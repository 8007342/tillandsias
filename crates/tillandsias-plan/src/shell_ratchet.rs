// @trace order:2872-847h, order:1384-bxhk, order:1577-57u3, order:1624-bv73
//
// `tillandsias-plan check-shell-ratchet [--dump-floors]`: the shell ratchet,
// ported from scripts/lua/check-shell-ratchet.lua. It runs on every --check
// (gate step 856), and it was the costliest Lua decider in the proc.run audit
// log: 750 calls in about three days, 9.5 s per bare run on memo. Most of that
// was one `git show` per historical version of each floor file. Here a single
// `git cat-file --batch` reads all of them.
//
// THE CONTRACT IS THE LUA'S, BYTE FOR BYTE: the same stdout lines, verdict line
// and exit code (0 ok, 1 violation, 3 could-not-run), and the same stderr
// detail lines. The one difference is ORDER: the Lua walked two hash tables with
// `pairs()`, so its new-pipes warn: lines, its new-piped-command detail lines
// and, when several floor keys were raised at once, the key it named came out
// in an unspecified order. Here they are sorted. Stdout was already sorted.
// scripts/lua/test-shell-ratchet.lua runs the frozen Lua beside this verb on
// the same scratch trees and requires identical stdout and rc.
//
// See the Lua's header (kept in scripts/lua/testdata/frozen-lua/) for why each
// arm exists. Populations, counting rules and verdict grammar are unchanged:
//   ok:shell-ratchet:sh=<n>:floor:<f> pipes=<p>:floor:<pf> litmus-form:command=<c>:steps=<s>:rust_queries=<r> litmus-arm=active:unconditional gate-steps:sh=<a>:lua=<b> shell-strings=<k>   exit 0
//   violation:shell-ratchet:new-decider:<path>             exit 1
//   violation:shell-ratchet:new-piped-command:<path>       exit 1
//   violation:shell-ratchet:floor-raised:<file>:<key>      exit 1
//   violation:shell-ratchet:stale-floor:<path>             exit 1
//   could-not-run:shell-ratchet:empty-population           exit 3
//   could-not-run:shell-ratchet:no-floor                   exit 3

use std::collections::{BTreeMap, BTreeSet};
use std::io::Write;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};

const DFLOOR: &str = "scripts/portability/shell-decider-floor.txt";
const PFLOOR: &str = "scripts/portability/pipe-site-floor.txt";
const BOOT: &str = "scripts/portability/bootstrap-shell-allowlist.txt";

/// What the run decided: stdout lines (the last is the verdict), stderr lines,
/// and the exit code. Kept as data so the unit tests read it without a process.
#[derive(Debug, Default, PartialEq)]
pub(crate) struct Outcome {
    pub stdout: Vec<String>,
    pub stderr: Vec<String>,
    pub code: i32,
}

pub(crate) fn run(args: &[String]) -> ! {
    let Some(root) = repo_root() else {
        println!("could-not-run:shell-ratchet:no-repo-root");
        eprintln!(
            "[check-shell-ratchet] no repository root (set TILLANDSIAS_REPO_ROOT, or run inside a checkout)"
        );
        std::process::exit(3);
    };
    let dump = args.first().map(String::as_str) == Some("--dump-floors");
    let o = decide(&root, dump);
    let mut err = std::io::stderr().lock();
    for l in &o.stderr {
        let _ = writeln!(err, "{l}");
    }
    let mut out = std::io::stdout().lock();
    for l in &o.stdout {
        let _ = writeln!(out, "{l}");
    }
    let _ = out.flush();
    std::process::exit(o.code);
}

/// TILLANDSIAS_REPO_ROOT, else the cwd's nearest ancestor holding
/// plan/index.yaml or .git: the root `script run` gave the Lua.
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

// ── Lua-compatible text helpers ─────────────────────────────────────────────

/// Lua's `%s`: space, \t, \n, \v, \f, \r.
fn lua_space(b: u8) -> bool {
    matches!(b, b' ' | b'\t' | b'\n' | 0x0b | 0x0c | b'\r')
}

/// The Lua `lines()`: split on "\n" only, keeping any "\r".
fn lines(s: &str) -> impl Iterator<Item = &str> {
    s.split('\n')
}

