// @trace order:2872-79zg, order:761-g36m, order:1055-6yp8, order:1374-4u6i, order:1384-ddua, order:1553-x8js
//
// `tillandsias-plan check-bash-dialect`: the bash-3.2 / BSD-tool dialect
// check, ported from scripts/lua/check-bash-dialect.lua (frozen, byte for
// byte, at scripts/lua/testdata/frozen-lua/check-bash-dialect.lua). The
// contract is the Lua's: the same stderr lines in the same order, the same
// verdict line on stdout and the same exit code.
//
//   ok:bash-dialect-clean                      exit 0
//   blocked:bash4-unguarded:<n>                exit 1
//   blocked:bash-dialect:scan-empty            exit 1
//   blocked:bash-dialect:scan-files-multiple   exit 1
//   could-not-run:bash-dialect:<why>           exit 3 (no repo root; delegate failed)
//
// PORTED IN SLICES (2872-79zg). The Lua prints, per file, its rule groups in a
// fixed order: MAIN, gnu-date, gnu-du, gnu-sed, bash4-builtin, procsub-source,
// empty-array, awk-v, case-in-$( ) (two passes), sed-brace/sed-i/stat-c; then
// the images/ case pass and the site-allowlist notes. A slice ports a PREFIX of
// that order here. The rest runs in DELEGATE (bash_dialect_unported.lua,
// embedded), once over the same population; it returns per-file records, and
// this verb prints its own lines for a file, then the delegate's. Slice 1: the
// skeleton (env, population, bootstrap count, scan refusals, summary, verdict)
// and the MAIN group. Slice 3 removes the delegate.

use std::path::{Component, Path, PathBuf};
use std::process::{Command, Stdio};

use regex::Regex;

const DELEGATE: &str = include_str!("bash_dialect_unported.lua");

const PAT_EXPANSION: &str = r"\$\{[A-Za-z_][A-Za-z0-9_]*(\[[^]]*\])?(,,|\^\^)";
const PAT_BUILTIN: &str = r"(^|[^A-Za-z0-9_])(mapfile|readarray)([^A-Za-z0-9_]|$)";
const PAT_ASSOC: &str = r"(declare|local|typeset|readonly) +-[a-zA-Z]*[Agn]";
const PAT_PRINTF_T: &str = r"%\([^)]*\)T";
const PAT_GNUDATE: &str = r#"(^|[^A-Za-z0-9_])date[^|;&()]*\+[^ "]*%-?[0-9]*N|(^|[^A-Za-z0-9_])date( +-[A-Za-z-]+)* +(-d|--date)[ =]"#;
const PAT_GNUDU: &str =
    r"(^|[^A-Za-z0-9_])du( +-[A-Za-z-]+)* +-[A-Za-z]*b|(^|[^A-Za-z0-9_])du[^|;&()]* --bytes";
const PAT_GNUSED: &str = r"(^|[^A-Za-z0-9_])sed[^|;&()]*\\[SsWwBbDd]";
const PAT_BASH4: &str = r"(^|[^A-Za-z0-9_])(mapfile|readarray)([^A-Za-z0-9_]|$)|(^|[^A-Za-z0-9_])read([[:space:]]+-[A-Za-z]*)*[[:space:]]+-[A-Za-z]*N";
const PAT_PROCSUB_SOURCE: &str = r"(^|[[:space:];&|(])(\.|source)[[:space:]]+<\(";
const PAT_EMPTYARR: &str =
    r#"for +[A-Za-z_][A-Za-z0-9_]* +in +"\$\{[A-Za-z_][A-Za-z0-9_]*\[@\]\}""#;
const PAT_AWKV: &str = r#"-v[[:space:]]*[A-Za-z_][A-Za-z0-9_]*="?\$"#;
const PAT_CASE_CS: &str = r"\$\(.*case[[:space:]]";
const PAT_CS_EOL: &str = r"\$\([[:space:]]*$";

/// Empty since 761-g36m's burndown; the branch is kept, as in the Lua.
const ALLOWLIST: &[&str] = &[];

