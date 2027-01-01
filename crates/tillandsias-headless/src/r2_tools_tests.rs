//! The tools through the real signing client, against a local server that
//! speaks the part of R2's S3 dialect they use.

use super::*;
use std::io::{BufRead, BufReader, Read, Write};
use std::sync::Mutex;

const SECRET: &str = concat!("r2-", "SECRET-77ab");

#[derive(Default)]
struct World {
    objects: BTreeMap<String, (Vec<u8>, Option<String>)>,
    /// "METHOD /path"
    seen: Vec<String>,
    /// Answer the next puts with this, after or before storing.
    fail_put: Vec<(u16, bool)>,
    keeps_checksum: bool,
    slow_put_ms: u64,
    down: bool,
}

type Shared = Arc<Mutex<World>>;

fn serve(w: Shared) -> String {
    let l = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
    let base = format!("http://{}", l.local_addr().unwrap());
    std::thread::spawn(move || {
        for c in l.incoming().flatten() {
            let w = w.clone();
            std::thread::spawn(move || one(c, &w));
        }
    });
    base
}

fn one(mut c: std::net::TcpStream, w: &Shared) {
    let mut r = BufReader::new(c.try_clone().unwrap());
    let mut first = String::new();
    r.read_line(&mut first).unwrap();
    let mut h = BTreeMap::new();
    loop {
        let mut l = String::new();
        r.read_line(&mut l).unwrap();
        match l.trim().split_once(": ") {
            Some((k, v)) => h.insert(k.to_ascii_lowercase(), v.to_string()),
            None => break,
        };
    }
    let mut body = vec![0; h.get("content-length").map_or(0, |n| n.parse().unwrap())];
    r.read_exact(&mut body).unwrap();
    let mut p = first.split(' ');
    let (method, path) = (p.next().unwrap(), p.next().unwrap());
    let key = path
        .split('?')
        .next()
        .unwrap()
        .splitn(3, '/')
        .nth(2)
        .unwrap_or("")
        .to_string();
    let signed = h.get("authorization").is_some_and(|a| {
        a.contains("Credential=id/")
            && a.contains("/auto/s3/aws4_request")
            && a.contains("Signature=")
    }) && h.get("x-amz-content-sha256") == Some(&sha256_hex(&body));
    let slow = w.lock().unwrap().slow_put_ms;
    if method == "PUT" && slow > 0 {
        std::thread::sleep(Duration::from_millis(slow));
    }
    let mut w = w.lock().unwrap();
    w.seen.push(format!("{method} {path}"));
    let mut head = String::new();
    let (status, out) = if !signed {
        (403, Vec::new())
    } else if w.down {
        (503, Vec::new())
    } else {
        match method {
            "PUT" => {
                assert_eq!(h["if-none-match"], "*", "an upload may never replace");
                let fail = w.fail_put.pop();
                let taken = w.objects.contains_key(&key);
                if taken {
                    (412, Vec::new())
                } else if let Some((s, false)) = fail {
                    (s, Vec::new())
                } else {
                    w.objects
                        .insert(key, (body, h.get("x-amz-meta-sha256").cloned()));
                    (fail.map_or(200, |f| f.0), Vec::new())
                }
            }
            "DELETE" => {
                w.objects.remove(&key);
                (204, Vec::new())
            }
            "GET" if key.is_empty() => {
                let mut x = "<ListBucketResult><IsTruncated>false</IsTruncated>".to_string();
                for (k, (b, _)) in &w.objects {
                    x += &format!(
                        "<Contents><Key>{k}</Key><LastModified>2020-01-01T00:00:00Z</LastModified><Size>{}</Size></Contents>",
                        b.len()
                    );
                }
                (200, (x + "</ListBucketResult>").into_bytes())
            }
            _ => match w.objects.get(&key) {
                None => (404, Vec::new()),
                Some((b, note)) => {
                    if w.keeps_checksum {
                        use base64::Engine;
                        use sha2::Digest;
                        let s = base64::engine::general_purpose::STANDARD
                            .encode(sha2::Sha256::digest(b));
                        head += &format!("x-amz-checksum-sha256: {s}\r\n");
                    }
                    if let Some(n) = note {
                        head += &format!("x-amz-meta-sha256: {n}\r\n");
                    }
                    (200, b.clone())
                }
            },
        }
    };
    drop(w);
    let _ = write!(
        c,
        "HTTP/1.1 {status} X\r\n{head}Content-Length: {}\r\nConnection: close\r\n\r\n",
        out.len()
    );
    if method != "HEAD" {
        let _ = c.write_all(&out);
    }
}

