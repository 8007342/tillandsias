//! ORDER 3124-twya: `r2.*`, a project's private file storage, for agents.
//!
//! @trace order:3124-twya
//! (design: openspec/changes/r2-storage-tools)
//!
//! The host does the work: the forge names a file and a key, never a bucket, a
//! project or an address. Storage is open to a project only where the operator
//! wrote it into `r2.toml` on this computer and stored a key in the vault.
//! Every write is signed into [`crate::r2_ledger`] first. While the account's
//! use cannot be read, writes stop.

// A refusal carries its numbers; these calls wait on a network, not on a move.
#![allow(clippy::result_large_err)]

use crate::provider_gate::{Clock, Gate, Limit};
use crate::r2_ledger::{File, Limits, Object, Op, Reported, Reserved, Stop};
use crate::r2_store::{Answer, S3, Store, listing, sha256_hex};
use serde_json::{Map, Value, json};
use std::collections::BTreeMap;
use std::path::PathBuf;
use std::sync::{Arc, mpsc};
use std::time::Duration;

/// Under the 100 MB a request through a Worker may have, so that the later
/// gateway changes nothing for an agent.
const MAX_FILE: u64 = 95_000_000;
/// How long one call waits for its upload. It goes on afterwards.
const UPLOAD_WAIT_S: u64 = 40;
/// Written by the project's own dashboard only.
const STATE: &str = "state/";
const PINS: &str = "state/pins.json";
const NOTES: &str = "state/operator-notes.jsonl";
pub(crate) const KEY_RECORD: &str = "secret/cloudflare/r2";

/// Our own pace towards R2; Cloudflare's page names no figure for one account.
static R2_API: Limit = Limit {
    resource: "r2.requests",
    max: 600,
    window_s: 300,
};

pub(crate) fn is_tool(name: &str) -> bool {
    name.starts_with("r2.")
}

/// The tools an agent sees: all of them where storage is open to its project.
pub(crate) fn descriptors(project: &str) -> Vec<Value> {
    if setup(project).is_ok() {
        all_descriptors()
    } else {
        Vec::new()
    }
}

fn all_descriptors() -> Vec<Value> {
    let key = json!({"type": "string", "description": "Name in storage, e.g. clips/a.mp4."});
    let tool = |name: &str, text: &str, props: Value, required: Value| {
        json!({"name": name, "description": text,
               "inputSchema": {"type": "object", "properties": props, "required": required}})
    };
    vec![
        tool(
            "r2.usage",
            "What this project stores in R2 and may still store, and whether writing works now. Call it before a batch.",
            json!({}),
            json!([]),
        ),
        tool(
            "r2.list",
            "Stored files under a prefix: size, date, sha256, pinned by r2.pin. 1000 a page.",
            json!({"prefix": {"type": "string"}, "cursor": {"type": "string", "description": "`next` from the last page."}}),
            json!([]),
        ),
        tool(
            "r2.get",
            "Copy one stored file into the project. Never overwrites.",
            json!({"key": key, "path": {"type": "string", "description": "Where, relative to the project."}}),
            json!(["key", "path"]),
        ),
        tool(
            "r2.put",
            "Store one project file (up to 95 MB) for the user's web pages or another computer. Never replaces a name. When it answers `uploading`, call it again the same way later.",
            json!({"path": {"type": "string", "description": "File, relative to the project."}, "key": key, "content_type": {"type": "string"}}),
            json!(["path", "key"]),
        ),
        tool(
            "r2.pin",
            "Protect one stored file from deletion.",
            json!({"key": key}),
            json!(["key"]),
        ),
        tool(
            "r2.unpin",
            "Undo r2.pin. What the user approved stays protected.",
            json!({"key": key}),
            json!(["key"]),
        ),
        tool(
            "r2.delete",
            "Delete one stored file by its exact name, only when the user asked for it. Refused for protected files.",
            json!({"key": key}),
            json!(["key"]),
        ),
        tool(
            "r2.evict",
            "List what the project's clean-up rules would delete to make room. It deletes nothing: show the list to the user.",
            json!({}),
            json!([]),
        ),
    ]
}

