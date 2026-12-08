// @trace order:2694-wkz5, order:2693-zfgk
// The in-forge forge-plan MCP's resources/* relay
// (images/default/config-overlay/mcp/forge-plan-resources.lua), driven through
// the real `tillandsias-plan script run --helper` against a FAKE lane socket:
// a unix listener in this test that answers like the tray's lane dispatcher.
// Pre-fix every arm fails: fs.connect_unix did not exist and forge-plan
// answered resources/list with an empty list of its own.
#![cfg(unix)]

use std::io::{BufRead, BufReader, Write};
use std::os::unix::net::UnixListener;
use std::path::{Path, PathBuf};
use std::process::{Command, Output};

const URI: &str = "forge-plan://capability";

fn relay_script() -> PathBuf {
    PathBuf::from(std::env::var("CARGO_MANIFEST_DIR").expect("cargo sets CARGO_MANIFEST_DIR"))
        .join("../../images/default/config-overlay/mcp/forge-plan-resources.lua")
}

fn root() -> tempfile::TempDir {
    let d = tempfile::Builder::new()
        .prefix("fpr")
        .tempdir_in(if Path::new("/tmp").is_dir() {
            Path::new("/tmp").to_path_buf()
        } else {
            std::env::temp_dir()
        })
        .unwrap();
    std::fs::create_dir_all(d.path().join(".git")).unwrap();
    d
}

fn run(root: &Path, sock: Option<&Path>, line: &str) -> Output {
    let mut c = Command::new(env!("CARGO_BIN_EXE_tillandsias-plan"));
    c.current_dir(root)
        .env("TILLANDSIAS_REPO_ROOT", root)
        .env_remove("TILLANDSIAS_POLICY_REGIME")
        .env_remove("CI");
    match sock {
        Some(s) => c.env("TILLANDSIAS_CONTROL_SOCKET", s),
        None => c.env_remove("TILLANDSIAS_CONTROL_SOCKET"),
    };
    c.args(["script", "run", "--helper"])
        .arg(relay_script())
        .args(["--", line])
        .output()
        .unwrap()
}

fn lines(o: &Output) -> Vec<serde_json::Value> {
    String::from_utf8_lossy(&o.stdout)
        .lines()
        .map(|l| serde_json::from_str(l).unwrap_or_else(|e| panic!("{l}: {e}")))
        .collect()
}

/// A fake lane: accepts one connection, records the request line, writes
/// `replies` (each a line), then closes. Returns the socket path and a handle
/// yielding the request it received.
fn fake_lane(
    dir: &Path,
    replies: Vec<String>,
) -> (PathBuf, std::thread::JoinHandle<serde_json::Value>) {
    let path = dir.join("mcp.sock");
    let l = UnixListener::bind(&path).unwrap();
    let h = std::thread::spawn(move || {
        let (s, _) = l.accept().unwrap();
        let mut r = BufReader::new(s.try_clone().unwrap());
        let mut req = String::new();
        r.read_line(&mut req).unwrap();
        let mut w = s;
        for line in replies {
            w.write_all(format!("{line}\n").as_bytes()).unwrap();
        }
        serde_json::from_str(req.trim()).unwrap_or(serde_json::Value::Null)
    });
    (path, h)
}

#[test]
fn list_goes_over_the_lane_socket() {
    let d = root();
    let reply = serde_json::json!({"jsonrpc":"2.0","id":3,"result":{"resources":[{"uri":URI,"name":"capability"}]}});
    let (sock, h) = fake_lane(d.path(), vec![reply.to_string()]);
    let o = run(
        d.path(),
        Some(&sock),
        r#"{"jsonrpc":"2.0","id":3,"method":"resources/list"}"#,
    );
    let got = lines(&o);
    assert_eq!(got.len(), 1, "{o:?}");
    assert_eq!(got[0]["result"]["resources"][0]["uri"], URI);
    assert_eq!(h.join().unwrap()["method"], "resources/list");
}

