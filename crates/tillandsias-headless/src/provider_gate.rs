//! ORDER 3124-ys7n: one gate in front of every call to a metered provider API.
//!
//! @trace order:3124-ys7n, spec:mcp-tool-socket
//! (design: openspec/changes/host-resource-quotas)
//!
//! It counts each project's calls, makes a busy project wait before others
//! suffer, repeats a safe call that failed for a passing reason, and says what
//! to do next when it gives up. It wraps [`HttpClient`], so a tool needs no
//! change to be on it.
//!
//! - The counts are in one small file, because each lane may be served by its
//!   own process. A forge cannot reach it. An unreadable count never blocks a
//!   READ: the provider's own 429 is behind it, and is obeyed for every lane.
//! - A project alone is limited only by the host's total. Shares matter only
//!   when several projects call and the total is no longer calm.
//! - All waiting inside one tool call is bounded ([`BUDGET_S`]).

use crate::cloudflare_oauth::{HttpClient, HttpResponse};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::cell::RefCell;
use std::collections::BTreeMap;
use std::path::PathBuf;
use std::time::Duration;

/// Seconds one tool call may spend waiting and repeating. A request itself may
/// take 15 s more; together they stay under a client's 60 s.
const BUDGET_S: u64 = 40;
const MAX_REPEATS: u32 = 3;
/// A 429 without Retry-After: hold off this long, then ask once.
const DEFAULT_COOLDOWN_S: u64 = 60;
const BACKOFF_CAP_S: u64 = 900;
const BUCKET_S: u64 = 10;
const KEEP_DAYS: u64 = 35;
const DAY_S: u64 = 86_400;

/// A provider's limit on calls in a sliding window.
pub(crate) struct Limit {
    pub resource: &'static str,
    /// The provider's figure.
    pub max: u64,
    pub window_s: u64,
}

/// "1,200 requests per five minute period per user"
/// (developers.cloudflare.com/fundamentals/api/reference/limits, 2026-12-31).
/// Our other computers use the same allowance, so 429 is still possible.
pub(crate) const CLOUDFLARE_API: Limit = Limit {
    resource: "cloudflare.api",
    max: 1200,
    window_s: 300,
};

impl Limit {
    /// What this host allows itself: 80%.
    fn safe(&self) -> u64 {
        self.max * 8 / 10
    }
}

#[derive(Clone, Default, Serialize, Deserialize)]
struct Project {
    /// 10-second bucket start → calls.
    #[serde(default)]
    recent: BTreeMap<u64, u64>,
    /// Day number → calls.
    #[serde(default)]
    days: BTreeMap<u64, u64>,
    #[serde(default)]
    refusals: u32,
    #[serde(default)]
    refused_at: u64,
}

#[derive(Clone, Default, Serialize, Deserialize)]
struct Counts {
    #[serde(default)]
    blocked_until: u64,
    #[serde(default)]
    projects: BTreeMap<String, Project>,
}

type State = BTreeMap<String, Counts>;

/// A named "not now", in the one shape every quota answers with.
#[derive(Clone, Debug, PartialEq)]
pub(crate) struct NotNow {
    pub state: &'static str,
    pub scope: &'static str,
    pub used: Option<u64>,
    pub limit: Option<u64>,
    pub retry_after_s: u64,
}

impl Counts {
    fn prune(&mut self, limit: &Limit, now: u64) {
        let day = now / DAY_S;
        for p in self.projects.values_mut() {
            p.recent.retain(|t, _| t + BUCKET_S + limit.window_s > now);
            p.days.retain(|d, _| d + KEEP_DAYS > day);
        }
        self.projects.retain(|_, p| !p.days.is_empty());
    }

    fn used(p: &Project) -> u64 {
        p.recent.values().sum()
    }