/// What the operator opened for one project on this computer.
#[derive(Clone, Debug)]
struct Setup {
    endpoint: String,
    bucket: String,
    /// The project's dashboard writes the two files under `state/`.
    state_files: bool,
    limits: Limits,
}

const NOT_OPEN: &str = "tell the user that R2 storage is not open for this project on this computer: it needs a bucket and a key from them. Keep the file in the project";

fn setup(project: &str) -> Result<Setup, Stop> {
    let file = tillandsias_core::config::config_dir().join("r2.toml");
    setup_from(std::fs::read_to_string(file).ok().as_deref(), project)
}

fn setup_from(text: Option<&str>, project: &str) -> Result<Setup, Stop> {
    let no = |reason: &str| Stop::new("unknown", reason, NOT_OPEN);
    let v: toml::Value = text
        .ok_or_else(|| no("not-open"))?
        .parse::<toml::Table>()
        .map(toml::Value::Table)
        .map_err(|_| no("r2-toml-unreadable"))?;
    let p = v
        .get("projects")
        .and_then(|p| p.get(project))
        .ok_or_else(|| no("not-open"))?;
    let bucket = p
        .get("bucket")
        .and_then(|b| b.as_str())
        .filter(|b| {
            (3..=63).contains(&b.len())
                && b.bytes()
                    .all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == b'-')
        })
        .ok_or_else(|| no("r2-toml-bucket"))?;
    let endpoint = v
        .get("endpoint")
        .and_then(|e| e.as_str())
        .filter(|e| crate::vault_bootstrap::cloudflare_token_endpoint_is_safe(e))
        .ok_or_else(|| no("r2-toml-endpoint"))?;
    let mut limits = Limits::default();
    if let Some(gb) = p.get("limit_gb").and_then(|g| g.as_integer()) {
        limits.project_bytes = (gb.max(0) as u64 * 1_000_000_000).min(limits.account_bytes);
    }
    Ok(Setup {
        endpoint: endpoint.into(),
        bucket: bucket.into(),
        state_files: p.get("state_files").and_then(|s| s.as_bool()) != Some(false),
        limits,
    })
}

/// The project's files, as its own forge sees them.
trait LaneFiles: Send + Sync {
    fn read(&self, rel: &str) -> Result<Vec<u8>, Stop>;
    fn write_new(&self, rel: &str, body: &[u8]) -> Result<(), Stop>;
}

type Use = dyn Fn() -> Result<Reported, Stop> + Send + Sync;
/// The project's clean-up rules, from its default branch; `None` without a file.
type Rules = dyn Fn() -> Result<Option<String>, Stop> + Send + Sync;

/// What a call needs; owned, because an upload may outlive the call.
#[derive(Clone)]
struct Env {
    project: String,
    setup: Setup,
    store: Arc<dyn Store>,
    files: Arc<dyn LaneFiles>,
    reported: Arc<Use>,
    rules: Arc<Rules>,
    ledger: Arc<File>,
    clock: Arc<dyn Clock + Send + Sync>,
    counts: PathBuf,
    upload_wait: Duration,
}

fn bad(reason: &str, instead: &str) -> Stop {
    Stop::new("refused", reason, instead)
}

fn key_ok(k: &str) -> Result<&str, Stop> {
    let fine = !k.is_empty()
        && k.len() <= 512
        && !k.starts_with('/')
        && !k.ends_with('/')
        && !k.chars().any(char::is_control)
        && k.split('/').all(|s| !matches!(s, "" | "." | ".."));
    fine.then_some(k).ok_or_else(|| {
        bad(
            "invalid-key",
            "use a name like clips/a.mp4: no leading or double slash, no .. and at most 512 bytes",
        )
    })
}

fn not_state(k: &str) -> Result<(), Stop> {
    if k.starts_with(STATE) {
        return Err(bad(
            "reserved-name",
            "names under state/ belong to the project's dashboard; choose another name",
        ));
    }
    Ok(())
}

