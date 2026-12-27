// @trace order:2538-fagt, order:3094-nj4v, order:3095-dnsi, openspec/changes/fleet-messaging-poc/specs/fleet-messaging/spec.md
//
// presence — which agents run on this host, for `msg agents`.
//
// A launch leaves one record under <root>/agents, which no forge can see. On
// its TTL sweep the mover asks which of those containers run and writes the
// roster, with an expiry, into every lane as agents.yaml. A stopped forge is
// left out of the next roster; a stopped mover lets the roster itself expire.

use crate::lanefs::{self, Lane};
use crate::store::{self, box_files, fmt_ts, parse_ts, read_yaml};
use chrono::{DateTime, Duration, Utc};
use serde::{Deserialize, Serialize};
use std::collections::BTreeSet;
use std::io;
use std::path::Path;

/// How long a roster entry lives after the mover last saw its forge: three sweeps.
pub const AGENT_TTL_S: i64 = 180;
/// How long a launch record waits for its container to appear.
pub const START_GRACE_S: i64 = 600;
/// The roster's name in a lane directory.
pub const ROSTER: &str = "agents.yaml";

/// What a launch records, once.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Launch {
    pub container: String,
    pub address: String,
    pub harness: String,
    pub project: String,
    pub since: String,
}

/// One roster entry.
#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord, Serialize, Deserialize)]
pub struct Agent {
    pub address: String,
    pub harness: String,
    pub project: String,
    pub since: String,
    pub expires: String,
    /// 3094-nj4v: set by the mover, never by an agent, while the harness's
    /// provider refuses it; the time the limit lifts, or "unknown".
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub rate_limited_until: Option<String>,
}

/// 3094-nj4v: the mover's renewal mark in every lane, so an empty roster
/// (no forge runs) is told apart from a roster nobody renews (no mover).
pub const RENEWED: &str = "agents.renewed";

/// What a sender learns about a recipient at queue time (3094-nj4v).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Recipient {
    Online,
    RateLimited(String),
    Offline,
    /// Another host, the bare-metal `host` lane, or no mover renews the roster.
    Unknown,
}

impl Recipient {
    /// The state token, or None when nothing is known.
    pub fn token(&self) -> Option<String> {
        match self {
            Recipient::Online => Some("online".into()),
            Recipient::RateLimited(u) => Some(format!("rate-limited:until={u}")),
            Recipient::Offline => Some("offline".into()),
            Recipient::Unknown => None,
        }
    }
}

/// The state of `address` as this lane's roster tells it. Only a forge lane on
/// `host` is judged: other hosts and the bare-metal `host` lane are Unknown.
pub fn recipient(lane_dir: &Path, host: &str, address: &str, now: DateTime<Utc>) -> Recipient {
    let Some((h, lane)) = address.split_once('/') else {
        return Recipient::Unknown;
    };
    if h != host || lane == "host" {
        return Recipient::Unknown;
    }
    let renewed = Lane::open(lane_dir)
        .and_then(|l| l.read("", RENEWED))
        .ok()
        .flatten()
        .and_then(|b| parse_ts(String::from_utf8_lossy(&b).trim()));
    if renewed.is_none_or(|t| now >= t) {
        return Recipient::Unknown;
    }
    match live(lane_dir, now)
        .into_iter()
        .find(|a| a.address == address)
    {
        None => Recipient::Offline,
        Some(a) => match a.rate_limited_until {
            Some(u) if u == "unknown" || parse_ts(&u).is_none_or(|t| now < t) => {
                Recipient::RateLimited(u)
            }
            _ => Recipient::Online,
        },
    }
}

/// 3095-dnsi: the provider-limit record a forge's harness wrapper leaves at
/// the top of its own lane (images/default/lib-provider-limit.sh), named here
/// so the wrapper and the mover agree on it.
pub const LIMIT_RECORD: &str = "provider-limit";

/// The time the recorded limit of `l`'s lane lifts, while it has not. The
/// record is `<until-epoch> <until-utc> ...`; a malformed or lifted one is None.
pub fn lane_rate_limit(root: &Path, l: &Launch, now: DateTime<Utc>) -> Option<String> {
    let lane = l.address.split_once('/')?.1;
    let bytes = Lane::open(&root.join("lanes").join(lane))
        .and_then(|d| d.read("", LIMIT_RECORD))
        .ok()??;
    let text = String::from_utf8_lossy(&bytes);
    let mut it = text.split_whitespace();
    let until: i64 = it.next()?.parse().ok()?;
    let utc = it.next()?;
    (now.timestamp() < until && parse_ts(utc).is_some()).then(|| utc.to_string())
}

pub fn record_launch(root: &Path, l: &Launch) -> io::Result<()> {
    if l.container.is_empty() || l.container.starts_with('.') || l.container.contains(['/', '\\']) {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            format!("{:?} is not a container name", l.container),
        ));
    }
    let dir = root.join("agents");
    let y = serde_yaml::to_string(l).map_err(io::Error::other)?;
    store::write_durable(&dir.join("tmp"), &dir, &l.container, y.as_bytes()).map(|_| ())
}