    /// Whether `project` may call now. Pure over the counts and the clock.
    fn judge(&self, limit: &Limit, project: &str, now: u64) -> Result<(), NotNow> {
        let frees = |first: Option<&u64>| {
            first.map_or(1, |t| {
                (t + BUCKET_S + limit.window_s).saturating_sub(now).max(1)
            })
        };
        if self.blocked_until > now {
            return Err(NotNow {
                state: "throttled",
                scope: "account",
                used: None,
                limit: Some(limit.max),
                retry_after_s: self.blocked_until - now,
            });
        }
        let total: u64 = self.projects.values().map(Self::used).sum();
        if total >= limit.safe() {
            let first = self.projects.values().flat_map(|p| p.recent.keys()).min();
            return Err(NotNow {
                state: "throttled",
                scope: "host",
                used: Some(total),
                limit: Some(limit.safe()),
                retry_after_s: frees(first),
            });
        }
        let share = self.share(limit, project);
        let mine = self.projects.get(project);
        let used = mine.map_or(0, Self::used);
        if total * 10 >= limit.safe() * 6 && used >= share {
            return Err(NotNow {
                state: "throttled",
                scope: "project",
                used: Some(used),
                limit: Some(share),
                retry_after_s: frees(mine.and_then(|p| p.recent.keys().next())),
            });
        }
        Ok(())
    }

    /// Equal parts between the projects that called in this window.
    fn share(&self, limit: &Limit, project: &str) -> u64 {
        let others = self
            .projects
            .iter()
            .filter(|(n, p)| n.as_str() != project && Self::used(p) > 0)
            .count() as u64;
        limit.safe() / (others + 1)
    }

    fn count(&mut self, project: &str, now: u64) {
        let p = self.projects.entry(project.to_string()).or_default();
        *p.recent.entry(now - now % BUCKET_S).or_default() += 1;
        *p.days.entry(now / DAY_S).or_default() += 1;
    }

    /// Each refusal in a row doubles the wait it names, up to 15 minutes, so an
    /// agent that asks again at once is told to stay away longer.
    fn refuse(&mut self, project: &str, now: u64, mut n: NotNow) -> NotNow {
        let p = self.projects.entry(project.to_string()).or_default();
        // An entry lives as long as its days; a refused project may have none.
        p.days.entry(now / DAY_S).or_default();
        if now.saturating_sub(p.refused_at) > BACKOFF_CAP_S {
            p.refusals = 0;
        }
        let backoff = (2u64 << p.refusals.min(9)).min(BACKOFF_CAP_S);
        p.refusals += 1;
        p.refused_at = now;
        n.retry_after_s = n.retry_after_s.max(backoff);
        n
    }
}

/// Time and chance, so the rules are tested without either.
pub(crate) trait Clock {
    fn now(&self) -> u64;
    fn sleep(&self, d: Duration);
    /// 0.0 to 1.0.
    fn chance(&self) -> f64;
}

pub(crate) struct Real;

impl Clock for Real {
    fn now(&self) -> u64 {
        std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map_or(0, |d| d.as_secs())
    }
    fn sleep(&self, d: Duration) {
        std::thread::sleep(d);
    }
    fn chance(&self) -> f64 {
        let mut b = [0u8; 1];
        let _ = getrandom::fill(&mut b);
        f64::from(b[0]) / 255.0
    }
}

pub(crate) fn counts_file() -> PathBuf {
    tillandsias_core::config::state_dir().join("provider-calls.json")
}

/// One tool call's way to a provider.
pub(crate) struct Gate<'a> {
    pub http: &'a dyn HttpClient,
    pub clock: &'a dyn Clock,
    pub limit: &'static Limit,
    /// The lane's project, from the socket; never from a request.
    pub project: &'a str,
    /// Only URLs under this base are counted here.
    pub base: &'a str,
    pub file: PathBuf,
    until: u64,
    /// Why the last call gave up, for the answer.
    last: RefCell<Option<NotNow>>,
}

impl<'a> Gate<'a> {
    pub fn new(
        http: &'a dyn HttpClient,
        clock: &'a dyn Clock,
        limit: &'static Limit,
        project: &'a str,
        base: &'a str,
        file: PathBuf,
    ) -> Self {
        Self {
            http,
            clock,
            limit,
            project,
            base,
            file,
            until: clock.now() + BUDGET_S,
            last: RefCell::new(None),
        }
    }

    /// Change the counts under a lock shared by every process on this host.
    fn with_counts<T>(&self, f: impl FnOnce(&mut Counts, u64) -> T) -> Result<T, String> {
        let _lock = crate::resource_lock::acquire("provider-calls", Duration::from_secs(5), false)?;
        let mut state: State = std::fs::read(&self.file)
            .ok()
            .and_then(|b| serde_json::from_slice(&b).ok())
            .unwrap_or_default();
        let now = self.clock.now();
        let counts = state.entry(self.limit.resource.to_string()).or_default();
        counts.prune(self.limit, now);
        let out = f(counts, now);
        let dir = self.file.parent().ok_or("no folder")?;
        std::fs::create_dir_all(dir).map_err(|e| e.to_string())?;
        let part = self.file.with_extension("part");
        let body = serde_json::to_vec(&state).map_err(|e| e.to_string())?;
        std::fs::write(&part, body).map_err(|e| e.to_string())?;
        std::fs::rename(&part, &self.file).map_err(|e| e.to_string())?;
        Ok(out)
    }