fn kind_of(path: &str) -> &'static str {
    match path
        .rsplit('.')
        .next()
        .unwrap_or("")
        .to_ascii_lowercase()
        .as_str()
    {
        "mp4" => "video/mp4",
        "webm" => "video/webm",
        "png" => "image/png",
        "jpg" | "jpeg" => "image/jpeg",
        "webp" => "image/webp",
        "wav" => "audio/wav",
        "mp3" => "audio/mpeg",
        "json" => "application/json",
        "txt" | "md" => "text/plain; charset=utf-8",
        _ => "application/octet-stream",
    }
}

impl Env {
    fn now(&self) -> u64 {
        self.clock.now()
    }

    /// One request through the shared gate. All of ours may repeat: a `put`
    /// never replaces, so a second one finds the first.
    fn ask(&self, call: impl FnMut() -> Result<Answer, String>) -> Result<Answer, Stop> {
        let http = crate::cloudflare_oauth::ReqwestHttpClient::default();
        let gate = Gate::new(
            &http,
            &*self.clock,
            &R2_API,
            &self.project,
            "",
            self.counts.clone(),
        );
        let out = gate.run(|a: &Answer| (a.status, a.retry_after_s), call);
        let wait = |reason: String| {
            let mut s = Stop::new(
                "unknown",
                reason,
                "do other work, then make the same call once more; the host already waited and repeated it",
            );
            if let Some(n) = gate.gave_up() {
                (s.state, s.retry_after_s) = (n.state, Some(n.retry_after_s));
            }
            s
        };
        match out {
            Ok(a) if a.status < 400 || matches!(a.status, 404 | 412) => Ok(a),
            Ok(a) if matches!(a.status, 401 | 403) => Err(Stop::new(
                "unknown",
                "key-refused",
                "tell the user that R2 did not accept this computer's key",
            )),
            Ok(a) => Err(wait(format!("http-{}", a.status))),
            Err(e) => Err(wait(e.replace("gate:", ""))),
        }
    }

    fn count(&self, op: Op) -> Result<(), Stop> {
        let now = self.now();
        self.ledger
            .with(|l| l.operation(&self.setup.limits, &self.project, op, None, now))?
    }

    fn head(&self, key: &str) -> Result<Option<Object>, Stop> {
        self.count(Op::B)?;
        let a = self.ask(|| self.store.head(&self.setup.bucket, key))?;
        Ok((a.status < 400).then(|| Object {
            size: a.size.unwrap_or(0),
            sha256: a.sha256,
            note: a.note,
            pinned: false,
        }))
    }

    fn fetch(&self, key: &str) -> Result<Option<Vec<u8>>, Stop> {
        self.count(Op::B)?;
        let a = self.ask(|| self.store.get(&self.setup.bucket, key))?;
        Ok((a.status < 400).then_some(a.body))
    }

    fn page(
        &self,
        prefix: &str,
        from: Option<&str>,
    ) -> Result<(Vec<crate::r2_store::Listed>, Option<String>), Stop> {
        self.count(Op::A)?;
        let a = self.ask(|| self.store.list(&self.setup.bucket, prefix, from))?;
        listing(&a.body).ok_or_else(|| {
            Stop::new(
                "unknown",
                "listing-unusable",
                "tell the user that R2 gave no list for this project's bucket",
            )
        })
    }

    fn whole_bucket(&self) -> Result<Vec<crate::r2_store::Listed>, Stop> {
        let (mut all, mut from) = (Vec::new(), None);
        loop {
            let (some, next) = self.page("", from.as_deref())?;
            all.extend(some);
            match next {
                Some(n) => from = Some(n),
                None => return Ok(all),
            }
        }
    }