/// `gsub("<q>[^<q>]*<q>", "<q><q>")`.
fn collapse_quoted(l: &[u8], q: u8) -> Vec<u8> {
    let mut out = Vec::with_capacity(l.len());
    let mut i = 0;
    while i < l.len() {
        if l[i] == q
            && let Some(j) = l[i + 1..].iter().position(|&b| b == q)
        {
            out.push(q);
            out.push(q);
            i += j + 2;
            continue;
        }
        out.push(l[i]);
        i += 1;
    }
    out
}

/// One line's pipe sites: quoted spans and comments stripped, `||` removed,
/// then each `|` counts once.
pub(crate) fn pipe_sites(line: &str) -> usize {
    let l = collapse_quoted(&collapse_quoted(line.as_bytes(), b'\''), b'"');
    let lead = l.iter().take_while(|&&b| lua_space(b)).count();
    if l.get(lead) == Some(&b'#') {
        return 0;
    }
    // gsub("%s#.*$", ""): cut at the first whitespace byte followed by '#'.
    let cut = l
        .windows(2)
        .position(|w| lua_space(w[0]) && w[1] == b'#')
        .unwrap_or(l.len());
    let l = &l[..cut];
    let mut n = 0;
    let mut i = 0;
    while i < l.len() {
        if l[i] == b'|' {
            if l.get(i + 1) == Some(&b'|') {
                i += 2;
                continue;
            }
            n += 1;
        }
        i += 1;
    }
    n
}

/// `^%s*%-?%s*command:%s*(.*)$`, then the outer YAML quote taken off and `\"`
/// unescaped: the text a litmus `command:` runs.
pub(crate) fn litmus_command(line: &str) -> Option<String> {
    let b = line.as_bytes();
    let mut i = b.iter().take_while(|&&c| lua_space(c)).count();
    if b.get(i) == Some(&b'-') {
        i += 1;
    }
    i += b[i..].iter().take_while(|&&c| lua_space(c)).count();
    let rest = line.get(i..)?.strip_prefix("command:")?;
    let v = rest.trim_start_matches(|c: char| c.is_ascii() && lua_space(c as u8));
    let t = v.trim_end_matches(|c: char| c.is_ascii() && lua_space(c as u8));
    let inner = b"\"'"
        .iter()
        .find_map(|&q| {
            let tb = t.as_bytes();
            (tb.len() >= 2 && tb[0] == q && tb[tb.len() - 1] == q).then(|| &t[1..t.len() - 1])
        })
        .unwrap_or(v);
    Some(inner.replace("\\\"", "\""))
}

fn starts_line(src: &str, word: &str) -> bool {
    src.starts_with(word) || src.contains(&format!("\n{word}"))
}

// ── the tree ────────────────────────────────────────────────────────────────

/// fs.walk: files under `root/dir` (symlinks neither followed nor listed),
/// repo-relative with '/', filtered by suffix, sorted.
fn walk(root: &Path, dir: &str, suffix: &str) -> Vec<String> {
    let mut found = Vec::new();
    let mut stack = vec![root.join(dir)];
    while let Some(d) = stack.pop() {
        let Ok(rd) = std::fs::read_dir(&d) else {
            continue;
        };
        for e in rd.flatten() {
            let Ok(ft) = e.file_type() else { continue };
            let p = e.path();
            if ft.is_dir() {
                stack.push(p);
            } else if ft.is_file() {
                let rel = p
                    .strip_prefix(root)
                    .unwrap_or(&p)
                    .to_string_lossy()
                    .replace('\\', "/");
                if rel.ends_with(suffix) {
                    found.push(rel);
                }
            }
        }
    }
    found.sort();
    found
}

fn read(root: &Path, rel: &str) -> Option<String> {
    std::fs::read(root.join(rel))
        .ok()
        .map(|b| String::from_utf8_lossy(&b).into_owned())
}

fn base(p: &str) -> &str {
    p.rsplit('/').next().unwrap_or(p)
}

fn parse_decider_floor(s: &str) -> (BTreeSet<String>, usize) {
    let mut t = BTreeSet::new();
    let mut n = 0;
    for l in lines(s) {
        let b = l.as_bytes();
        let i = b.iter().take_while(|&&c| lua_space(c)).count();
        match b.get(i) {
            Some(&c) if c != b'#' && !lua_space(c) => {
                let end = b[i..]
                    .iter()
                    .position(|&c| lua_space(c))
                    .map_or(b.len(), |e| i + e);
                t.insert(l[i..end].to_string());
                n += 1;
            }
            _ => {}
        }
    }
    (t, n)
}

