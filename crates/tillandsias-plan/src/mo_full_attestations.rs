// @trace order:2872-ntxp, order:2764-phiz, order:742-ye7w, order:651-2x5s, order:848-bx2q
// @trace spec:meta-orchestration
//
// `tillandsias-plan check-mo-full-attestations --host <label>`: the MO-FULL
// ledger check, ported from scripts/lua/check-mo-full-attestations.lua. It runs
// on every --check (gate step 848) and in the plan-only push lane, and was the
// third Lua decider by measured cost (742 calls in about three days, 638 ms
// per bare run on memo).
//
// THE CONTRACT IS THE LUA'S, BYTE FOR BYTE: one stdout verdict line, the same
// REFUSED: detail lines on stderr in the same order, and exit 0 or 1:
//   ok:mo-full-attestations:...                          exit 0
//   violation:mo-full-attestations:<n>                   exit 1
//   violation:mo-full-attestations:host-unresolved       exit 1
//
// THE HOST LABEL IS NOT RE-IMPLEMENTED HERE. It comes from
// lib/lua/common/mofull_host.lua, which is shared with the ledger's writer
// (mo-full-attest.lua). The shim resolves it and passes it as --host. Without
// --host, MO_FULL_HOST is read. An empty label is host-unresolved, as before.
//
// The roster note ("NEVER ATTESTED: ...") asks this same binary for
// `capability-matrix --hosts`. The Lua asked whichever plan binary it resolved.
// Both read the same ledger, so the note is the same.

use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};

const LEDGER: &str = "plan/mo-full-attestations.d";

#[derive(Debug, Default, PartialEq)]
pub(crate) struct Outcome {
    pub stdout: String,
    pub stderr: Vec<String>,
    pub code: i32,
}

pub(crate) fn run(args: &[String]) -> ! {
    let mut host: Option<String> = None;
    let mut i = 0;
    while i < args.len() {
        match args[i].as_str() {
            "--host" => {
                host = Some(args.get(i + 1).cloned().unwrap_or_default());
                i += 2;
            }
            other => {
                eprintln!(
                    "usage: tillandsias-plan check-mo-full-attestations [--host <label>] (unknown argument '{other}')"
                );
                std::process::exit(2);
            }
        }
    }
    let host = host
        .or_else(|| std::env::var("MO_FULL_HOST").ok())
        .unwrap_or_default();
    let root = repo_root().unwrap_or_else(|| PathBuf::from("."));
    let exe = std::env::current_exe().ok();
    let o = decide(&root, &host, &|| roster_hosts(&root, exe.as_deref()));
    for l in &o.stderr {
        eprintln!("{l}");
    }
    println!("{}", o.stdout);
    std::process::exit(o.code);
}

fn repo_root() -> Option<PathBuf> {
    if let Some(r) = std::env::var_os("TILLANDSIAS_REPO_ROOT").filter(|v| !v.is_empty()) {
        return Some(PathBuf::from(r));
    }
    let mut d = std::env::current_dir().ok()?;
    loop {
        if d.join("plan/index.yaml").is_file() || d.join(".git").exists() {
            return Some(d);
        }
        if !d.pop() {
            return None;
        }
    }
}

/// `capability-matrix --hosts`, first tab-separated field of each line.
fn roster_hosts(root: &Path, exe: Option<&Path>) -> Vec<String> {
    let Some(exe) = exe else { return Vec::new() };
    let Ok(o) = Command::new(exe)
        .args(["capability-matrix", "--hosts"])
        .current_dir(root)
        .stderr(Stdio::null())
        .output()
    else {
        return Vec::new();
    };
    if !o.status.success() {
        return Vec::new();
    }
    String::from_utf8_lossy(&o.stdout)
        .split('\n')
        .filter_map(|l| {
            l.split('\t')
                .next()
                .filter(|h| !h.is_empty())
                .map(str::to_string)
        })
        .collect()
}

fn git_ok(root: &Path, args: &[&str]) -> bool {
    Command::new("git")
        .args(args)
        .current_dir(root)
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status()
        .is_ok_and(|s| s.success())
}