    /// Wait `s` (plus up to a fifth, so lanes do not return together) when it
    /// fits in what is left of this call.
    fn wait(&self, s: u64) -> bool {
        let d = s as f64 * (1.0 + 0.2 * self.clock.chance());
        if self.clock.now() + d.ceil() as u64 > self.until {
            return false;
        }
        self.clock.sleep(Duration::from_secs_f64(d));
        true
    }

    /// Count this call, or say why not now.
    fn enter(&self) -> Result<(), NotNow> {
        loop {
            let verdict = self.with_counts(|c, now| {
                let v = c.judge(self.limit, self.project, now);
                if v.is_ok() {
                    c.count(self.project, now);
                }
                v
            });
            match verdict {
                Ok(Ok(())) => return Ok(()),
                Ok(Err(n)) if self.wait(n.retry_after_s) => continue,
                Ok(Err(n)) => return Err(self.refuse(n)),
                Err(e) => {
                    eprintln!("note:provider-gate:not-counted:{e} (the read goes ahead)");
                    return Ok(());
                }
            }
        }
    }

    fn refuse(&self, n: NotNow) -> NotNow {
        self.with_counts(|c, now| c.refuse(self.project, now, n.clone()))
            .unwrap_or(n)
    }

    /// A GET through the gate.
    fn get(&self, url: &str, bearer: &str) -> Result<HttpResponse, String> {
        self.run(
            |r: &HttpResponse| (r.status, r.retry_after_s),
            || self.http.get_with_bearer(url, bearer),
        )
    }

    /// Make one call that is SAFE TO REPEAT: counted, held back when it must
    /// be, and repeated after a passing failure. `facts` reads the status and
    /// Retry-After from an answer.
    pub fn run<T>(
        &self,
        facts: impl Fn(&T) -> (u16, Option<u64>),
        mut call: impl FnMut() -> Result<T, String>,
    ) -> Result<T, String> {
        let mut repeats = 0;
        loop {
            if let Err(n) = self.enter() {
                *self.last.borrow_mut() = Some(n);
                return Err("gate:throttled".into());
            }
            let out = call();
            let answer = out.as_ref().ok().map(&facts);
            let passing = match (&out, answer) {
                (_, Some((429, told))) => {
                    // Every lane holds off, not only this one.
                    let s = told.unwrap_or(DEFAULT_COOLDOWN_S);
                    let _ = self.with_counts(|c, now| {
                        c.blocked_until = c.blocked_until.max(now + s);
                    });
                    Some(("throttled", s))
                }
                (_, Some((500 | 502 | 503 | 504, told))) => {
                    Some(("unknown", told.unwrap_or(1 << repeats)))
                }
                // Our own unsupported or misbuilt request does not pass by itself.
                (Err(e), _) if e.ends_with("unsupported") || e.ends_with("request-build") => None,
                (Err(_), _) => Some(("unknown", 1 << repeats)),
                _ => None,
            };
            let Some((state, s)) = passing else {
                if answer.is_some_and(|(status, _)| status < 400) {
                    *self.last.borrow_mut() = None;
                    let _ = self.with_counts(|c, _| {
                        if let Some(p) = c.projects.get_mut(self.project) {
                            p.refusals = 0;
                        }
                    });
                }
                return out;
            };
            if repeats < MAX_REPEATS && self.wait(s) {
                repeats += 1;
                continue;
            }
            let n = NotNow {
                state,
                scope: "account",
                used: None,
                limit: (state == "throttled").then_some(self.limit.max),
                retry_after_s: s.max(30),
            };
            *self.last.borrow_mut() = Some(self.refuse(n));
            return out;
        }
    }

    /// Why the last call gave up, if it did.
    pub fn gave_up(&self) -> Option<NotNow> {
        self.last.borrow().clone()
    }