    /// The clean-up rules' trial list. It only reads, so it answers while the
    /// account's use is unknown.
    fn evict(&self) -> Result<Value, Stop> {
        let text = (self.rules)()?.ok_or_else(|| {
            bad(
                "no-policy",
                "the project has no clean-up rules; the user decides them, in .tillandsias/r2-policy.toml on the default branch",
            )
        })?;
        let policy = crate::r2_evict::Policy::read(&text).map_err(|why| {
            bad(
                why,
                "tell the user that .tillandsias/r2-policy.toml on the default branch has a mistake",
            )
        })?;
        let approved = self.approved()?;
        let listed = self.whole_bucket()?;
        for (key, sha) in &approved {
            let known = self
                .ledger
                .with(|l| l.object(&self.project, key).cloned())?;
            let there = match known.filter(|o| o.content().is_some()) {
                Some(o) => Some(o),
                None => self.head(key)?,
            };
            let same = there.as_ref().and_then(Object::content) == Some(sha)
                && listed.iter().any(|o| o.0 == *key);
            if !same {
                return Err(Stop::new(
                    "unknown",
                    "approved-file-differs",
                    format!(
                        "delete nothing; tell the user that the approved file {key:?} is not stored as they approved it"
                    ),
                ));
            }
        }
        let mut protected: std::collections::BTreeSet<String> = approved.into_keys().collect();
        protected.extend(self.ledger.with(|l| l.pinned(&self.project))?);
        Ok(crate::r2_evict::plan(
            &policy,
            &listed,
            &protected,
            self.now(),
        ))
    }

    /// Use is known: the account's figures were read, and what the bucket held
    /// before this ledger began is counted.
    fn known(&self) -> Result<Reported, Stop> {
        let r = (self.reported)()?;
        if !self.ledger.with(|l| l.counted(&self.project))? {
            let all = self
                .whole_bucket()?
                .into_iter()
                .map(|o| (o.0, o.1))
                .collect();
            self.ledger.with(|l| l.count_bucket(&self.project, all))?;
        }
        Ok(r)
    }

    fn put(&self, path: &str, key: &str, kind: Option<&str>) -> Result<Value, Stop> {
        not_state(key_ok(key)?)?;
        let kind = kind.unwrap_or_else(|| kind_of(path)).to_string();
        if kind.len() > 100 || !kind.bytes().all(|b| (0x20..0x7f).contains(&b)) {
            return Err(bad("invalid-content-type", "leave content_type out"));
        }
        let reported = self.known()?;
        let body = self.files.read(path)?;
        let sha = sha256_hex(&body);
        let size = body.len() as u64;
        for asked in [false, true] {
            let now = self.now();
            let r = self.ledger.with(|l| {
                l.reserve(
                    &self.setup.limits,
                    &self.project,
                    key,
                    size,
                    &sha,
                    reported,
                    now,
                )
            })??;
            match r {
                Reserved::Go => break,
                Reserved::AlreadyStored => return self.stored(key, "already stored"),
                Reserved::Uploading => return Ok(uploading(key)),
                Reserved::AskFirst if !asked => {
                    let there = self.head(key)?;
                    self.ledger.with(|l| l.settle(&self.project, key, there))?;
                }
                Reserved::AskFirst => return Ok(uploading(key)),
            }
        }
        // It may take longer than an agent's call may: finish on a thread.
        let (tx, rx) = mpsc::channel();
        let (me, k) = (self.clone(), key.to_string());
        std::thread::spawn(move || {
            let _ = tx.send(me.upload(&k, &body, &sha, &kind));
        });
        match rx.recv_timeout(self.upload_wait) {
            Ok(r) => r,
            Err(_) => Ok(uploading(key)),
        }
    }

    /// Send reserved content and settle the reservation by what is there. An
    /// answer that leaves it open keeps the space held.
    fn upload(&self, key: &str, body: &[u8], sha: &str, kind: &str) -> Result<Value, Stop> {
        let sent = self.ask(|| self.store.put(&self.setup.bucket, key, body, sha, kind));
        let there = self.head(key)?;
        let same = there
            .as_ref()
            .is_some_and(|o| o.content() == Some(sha) && o.size == body.len() as u64);
        self.ledger
            .with(|l| l.settle(&self.project, key, there.clone()))?;
        match sent {
            _ if same => self.stored(key, "stored"),
            Ok(_) if there.is_some() => Err(bad(
                "key-exists",
                "this name already holds other content and is never replaced; choose a new name",
            )),
            Ok(_) => Err(Stop::new(
                "unknown",
                "not-stored",
                "make the same call once more; if it repeats, tell the user",
            )),
            Err(s) => Err(s),
        }
    }