/// Write the roster of running agents into every lane of `lanes`. `running`
/// names the running containers, and is asked only when there is a launch
/// record; `None` means it could not tell, and the rosters are left to expire.
pub fn refresh(
    root: &Path,
    lanes: &[String],
    now: DateTime<Utc>,
    running: impl FnOnce() -> Option<BTreeSet<String>>,
    rate_limited_until: impl Fn(&Launch) -> Option<String>,
) {
    let mut agents = Vec::new();
    let files = box_files(&root.join("agents"));
    if !files.is_empty() {
        let Some(up) = running() else { return };
        for f in files {
            let Some(l) = read_yaml::<Launch>(&f) else {
                let _ = std::fs::remove_file(&f);
                continue;
            };
            if up.contains(&l.container) {
                let limited = rate_limited_until(&l);
                agents.push(Agent {
                    rate_limited_until: limited,
                    address: l.address,
                    harness: l.harness,
                    project: l.project,
                    since: l.since,
                    expires: fmt_ts(now + Duration::seconds(AGENT_TTL_S)),
                });
            } else if parse_ts(&l.since).is_none_or(|t| now >= t + Duration::seconds(START_GRACE_S))
            {
                let _ = std::fs::remove_file(&f);
            }
        }
    }
    agents.sort();
    let body = serde_yaml::to_string(&agents).unwrap_or_default();
    let renewed = fmt_ts(now + Duration::seconds(AGENT_TTL_S));
    for lane in lanes {
        // A lane that is not plain is reported by the pass that drains it.
        let Ok(l) = Lane::open(&root.join("lanes").join(lane)) else {
            continue;
        };
        let _ = l.write_durable(
            "inbox/tmp",
            "",
            RENEWED,
            renewed.as_bytes(),
            lanefs::no_sync,
        );
        let _ = if agents.is_empty() {
            l.remove("", ROSTER).map(|_| ())
        } else {
            l.write_durable("inbox/tmp", "", ROSTER, body.as_bytes(), lanefs::no_sync)
        };
    }
}