    /// This project's and the host's calls in the window, and today's.
    pub fn usage(&self) -> Option<Value> {
        self.with_counts(|c, now| {
            let mine = c.projects.get(self.project).cloned().unwrap_or_default();
            json!({
                "resource": self.limit.resource,
                "window_s": self.limit.window_s,
                "used": c.projects.values().map(Counts::used).sum::<u64>(),
                "limit": self.limit.safe(),
                "project_used": Counts::used(&mine),
                "project_share": c.share(self.limit, self.project),
                "project_today": mine.days.get(&(now / DAY_S)).copied().unwrap_or(0),
                "throttled_for_s": c.blocked_until.saturating_sub(now),
            })
        })
        .ok()
    }

    /// The refusal as an agent gets it: the text it always had, one more line
    /// that says what to do next, and the same facts as data.
    pub fn error(&self, text: String) -> (String, Value) {
        let first = text.lines().next().unwrap_or("");
        let reason = first.splitn(3, ':').nth(2).unwrap_or(first).to_string();
        let mut data = json!({ "reason": reason, "resource": self.limit.resource });
        let next = if let Some(n) = self.last.borrow().as_ref() {
            data["state"] = n.state.into();
            data["scope"] = n.scope.into();
            data["used"] = json!(n.used);
            data["limit"] = json!(n.limit);
            data["unit"] = format!("requests per {} s", self.limit.window_s).into();
            data["retry_after_s"] = n.retry_after_s.into();
            format!(
                "do other work for about {} s, then ask once more; the host already waited and repeated the call",
                n.retry_after_s
            )
        } else if let Some(scope) = reason.strip_prefix("scope-missing:") {
            data["state"] = "unknown".into();
            data["permission"] = scope.into();
            "do not ask again; tell the user which permission is missing and go on without this read"
                .into()
        } else if reason.contains("argument") || reason == "unknown-tool" || reason == "not-found" {
            "correct the call as the remedy says, then ask again".into()
        } else {
            "do not repeat it unchanged; follow the remedy, or tell the user".into()
        };
        data["retryable"] = data.get("retry_after_s").is_some().into();
        data["instead"] = next.clone().into();
        (format!("{text}\n  next: {next}"), data)
    }
}

