//! Order 2002-stjb: a studio workflow queued as a job, answered with a ticket.
//!
//! @trace order:2002-stjb, spec:imagegen-studio (spec: openspec/changes/studio-asset-pipeline, not yet archived)
//!
//! `studio.run_workflow` blocks its caller for the whole batch, so a long batch
//! needed an agent attending it, and a lane restart lost it. Here:
//!
//! - `studio.queue_workflow` takes the same arguments, checks them as
//!   `run_workflow` would parse them (a malformed request fails at once), writes
//!   a ticket and runs the job on a worker thread through the same
//!   `studio_tool::call`. It answers `{ticket, status: "queued"}` immediately.
//! - `studio.job_status {ticket}` reads the ticket: `queued`, `running`,
//!   `done` (with the run's outputs, exactly what `run_workflow` returns) or
//!   `failed` (with the error).
//!
//! Tickets are JSON files on the HOST, under `<state>/tillandsias/studio-jobs/
//! <project>-<instance>/`, written atomically (temp file + rename). A lane
//! restart therefore keeps every finished ticket and its outputs. A ticket
//! left `queued` or `running` by a process that is no longer alive is reported
//! `failed` with `interrupted: the lane process that ran it (pid N) ended`,
//! never as still running; that verdict is written back once.
#![cfg_attr(not(test), allow(dead_code))]

use std::path::{Path, PathBuf};
use std::sync::Mutex;

use serde_json::{Value, json};

/// Test seam: the tickets' root directory (never the real state dir under test).
static ROOT_SEAM: Mutex<Option<PathBuf>> = Mutex::new(None);

#[cfg(test)]
pub(crate) fn set_root_for_test(root: Option<PathBuf>) {
    *ROOT_SEAM.lock().unwrap_or_else(|p| p.into_inner()) = root;
}

fn root() -> PathBuf {
    if let Some(r) = ROOT_SEAM.lock().unwrap_or_else(|p| p.into_inner()).clone() {
        return r;
    }
    Path::new(&crate::ca_dir()).with_file_name("studio-jobs")
}

/// A lane's ticket directory. Project and instance labels become one path
/// segment; anything but `[A-Za-z0-9._-]` is replaced, so no label escapes.
fn lane_dir(project: &str, instance: &str) -> PathBuf {
    let clean = |s: &str| -> String {
        s.chars()
            .map(|c| {
                if c.is_ascii_alphanumeric() || "._-".contains(c) {
                    c
                } else {
                    '_'
                }
            })
            .collect()
    };
    root().join(format!("{}-{}", clean(project), clean(instance)))
}

/// A ticket names a file, so it must be one we could have issued.
fn valid_ticket(t: &str) -> bool {
    t.starts_with("tk-")
        && t.len() <= 64
        && t.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-')
}

fn new_ticket() -> String {
    let stamp = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis())
        .unwrap_or(0);
    static SEQ: std::sync::atomic::AtomicU32 = std::sync::atomic::AtomicU32::new(0);
    let n = SEQ.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
    format!("tk-{stamp}-{}-{n}", std::process::id())
}

fn now_secs() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

fn write_record(dir: &Path, ticket: &str, rec: &Value) -> Result<(), String> {
    std::fs::create_dir_all(dir)
        .map_err(|e| format!("runtime_not_ready: studio job store: {e}"))?;
    let tmp = dir.join(format!(".{ticket}.{}.tmp", std::process::id()));
    std::fs::write(&tmp, serde_json::to_vec_pretty(rec).unwrap_or_default())
        .map_err(|e| format!("runtime_not_ready: studio job store: {e}"))?;
    std::fs::rename(&tmp, dir.join(format!("{ticket}.json"))).map_err(|e| {
        let _ = std::fs::remove_file(&tmp);
        format!("runtime_not_ready: studio job store: {e}")
    })
}

fn update(dir: &Path, ticket: &str, f: impl FnOnce(&mut Value)) -> Result<(), String> {
    let path = dir.join(format!("{ticket}.json"));
    let mut rec: Value = std::fs::read(&path)
        .ok()
        .and_then(|b| serde_json::from_slice(&b).ok())
        .unwrap_or_else(|| json!({"ticket": ticket}));
    f(&mut rec);
    write_record(dir, ticket, &rec)
}

#[cfg(unix)]
fn pid_alive(pid: u64) -> bool {
    Path::new(&format!("/proc/{pid}")).exists()
}

#[cfg(not(unix))]
fn pid_alive(_pid: u64) -> bool {
    true
}