const M_UNGUARDED_HITS: &str = "[check-bash-dialect] UNGUARDED bash-4-ism in '$f' (first hits):";
const M_ALLOW_NOTE: &str = "[check-bash-dialect] note: '$base' is allowlisted but carries no bash-4-ism any more — shrink the allowlist (761-g36m burndown)";
const M_SUMMARY: &str = "[check-bash-dialect] $unguarded file(s) carry bash-4-only constructs with no BASH_VERSINFO refusal guard and no allowlist entry. Either write the script bash-3.2-clean (see agent-identity.sh's case-table lowercase) or add an early exit-nonzero version refusal. Do NOT extend the allowlist — it is a burndown list (761-g36m).";
const M_ALLOW_LEFT: &str = "[check-bash-dialect] $allowlisted_hits allowlisted legacy carrier(s) remain (761-g36m burndown)";
const M_SCAN_MULTI: &str = "[check-bash-dialect] TILLANDSIAS_DIALECT_SCAN_FILES names ONE path (file or directory); got: '$TILLANDSIAS_DIALECT_SCAN_FILES'";

/// What the run decided, kept as data so the unit tests read it without a process.
#[derive(Debug, Default, PartialEq)]
pub(crate) struct Outcome {
    pub stderr: Vec<String>,
    pub verdict: String,
    pub code: i32,
}