    fn stored(&self, key: &str, status: &str) -> Result<Value, Stop> {
        let o = self
            .ledger
            .with(|l| l.object(&self.project, key).cloned())?;
        let kept = o.as_ref().is_some_and(|o| o.sha256.is_some());
        let mut v = json!({"status": status, "key": key,
            "size": o.as_ref().map(|o| o.size),
            "sha256": o.as_ref().and_then(|o| o.content()),
            "can_be_pinned": kept});
        if !kept {
            v["note"] =
                "R2 kept no checksum of its own for this file, so it cannot be pinned".into();
        }
        Ok(v)
    }

    /// What the user approved, from the dashboard's files. Any doubt is a stop.
    fn approved(&self) -> Result<BTreeMap<String, String>, Stop> {
        if !self.setup.state_files {
            return Ok(BTreeMap::new());
        }
        let no = |why: &str| {
            Stop::new(
                "unknown",
                format!("approvals-unreadable:{why}"),
                "delete nothing; tell the user that the list of approved files cannot be trusted now",
            )
        };
        let pins = self.fetch(PINS)?.ok_or_else(|| no("pins-missing"))?;
        let notes = self.fetch(NOTES)?.ok_or_else(|| no("notes-missing"))?;
        approvals(&pins, &notes).map_err(no)
    }

    fn delete(&self, key: &str) -> Result<Value, Stop> {
        not_state(key_ok(key)?)?;
        let pinned = || {
            bad(
                "protected",
                "this file is approved or pinned; only the user can release what they approved",
            )
        };
        if self
            .ledger
            .with(|l| l.object(&self.project, key).is_some_and(|o| o.pinned))?
            || self.approved()?.contains_key(key)
        {
            return Err(pinned());
        }
        self.count(Op::Delete)?;
        self.ask(|| self.store.delete(&self.setup.bucket, key))?;
        self.ledger.with(|l| l.settle(&self.project, key, None))?;
        Ok(json!({"status": "deleted", "key": key}))
    }

    fn pin(&self, key: &str, on: bool) -> Result<Value, Stop> {
        not_state(key_ok(key)?)?;
        if on {
            let there = self.head(key)?.ok_or_else(|| missing(key))?;
            if there.sha256.is_none() {
                return Err(bad(
                    "no-checksum",
                    "R2 kept no checksum of its own for this file, so it cannot be pinned; tell the user",
                ));
            }
            self.ledger
                .with(|l| l.settle(&self.project, key, Some(there)))?;
        }
        if !self.ledger.with(|l| l.pin(&self.project, key, on))? {
            return Err(missing(key));
        }
        Ok(json!({"key": key, "pinned": on}))
    }

    fn list(&self, prefix: &str, from: Option<&str>) -> Result<Value, Stop> {
        let (some, next) = self.page(prefix, from)?;
        let files = self.ledger.with(|l| {
            some.iter()
                .map(|(k, size, date)| {
                    let o = l.object(&self.project, k);
                    json!({"key": k, "size": size, "date": date,
                        "sha256": o.and_then(|o| o.content()),
                        "pinned": o.is_some_and(|o| o.pinned)})
                })
                .collect::<Vec<_>>()
        })?;
        Ok(json!({"files": files, "next": next}))
    }

    fn get(&self, key: &str, path: &str) -> Result<Value, Stop> {
        key_ok(key)?;
        let body = self.fetch(key)?.ok_or_else(|| missing(key))?;
        self.files.write_new(path, &body)?;
        Ok(json!({"key": key, "path": path, "size": body.len(), "sha256": sha256_hex(&body)}))
    }