/// `^%s*(%a+)%s+(%S+)%s+(%d+)` per line; key "<kind> <path>", last one wins.
fn parse_pipe_floor(s: &str) -> BTreeMap<String, u64> {
    let mut t = BTreeMap::new();
    for l in lines(s) {
        let b = l.as_bytes();
        let mut i = b.iter().take_while(|&&c| lua_space(c)).count();
        let k0 = i;
        i += b[i..]
            .iter()
            .take_while(|c| c.is_ascii_alphabetic())
            .count();
        if i == k0 {
            continue;
        }
        let kind = &l[k0..i];
        let s1 = b[i..].iter().take_while(|&&c| lua_space(c)).count();
        if s1 == 0 {
            continue;
        }
        i += s1;
        let p0 = i;
        i += b[i..].iter().take_while(|&&c| !lua_space(c)).count();
        // %S+ is greedy and must leave room for %s+%d+: a path token is
        // whatever precedes the whitespace run, as Lua backtracks to.
        let path = &l[p0..i];
        if path.is_empty() {
            continue;
        }
        let s2 = b[i..].iter().take_while(|&&c| lua_space(c)).count();
        if s2 == 0 {
            continue;
        }
        i += s2;
        let d = b[i..].iter().take_while(|c| c.is_ascii_digit()).count();
        if d == 0 {
            continue;
        }
        if let Ok(n) = l[i..i + d].parse::<u64>() {
            t.insert(format!("{kind} {path}"), n);
        }
    }
    t
}

/// HEAD's version, then every commit in the file's own history, read with one
/// `git log` and one `git cat-file --batch`. A version that cannot be read is
/// skipped, as the Lua skipped a failed `git show`.
fn versions(root: &Path, path: &str) -> Vec<(String, String)> {
    let mut wanted: Vec<(String, String)> = vec![("HEAD".into(), format!("HEAD:{path}"))];
    if let Ok(o) = Command::new("git")
        .args(["log", "--format=%H", "--", path])
        .current_dir(root)
        .stderr(Stdio::null())
        .output()
        && o.status.success()
    {
        for sha in String::from_utf8_lossy(&o.stdout).split('\n') {
            if !sha.is_empty() {
                wanted.push((sha.chars().take(9).collect(), format!("{sha}:{path}")));
            }
        }
    }
    let Ok(mut child) = Command::new("git")
        .args(["cat-file", "--batch"])
        .current_dir(root)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()
    else {
        return Vec::new();
    };
    let req: String = wanted.iter().map(|(_, s)| format!("{s}\n")).collect();
    let mut stdin = child.stdin.take();
    let writer = std::thread::spawn(move || {
        if let Some(w) = stdin.as_mut() {
            let _ = w.write_all(req.as_bytes());
        }
    });
    let out = child
        .wait_with_output()
        .map(|o| o.stdout)
        .unwrap_or_default();
    let _ = writer.join();
    let mut got = Vec::new();
    let mut pos = 0;
    for (tag, _) in wanted {
        let Some(nl) = out[pos..].iter().position(|&b| b == b'\n') else {
            break;
        };
        let header = String::from_utf8_lossy(&out[pos..pos + nl]).into_owned();
        pos += nl + 1;
        let parts: Vec<&str> = header.split(' ').collect();
        if parts.len() == 3
            && let Ok(size) = parts[2].parse::<usize>()
        {
            if pos + size > out.len() {
                break;
            }
            if parts[1] == "blob" {
                got.push((
                    tag,
                    String::from_utf8_lossy(&out[pos..pos + size]).into_owned(),
                ));
            }
            pos += size + 1; // content, then its trailing LF
        }
    }
    got
}

/// The first key of `now` that no earlier version allowed, as `<key>@<tag>`.
fn first_raised<V: PartialOrd>(
    now: &BTreeMap<String, V>,
    older: impl Iterator<Item = (String, BTreeMap<String, V>)>,
    is_set: bool,
) -> Option<String> {
    for (tag, then) in older {
        for (k, nv) in now {
            match then.get(k) {
                None => return Some(format!("{k}@{tag}")),
                Some(ov) if !is_set && nv > ov => return Some(format!("{k}@{tag}")),
                _ => {}
            }
        }
    }
    None
}