/// Project files in a folder; no forge needed.
struct Dir(PathBuf);
impl LaneFiles for Dir {
    fn read(&self, rel: &str) -> Result<Vec<u8>, Stop> {
        std::fs::read(self.0.join(rel)).map_err(|_| file_stop(Some(3), false))
    }
    fn write_new(&self, rel: &str, body: &[u8]) -> Result<(), Stop> {
        let p = self.0.join(rel);
        if p.exists() {
            return Err(file_stop(Some(3), true));
        }
        std::fs::write(p, body).map_err(|_| file_stop(None, true))
    }
}

struct T {
    dir: tempfile::TempDir,
    world: Shared,
    env: Env,
}

fn t() -> T {
    let dir = tempfile::tempdir().unwrap();
    let world = Shared::default();
    world.lock().unwrap().keeps_checksum = true;
    let mut setup = setup_from(
        Some(&format!(
            "endpoint = \"{}\"\n[projects.film]\nbucket = \"film-clips\"\n",
            serve(world.clone())
        )),
        "film",
    )
    .unwrap();
    setup.limits.project_bytes = 100;
    let env = Env {
        project: "film".into(),
        store: Arc::new(S3 {
            endpoint: setup.endpoint.clone(),
            id: "id".into(),
            secret: SECRET.into(),
        }),
        setup,
        files: Arc::new(Dir(dir.path().into())),
        reported: Arc::new(|| Ok(Reported::default())),
        rules: Arc::new(|| Ok(None)),
        ledger: Arc::new(File(dir.path().join("host/ledger.json"))),
        clock: Arc::new(crate::provider_gate::Real),
        counts: dir.path().join("host/calls.json"),
        upload_wait: Duration::from_secs(20),
    };
    T { dir, world, env }
}

impl T {
    fn file(&self, name: &str, body: &[u8]) {
        std::fs::write(self.dir.path().join(name), body).unwrap();
    }
    fn go(&self, name: &str, args: Value) -> Result<Value, Stop> {
        let m = args.as_object().unwrap().clone();
        let a = Args(&m);
        a.check(name)?;
        self.env.call(name, &a)
    }
    fn put(&self, path: &str, key: &str) -> Result<Value, Stop> {
        self.go("r2.put", json!({"path": path, "key": key}))
    }
    fn stored(&self, key: &str) -> Option<Vec<u8>> {
        self.world
            .lock()
            .unwrap()
            .objects
            .get(key)
            .map(|o| o.0.clone())
    }
    fn place(&self, key: &str, body: &str) {
        let v = (body.as_bytes().to_vec(), None);
        self.world.lock().unwrap().objects.insert(key.into(), v);
    }
    fn sent(&self, what: &str) -> usize {
        let w = self.world.lock().unwrap();
        w.seen.iter().filter(|s| s.starts_with(what)).count()
    }
}

#[test]
fn r2_tools_store_list_read_back_and_never_replace() {
    let t = t();
    t.file("a.mp4", b"moving picture");
    let r = t.put("a.mp4", "clips/a b.mp4").unwrap();
    assert_eq!(
        (&r["status"], &r["can_be_pinned"]),
        (&json!("stored"), &json!(true)),
        "{r}"
    );
    assert_eq!(r["sha256"], sha256_hex(b"moving picture"));
    // The same again costs nothing; other content under that name is refused.
    assert_eq!(
        t.put("a.mp4", "clips/a b.mp4").unwrap()["status"],
        "already stored"
    );
    t.file("a.mp4", b"another picture");
    assert_eq!(
        t.put("a.mp4", "clips/a b.mp4").unwrap_err().reason,
        "key-exists"
    );
    assert_eq!(t.sent("PUT"), 1);

    let l = t.go("r2.list", json!({"prefix": "clips/"})).unwrap();
    assert_eq!(l["files"][0]["key"], "clips/a%20b.mp4");
    let g = json!({"key": "clips/a b.mp4", "path": "back.mp4"});
    assert_eq!(t.go("r2.get", g.clone()).unwrap()["size"], 14);
    assert_eq!(
        std::fs::read(t.dir.path().join("back.mp4")).unwrap(),
        b"moving picture"
    );
    assert_eq!(t.go("r2.get", g).unwrap_err().reason, "file-exists");
}