/// Lua's `%s`.
fn sp(c: char) -> bool {
    matches!(c, ' ' | '\t' | '\n' | '\x0b' | '\x0c' | '\r')
}
fn trim(s: &str) -> &str {
    s.trim_matches(sp)
}
fn is_sha(s: &str) -> bool {
    s.len() == 40
        && s.bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}
pub(crate) fn is_ts(s: &str) -> bool {
    let b = s.as_bytes();
    b.len() == 20
        && b.iter().enumerate().all(|(i, &c)| match i {
            4 | 7 => c == b'-',
            10 => c == b'T',
            13 | 16 => c == b':',
            19 => c == b'Z',
            _ => c.is_ascii_digit(),
        })
}
pub(crate) fn is_branch(s: &str) -> bool {
    let b = s.as_bytes();
    !b.is_empty()
        && b[0].is_ascii_alphanumeric()
        && b[1..]
            .iter()
            .all(|&c| c.is_ascii_alphanumeric() || matches!(c, b'.' | b'_' | b'/' | b'-'))
}

/// bash `read -r _tag disp local_sha branch remote_sha`, as the Lua spelled it:
/// four whitespace-split words, the remainder trimmed into the fifth.
pub(crate) fn marker_fields(marker: &str) -> [String; 5] {
    let mut rest = trim(marker);
    let mut f: [String; 5] = Default::default();
    for slot in f.iter_mut().take(4) {
        let w_end = rest.find(sp).unwrap_or(rest.len());
        *slot = rest[..w_end].to_string();
        rest = rest[w_end..].trim_start_matches(sp);
    }
    f[4] = trim(rest).to_string();
    f
}

struct State<'a> {
    root: &'a Path,
    own_file: String,
    violations: usize,
    markers: usize,
    err: Vec<String>,
}

impl State<'_> {
    fn refuse(&mut self, f: &str, details: &[String]) {
        self.violations += 1;
        self.err.push(format!("REFUSED: {f}"));
        for d in details {
            self.err.push(format!("   {d}"));
        }
    }

    fn verify_file(&mut self, f: &str, body: &str) {
        let (mut last_heading, mut heading_marker, mut seen_heading) =
            (String::new(), false, false);
        let mut lines: Vec<&str> = body.split('\n').collect();
        if body.ends_with('\n') || body.is_empty() {
            lines.pop();
        }
        for (idx, line) in lines.iter().enumerate() {
            let ln = idx + 1;
            if let Some(heading) = line.strip_prefix("## ") {
                if seen_heading && !heading_marker {
                    self.refuse(f, &[format!("heading '{last_heading}' has no following marker line (parsing becomes ambiguous)")]);
                }
                let (ts, hbranch) = heading.split_once(' ').unwrap_or((heading, heading));
                if !is_ts(ts) || hbranch.is_empty() {
                    self.refuse(f, &[format!("malformed heading at line {ln}: '{line}' (want '## <ISO-UTC-ts> <host>')")]);
                }
                last_heading = heading.to_string();
                heading_marker = false;
                seen_heading = true;
            } else if line.is_empty() || line.starts_with('#') || line.starts_with("--") {
            } else if line.starts_with("MO-FULL: ") {
                let marker = *line;
                self.markers += 1;
                if !seen_heading {
                    self.refuse(
                        f,
                        &[format!(
                            "marker at line {ln} precedes any '## <ts> <host>' heading: {marker}"
                        )],
                    );
                }
                if heading_marker {
                    self.refuse(
                        f,
                        &[format!(
                            "more than one marker after heading '{last_heading}' at line {ln}"
                        )],
                    );
                }
                heading_marker = true;
                let [_, disp, local_sha, branch, remote_sha] = marker_fields(marker);
                if disp != "COMPLETE" && disp != "BLOCKED" {
                    self.refuse(
                        f,
                        &[format!(
                            "malformed disposition '{disp}' at line {ln}: {marker}"
                        )],
                    );
                }
                if !is_sha(&local_sha) || !is_sha(&remote_sha) {
                    self.refuse(f, &[format!("malformed sha at line {ln}: {marker}")]);
                }
                if local_sha != remote_sha {
                    self.refuse(
                        f,
                        &[format!(
                            "unpushed commit claim at line {ln} (LOCAL_SHA != REMOTE_SHA): {marker}"
                        )],
                    );
                }
                if !is_branch(&branch) {
                    self.refuse(
                        f,
                        &[format!(
                            "malformed branch '{branch}' at line {ln}: {marker}"
                        )],
                    );
                }
                if f == self.own_file {
                    let root = self.root;
                    if !git_ok(
                        root,
                        &["cat-file", "-e", &format!("{local_sha}^{{commit}}")],
                    ) {
                        self.refuse(f, &[format!("LOCAL_SHA {local_sha} is not a real commit in this repo — fabricated or tampered (line {ln}): {marker}")]);
                    } else {
                        let heads = format!("refs/heads/{branch}");
                        let remote = format!("refs/remotes/origin/{branch}");
                        let r = if git_ok(root, &["show-ref", "--verify", "--quiet", &heads]) {
                            heads
                        } else if git_ok(root, &["show-ref", "--verify", "--quiet", &remote]) {
                            remote
                        } else {
                            String::new()
                        };
                        if r.is_empty() {
                            self.refuse(f, &[format!("marker claims branch '{branch}' with no local or remote tracking ref — this host records only its own branches, so this is tampered or lost history (line {ln}): {marker}")]);
                        } else if !git_ok(root, &["merge-base", "--is-ancestor", &local_sha, &r]) {
                            self.refuse(f, &[format!("LOCAL_SHA {local_sha} is not reachable from {r} — recorded marker was never a durable ancestor (line {ln}): {marker}")]);
                        }
                    }
                }
            } else {
                self.refuse(f, &[format!("unexpected line at line {ln}: '{line}' (want 'MO-FULL: …', '## …', or a header comment)")]);
            }
        }
        if !heading_marker && !last_heading.is_empty() {
            self.refuse(
                f,
                &[format!(
                    "heading '{last_heading}' has no following marker line"
                )],
            );
        }
    }
}