pub(crate) fn decide(root: &Path, dump: bool) -> Outcome {
    let mut o = Outcome::default();
    let boot: BTreeSet<String> = lines(&read(root, BOOT).unwrap_or_default())
        .filter_map(|l| {
            let f = l
                .trim_start_matches(|c: char| c.is_ascii() && lua_space(c as u8))
                .split(|c: char| c.is_ascii() && lua_space(c as u8))
                .next()
                .filter(|f| !f.is_empty())?;
            (!f.starts_with('#')).then(|| f.to_string())
        })
        .collect();
    let scripts_sh: Vec<String> = walk(root, "scripts", ".sh")
        .into_iter()
        .filter(|f| !boot.contains(f))
        .collect();
    let deciders: Vec<&String> = scripts_sh
        .iter()
        .filter(|f| {
            let rel = &f["scripts/".len()..];
            !rel.contains('/')
                && ["check-", "test-", "verify-", "guard-"]
                    .iter()
                    .any(|p| rel.starts_with(p))
        })
        .collect();
    let litmus_files = walk(root, "openspec/litmus-tests", ".yaml");
    if scripts_sh.is_empty() || litmus_files.is_empty() {
        o.stderr.push("[check-shell-ratchet] the scan population is empty (scripts/**/*.sh or openspec/litmus-tests/*.yaml): nothing was counted, so nothing is vouched for".into());
        o.stdout
            .push("could-not-run:shell-ratchet:empty-population".into());
        o.code = 3;
        return o;
    }

    let mut script_pipes: BTreeMap<&str, usize> = BTreeMap::new();
    let mut total_pipes = 0;
    for f in &scripts_sh {
        let n: usize = lines(&read(root, f).unwrap_or_default())
            .map(pipe_sites)
            .sum();
        if n > 0 {
            script_pipes.insert(f, n);
        }
        total_pipes += n;
    }
    let (mut litmus_piped, mut n_commands, mut n_steps, mut n_rq) = (BTreeMap::new(), 0, 0, 0);
    for f in &litmus_files {
        let src = read(root, f).unwrap_or_default();
        if starts_line(&src, "steps:") {
            n_steps += 1;
        }
        if starts_line(&src, "rust_queries:") {
            n_rq += 1;
        }
        let mut piped = 0;
        for l in lines(&src) {
            if let Some(inner) = litmus_command(l) {
                n_commands += 1;
                if pipe_sites(&inner) > 0 {
                    piped += 1;
                }
            }
        }
        if piped > 0 {
            litmus_piped.insert(f.as_str(), piped as u64);
        }
    }
    let (mut gs_sh, mut gs_lua) = (0, 0);
    for f in walk(root, "scripts/gate-steps.d", ".step") {
        let s = read(root, &f).unwrap_or_default();
        if starts_line(&s, "STEP_LUA=") {
            gs_lua += 1;
        } else if starts_line(&s, "STEP_SCRIPT=") {
            gs_sh += 1;
        }
    }
    let strings_re = regex::Regex::new(r"allow_shell_strings\s*=\s*true").expect("static regex");
    let shell_strings: usize = walk(root, "scripts/lua", ".lua")
        .iter()
        .map(|f| {
            read(root, f)
                .unwrap_or_default()
                .lines()
                .filter(|l| strings_re.is_match(l))
                .count()
        })
        .sum();

    if dump {
        o.stdout.push(format!("# === {DFLOOR}"));
        o.stdout
            .push("# The .sh deciders allowed to exist (1384-bxhk). May only SHRINK.".into());
        o.stdout.extend(deciders.iter().map(|f| f.to_string()));
        o.stdout.push(format!("# === {PFLOOR}"));
        o.stdout.push(
            "# Per-file pipe sites (scripts) and piped litmus commands (1384-bxhk). May only DESCEND."
                .into(),
        );
        let mut ks: Vec<String> = script_pipes
            .iter()
            .map(|(f, n)| format!("scripts {f} {n}"))
            .chain(litmus_piped.iter().map(|(f, n)| format!("litmus {f} {n}")))
            .collect();
        ks.sort();
        let nk = ks.len();
        o.stdout.extend(ks);
        o.stdout.push(format!(
            "ok:shell-ratchet-floors-dumped:{}:{nk}",
            deciders.len()
        ));
        return o;
    }

    let (Some(dsrc), Some(psrc)) = (read(root, DFLOOR), read(root, PFLOOR)) else {
        o.stderr.push(format!("[check-shell-ratchet] a floor file is missing ({DFLOOR}, {PFLOOR}): with no floor nothing can be judged new"));
        o.stdout.push("could-not-run:shell-ratchet:no-floor".into());
        o.code = 3;
        return o;
    };
    let (dfloor, dfloor_n) = parse_decider_floor(&dsrc);
    let pfloor = parse_pipe_floor(&psrc);
    let pfloor_total: u64 = pfloor
        .iter()
        .filter(|(k, _)| k.starts_with("scripts "))
        .map(|(_, n)| n)
        .sum();

    let mut violations: Vec<String> = Vec::new();
    for f in &deciders {
        if dfloor.contains(f.as_str()) {
            continue;
        }
        let b = base(f);
        if b.starts_with("test-") {
            o.stderr.push(format!("warn:shell-ratchet:new-shell-fixture:{f} — counted, not refused while scripts/lua cannot spawn (1384-aixy); a Lua fixture is preferred"));
        } else {
            violations.push(format!("violation:shell-ratchet:new-decider:{f}"));
            let lua = b
                .strip_suffix(".sh")
                .map_or_else(|| b.to_string(), |s| format!("{s}.lua"));
            o.stderr.push(format!("  {f} is a NEW shell decider. Write scripts/lua/{lua} instead; the runner is `tillandsias-plan script run` (1384-bqhy)."));
        }
    }
    for (f, n) in &script_pipes {
        let fl = pfloor.get(&format!("scripts {f}")).copied().unwrap_or(0);
        if *n as u64 > fl {
            o.stderr.push(format!("warn:shell-ratchet:new-pipes:{f}:{n}>floor:{fl} — counted, not refused; capture then match (grep -q PAT <<<\"$var\"), or move the logic into scripts/lua"));
        }
    }
    for (f, n) in &litmus_piped {
        if *n > pfloor.get(&format!("litmus {f}")).copied().unwrap_or(0) {
            violations.push(format!("violation:shell-ratchet:new-piped-command:{f}"));
            o.stderr.push(format!("  {f} adds a `command:` with a pipe outside quotes. Capture then match (out=$(cmd); grep -q PAT <<<\"$out\"), use a temp file, or call a fixture script; the steps: form (902-5bf9) once the runner supports it."));
        }
    }

    let mut stale: Vec<String> = dfloor
        .iter()
        .filter(|p| !root.join(p).exists())
        .map(|p| format!("{DFLOOR}:{p}"))
        .collect();
    for k in pfloor.keys() {
        if let Some((_, p)) = k.split_once(' ')
            && !root.join(p).exists()
        {
            stale.push(format!("{PFLOOR}:{p}"));
        }
    }
    stale.sort();
    let mut seen = BTreeSet::new();
    for sk in &stale {
        let p = sk.split_once(':').map_or("", |(_, p)| p);
        o.stderr.push(format!("  {sk} names a file that does not exist. Drop the line: `tillandsias-plan script run scripts/lua/check-shell-ratchet.lua -- --dump-floors` prints both floors for this tree."));
        if seen.insert(p.to_string()) {
            violations.push(format!("violation:shell-ratchet:stale-floor:{p}"));
        }
    }

    let now_d: BTreeMap<String, bool> = dfloor.iter().map(|k| (k.clone(), true)).collect();
    let raised_d = first_raised(
        &now_d,
        versions(root, DFLOOR).into_iter().map(|(t, v)| {
            (
                t,
                parse_decider_floor(&v)
                    .0
                    .into_iter()
                    .map(|k| (k, true))
                    .collect(),
            )
        }),
        true,
    );
    if let Some(r) = raised_d {
        violations.push(format!("violation:shell-ratchet:floor-raised:{DFLOOR}:{r}"));
        o.stderr.push(format!(
            "  a floor may only descend; {r} was ADDED to {DFLOOR}. Port it instead."
        ));
    }
    let raised_p = first_raised(
        &pfloor,
        versions(root, PFLOOR)
            .into_iter()
            .map(|(t, v)| (t, parse_pipe_floor(&v))),
        false,
    );
    if let Some(r) = raised_p {
        violations.push(format!("violation:shell-ratchet:floor-raised:{PFLOOR}:{r}"));
        o.stderr.push(format!(
            "  a floor may only descend; {r} went UP in {PFLOOR}."
        ));
    }

    violations.sort();
    if !violations.is_empty() {
        o.stdout = violations;
        o.code = 1;
        return o;
    }
    o.stdout.push(format!(
        "ok:shell-ratchet:sh={}:floor:{dfloor_n} pipes={total_pipes}:floor:{pfloor_total} litmus-form:command={n_commands}:steps={n_steps}:rust_queries={n_rq} litmus-arm=active:unconditional gate-steps:sh={gs_sh}:lua={gs_lua} shell-strings={shell_strings}",
        deciders.len()
    ));
    o
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn pipe_sites_follow_the_lua_rules() {
        assert_eq!(pipe_sites("a | b | c"), 2);
        assert_eq!(pipe_sites("a || b"), 0);
        assert_eq!(pipe_sites("echo 'a|b' \"c|d\""), 0);
        assert_eq!(pipe_sites("  # a | b"), 0);
        assert_eq!(pipe_sites("a | b # c | d"), 1);
        assert_eq!(
            pipe_sites("a|b#c|d"),
            2,
            "a '#' with no space before it is not a comment"
        );
        assert_eq!(
            pipe_sites("echo 'open | x"),
            1,
            "an unclosed quote strips nothing"
        );
        assert_eq!(pipe_sites("a ||| b"), 1);
    }

    #[test]
    fn litmus_command_takes_the_outer_quote_off() {
        assert_eq!(
            litmus_command("  - command: \"a | b\"").as_deref(),
            Some("a | b")
        );
        assert_eq!(litmus_command("command: 'x'  ").as_deref(), Some("x"));
        assert_eq!(
            litmus_command("command: grep \\\"a\\\"").as_deref(),
            Some("grep \"a\"")
        );
        assert_eq!(
            litmus_command("    command:plain").as_deref(),
            Some("plain")
        );
        assert_eq!(litmus_command("  name: command: x"), None);
        assert_eq!(litmus_command("command: \"").as_deref(), Some("\""));
    }

    #[test]
    fn floors_parse_as_the_lua_did() {
        let (d, n) =
            parse_decider_floor("# head\nscripts/a.sh\n  scripts/b.sh extra\n\nscripts/a.sh\n");
        assert_eq!(
            n, 3,
            "duplicates count in the floor's n, as the Lua counted lines"
        );
        assert_eq!(d.len(), 2);
        let p = parse_pipe_floor(
            "# x\nscripts scripts/a.sh 4\nlitmus openspec/x.yaml 2\nbad line\nscripts scripts/a.sh 5\n",
        );
        assert_eq!(p.get("scripts scripts/a.sh"), Some(&5));
        assert_eq!(p.get("litmus openspec/x.yaml"), Some(&2));
        assert_eq!(p.len(), 2);
    }

    #[test]
    fn a_raise_names_the_first_key_and_version() {
        let now: BTreeMap<String, u64> = [("scripts a".into(), 3), ("scripts b".into(), 1)].into();
        let older = vec![
            ("HEAD".to_string(), now.clone()),
            (
                "abc".to_string(),
                [("scripts a".into(), 2u64), ("scripts b".into(), 1)].into(),
            ),
        ];
        assert_eq!(
            first_raised(&now, older.clone().into_iter(), false).as_deref(),
            Some("scripts a@abc")
        );
        let lowered: BTreeMap<String, u64> =
            [("scripts a".into(), 1), ("scripts b".into(), 1)].into();
        assert_eq!(first_raised(&lowered, older.into_iter(), false), None);
    }

    #[test]
    fn an_empty_tree_is_could_not_run() {
        let d = std::env::temp_dir().join(format!("shell-ratchet-empty-{}", std::process::id()));
        std::fs::create_dir_all(&d).unwrap();
        let o = decide(&d, false);
        assert_eq!(o.code, 3);
        assert_eq!(
            o.stdout,
            vec!["could-not-run:shell-ratchet:empty-population".to_string()]
        );
        let _ = std::fs::remove_dir_all(&d);
    }
}