    fn usage(&self) -> Result<Value, Stop> {
        let now = self.now();
        let mut v = self
            .ledger
            .with(|l| l.usage(&self.setup.limits, &self.project, now))?;
        v["writing"] = match (self.reported)() {
            Ok(r) => json!({"works": true,
                "account_reported": {"bytes": r.bytes, "class_a": r.a, "class_b": r.b}}),
            Err(s) => json!({"works": false, "why": s.json()}),
        };
        Ok(v)
    }

    fn call(&self, name: &str, a: &Args) -> Result<Value, Stop> {
        match name {
            "r2.usage" => self.usage(),
            "r2.evict" => self.evict(),
            "r2.list" => self.list(a.opt("prefix")?.unwrap_or(""), a.opt("cursor")?),
            "r2.get" => self.get(a.need("key")?, &a.path()?),
            "r2.put" => self.put(&a.path()?, a.need("key")?, a.opt("content_type")?),
            "r2.pin" => self.pin(a.need("key")?, true),
            "r2.unpin" => self.pin(a.need("key")?, false),
            "r2.delete" => self.delete(a.need("key")?),
            _ => Err(bad(
                "unknown-tool",
                "call tillandsias.index for the tools there are",
            )),
        }
    }
}

fn missing(key: &str) -> Stop {
    bad(
        "not-found",
        &format!("no stored file is named {key:?}; look with r2.list"),
    )
}

fn uploading(key: &str) -> Value {
    json!({"status": "uploading", "key": key, "retry_after_s": 30,
        "instead": "go on with other work; make the same r2.put call again later to see it stored"})
}

/// The keys in `pins.json`, when it can be trusted: version 1, complete, and at
/// least as new as every note needs.
fn approvals(pins: &[u8], notes: &[u8]) -> Result<BTreeMap<String, String>, &'static str> {
    let p: Value = serde_json::from_slice(pins).map_err(|_| "pins-not-json")?;
    if p["version"] != 1 || p["complete"] != true {
        return Err("pins-incomplete");
    }
    let seq = p["seq"].as_u64().ok_or("pins-no-seq")?;
    let notes = std::str::from_utf8(notes).map_err(|_| "notes-not-text")?;
    for line in notes.lines().filter(|l| !l.trim().is_empty()) {
        let n: Value = serde_json::from_str(line).map_err(|_| "notes-not-json")?;
        match n.get("pins_seq") {
            None => {}
            Some(s) if s.as_u64().ok_or("notes-bad-seq")? > seq => return Err("pins-too-old"),
            Some(_) => {}
        }
    }
    p["pins"]
        .as_array()
        .ok_or("pins-no-list")?
        .iter()
        .map(|x| Some((x["key"].as_str()?.into(), x["sha256"].as_str()?.into())))
        .collect::<Option<_>>()
        .ok_or("pins-bad-entry")
}

struct Args<'a>(&'a Map<String, Value>);

impl Args<'_> {
    fn check(&self, name: &str) -> Result<(), Stop> {
        let known: &[&str] = match name {
            "r2.usage" | "r2.evict" => &[],
            "r2.list" => &["prefix", "cursor"],
            "r2.get" => &["key", "path"],
            "r2.put" => &["path", "key", "content_type"],
            _ => &["key"],
        };
        match self.0.keys().find(|k| !known.contains(&k.as_str())) {
            None => Ok(()),
            Some(k) if matches!(k.as_str(), "project" | "bucket" | "account" | "account_id") => {
                Err(bad(
                    "project-from-lane",
                    "leave it out: storage is always this project's own",
                ))
            }
            Some(_) => Err(bad(
                "unknown-argument",
                "pass only the arguments the tool's schema lists",
            )),
        }
    }
    fn opt(&self, k: &str) -> Result<Option<&str>, Stop> {
        match self.0.get(k) {
            None => Ok(None),
            Some(v) => v
                .as_str()
                .map(Some)
                .ok_or_else(|| bad(&format!("invalid-argument:{k}"), "pass it as a text")),
        }
    }
    fn need(&self, k: &str) -> Result<&str, Stop> {
        self.opt(k)?.ok_or_else(|| {
            bad(
                &format!("invalid-argument:{k}"),
                "this argument is required",
            )
        })
    }
    fn path(&self) -> Result<String, Stop> {
        crate::studio_contract::project_relative(self.need("path")?).map_err(|_| {
            bad(
                "invalid-argument:path",
                "give a path inside the project, relative to it, with no .. and no hidden folder",
            )
        })
    }
}