#[test]
fn read_relays_the_cap_verbatim_and_skips_unrelated_lines() {
    let d = root();
    let cap = r#"{"schema_version":1,"epoch":4,"max_age_secs":600}"#;
    let push = serde_json::json!({"jsonrpc":"2.0","method":"notifications/message","params":{}});
    let reply = serde_json::json!({"jsonrpc":"2.0","id":"r1","result":{"contents":[{"uri":URI,"mimeType":"application/json","text":cap}]}});
    let (sock, h) = fake_lane(d.path(), vec![push.to_string(), reply.to_string()]);
    let o = run(
        d.path(),
        Some(&sock),
        &serde_json::json!({"jsonrpc":"2.0","id":"r1","method":"resources/read","params":{"uri":URI}}).to_string(),
    );
    let got = lines(&o);
    assert_eq!(got, vec![reply], "{o:?}");
    assert_eq!(h.join().unwrap()["params"]["uri"], URI);
}

#[test]
fn subscribe_relays_exactly_the_updated_notification() {
    let d = root();
    let ack = serde_json::json!({"jsonrpc":"2.0","id":9,"result":{}});
    let updated = serde_json::json!({"jsonrpc":"2.0","method":"notifications/resources/updated","params":{"uri":URI}});
    let other = serde_json::json!({"jsonrpc":"2.0","method":"notifications/resources/updated","params":{"uri":"forge-plan://other"}});
    let (sock, h) = fake_lane(
        d.path(),
        vec![ack.to_string(), other.to_string(), updated.to_string()],
    );
    let o = run(
        d.path(),
        Some(&sock),
        &serde_json::json!({"jsonrpc":"2.0","id":9,"method":"resources/subscribe","params":{"uri":URI}}).to_string(),
    );
    assert_eq!(lines(&o), vec![ack, updated], "{o:?}");
    assert_eq!(h.join().unwrap()["method"], "resources/subscribe");
}

#[test]
fn no_lane_lists_nothing_and_refuses_a_read() {
    let d = root();
    let o = run(
        d.path(),
        None,
        r#"{"jsonrpc":"2.0","id":1,"method":"resources/list"}"#,
    );
    assert_eq!(lines(&o)[0]["result"]["resources"], serde_json::json!([]));
    let o = run(
        d.path(),
        None,
        r#"{"jsonrpc":"2.0","id":2,"method":"resources/read","params":{"uri":"forge-plan://capability"}}"#,
    );
    let got = lines(&o);
    assert_eq!(got[0]["error"]["code"], -32002);
    assert!(
        String::from_utf8_lossy(&o.stderr).contains("refused:no-lane-socket:forge-plan-resources")
    );
}

/// NEGATIVE CONTROL: fs.connect_unix refuses a socket outside every declared
/// @read-env root, so the primitive cannot reach an arbitrary socket.
#[test]
fn connect_outside_a_declared_root_is_refused() {
    let d = root();
    let (sock, _h) = fake_lane(d.path(), vec![]);
    let script = d.path().join("c.lua");
    std::fs::write(
        &script,
        format!(
            "local ok, e = pcall(fs.connect_unix, {:?})\nio.write(ok and 'connected' or tostring(e), '\\n')\n",
            sock.display().to_string()
        ),
    )
    .unwrap();
    let o = Command::new(env!("CARGO_BIN_EXE_tillandsias-plan"))
        .current_dir(d.path())
        .env("TILLANDSIAS_REPO_ROOT", d.path())
        .args(["script", "run", "--helper"])
        .arg(&script)
        .output()
        .unwrap();
    let out = String::from_utf8_lossy(&o.stdout);
    assert!(
        out.contains("not inside a declared @read-env root"),
        "{o:?}"
    );
    // Unblock the fake lane's accept.
    let _ = std::os::unix::net::UnixStream::connect(&sock);
}

// ---- 2694-wkz5: forge-plan's stdout has ONE writer at a time.
//
// forge-plan.sh's emit_frame is extracted verbatim and run under bash: a
// background subscriber fires notifications while the main path writes
// ~16 KB responses (over PIPE_BUF, so not one atomic write) to one pipe.