/// 3077-y766: the longest a waiting ticket sleeps between admissions. The
/// operator's polling ruling is minutes, not hours.
pub(crate) const RETRY_CAP_S: u64 = 300;

/// The `retry_after_s=<n>` a refusal carries, if it carries one.
fn retry_after_s(e: &str) -> Option<u64> {
    let rest = e.split("retry_after_s=").nth(1)?;
    let digits: String = rest.chars().take_while(char::is_ascii_digit).collect();
    digits.parse().ok()
}

/// The wait before admission `attempt + 1`: `after`, doubled per attempt,
/// capped at [`RETRY_CAP_S`].
fn backoff_s(after: u64, attempt: u32) -> u64 {
    after
        .max(1)
        .saturating_mul(1u64 << attempt.min(16))
        .min(RETRY_CAP_S)
}

/// Test seam: how long one backoff second sleeps (a millisecond under test).
static BACKOFF_UNIT_SEAM: Mutex<Option<std::time::Duration>> = Mutex::new(None);

fn backoff_unit() -> std::time::Duration {
    BACKOFF_UNIT_SEAM
        .lock()
        .unwrap_or_else(|p| p.into_inner())
        .unwrap_or(std::time::Duration::from_secs(1))
}

/// The runner a queued job uses: `studio_tool::call` in production, a stub
/// under test.
pub(crate) type Runner = dyn Fn(&str, &str, &Value) -> Result<Value, String> + Send + Sync;

fn live_runner(project: &str, instance: &str, args: &Value) -> Result<Value, String> {
    crate::studio_tool::call(project, instance, args, &mut |_| {})
}

/// `studio.queue_workflow`.
pub fn queue(project: &str, instance: &str, args: &Value) -> Result<Value, String> {
    queue_with(project, instance, args, std::sync::Arc::new(live_runner))
}

pub(crate) fn queue_with(
    project: &str,
    instance: &str,
    args: &Value,
    runner: std::sync::Arc<Runner>,
) -> Result<Value, String> {
    // The same request parse run_workflow does, so a malformed call fails now.
    crate::studio_tool::parse_request(args)?;
    let dir = lane_dir(project, instance);
    let ticket = new_ticket();
    write_record(
        &dir,
        &ticket,
        &json!({
            "ticket": ticket,
            "status": "queued",
            "owner_pid": std::process::id(),
            "queued_at": now_secs(),
            "workflow": args.get("workflow").cloned().unwrap_or(Value::Null),
        }),
    )?;
    let (p, i, a, t, d) = (
        project.to_string(),
        instance.to_string(),
        args.clone(),
        ticket.clone(),
        dir.clone(),
    );
    std::thread::Builder::new()
        .name(format!("studio-job-{ticket}"))
        .spawn(move || {
            let _ = update(&d, &t, |r| {
                r["status"] = json!("running");
                r["started_at"] = json!(now_secs());
            });
            // 3077-y766: a refusal that names a retry_after_s (runtime_busy:
            // the host is busy now, the job would fit later) waits and is
            // admitted again, with exponential backoff from that figure capped
            // at RETRY_CAP_S. Every other error fails the ticket as before.
            // Pre-fix a busy host failed the ticket, so an agent polled with
            // sleeps for hours (lean-forge, macuahuitl 2026-12-23).
            let mut attempt: u32 = 0;
            let out = loop {
                let out = runner(&p, &i, &a);
                let Err(e) = &out else { break out };
                let Some(after) = retry_after_s(e) else {
                    break out;
                };
                let wait = backoff_s(after, attempt);
                attempt += 1;
                let _ = update(&d, &t, |r| {
                    r["status"] = json!("waiting");
                    r["waiting_reason"] = json!(e);
                    r["attempts"] = json!(attempt);
                    r["retry_at"] = json!(now_secs() + wait);
                });
                // 3080-ia7n: the ticket waits; say so on the curated path.
                let reason: String = e
                    .split(':')
                    .next()
                    .unwrap_or("")
                    .chars()
                    .filter(|c| c.is_ascii_alphanumeric() || *c == '_')
                    .collect();
                crate::studio_tool::emit_admission(crate::studio_tool::admission_span(
                    &p,
                    "waiting",
                    &[
                        ("ticket", json!(t)),
                        ("attempt", json!(attempt)),
                        ("retry_after_s", json!(wait)),
                        ("reason", json!(reason)),
                    ],
                ));
                std::thread::sleep(backoff_unit() * wait as u32);
                let _ = update(&d, &t, |r| {
                    r["status"] = json!("running");
                });
            };
            let _ = update(&d, &t, |r| {
                r["finished_at"] = json!(now_secs());
                match out {
                    Ok(result) => {
                        r["status"] = json!("done");
                        r["result"] = result;
                    }
                    Err(e) => {
                        r["status"] = json!("failed");
                        r["error"] = json!(e);
                    }
                }
            });
        })
        .map_err(|e| format!("runtime_not_ready: studio job worker: {e}"))?;
    Ok(json!({
        "ticket": ticket,
        "status": "queued",
        "note": "poll studio.job_status {ticket}; the ticket survives a lane restart",
    }))
}