/// Files in the lane's own forge, the one its socket belongs to.
struct Forge {
    project: String,
    instance: String,
}

const READ_SH: &str =
    r#"[ -f "$1" ] || exit 3; [ "$(wc -c < "$1")" -le "$2" ] || exit 4; exec cat -- "$1""#;
/// `ln` fails when the name is taken, so nothing is overwritten.
const WRITE_SH: &str = r#"[ ! -e "$1" ] || exit 3
mkdir -p "$(dirname "$1")" || exit 1
p="$1.r2-part.$$"; trap 'rm -f -- "$p"' EXIT
cat > "$p" && [ "$(wc -c < "$p")" -eq "$2" ] || exit 1
ln -- "$p" "$1" || exit 3"#;

fn file_stop(code: Option<i32>, writing: bool) -> Stop {
    match (code, writing) {
        (Some(3), false) => bad(
            "no-such-file",
            "check the path; it is relative to the project",
        ),
        (Some(4), false) => bad(
            "too-large",
            "a file may have 95 MB; make a smaller version, or tell the user",
        ),
        (Some(3), true) => bad("file-exists", "choose a path where no file is yet"),
        _ => Stop::new(
            "unknown",
            "forge-files",
            "the host could not reach this forge's files; try once more, then tell the user",
        ),
    }
}

impl Forge {
    fn exec(&self) -> Result<(tillandsias_podman::SyncPodmanCommand, String), Stop> {
        let lane = crate::local_web_preview::resolve_live_source(&self.project, &self.instance)
            .map_err(|_| file_stop(None, false))?;
        Ok((tillandsias_podman::podman_cmd_sync(), lane.forge_id))
    }
    fn full(&self, rel: &str) -> String {
        format!("{}/{rel}", crate::studio::checkout_dir(&self.project))
    }
}

impl LaneFiles for Forge {
    fn read(&self, rel: &str) -> Result<Vec<u8>, Stop> {
        use std::io::{Read, Seek};
        let gone = |_| file_stop(None, false);
        let (mut cmd, id) = self.exec()?;
        // Through a file: captured output is cut at 8 MiB.
        let mut tmp = tempfile::tempfile().map_err(gone)?;
        let status = cmd
            .args(["exec", &id, "sh", "-c", READ_SH, "sh"])
            .args([self.full(rel), MAX_FILE.to_string()])
            .stdout(tmp.try_clone().map_err(gone)?)
            .stderr(std::process::Stdio::null())
            .status_bounded(Duration::from_secs(60))
            .map_err(gone)?;
        if !status.success() {
            return Err(file_stop(status.code(), false));
        }
        let mut body = Vec::new();
        tmp.rewind().map_err(gone)?;
        tmp.read_to_end(&mut body).map_err(gone)?;
        Ok(body)
    }
    fn write_new(&self, rel: &str, body: &[u8]) -> Result<(), Stop> {
        let (mut cmd, id) = self.exec()?;
        let out = cmd
            .args(["exec", "-i", &id, "sh", "-c", WRITE_SH, "sh"])
            .args([self.full(rel), body.len().to_string()])
            .output_bounded_with_stdin(body, Duration::from_secs(60))
            .map_err(|_| file_stop(None, true))?;
        if out.status.success() {
            Ok(())
        } else {
            Err(file_stop(out.status.code(), true))
        }
    }
}