impl HttpClient for Gate<'_> {
    fn get(&self, url: &str) -> Result<HttpResponse, String> {
        self.http.get(url)
    }
    fn post_form(&self, url: &str, form: &[(&str, &str)]) -> Result<HttpResponse, String> {
        self.http.post_form(url, form)
    }
    fn get_with_bearer(&self, url: &str, bearer: &str) -> Result<HttpResponse, String> {
        if url.starts_with(self.base) {
            Gate::get(self, url, bearer)
        } else {
            self.http.get_with_bearer(url, bearer)
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::cell::Cell;

    /// A clock that moves only when the gate sleeps.
    struct Fake(Cell<u64>, RefCell<Vec<u64>>);
    impl Fake {
        fn new() -> Self {
            Self(Cell::new(1_000_000), RefCell::new(Vec::new()))
        }
    }
    impl Clock for Fake {
        fn now(&self) -> u64 {
            self.0.get()
        }
        fn sleep(&self, d: Duration) {
            self.0.set(self.0.get() + d.as_secs());
            self.1.borrow_mut().push(d.as_secs());
        }
        fn chance(&self) -> f64 {
            0.0
        }
    }

    /// Answers in order; the last one repeats.
    struct Api(Vec<Result<(u16, Option<u64>), &'static str>>, Cell<usize>);
    impl Api {
        fn new(a: &[Result<(u16, Option<u64>), &'static str>]) -> Self {
            Self(a.to_vec(), Cell::new(0))
        }
    }
    impl HttpClient for Api {
        fn get(&self, _: &str) -> Result<HttpResponse, String> {
            Err("no".into())
        }
        fn post_form(&self, _: &str, _: &[(&str, &str)]) -> Result<HttpResponse, String> {
            Err("no".into())
        }
        fn get_with_bearer(&self, _: &str, _: &str) -> Result<HttpResponse, String> {
            let i = self.1.replace(self.1.get() + 1);
            match self.0[i.min(self.0.len() - 1)] {
                Ok((status, retry_after_s)) => Ok(HttpResponse {
                    status,
                    body: String::new(),
                    retry_after_s,
                }),
                Err(e) => Err(e.into()),
            }
        }
    }

    const B: &str = "https://api.test/";
    static SMALL: Limit = Limit {
        resource: "test.api",
        max: 100,
        window_s: 300,
    };

    fn gate<'a>(
        api: &'a Api,
        clock: &'a Fake,
        project: &'a str,
        dir: &tempfile::TempDir,
    ) -> Gate<'a> {
        Gate::new(
            api,
            clock,
            &SMALL,
            project,
            B,
            dir.path().join("s/calls.json"),
        )
    }
    fn go(g: &Gate) -> Result<u16, String> {
        g.get_with_bearer("https://api.test/x", "t")
            .map(|r| r.status)
    }

    #[test]
    fn provider_gate_repeats_a_passing_failure_with_growing_waits() {
        let (dir, clock) = (tempfile::tempdir().unwrap(), Fake::new());
        let api = Api::new(&[
            Ok((503, None)),
            Err("x:transport-get-timeout"),
            Ok((200, None)),
        ]);
        assert_eq!(go(&gate(&api, &clock, "a", &dir)), Ok(200));
        assert_eq!(*clock.1.borrow(), [1, 2]);
        assert_eq!(api.1.get(), 3);

        // It gives up, keeps the provider's answer, and says when to ask again.
        let (dir, clock) = (tempfile::tempdir().unwrap(), Fake::new());
        let api = Api::new(&[Ok((502, None))]);
        let g = gate(&api, &clock, "a", &dir);
        assert_eq!(go(&g), Ok(502));
        assert_eq!(*clock.1.borrow(), [1, 2, 4]);
        let (text, data) = g.error("refused:cloudflare-mcp:http-502\n  why: x".into());
        assert_eq!(data["state"], "unknown", "{data}");
        assert_eq!(data["retry_after_s"], 30);
        assert_eq!(data["reason"], "http-502");
        assert!(
            text.starts_with("refused:cloudflare-mcp:http-502\n"),
            "{text}"
        );
        assert!(
            text.contains("\n  next: do other work for about 30 s"),
            "{text}"
        );
    }

    #[test]
    fn provider_gate_never_repeats_an_answer_that_will_not_change() {
        for s in [400, 401, 403, 404] {
            let (dir, clock) = (tempfile::tempdir().unwrap(), Fake::new());
            let api = Api::new(&[Ok((s, None))]);
            assert_eq!(go(&gate(&api, &clock, "a", &dir)), Ok(s));
            assert_eq!(api.1.get(), 1, "{s}");
            assert!(clock.1.borrow().is_empty());
        }
    }

    #[test]
    fn provider_gate_honours_retry_after_and_holds_every_lane() {
        let (dir, clock) = (tempfile::tempdir().unwrap(), Fake::new());
        let api = Api::new(&[Ok((429, Some(7))), Ok((200, None))]);
        assert_eq!(go(&gate(&api, &clock, "a", &dir)), Ok(200));
        assert_eq!(*clock.1.borrow(), [7]);

        // Longer than the call may wait: refused at once, and another project
        // is refused too without a request to the provider.
        let api = Api::new(&[Ok((429, Some(290)))]);
        let g = gate(&api, &clock, "a", &dir);
        assert_eq!(go(&g), Ok(429));
        let (_, data) = g.error("refused:cloudflare-mcp:rate-limited".into());
        assert_eq!(
            (&data["state"], &data["retry_after_s"]),
            (&json!("throttled"), &json!(290))
        );
        let other = Api::new(&[Ok((200, None))]);
        let g = gate(&other, &clock, "b", &dir);
        assert_eq!(go(&g), Err("gate:throttled".into()));
        assert_eq!(other.1.get(), 0);
        clock.0.set(clock.0.get() + 291);
        assert_eq!(go(&gate(&other, &clock, "b", &dir)), Ok(200));
    }

    #[test]
    fn provider_gate_one_project_alone_gets_the_whole_host_total() {
        let (dir, clock) = (tempfile::tempdir().unwrap(), Fake::new());
        let api = Api::new(&[Ok((200, None))]);
        for i in 0..80 {
            assert_eq!(go(&gate(&api, &clock, "a", &dir)), Ok(200), "call {i}");
        }
        let g = gate(&api, &clock, "a", &dir);
        assert_eq!(go(&g), Err("gate:throttled".into()));
        assert_eq!(api.1.get(), 80);
        let (_, data) = g.error("refused:cloudflare-mcp:throttled".into());
        assert_eq!(
            (&data["scope"], &data["used"], &data["limit"]),
            (&json!("host"), &json!(80), &json!(80))
        );
        // The window passes and it works again.
        clock.0.set(clock.0.get() + 320);
        assert_eq!(go(&gate(&api, &clock, "a", &dir)), Ok(200));
    }

    #[test]
    fn provider_gate_a_busy_project_leaves_room_for_another() {
        let (dir, clock) = (tempfile::tempdir().unwrap(), Fake::new());
        let api = Api::new(&[Ok((200, None))]);
        assert_eq!(go(&gate(&api, &clock, "small", &dir)), Ok(200));
        let mut busy = 0;
        while go(&gate(&api, &clock, "busy", &dir)).is_ok() {
            busy += 1;
            assert!(busy < 80, "the busy project was never held");
        }
        // Over its half (40) while calm (under 48), then held.
        assert_eq!(busy, 47);
        let u = gate(&api, &clock, "small", &dir).usage().unwrap();
        assert_eq!(
            (&u["project_used"], &u["project_share"], &u["used"]),
            (&json!(1), &json!(40), &json!(48))
        );
        assert_eq!(go(&gate(&api, &clock, "small", &dir)), Ok(200));
    }

    #[test]
    fn provider_gate_refusals_in_a_row_name_longer_waits() {
        let (dir, clock) = (tempfile::tempdir().unwrap(), Fake::new());
        let g0 = Api::new(&[Ok((429, Some(41)))]);
        assert_eq!(go(&gate(&g0, &clock, "a", &dir)), Ok(429));
        let waits: Vec<u64> = (0..12)
            .map(|_| {
                let g = gate(&g0, &clock, "a", &dir);
                assert!(go(&g).is_err());
                g.last.borrow().as_ref().unwrap().retry_after_s
            })
            .collect();
        assert_eq!(waits[0], 41);
        assert_eq!(*waits.last().unwrap(), BACKOFF_CAP_S);
        assert!(waits.windows(2).all(|w| w[0] <= w[1]), "{waits:?}");
    }

    #[test]
    fn provider_gate_a_broken_count_never_blocks_a_read() {
        let (dir, clock) = (tempfile::tempdir().unwrap(), Fake::new());
        std::fs::create_dir_all(dir.path().join("s")).unwrap();
        std::fs::write(dir.path().join("s/calls.json"), "{half").unwrap();
        let api = Api::new(&[Ok((200, None))]);
        assert_eq!(go(&gate(&api, &clock, "a", &dir)), Ok(200));
        // The folder's name is taken by a file: nothing can be counted.
        std::fs::write(dir.path().join("f"), "").unwrap();
        let mut g = gate(&api, &clock, "a", &dir);
        g.file = dir.path().join("f/calls.json");
        assert_eq!(go(&g), Ok(200));
    }

    #[test]
    fn provider_gate_names_a_missing_permission_and_counts_only_its_own_provider() {
        let (dir, clock) = (tempfile::tempdir().unwrap(), Fake::new());
        let api = Api::new(&[Ok((403, None))]);
        let g = gate(&api, &clock, "a", &dir);
        assert_eq!(go(&g), Ok(403));
        let (text, data) =
            g.error("refused:cloudflare-mcp:scope-missing:zone.read\n  why: x".into());
        assert_eq!(data["permission"], "zone.read");
        assert_eq!(
            (&data["state"], &data["retryable"]),
            (&json!("unknown"), &json!(false))
        );
        assert!(text.contains("which permission is missing"), "{text}");
        assert!(g.get_with_bearer("https://other.test/x", "t").is_ok());
        assert_eq!(g.usage().unwrap()["project_used"], 1);
    }

    /// The real client dropped the header, so nothing could honour it.
    #[test]
    fn provider_gate_the_real_client_keeps_retry_after() {
        use std::io::{Read, Write};
        let l = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let url = format!("http://{}/x", l.local_addr().unwrap());
        let t = std::thread::spawn(move || {
            let (mut c, _) = l.accept().unwrap();
            let _ = c.read(&mut [0u8; 2048]);
            c.write_all(
                b"HTTP/1.1 429 X\r\nRetry-After: 17\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
            )
            .unwrap();
        });
        let http = crate::cloudflare_oauth::ReqwestHttpClient::default();
        let r = http.get_with_bearer(&url, "t").unwrap();
        t.join().unwrap();
        assert_eq!((r.status, r.retry_after_s), (429, Some(17)));
    }
}