/// `studio.job_status`.
pub fn status(project: &str, instance: &str, args: &Value) -> Result<Value, String> {
    status_with(project, instance, args, &pid_alive)
}

pub(crate) fn status_with(
    project: &str,
    instance: &str,
    args: &Value,
    alive: &dyn Fn(u64) -> bool,
) -> Result<Value, String> {
    let ticket = args
        .get("ticket")
        .and_then(Value::as_str)
        .filter(|t| valid_ticket(t))
        .ok_or("invalid_arguments: ticket must be a tk-... value studio.queue_workflow returned")?;
    let dir = lane_dir(project, instance);
    let path = dir.join(format!("{ticket}.json"));
    let mut rec: Value = match std::fs::read(&path) {
        Ok(b) => serde_json::from_slice(&b)
            .map_err(|_| format!("runtime_not_ready: ticket {ticket} is unreadable"))?,
        Err(_) => return Err(format!("not_found: no ticket {ticket} for this lane")),
    };
    let state = rec["status"].as_str().unwrap_or("").to_string();
    let owner = rec["owner_pid"].as_u64().unwrap_or(0);
    if (state == "queued" || state == "running" || state == "waiting")
        && owner != 0
        && !alive(owner)
    {
        let why = format!(
            "interrupted: the lane process that ran it (pid {owner}) ended while it was {state}; queue it again"
        );
        rec["status"] = json!("failed");
        rec["error"] = json!(why);
        let _ = write_record(&dir, ticket, &rec);
    }
    Ok(rec)
}

pub fn queue_descriptor() -> Value {
    let mut d = crate::studio_tool::descriptor();
    d["name"] = json!("studio.queue_workflow");
    d["description"] = json!(
        "Queue the same run as studio.run_workflow (same arguments) and return a ticket at once \
         instead of blocking. Poll studio.job_status {ticket}: queued, running, done (with the \
         outputs run_workflow would return) or failed (with its error). Tickets are kept on the \
         host and survive a lane restart; a job its lane process did not live to finish reports \
         failed: interrupted."
    );
    d
}