/// The account's figures need a permission the sign-in does not have yet.
fn reported_live() -> Result<Reported, Stop> {
    Err(Stop {
        scope: "account",
        ..Stop::new(
            "unknown",
            "permission-missing:Account Analytics: Read",
            "keep the file in the project; tell the user that storing waits for their permission to read the account's usage numbers (Account Analytics: Read)",
        )
    })
}

/// The rules file as the project's git mirror has it on its default branch.
fn rules_live(project: &str) -> Result<Option<String>, Stop> {
    let git = |args: &[&str]| {
        tillandsias_podman::podman_cmd_sync()
            .args(crate::licence_consent::mirror_git_argv(project, args))
            .output_bounded(Duration::from_secs(15))
            .ok()
            .filter(|o| o.status.success())
            .map(|o| String::from_utf8_lossy(&o.stdout).into_owned())
    };
    let no_mirror = || {
        Stop::new(
            "unknown",
            "git-mirror-unreadable",
            "try once more; if it repeats, tell the user that the project's git mirror did not answer",
        )
    };
    // "No such file" and "no answer" must not look alike.
    let there =
        git(&["ls-tree", "--name-only", "HEAD", crate::r2_evict::POLICY]).ok_or_else(no_mirror)?;
    if there.trim().is_empty() {
        return Ok(None);
    }
    git(&["show", &format!("HEAD:{}", crate::r2_evict::POLICY)])
        .map(Some)
        .ok_or_else(no_mirror)
}

fn live(project: &str, instance: &str) -> Result<Env, Stop> {
    let setup = setup(project)?;
    let vault = crate::vault_bootstrap::VaultCloudflareTokenStore {
        debug: false,
        may_start_vault: true,
    };
    let record = vault
        .read_record(KEY_RECORD)
        .map_err(|_| {
            Stop::new(
                "unknown",
                "vault-unavailable",
                "tell the user that this computer's vault did not answer; try again later",
            )
        })?
        .unwrap_or_default();
    let part = |k: &str| record[k].as_str().unwrap_or("").to_string();
    let (id, secret) = (part("access_key_id"), part("secret_access_key"));
    if id.is_empty() || secret.is_empty() {
        return Err(Stop::new("unknown", "no-key", NOT_OPEN));
    }
    let state = tillandsias_core::config::state_dir();
    Ok(Env {
        project: project.into(),
        store: Arc::new(S3 {
            endpoint: setup.endpoint.clone(),
            id,
            secret,
        }),
        setup,
        files: Arc::new(Forge {
            project: project.into(),
            instance: instance.into(),
        }),
        reported: Arc::new(reported_live),
        rules: Arc::new({
            let project = project.to_string();
            move || rules_live(&project)
        }),
        ledger: Arc::new(File(state.join("r2-ledger.json"))),
        clock: Arc::new(crate::provider_gate::Real),
        counts: crate::provider_gate::counts_file(),
        upload_wait: Duration::from_secs(UPLOAD_WAIT_S),
    })
}

/// Serve one `r2.*` call. An error is a line an agent can act on, and the same
/// facts as data.
pub(crate) fn call(
    project: &str,
    instance: &str,
    name: &str,
    args: Option<&Map<String, Value>>,
) -> Result<Value, (String, Value)> {
    let none = Map::new();
    let args = Args(args.unwrap_or(&none));
    args.check(name)
        .and_then(|()| live(project, instance))
        .and_then(|env| env.call(name, &args))
        .map_err(|s| {
            let mut text = format!("refused:r2:{}", s.reason);
            if let (Some(u), Some(l)) = (s.used, s.limit) {
                text.push_str(&format!("\n  used: {u} of {l} {} ({})", s.unit, s.scope));
            }
            match (s.retry_after_s, &s.resets_at) {
                (Some(w), _) => text.push_str(&format!("\n  retry: in about {w} s")),
                (_, Some(t)) => text.push_str(&format!("\n  resets: {t}")),
                _ => {}
            }
            text.push_str(&format!("\n  next: {}", s.instead));
            (text, s.json())
        })
}

#[cfg(test)]
#[path = "r2_tools_tests.rs"]
mod tests;