pub(crate) fn decide(root: &Path, host: &str, roster: &dyn Fn() -> Vec<String>) -> Outcome {
    let dir = root.join(LEDGER);
    let own_file = if !host.is_empty() && dir.join(format!("{host}.md")).exists() {
        format!("{LEDGER}/{host}.md")
    } else {
        String::new()
    };
    let names: Option<Vec<String>> = std::fs::read_dir(&dir).ok().map(|rd| {
        let mut v: Vec<String> = rd
            .flatten()
            .map(|e| e.file_name().to_string_lossy().into_owned())
            .collect();
        v.sort();
        v
    });
    let mut st = State {
        root,
        own_file,
        violations: 0,
        markers: 0,
        err: Vec::new(),
    };
    if host.is_empty() && names.is_some() {
        st.err.push(format!("REFUSED: {LEDGER}"));
        st.err.push("   cannot resolve this host label (scripts/lua/mo-full-attest.lua host returned empty)".into());
        st.err.push(
            "   without it every ledger degrades to a grammar sweep and fabricated markers pass"
                .into(),
        );
        return Outcome {
            stdout: "violation:mo-full-attestations:host-unresolved".into(),
            stderr: st.err,
            code: 1,
        };
    }
    let mut files = 0;
    for name in names.iter().flatten() {
        if !name.ends_with(".md") {
            continue;
        }
        let f = format!("{LEDGER}/{name}");
        let body = std::fs::read_to_string(dir.join(name)).ok();
        if name == "README.md" {
            match body {
                None => st.refuse(
                    &f,
                    &["exempt file could not be read, so no marker check ran on it".into()],
                ),
                Some(b) if format!("\n{b}").contains("\nMO-FULL: ") => st.refuse(
                    &f,
                    &[
                        "exempt file carries a column-0 MO-FULL marker — fabricated or misplaced"
                            .into(),
                        "(document the grammar indented, as the rest of this README does)".into(),
                    ],
                ),
                Some(_) => {}
            }
        } else {
            files += 1;
            match body {
                None => st.refuse(
                    &f,
                    &["ledger file could not be read, so no marker check ran on it".into()],
                ),
                Some(b) => st.verify_file(&f, &b),
            }
        }
    }
    if st.violations > 0 {
        return Outcome {
            stdout: format!("violation:mo-full-attestations:{}", st.violations),
            stderr: st.err,
            code: 1,
        };
    }
    let silent: Vec<String> = roster()
        .into_iter()
        .filter(|h| !dir.join(format!("{h}.md")).exists())
        .collect();
    let note = if silent.is_empty() {
        String::new()
    } else {
        format!(
            " — NEVER ATTESTED: {} (in the capability roster, no ledger file)",
            silent.join(",")
        )
    };
    let markers = st.markers;
    let stdout = if files == 0 {
        "ok:mo-full-attestations:no-ledger-dir 0 markers verified".to_string()
    } else if st.own_file.is_empty() {
        format!(
            "ok:mo-full-attestations:{files} files {markers} markers grammar-verified (no own-host file '{host}.md' — reachability owned by the recording host){note}"
        )
    } else {
        format!(
            "ok:mo-full-attestations:{files} files {markers} markers verified ({host}.md reachability-checked){note}"
        )
    };
    Outcome {
        stdout,
        stderr: st.err,
        code: 0,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const A: &str = "0000000000000000000000000000000000000001";

    fn tree(files: &[(&str, &str)]) -> PathBuf {
        static N: std::sync::atomic::AtomicUsize = std::sync::atomic::AtomicUsize::new(0);
        let d = std::env::temp_dir().join(format!(
            "mo-full-unit-{}-{}",
            std::process::id(),
            N.fetch_add(1, std::sync::atomic::Ordering::SeqCst)
        ));
        let _ = std::fs::remove_dir_all(&d);
        std::fs::create_dir_all(d.join(LEDGER)).unwrap();
        for (n, b) in files {
            std::fs::write(d.join(LEDGER).join(n), b).unwrap();
        }
        d
    }
    fn none() -> Vec<String> {
        Vec::new()
    }

    #[test]
    fn grammar_helpers() {
        assert!(is_ts("2026-08-20T10:00:00Z"));
        assert!(!is_ts("yesterday"));
        assert!(is_branch("linux-next") && is_branch("work/2872-ntxp"));
        assert!(!is_branch("-bad") && !is_branch(""));
        let f = marker_fields("MO-FULL: COMPLETE a  b   c d e ");
        assert_eq!(
            f,
            ["MO-FULL:", "COMPLETE", "a", "b", "c d e"].map(String::from)
        );
    }

    #[test]
    fn a_good_ledger_passes_and_a_bad_one_counts_each_refusal() {
        let good =
            format!("# h\n## 2026-08-20T10:00:00Z x\nMO-FULL: COMPLETE {A} linux-next {A}\n");
        let d = tree(&[("x.md", &good)]);
        let o = decide(&d, "other", &none);
        assert_eq!(o.code, 0, "{o:?}");
        assert!(
            o.stdout
                .starts_with("ok:mo-full-attestations:1 files 1 markers grammar-verified")
        );
        let bad = format!("## 2026-08-20T10:00:00Z x\nMO-FULL: DONE {A} -bad {A}x\n");
        let d2 = tree(&[("x.md", &bad)]);
        let o2 = decide(&d2, "other", &none);
        assert_eq!(o2.code, 1);
        assert_eq!(
            o2.stdout, "violation:mo-full-attestations:4",
            "{:?}",
            o2.stderr
        );
        let _ = std::fs::remove_dir_all(d);
        let _ = std::fs::remove_dir_all(d2);
    }

    #[test]
    fn an_empty_host_fails_closed_and_the_roster_note_names_the_silent() {
        let d = tree(&[("README.md", "# prose\n")]);
        assert_eq!(
            decide(&d, "", &none).stdout,
            "violation:mo-full-attestations:host-unresolved"
        );
        let o = decide(&d, "h", &|| vec!["ghost".to_string()]);
        assert_eq!(
            o.stdout,
            "ok:mo-full-attestations:no-ledger-dir 0 markers verified"
        );
        let good = format!("## 2026-08-20T10:00:00Z x\nMO-FULL: COMPLETE {A} linux-next {A}");
        let d2 = tree(&[("x.md", &good)]);
        let o2 = decide(&d2, "h", &|| vec!["x".to_string(), "ghost".to_string()]);
        assert!(
            o2.stdout
                .ends_with(" — NEVER ATTESTED: ghost (in the capability roster, no ledger file)"),
            "{}",
            o2.stdout
        );
        let _ = std::fs::remove_dir_all(d);
        let _ = std::fs::remove_dir_all(d2);
    }
}