#[test]
fn r2_tools_two_uploads_at_once_cannot_pass_the_limit() {
    let t = t();
    t.world.lock().unwrap().slow_put_ms = 300;
    t.file("a", &[1; 60]);
    t.file("b", &[2; 60]);
    let (a, b) = std::thread::scope(|s| {
        let a = s.spawn(|| t.put("a", "a"));
        let b = s.spawn(|| t.put("b", "b"));
        (a.join().unwrap(), b.join().unwrap())
    });
    let no = match (a, b) {
        (Ok(_), Err(e)) | (Err(e), Ok(_)) => e,
        other => panic!("exactly one must be stored: {other:?}"),
    };
    assert_eq!(
        (no.state, no.used, no.limit),
        ("exhausted", Some(60), Some(100))
    );
    assert_eq!(t.world.lock().unwrap().objects.len(), 1);
}

#[test]
fn r2_tools_unknown_use_sends_nothing_and_names_the_permission() {
    let mut t = t();
    t.env.reported = Arc::new(reported_live);
    t.file("a", b"x");
    let e = t.put("a", "a").unwrap_err();
    assert_eq!(e.state, "unknown");
    assert!(e.reason.contains("Account Analytics: Read"), "{e:?}");
    assert!(t.world.lock().unwrap().seen.is_empty());
    let u = t.go("r2.usage", json!({})).unwrap();
    assert_eq!(u["writing"]["works"], false);
}

#[test]
fn r2_tools_what_was_there_before_is_counted_first() {
    let t = t();
    t.place("old", &"o".repeat(70));
    t.file("a", &[1; 40]);
    assert_eq!(t.put("a", "a").unwrap_err().used, Some(70));
}

#[test]
fn r2_tools_a_lost_answer_is_settled_by_asking_storage() {
    // Stored, but the answer was an error: the repeat meets it and all is well.
    let t = t();
    t.world.lock().unwrap().fail_put = vec![(500, true)];
    t.file("a", b"abc");
    assert_eq!(t.put("a", "a").unwrap()["status"], "stored");
    assert_eq!(t.stored("a").unwrap(), b"abc");
    // Refused for good: the space is free again.
    t.world.lock().unwrap().fail_put = vec![(400, false)];
    t.file("b", &[7; 90]);
    assert!(t.put("b", "b").is_err());
    assert_eq!(
        t.go("r2.usage", json!({})).unwrap()["project"]["bytes"]["used"],
        3
    );
}

#[test]
fn r2_tools_a_slow_upload_goes_on_after_the_call() {
    let mut t = t();
    t.world.lock().unwrap().slow_put_ms = 700;
    t.env.upload_wait = Duration::from_millis(50);
    t.file("a", b"abc");
    assert_eq!(t.put("a", "a").unwrap()["status"], "uploading");
    assert_eq!(t.put("a", "a").unwrap()["status"], "uploading");
    let end = std::time::Instant::now() + Duration::from_secs(20);
    while t.put("a", "a").unwrap()["status"] != "already stored" {
        assert!(std::time::Instant::now() < end, "never stored");
        std::thread::sleep(Duration::from_millis(100));
    }
    assert_eq!(t.sent("PUT"), 1);
}