pub(crate) fn run(_args: &[String]) -> ! {
    let o = match repo_root() {
        Some(root) => decide(&root, &Env::from_process(), &run_delegate),
        None => Outcome {
            stderr: vec![
                "[check-bash-dialect] no repository root (set TILLANDSIAS_REPO_ROOT, or run inside a checkout)"
                    .into(),
            ],
            verdict: "could-not-run:bash-dialect:no-repo-root".into(),
            code: 3,
        },
    };
    use std::io::Write;
    let mut err = std::io::stderr().lock();
    for l in &o.stderr {
        let _ = writeln!(err, "{l}");
    }
    let _ = err.flush();
    let mut out = std::io::stdout().lock();
    let _ = writeln!(out, "{}", o.verdict);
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

/// The three variables the Lua declared (`-- @env`).
#[derive(Debug, Default, Clone)]
pub(crate) struct Env {
    pub scan_dir: Option<String>,
    pub scan_files: Option<String>,
    pub bootstrap_allowlist: Option<String>,
}

impl Env {
    fn from_process() -> Env {
        let get = |n: &str| std::env::var(n).ok();
        Env {
            scan_dir: get("TILLANDSIAS_DIALECT_SCAN_DIR"),
            scan_files: get("TILLANDSIAS_DIALECT_SCAN_FILES"),
            bootstrap_allowlist: get("TILLANDSIAS_BOOTSTRAP_ALLOWLIST"),
        }
    }
}

// ── the Lua runtime's fs, as check-bash-dialect.lua saw it ─────────────────

fn normalize(p: &Path) -> PathBuf {
    let mut out = PathBuf::new();
    for c in p.components() {
        match c {
            Component::ParentDir => {
                out.pop();
            }
            Component::CurDir => {}
            other => out.push(other.as_os_str()),
        }
    }
    out
}

/// fs.read: nil on any failure (a directory, a missing file). An absolute
/// path is one of the declared read roots, read as text, as the runner did.
fn read(root: &Path, p: &str) -> Option<String> {
    if p.is_empty() {
        return None;
    }
    if Path::new(p).is_absolute() {
        return std::fs::read_to_string(p).ok();
    }
    std::fs::read(normalize(&root.join(p)))
        .ok()
        .map(|b| String::from_utf8_lossy(&b).into_owned())
}

/// fs.walk(dir, {suffix}): sorted; relative dirs list repo-relative paths, an
/// absolute dir lists `<dir as spelled>/<rel>`. Err is the Lua's pcall failure.
fn walk(root: &Path, dir: &str, suffix: &str) -> Result<Vec<String>, ()> {
    fn files_under(base: &Path, strip: &Path, suffix: &str) -> Vec<String> {
        let mut found = Vec::new();
        let mut stack = vec![base.to_path_buf()];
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
                        .strip_prefix(strip)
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
    if Path::new(dir).is_absolute() {
        let base = std::fs::canonicalize(dir).map_err(|_| ())?;
        let d = dir.trim_end_matches('/');
        return Ok(files_under(&base, &base, suffix)
            .into_iter()
            .map(|f| format!("{d}/{f}"))
            .collect());
    }
    if dir.starts_with('/') || dir.split('/').any(|c| c == "..") {
        return Err(());
    }
    Ok(files_under(&root.join(dir), root, suffix))
}

// ── Lua string helpers ──────────────────────────────────────────────────────

/// Lua's `%s`.
fn lua_space(c: char) -> bool {
    matches!(c, ' ' | '\t' | '\n' | '\x0b' | '\x0c' | '\r')
}

/// The Lua's lines_of: split on "\n"; a trailing "\n" adds no empty line.
fn lines_of(s: &str) -> Vec<&str> {
    let mut v: Vec<&str> = s.split('\n').collect();
    if s.ends_with('\n') {
        v.pop();
    }
    v
}

/// The Lua's sub(): `$name` then `${name}` from one table.
fn sub(t: &str, kv: &[(&str, &str)]) -> String {
    let pass = |s: &str, re: &Regex| -> String {
        re.replace_all(s, |c: &regex::Captures| {
            kv.iter()
                .find(|(k, _)| *k == &c[1])
                .map(|(_, v)| v.to_string())
                .unwrap_or_else(|| c[0].to_string())
        })
        .into_owned()
    };
    let a = pass(t, &Regex::new(r"\$([A-Za-z_]+)").unwrap());
    pass(&a, &Regex::new(r"\$\{([A-Za-z_]+)\}").unwrap())
}

// ── the delegate (unported rule groups) ────────────────────────────────────

/// The delegate's records, split per file.
#[derive(Debug, Default, PartialEq)]
pub(crate) struct Delegated {
    pub population: usize,
    /// per file (index 0 = file 1): its diagnostic lines and whether it is bad
    pub files: Vec<(Vec<String>, bool)>,
    /// the epilogue's lines and how many of its files were bad
    pub epilogue: (Vec<String>, usize),
}

pub(crate) fn parse_delegate(stdout: &str) -> Result<Delegated, String> {
    let mut d = Delegated::default();
    let mut in_epilogue = false;
    let mut saw_verdict = false;
    for l in stdout.lines() {
        if let Some(n) = l.strip_prefix("P\t") {
            d.population = n
                .parse()
                .map_err(|_| format!("bad population record '{l}'"))?;
        } else if let Some(n) = l.strip_prefix("F\t") {
            let i: usize = n.parse().map_err(|_| format!("bad file record '{l}'"))?;
            if in_epilogue || i != d.files.len() + 1 {
                return Err(format!("file record {i} out of order"));
            }
            d.files.push((Vec::new(), false));
        } else if l == "E" {
            in_epilogue = true;
        } else if l == "B" {
            if in_epilogue {
                d.epilogue.1 += 1;
            } else if let Some(f) = d.files.last_mut() {
                f.1 = true;
            } else {
                return Err("bad record before any file".into());
            }
        } else if let Some(s) = l.strip_prefix("L\t") {
            if in_epilogue {
                d.epilogue.0.push(s.to_string());
            } else if let Some(f) = d.files.last_mut() {
                f.0.push(s.to_string());
            } else {
                return Err("diagnostic before any file".into());
            }
        } else if l == "ok:bash-dialect-unported" {
            saw_verdict = true;
        } else {
            return Err(format!("unexpected delegate line '{l}'"));
        }
    }
    if !saw_verdict || !in_epilogue {
        return Err("the delegate printed no epilogue or no verdict".into());
    }
    Ok(d)
}

/// Run the embedded delegate under this binary's own `script run`.
fn run_delegate(root: &Path) -> Result<String, String> {
    let exe = std::env::current_exe().map_err(|e| format!("current_exe: {e}"))?;
    let nanos = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    let path = std::env::temp_dir().join(format!(
        "check-bash-dialect-unported-{}-{nanos}.lua",
        std::process::id()
    ));
    std::fs::write(&path, DELEGATE).map_err(|e| format!("{}: {e}", path.display()))?;
    let r = Command::new(exe)
        .arg("script")
        .arg("run")
        .arg(&path)
        .current_dir(root)
        .env("TILLANDSIAS_REPO_ROOT", root)
        .stdin(Stdio::null())
        .output();
    let _ = std::fs::remove_file(&path);
    let r = r.map_err(|e| format!("spawn: {e}"))?;
    if r.status.code() != Some(0) {
        return Err(format!(
            "rc {:?}: {} {}",
            r.status.code(),
            String::from_utf8_lossy(&r.stdout)
                .lines()
                .last()
                .unwrap_or(""),
            String::from_utf8_lossy(&r.stderr)
                .lines()
                .take(5)
                .collect::<Vec<_>>()
                .join(" | ")
        ));
    }
    Ok(String::from_utf8_lossy(&r.stdout).into_owned())
}

// ── the decision ────────────────────────────────────────────────────────────

pub(crate) fn decide(
    root: &Path,
    env: &Env,
    delegate: &dyn Fn(&Path) -> Result<String, String>,
) -> Outcome {
    let mut o = Outcome::default();
    let blocked = |mut o: Outcome, v: &str| {
        o.verdict = v.to_string();
        o.code = 1;
        o
    };
    // ── scan population ──
    let nonempty = |v: &Option<String>| v.as_deref().filter(|s| !s.is_empty()).map(str::to_string);
    let mut scan_dir_env = nonempty(&env.scan_dir);
    if scan_dir_env.is_none()
        && let Some(sf) = nonempty(&env.scan_files)
    {
        if sf.chars().any(lua_space) {
            o.stderr.push(sub(
                M_SCAN_MULTI,
                &[("TILLANDSIAS_DIALECT_SCAN_FILES", &sf)],
            ));
            return blocked(o, "blocked:bash-dialect:scan-files-multiple");
        }
        scan_dir_env = Some(sf);
    }
    let scan_dir_set = scan_dir_env.is_some();
    let scan_dir = scan_dir_env.unwrap_or_else(|| "scripts".to_string());
    let mut files: Vec<String> = Vec::new();
    if read(root, &scan_dir).is_some() {
        files.push(scan_dir.clone());
    } else {
        let base = scan_dir.trim_end_matches('/');
        let all = walk(root, base, ".sh").unwrap_or_default();
        let (mut d1, mut d2) = (Vec::new(), Vec::new());
        for f in all {
            // f:sub(#base + 2), byte-wise
            let rel = f.get(base.len() + 1..).unwrap_or("");
            match rel.matches('/').count() + 1 {
                1 => d1.push(f),
                2 => d2.push(f),
                _ => {}
            }
        }
        files.extend(d1);
        files.extend(d2);
    }
    if !scan_dir_set && read(root, "build.sh").is_some() {
        files.push("build.sh".into());
    }

    let allow_path = env
        .bootstrap_allowlist
        .clone()
        .unwrap_or_else(|| "scripts/portability/bootstrap-shell-allowlist.txt".into());
    let boot_src = read(root, &allow_path).unwrap_or_default();
    let mut boot = std::collections::HashSet::new();
    for l in lines_of(&boot_src) {
        let first: String = l
            .trim_start_matches(lua_space)
            .chars()
            .take_while(|c| !lua_space(*c))
            .collect();
        if !first.is_empty() && !first.starts_with('#') {
            boot.insert(first);
        }
    }
    let nb = files
        .iter()
        .filter(|f| boot.contains(f.strip_prefix("./").unwrap_or(f)))
        .count();
    o.stderr
        .push(format!("population={} bootstrap={nb}", files.len()));

    if files.is_empty() {
        o.stderr.push(sub(
            "[check-bash-dialect] TILLANDSIAS_DIALECT_SCAN_DIR='${SCAN_DIR}' matched no .sh file.",
            &[("SCAN_DIR", &scan_dir)],
        ));
        o.stderr.push("  CAUSE: the path is neither a readable file nor a directory containing *.sh or */*.sh. Nothing was judged.".into());
        o.stderr.push("  REMEDY: point it at an existing directory or a single .sh file. Do not read this as a passing dialect check — no file was read at all.".into());
        return blocked(o, "blocked:bash-dialect:scan-empty");
    }

    let delegated = match delegate(root).and_then(|s| parse_delegate(&s)) {
        Ok(d) if d.population == files.len() && d.files.len() == files.len() => d,
        Ok(d) => {
            o.stderr.push(format!(
                "[check-bash-dialect] the unported-rules delegate read a population of {} files, this verb {} (2872-79zg)",
                d.population,
                files.len()
            ));
            o.verdict = "could-not-run:bash-dialect:delegate-population".into();
            o.code = 3;
            return o;
        }
        Err(e) => {
            o.stderr.push(format!(
                "[check-bash-dialect] the unported-rules delegate failed (2872-79zg): {e}"
            ));
            o.verdict = "could-not-run:bash-dialect:delegate".into();
            o.code = 3;
            return o;
        }
    };

    // ── per file ──
    let trigger = Regex::new(
        &("(?m)".to_string()
            + &[
                PAT_EXPANSION,
                PAT_BUILTIN,
                PAT_ASSOC,
                PAT_PRINTF_T,
                PAT_GNUDATE,
                PAT_GNUDU,
                PAT_GNUSED,
                PAT_BASH4,
                PAT_PROCSUB_SOURCE,
                PAT_EMPTYARR,
                PAT_AWKV,
                PAT_CASE_CS,
                PAT_CS_EOL,
            ]
            .join("|")),
    )
    .expect("TRIGGER");
    let main =
        Regex::new(&[PAT_EXPANSION, PAT_BUILTIN, PAT_ASSOC, PAT_PRINTF_T].join("|")).expect("MAIN");
    let guard_re = Regex::new(r"BASH_VERSINFO|# bash-dialect: dual").expect("guard");

    let (mut unguarded, mut allowlisted_hits) = (0usize, 0usize);
    for (i, f) in files.iter().enumerate() {
        let base = f.rsplit('/').next().unwrap_or(f);
        let allowlisted = ALLOWLIST.contains(&base);
        let src = read(root, f).filter(|s| allowlisted || trigger.is_match(s));
        let mut file_bad = false;
        if let Some(src) = src.as_deref()
            && base != "check-bash-dialect.sh"
            && !base.starts_with("test-check-bash-dialect")
        {
            let guard = src.lines().take(40).any(|l| guard_re.is_match(l));
            let hits: Vec<String> = lines_of(src)
                .iter()
                .enumerate()
                .filter_map(|(n, l)| {
                    let code = l.find('#').map_or(*l, |p| &l[..p]);
                    main.is_match(code).then(|| format!("{}:{code}", n + 1))
                })
                .collect();
            if !hits.is_empty() {
                if guard {
                } else if allowlisted {
                    allowlisted_hits += 1;
                } else {
                    o.stderr.push(sub(M_UNGUARDED_HITS, &[("f", f)]));
                    o.stderr.extend(hits.into_iter().take(3));
                    file_bad = true;
                }
            } else if allowlisted {
                o.stderr.push(sub(M_ALLOW_NOTE, &[("base", base)]));
            }
        }
        let (lines, bad) = &delegated.files[i];
        o.stderr.extend(lines.iter().cloned());
        if file_bad || *bad {
            unguarded += 1;
        }
    }
    o.stderr.extend(delegated.epilogue.0.iter().cloned());
    unguarded += delegated.epilogue.1;

    if unguarded > 0 {
        o.stderr
            .push(sub(M_SUMMARY, &[("unguarded", &unguarded.to_string())]));
        return blocked(o, &format!("blocked:bash4-unguarded:{unguarded}"));
    }
    if allowlisted_hits > 0 {
        o.stderr.push(sub(
            M_ALLOW_LEFT,
            &[("allowlisted_hits", &allowlisted_hits.to_string())],
        ));
    }
    o.verdict = "ok:bash-dialect-clean".into();
    o
}

#[cfg(test)]
mod tests {
    use super::*;

    fn scratch(name: &str) -> PathBuf {
        let d = std::env::temp_dir().join(format!(
            "bash-dialect-{name}-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos()
        ));
        std::fs::create_dir_all(d.join("scripts")).unwrap();
        d
    }

    /// A delegate that reports `n` clean files.
    fn clean(n: usize) -> impl Fn(&Path) -> Result<String, String> {
        move |_| {
            let mut s = format!("P\t{n}\n");
            for i in 1..=n {
                s += &format!("F\t{i}\n");
            }
            Ok(s + "E\nok:bash-dialect-unported\n")
        }
    }

    #[test]
    fn main_group_refuses_an_unguarded_expansion_and_passes_a_guarded_one() {
        let d = scratch("main");
        std::fs::write(
            d.join("scripts/a.sh"),
            "#!/bin/bash\nx=\"$1\"\nprintf %s \"${x,,}\" # c\n",
        )
        .unwrap();
        std::fs::write(
            d.join("scripts/b.sh"),
            "#!/bin/bash\n[ \"${BASH_VERSINFO[0]}\" -lt 4 ] && exit 3\necho \"${x^^}\"\n",
        )
        .unwrap();
        let o = decide(&d, &Env::default(), &clean(2));
        assert_eq!(o.verdict, "blocked:bash4-unguarded:1");
        assert_eq!(o.code, 1);
        assert_eq!(o.stderr[0], "population=2 bootstrap=0");
        assert_eq!(
            o.stderr[1],
            "[check-bash-dialect] UNGUARDED bash-4-ism in 'scripts/a.sh' (first hits):"
        );
        assert_eq!(o.stderr[2], "3:printf %s \"${x,,}\" ");
        let _ = std::fs::remove_dir_all(&d);
    }

    #[test]
    fn delegate_lines_follow_the_files_own_and_its_bad_flag_counts() {
        let d = scratch("merge");
        std::fs::write(d.join("scripts/a.sh"), "mapfile -t x < f\n").unwrap();
        let del = |_: &Path| {
            Ok(
                "P\t1\nF\t1\nL\tlater rule\nB\nE\nL\tnote\nB\nok:bash-dialect-unported\n"
                    .to_string(),
            )
        };
        let o = decide(&d, &Env::default(), &del);
        assert_eq!(o.verdict, "blocked:bash4-unguarded:2");
        assert_eq!(o.stderr[3], "later rule");
        assert_eq!(o.stderr[4], "note");
        let _ = std::fs::remove_dir_all(&d);
    }

    #[test]
    fn scan_refusals_never_run_the_delegate() {
        let d = scratch("empty");
        let never = |_: &Path| -> Result<String, String> { panic!("delegate ran") };
        let env = Env {
            scan_files: Some("a b".into()),
            ..Env::default()
        };
        assert_eq!(
            decide(&d, &env, &never).verdict,
            "blocked:bash-dialect:scan-files-multiple"
        );
        let env = Env {
            scan_dir: Some("nowhere".into()),
            ..Env::default()
        };
        let o = decide(&d, &env, &never);
        assert_eq!(
            (o.verdict.as_str(), o.code),
            ("blocked:bash-dialect:scan-empty", 1)
        );
        let _ = std::fs::remove_dir_all(&d);
    }

    #[test]
    fn a_population_mismatch_is_could_not_run() {
        let d = scratch("pop");
        std::fs::write(d.join("scripts/a.sh"), "echo ok\n").unwrap();
        let o = decide(&d, &Env::default(), &clean(2));
        assert_eq!(
            (o.verdict.as_str(), o.code),
            ("could-not-run:bash-dialect:delegate-population", 3)
        );
        let _ = std::fs::remove_dir_all(&d);
    }

    #[test]
    fn sub_replaces_dollar_and_braced_names() {
        assert_eq!(
            sub("a '$f' ${g} $h", &[("f", "x"), ("g", "y")]),
            "a 'x' y $h"
        );
    }
}