fn forge_plan_sh() -> String {
    std::fs::read_to_string(
        PathBuf::from(std::env::var("CARGO_MANIFEST_DIR").expect("cargo sets CARGO_MANIFEST_DIR"))
            .join("../../images/default/config-overlay/mcp/forge-plan.sh"),
    )
    .unwrap()
}

/// The lock variable and emit_frame, exactly as shipped.
fn shipped_emit_frame() -> String {
    let src = forge_plan_sh();
    let start = src
        .find("FORGE_PLAN_STDOUT_LOCK=")
        .expect("forge-plan.sh defines the stdout lock");
    let body = &src[start..];
    let end = body.find("\n}\n").expect("emit_frame ends") + 3;
    let block = body[..end].to_string();
    assert!(block.contains("emit_frame() {"), "{block}");
    block
}

/// Every line a complete JSON-RPC message, or the first bad line.
fn first_corrupt_line(out: &str) -> Option<String> {
    out.lines()
        .find(|l| {
            serde_json::from_str::<serde_json::Value>(l)
                .map(|v| v["jsonrpc"] != "2.0")
                .unwrap_or(true)
        })
        .map(|l| l.chars().take(120).collect())
}

fn race(emit_frame: &str) -> String {
    let d = root();
    let script = d.path().join("race.bash");
    std::fs::write(
        &script,
        format!(
            r#"TMPDIR={tmp}
{emit_frame}
pad=$(head -c 16384 /dev/zero | tr '\0' x)
big="{{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{{\"contents\":[{{\"uri\":\"forge-plan://capability\",\"text\":\"$pad\"}}]}}}}"
( i=0; while [ $i -lt 400 ]; do emit_frame '{{"jsonrpc":"2.0","method":"notifications/resources/updated","params":{{"uri":"forge-plan://capability"}}}}'; i=$((i+1)); done ) &
i=0; while [ $i -lt 80 ]; do emit_frame "$big"; i=$((i+1)); done
wait
"#,
            tmp = d.path().display()
        ),
    )
    .unwrap();
    let o = Command::new("bash").arg(&script).output().unwrap();
    assert!(o.status.success(), "{o:?}");
    String::from_utf8_lossy(&o.stdout).into_owned()
}

#[test]
fn locked_stdout_never_interleaves_a_notification_into_a_large_frame() {
    let out = race(&shipped_emit_frame());
    assert_eq!(first_corrupt_line(&out), None);
    let n = out.lines().count();
    assert_eq!(
        n, 480,
        "every frame arrives whole: 80 responses + 400 notifications"
    );
    assert_eq!(out.lines().filter(|l| l.len() > 16384).count(), 80);
}

/// NEGATIVE CONTROL: the detector catches an interleaved stream. A
/// notification landing inside a large frame (what an unsynchronised writer
/// produces once a frame exceeds PIPE_BUF) is reported, deterministically.
#[test]
fn the_detector_catches_a_notification_spliced_into_a_frame() {
    let note = r#"{"jsonrpc":"2.0","method":"notifications/resources/updated","params":{"uri":"forge-plan://capability"}}"#;
    let big = format!(
        r#"{{"jsonrpc":"2.0","id":1,"result":{{"text":"{}"}}}}"#,
        "x".repeat(16384)
    );
    let (head, tail) = big.split_at(4096);
    let spliced = format!("{head}{note}\n{tail}\n");
    assert!(first_corrupt_line(&spliced).is_some());
    assert_eq!(first_corrupt_line(&format!("{big}\n{note}\n")), None);
}

/// The OLD unsynchronised emit_frame under the same race, for the record: it
/// is reported, not asserted, because whether a given run splits depends on
/// scheduling. The detector above is what makes a split visible.
#[test]
fn the_unsynchronised_path_is_exercised_and_judged_by_the_same_detector() {
    let out = race("emit_frame() {\n    printf '%s\\n' \"$1\"\n}\n");
    match first_corrupt_line(&out) {
        Some(l) => eprintln!("unsynchronised path corrupted the stream (expected): {l}"),
        None => eprintln!("unsynchronised path happened not to split this run"),
    }
}