#[test]
fn r2_tools_what_is_approved_or_pinned_is_not_deleted() {
    let t = t();
    for k in ["liked", "mine", "free"] {
        t.place(k, "x");
    }
    let del = |k: &str| t.go("r2.delete", json!({"key": k}));
    // No list of approvals: nothing goes.
    assert!(del("free").unwrap_err().reason.contains("pins-missing"));
    t.place(PINS, r#"{"version":1,"complete":true,"seq":7,"pins":[{"key":"liked","sha256":"s","reason":"approved"}]}"#);
    t.place(NOTES, "{\"pins_seq\":8}\n");
    assert!(del("free").unwrap_err().reason.contains("pins-too-old"));
    t.place(
        NOTES,
        "{\"pins_seq\":7}\n{\"kind\":\"cut\"}\n{\"pins_seq\":0}\n",
    );
    assert_eq!(del("liked").unwrap_err().reason, "protected");
    t.go("r2.pin", json!({"key": "mine"})).unwrap();
    assert_eq!(del("mine").unwrap_err().reason, "protected");
    assert_eq!(del(PINS).unwrap_err().reason, "reserved-name");
    assert_eq!(del("free").unwrap()["status"], "deleted");
    t.go("r2.unpin", json!({"key": "mine"})).unwrap();
    assert!(del("mine").is_ok());
    assert_eq!(t.sent("DELETE"), 2);
}

#[test]
fn r2_tools_evict_only_lists_and_any_doubt_stops_it() {
    let mut t = t();
    let ev = |t: &T| t.go("r2.evict", json!({}));
    assert_eq!(ev(&t).unwrap_err().reason, "no-policy");
    t.env.rules = Arc::new(|| {
        Ok(Some(
            "free_down_to_gb = 0\n[[rule]]\nfiles = \"clips/*\"\nkeep_newest = 1\n".into(),
        ))
    });
    // The account's use is not needed for a list.
    t.env.reported = Arc::new(reported_live);
    for k in ["a", "b", "c", "d"] {
        t.place(&format!("clips/{k}"), k);
    }
    assert!(ev(&t).unwrap_err().reason.contains("pins-missing"));
    let pins = |sha: &str| {
        format!(
            r#"{{"version":1,"complete":true,"seq":1,"pins":[{{"key":"clips/a","sha256":"{sha}"}}]}}"#
        )
    };
    t.place(NOTES, "{\"pins_seq\":1}\n");
    t.place(PINS, &pins(&sha256_hex(b"other")));
    assert_eq!(ev(&t).unwrap_err().reason, "approved-file-differs");
    t.place(PINS, &pins(&sha256_hex(b"a")));
    t.go("r2.pin", json!({"key": "clips/b"})).unwrap();
    let v = ev(&t).unwrap();
    // a is approved, b pinned, d the newest by name on equal dates.
    assert_eq!(v["would_delete_files"], 1, "{v}");
    assert_eq!(v["would_delete"][0]["key"], "clips/c");
    assert_eq!(
        t.go("r2.evict", json!({"dry_run": false}))
            .unwrap_err()
            .reason,
        "unknown-argument"
    );
    assert_eq!(t.sent("DELETE"), 0);
    assert!(t.stored("clips/c").is_some());
}

#[test]
fn r2_tools_without_a_checksum_in_storage_there_is_no_pin() {
    let t = t();
    t.world.lock().unwrap().keeps_checksum = false;
    t.file("a", b"abc");
    let r = t.put("a", "a").unwrap();
    assert_eq!(
        (&r["status"], &r["can_be_pinned"]),
        (&json!("stored"), &json!(false)),
        "{r}"
    );
    assert_eq!(
        t.go("r2.pin", json!({"key": "a"})).unwrap_err().reason,
        "no-checksum"
    );
}

#[test]
fn r2_tools_approvals_need_both_files_whole() {
    let p = |s: &str| format!(r#"{{"version":1,"complete":true,"seq":3,"pins":[{s}]}}"#);
    let ok = p(r#"{"key":"a","sha256":"x"}"#);
    let go = |p: &str, n: &str| approvals(p.as_bytes(), n.as_bytes());
    assert_eq!(go(&ok, "").unwrap().len(), 1);
    for (pins, notes) in [
        ("{", ""),
        (&*ok.replace("true", "false"), ""),
        (&*ok.replace("version\":1", "version\":2"), ""),
        (&*ok.replace("\"seq\":3,", ""), ""),
        (&*p(r#"{"key":"a"}"#), ""),
        (&*ok, "{half"),
        (&*ok, "{\"pins_seq\":\"9\"}"),
        (&*ok, "{\"pins_seq\":4}"),
    ] {
        assert!(go(pins, notes).is_err(), "{pins} {notes}");
    }
}

#[test]
fn r2_tools_the_project_comes_from_the_lane_and_names_are_checked() {
    let t = t();
    t.file("a", b"x");
    let e = t.go(
        "r2.put",
        json!({"path": "a", "key": "a", "bucket": "other"}),
    );
    assert_eq!(e.unwrap_err().reason, "project-from-lane");
    for k in ["", "/a", "a/", "a//b", "../a", "a/../b", "a\nb"] {
        assert_eq!(t.put("a", k).unwrap_err().reason, "invalid-key", "{k:?}");
    }
    assert_eq!(
        t.put("a", "state/pins.json").unwrap_err().reason,
        "reserved-name"
    );
    for p in ["/etc/passwd", "../x", ".ssh/id"] {
        assert_eq!(
            t.put(p, "a").unwrap_err().reason,
            "invalid-argument:path",
            "{p}"
        );
    }
    assert!(t.world.lock().unwrap().seen.is_empty());
}

#[test]
fn r2_tools_the_key_is_in_no_answer_and_a_refused_key_is_said() {
    let mut t = t();
    t.file("a", b"x");
    let good = t.put("a", "a").unwrap().to_string();
    t.env.store = Arc::new(S3 {
        endpoint: t.env.setup.endpoint.clone(),
        id: "wrong".into(),
        secret: SECRET.into(),
    });
    let e = t.go("r2.list", json!({})).unwrap_err();
    assert_eq!(e.reason, "key-refused");
    assert!(!format!("{good}{e:?}").contains(SECRET));
}

#[test]
fn r2_tools_an_unopened_project_gets_a_useful_answer_and_no_tools() {
    let two = "endpoint = \"https://x.r2.cloudflarestorage.com\"\n[projects.a]\nbucket = \"aaa\"\nlimit_gb = 2\n";
    assert_eq!(
        setup_from(Some(two), "a").unwrap().limits.project_bytes,
        2_000_000_000
    );
    for (text, p) in [
        (None, "a"),
        (Some(two), "b"),
        (Some("{"), "a"),
        (
            Some("endpoint = \"http://evil.test\"\n[projects.a]\nbucket = \"aaa\""),
            "a",
        ),
        (
            Some("endpoint = \"https://x.test\"\n[projects.a]\nbucket = \"A/../b\""),
            "a",
        ),
    ] {
        let e = setup_from(text, p).unwrap_err();
        assert_eq!(e.state, "unknown");
        assert!(e.instead.contains("a bucket and a key"), "{e:?}");
    }
    let size: usize = all_descriptors().iter().map(|d| d.to_string().len()).sum();
    assert!(
        size < 2_800,
        "{size}: an agent carries this in every first turn"
    );
}

/// The two scripts, as a forge runs them.
#[cfg(unix)]
#[test]
fn r2_tools_forge_scripts_read_whole_files_and_never_overwrite() {
    let d = tempfile::tempdir().unwrap();
    let run = |script: &str, args: [&str; 2], input: &[u8]| {
        let mut c = std::process::Command::new("sh")
            .args(["-c", script, "sh"])
            .args(args)
            .stdin(std::process::Stdio::piped())
            .stdout(std::process::Stdio::piped())
            .stderr(std::process::Stdio::null())
            .spawn()
            .unwrap();
        let _ = c.stdin.take().unwrap().write_all(input);
        let o = c.wait_with_output().unwrap();
        (o.status.code(), o.stdout)
    };
    let p = d.path().join("new folder/f");
    let p = p.to_str().unwrap();
    assert_eq!(run(WRITE_SH, [p, "3"], b"abc").0, Some(0));
    assert_eq!(run(WRITE_SH, [p, "3"], b"xyz").0, Some(3));
    assert_eq!(run(READ_SH, [p, "3"], b""), (Some(0), b"abc".to_vec()));
    assert_eq!(run(READ_SH, [p, "2"], b"").0, Some(4));
    assert_eq!(run(READ_SH, ["/nowhere", "2"], b"").0, Some(3));
    let q = d.path().join("half");
    assert_eq!(run(WRITE_SH, [q.to_str().unwrap(), "9"], b"abc").0, Some(1));
    assert_eq!(
        std::fs::read_dir(d.path()).unwrap().count(),
        1,
        "nothing half is left"
    );
}