/// The agents this lane's roster names that have not expired.
pub fn live(lane_dir: &Path, now: DateTime<Utc>) -> Vec<Agent> {
    let bytes = Lane::open(lane_dir).and_then(|l| l.read("", ROSTER));
    let Ok(Some(bytes)) = bytes else {
        return Vec::new();
    };
    let all: Vec<Agent> = serde_yaml::from_slice(&bytes).unwrap_or_default();
    all.into_iter()
        .filter(|a| parse_ts(&a.expires).is_some_and(|t| now < t))
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn at(s: i64) -> DateTime<Utc> {
        parse_ts("2026-12-19T10:00:00Z").unwrap() + Duration::seconds(s)
    }

    fn launch(container: &str, harness: &str) -> Launch {
        Launch {
            container: container.into(),
            address: "h/a-default".into(),
            harness: harness.into(),
            project: "a".into(),
            since: fmt_ts(at(0)),
        }
    }

    fn up(names: &[&str]) -> Option<BTreeSet<String>> {
        Some(names.iter().map(|n| n.to_string()).collect())
    }

    fn root() -> (tempfile::TempDir, Vec<String>) {
        let t = tempfile::tempdir().unwrap();
        let lanes = vec!["a-default".to_string(), "host".to_string()];
        for l in &lanes {
            store::ensure_lane(&t.path().join("lanes").join(l)).unwrap();
        }
        (t, lanes)
    }

    #[test]
    fn every_lane_sees_the_running_agents_and_a_stopped_one_leaves() {
        let (t, lanes) = root();
        let r = t.path();
        record_launch(r, &launch("c1", "claude")).unwrap();
        record_launch(r, &launch("c2", "codex")).unwrap();
        refresh(r, &lanes, at(5), || up(&["c1", "c2"]), |_| None);
        for l in &lanes {
            let got = live(&r.join("lanes").join(l), at(6));
            let h: Vec<_> = got.iter().map(|a| a.harness.as_str()).collect();
            assert_eq!(h, ["claude", "codex"], "{l}");
        }
        refresh(r, &lanes, at(START_GRACE_S), || up(&["c2"]), |_| None);
        let got = live(&r.join("lanes/host"), at(START_GRACE_S));
        assert_eq!(got.len(), 1);
        assert_eq!(got[0].harness, "codex");
        assert!(!r.join("agents/c1").exists());
        refresh(r, &lanes, at(2 * START_GRACE_S), || up(&[]), |_| None);
        assert!(!r.join("lanes/host").join(ROSTER).exists());
    }

    #[test]
    fn a_roster_nobody_renews_expires_after_its_ttl() {
        let (t, lanes) = root();
        let (r, host) = (t.path(), t.path().join("lanes/host"));
        record_launch(r, &launch("c1", "claude")).unwrap();
        refresh(r, &lanes, at(0), || up(&["c1"]), |_| None);
        // Podman could not answer: nothing is renewed and no record is dropped.
        refresh(r, &lanes, at(START_GRACE_S), || None, |_| None);
        assert_eq!(live(&host, at(AGENT_TTL_S - 1)).len(), 1);
        assert!(live(&host, at(AGENT_TTL_S)).is_empty());
        refresh(r, &lanes, at(START_GRACE_S), || up(&["c1"]), |_| None);
        assert_eq!(live(&host, at(START_GRACE_S)).len(), 1);
    }

    #[test]
    fn a_launch_still_starting_keeps_its_record_and_is_not_listed() {
        let (t, lanes) = root();
        let r = t.path();
        record_launch(r, &launch("c1", "claude")).unwrap();
        refresh(r, &lanes, at(30), || up(&[]), |_| None);
        assert!(live(&r.join("lanes/host"), at(30)).is_empty());
        refresh(r, &lanes, at(60), || up(&["c1"]), |_| None);
        assert_eq!(live(&r.join("lanes/host"), at(60)).len(), 1);
    }

    #[test]
    fn without_a_launch_record_nobody_asks_what_runs() {
        let (t, lanes) = root();
        refresh(t.path(), &lanes, at(0), || panic!("asked"), |_| None);
        assert!(record_launch(t.path(), &launch("../x", "claude")).is_err());
    }

    // 3094-nj4v: what a sender is told about a recipient.
    #[test]
    fn a_sender_learns_online_rate_limited_offline_or_unknown() {
        let (t, lanes) = root();
        let r = t.path();
        let me = r.join("lanes/host");
        // No mover has renewed the roster: nothing is claimed.
        assert_eq!(
            recipient(&me, "h", "h/a-default", at(0)),
            Recipient::Unknown
        );
        record_launch(r, &launch("c1", "opencode")).unwrap();
        refresh(r, &lanes, at(0), || up(&["c1"]), |_| None);
        assert_eq!(recipient(&me, "h", "h/a-default", at(1)), Recipient::Online);
        assert_eq!(
            recipient(&me, "h", "h/b-default", at(1)),
            Recipient::Offline
        );
        assert_eq!(
            recipient(&me, "h", "other/a-default", at(1)),
            Recipient::Unknown
        );
        assert_eq!(recipient(&me, "h", "h/host", at(1)), Recipient::Unknown);
        let until = fmt_ts(at(3600));
        refresh(r, &lanes, at(60), || up(&["c1"]), |_| Some(until.clone()));
        assert_eq!(
            recipient(&me, "h", "h/a-default", at(61)),
            Recipient::RateLimited(until.clone())
        );
        assert_eq!(
            Recipient::RateLimited(until.clone()).token().unwrap(),
            format!("rate-limited:until={until}")
        );
        // The forge stopped: the next sweep reports it offline.
        refresh(r, &lanes, at(120), || up(&[]), |_| None);
        assert_eq!(
            recipient(&me, "h", "h/a-default", at(121)),
            Recipient::Offline
        );
        // The mover stopped: after the renewal lapses nothing is claimed.
        assert_eq!(
            recipient(&me, "h", "h/a-default", at(120 + AGENT_TTL_S)),
            Recipient::Unknown
        );
    }

    // 3095-dnsi: the mover reads the limit record the wrapper left in the lane.
    #[test]
    fn a_limit_record_in_the_lane_marks_its_agent_until_it_lifts() {
        let (t, lanes) = root();
        let r = t.path();
        let l = launch("c1", "opencode");
        record_launch(r, &l).unwrap();
        assert_eq!(lane_rate_limit(r, &l, at(0)), None);
        let until = at(3600);
        let rec = format!(
            "{} {} {}\n",
            until.timestamp(),
            fmt_ts(until),
            fmt_ts(at(0))
        );
        std::fs::write(r.join("lanes/a-default").join(LIMIT_RECORD), rec).unwrap();
        refresh(
            r,
            &lanes,
            at(0),
            || up(&["c1"]),
            |x| lane_rate_limit(r, x, at(0)),
        );
        let me = r.join("lanes/host");
        assert_eq!(
            recipient(&me, "h", "h/a-default", at(1)),
            Recipient::RateLimited(fmt_ts(until))
        );
        // Lifted: the next sweep reports it online again.
        refresh(
            r,
            &lanes,
            at(3600),
            || up(&["c1"]),
            |x| lane_rate_limit(r, x, at(3600)),
        );
        assert_eq!(
            recipient(&me, "h", "h/a-default", at(3601)),
            Recipient::Online
        );
        std::fs::write(r.join("lanes/a-default").join(LIMIT_RECORD), "junk\n").unwrap();
        assert_eq!(lane_rate_limit(r, &l, at(0)), None);
    }
}