pub fn status_descriptor() -> Value {
    json!({
        "name": "studio.job_status",
        "description": "The status of a studio.queue_workflow ticket: queued, running, done \
                        (with outputs) or failed (with the error). Survives a lane restart.",
        "inputSchema": {
            "type": "object",
            "properties": {"ticket": {"type": "string", "description": "the tk-... ticket"}},
            "required": ["ticket"],
            "additionalProperties": false
        }
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Arc;

    static SERIAL: Mutex<()> = Mutex::new(());

    fn wait_for(project: &str, ticket: &str, want: &str) -> Value {
        for _ in 0..200 {
            let r = status_with(project, "a", &json!({"ticket": ticket}), &|_| true).unwrap();
            if r["status"] == want {
                return r;
            }
            std::thread::sleep(std::time::Duration::from_millis(10));
        }
        panic!("ticket {ticket} never reached {want}");
    }

    /// 2002-stjb: queueing answers a ticket at once; status walks queued /
    /// running to done with the run's outputs, or to failed with the error.
    /// Pre-fix: FAILS, there was no queue and no ticket.
    #[test]
    fn a_queued_workflow_returns_a_ticket_at_once_and_reports_its_outputs() {
        let _g = SERIAL.lock().unwrap_or_else(|p| p.into_inner());
        let tmp = tempfile::tempdir().unwrap();
        set_root_for_test(Some(tmp.path().to_path_buf()));
        let (tx, rx) = std::sync::mpsc::channel::<()>();
        let rx = Mutex::new(rx);
        let runner: Arc<Runner> = Arc::new(move |_, _, args: &Value| {
            rx.lock().unwrap().recv().ok();
            if args["workflow"] == "tool/sfx/bad.api.json" {
                Err("engine_failed: studio execution failed: KSampler".into())
            } else {
                Ok(
                    json!({"outputs": [{"path": "/work/tmp/imagegen/studio/st-1/0/x.flac", "kind": "audio"}]}),
                )
            }
        });
        let t0 = std::time::Instant::now();
        let q = queue_with(
            "game",
            "a",
            &json!({"workflow": "tool/sfx/ok.api.json"}),
            runner.clone(),
        )
        .unwrap();
        assert!(
            t0.elapsed() < std::time::Duration::from_secs(2),
            "answered at once"
        );
        let ticket = q["ticket"].as_str().unwrap().to_string();
        assert_eq!(q["status"], "queued");
        let mid = status_with("game", "a", &json!({"ticket": ticket}), &|_| true).unwrap();
        assert!(
            mid["status"] == "queued" || mid["status"] == "running",
            "{mid}"
        );
        tx.send(()).unwrap();
        let done = wait_for("game", &ticket, "done");
        assert_eq!(done["result"]["outputs"][0]["kind"], "audio");

        let bad = queue_with(
            "game",
            "a",
            &json!({"workflow": "tool/sfx/bad.api.json"}),
            runner,
        )
        .unwrap();
        tx.send(()).unwrap();
        let failed = wait_for("game", bad["ticket"].as_str().unwrap(), "failed");
        assert!(
            failed["error"].as_str().unwrap().contains("KSampler"),
            "{failed}"
        );

        // A malformed request fails at once and issues no ticket.
        let e = queue_with("game", "a", &json!({}), Arc::new(|_, _, _| Ok(json!({})))).unwrap_err();
        assert!(e.starts_with("invalid_arguments"), "{e}");
        set_root_for_test(None);
    }

    /// 3077-y766: two tickets back to back, the second refused runtime_busy
    /// while the first holds the host: the second goes `waiting` (never
    /// `failed`), is admitted again once the first finishes, and runs. An
    /// error carrying no retry_after_s still fails at once.
    /// Pre-fix: FAILS, the second ticket went straight to failed.
    #[test]
    fn a_busy_refusal_waits_and_then_runs() {
        let _g = SERIAL.lock().unwrap_or_else(|p| p.into_inner());
        let _s = crate::studio_tool::SEAM_TEST_LOCK
            .lock()
            .unwrap_or_else(|p| p.into_inner());
        *crate::studio_tool::SPAN_SEAM.lock().unwrap() = Some(Vec::new());
        let tmp = tempfile::tempdir().unwrap();
        set_root_for_test(Some(tmp.path().to_path_buf()));
        *BACKOFF_UNIT_SEAM.lock().unwrap() = Some(std::time::Duration::from_millis(1));
        let busy = Arc::new(std::sync::atomic::AtomicBool::new(false));
        let (tx, rx) = std::sync::mpsc::channel::<()>();
        let rx = Mutex::new(rx);
        let b = busy.clone();
        let runner: Arc<Runner> = Arc::new(move |_, _, args: &Value| {
            if args["workflow"] == "tool/sfx/first.api.json" {
                b.store(true, std::sync::atomic::Ordering::SeqCst);
                rx.lock().unwrap().recv().ok();
                b.store(false, std::sync::atomic::Ordering::SeqCst);
                return Ok(json!({"outputs": [{"kind": "audio"}]}));
            }
            if args["workflow"] == "tool/sfx/nofit.api.json" {
                return Err(
                    "does_not_fit_host: this job needs more memory than the host has".into(),
                );
            }
            if b.load(std::sync::atomic::Ordering::SeqCst) {
                Err("runtime_busy: this job needs about 21.5 GiB of host RAM beside the GPU, and 46.3 GiB is available; retry_after_s=60. Close other heavy work".into())
            } else {
                Ok(json!({"outputs": [{"kind": "image"}]}))
            }
        });
        let first = queue_with(
            "game",
            "a",
            &json!({"workflow": "tool/sfx/first.api.json"}),
            runner.clone(),
        )
        .unwrap();
        wait_for("game", first["ticket"].as_str().unwrap(), "running");
        while !busy.load(std::sync::atomic::Ordering::SeqCst) {
            std::thread::sleep(std::time::Duration::from_millis(1));
        }
        let second = queue_with(
            "game",
            "a",
            &json!({"workflow": "tool/sfx/second.api.json"}),
            runner.clone(),
        )
        .unwrap();
        let t2 = second["ticket"].as_str().unwrap().to_string();
        let w = wait_for("game", &t2, "waiting");
        assert!(
            w["waiting_reason"]
                .as_str()
                .unwrap()
                .starts_with("runtime_busy:"),
            "{w}"
        );
        assert!(w["attempts"].as_u64().unwrap() >= 1, "{w}");
        tx.send(()).unwrap();
        wait_for("game", first["ticket"].as_str().unwrap(), "done");
        let done = wait_for("game", &t2, "done");
        assert_eq!(done["result"]["outputs"][0]["kind"], "image");

        let nofit = queue_with(
            "game",
            "a",
            &json!({"workflow": "tool/sfx/nofit.api.json"}),
            runner,
        )
        .unwrap();
        let f = wait_for("game", nofit["ticket"].as_str().unwrap(), "failed");
        assert!(
            f["error"]
                .as_str()
                .unwrap()
                .starts_with("does_not_fit_host"),
            "{f}"
        );
        let spans = crate::studio_tool::SPAN_SEAM
            .lock()
            .unwrap()
            .take()
            .unwrap_or_default();
        let waiting: Vec<_> = spans
            .iter()
            .filter(|s| s["outcome"] == "waiting" && s["ticket"] == t2.as_str())
            .collect();
        assert!(
            !waiting.is_empty(),
            "3080-ia7n: a waiting span for the busy ticket: {spans:?}"
        );
        assert_eq!(waiting[0]["reason"], "runtime_busy");
        assert_eq!(waiting[0]["retry_after_s"], 60);
        *BACKOFF_UNIT_SEAM.lock().unwrap() = None;
        set_root_for_test(None);
    }

    /// 3077-y766: the backoff starts at the refusal's retry_after_s, doubles,
    /// and never exceeds RETRY_CAP_S; a refusal without the field is not read
    /// as one.
    #[test]
    fn backoff_starts_at_retry_after_doubles_and_caps() {
        assert_eq!(
            retry_after_s("runtime_busy: x; retry_after_s=60. Close"),
            Some(60)
        );
        assert_eq!(retry_after_s("engine_failed: KSampler"), None);
        assert_eq!(
            (0..4).map(|a| backoff_s(60, a)).collect::<Vec<_>>(),
            vec![60, 120, 240, 300]
        );
        assert_eq!(backoff_s(60, 40), RETRY_CAP_S);
        assert_eq!(backoff_s(0, 0), 1);
    }

    /// 2002-stjb: after a lane restart (a new process reading the same store,
    /// the old pid gone) a finished ticket reports the same status and
    /// outputs, and a ticket its process left running is failed: interrupted,
    /// never "running" forever. Pre-fix: FAILS, a restart lost every job.
    #[test]
    fn a_ticket_survives_a_lane_restart() {
        let _g = SERIAL.lock().unwrap_or_else(|p| p.into_inner());
        let tmp = tempfile::tempdir().unwrap();
        set_root_for_test(Some(tmp.path().to_path_buf()));
        let dir = lane_dir("game", "a");
        // What the previous lane process (pid 4242) left on disk.
        write_record(&dir, "tk-1-4242-0", &json!({"ticket": "tk-1-4242-0", "status": "done",
            "owner_pid": 4242, "result": {"outputs": [{"path": "/work/tmp/imagegen/studio/st-9/0/a.flac"}]}})).unwrap();
        write_record(
            &dir,
            "tk-1-4242-1",
            &json!({"ticket": "tk-1-4242-1", "status": "running",
            "owner_pid": 4242}),
        )
        .unwrap();
        let dead = |pid: u64| pid != 4242;
        let done = status_with("game", "a", &json!({"ticket": "tk-1-4242-0"}), &dead).unwrap();
        assert_eq!(done["status"], "done");
        assert_eq!(
            done["result"]["outputs"][0]["path"],
            "/work/tmp/imagegen/studio/st-9/0/a.flac"
        );
        let lost = status_with("game", "a", &json!({"ticket": "tk-1-4242-1"}), &dead).unwrap();
        assert_eq!(lost["status"], "failed");
        assert!(
            lost["error"].as_str().unwrap().contains("interrupted")
                && lost["error"].as_str().unwrap().contains("4242")
        );
        // Written back: a later read without the liveness check agrees.
        let again = status_with("game", "a", &json!({"ticket": "tk-1-4242-1"}), &|_| true).unwrap();
        assert_eq!(again["status"], "failed");
        // Another lane cannot read it, and a forged ticket names no file.
        assert!(
            status_with("game", "b", &json!({"ticket": "tk-1-4242-0"}), &dead)
                .unwrap_err()
                .starts_with("not_found")
        );
        assert!(
            status_with(
                "game",
                "a",
                &json!({"ticket": "../../ca/intermediate"}),
                &dead
            )
            .unwrap_err()
            .starts_with("invalid_arguments")
        );
        set_root_for_test(None);
    }
}
