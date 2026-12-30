// @trace order:2872-79zg, order:2872-q4dl, order:2926-q637, order:2927-8rnm, order:761-g36m, order:1582-c32p, order:1055-6yp8, order:1374-4u6i, order:1384-ddua, order:1553-x8js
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
//   could-not-run:bash-dialect:<why>           exit 3 (no repo root)
//
// PORTED IN SLICES (2872-79zg), in the Lua's per-file order: MAIN, gnu-date,
// gnu-du, gnu-sed, bash4-builtin, procsub-source, empty-array, awk-v,
// case-in-$( ) (two passes), sed-brace/sed-i/stat-c; then the images/ case
// pass and the site-allowlist notes. Slice 1: the skeleton (env, population,
// bootstrap count, scan refusals, summary, verdict) and MAIN. Slice 2
// (2872-q4dl): the regex groups gnu-date .. awk-v. Slice 3 (2926-q637): both
// case-in-$( ) passes and the images/ pass. Slice 4 (2927-8rnm): sed-brace,
// sed-i, stat-c and the site-allowlist notes; the embedded Lua delegate that
// ran the unported groups is gone, so the whole check is this file.

use std::path::{Component, Path, PathBuf};

use regex::Regex;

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
const M_GNUDATE: &str = "[check-bash-dialect] UNEXEMPTED GNU-date-ism in '$f' (BSD date succeeds with garbage output — exit-code guards cannot catch it):";
const M_GNUDU: &str = "[check-bash-dialect] UNEXEMPTED GNU-du-ism in '$f' (BSD du REFUSES -b, so the substitution is empty and a '|| n=0' fallback silently becomes the answer):";
const M_GNUSED: &str = r"[check-bash-dialect] UNEXEMPTED GNU-sed class in '$f' (BSD sed does not implement \S \s \w \b \d and does NOT error — the substitution silently leaves the input unchanged, so the consumer gets the whole line; see 803-bqte):";
const M_BASH4: &str = "[check-bash-dialect] UNEXEMPTED bash-4 builtin in '$f' (mapfile/readarray/read -N do not exist in bash 3.2; darwin errors and then reports a violation against a healthy tree; see 1055-6yp8):";
const M_PROCSUB: &str = r#"[check-bash-dialect] SOURCED process substitution in '$f' (bash 3.2 — the only bash macOS ships — sources NOTHING from '. <(cmd)' and returns 0, so the consumer reads an empty variable; redded every macOS gate via 1349-53h6 arm5, see 1373-sr9g). Use eval "$(cmd)":"#;
const M_EMPTYARR: &str = r#"[check-bash-dialect] EMPTY-ARRAY expansion under set -u in '$f' (bash 3.2 — the only bash macOS ships — dies with 'unbound variable' on an EMPTY array here, while bash 4.4+ expands to nothing, so this is invisible on linux/windows and fatal on darwin; broke 747-knbp 2026-08-30). Use ${arr[@]+"${arr[@]}"}:"#;
const M_AWKV: &str = r#"[check-bash-dialect] MULTI-LINE awk -v value in '$f' (BSD awk — the awk macOS ships — rejects a newline in a -v assignment with 'newline in string' and prints nothing; the program splits this variable on "\n", so it IS multi-line. Silent on darwin, and fully silent under 2>/dev/null or || true; 1399-wtpq). Pass it via the environment: NAME="$var" awk '... ENVIRON["NAME"] ...':"#;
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
        Some(root) => decide(&root, &Env::from_process()),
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

// ── slice 2 (2872-q4dl): the regex groups after MAIN ───────────────────────

/// grep -n over the code lines: (1-based line, "<n>:<code line>").
fn grep_n(code: &[&str], re: &Regex) -> Vec<(usize, String)> {
    code.iter()
        .enumerate()
        .filter(|(_, l)| re.is_match(l))
        .map(|(i, l)| (i + 1, format!("{}:{l}", i + 1)))
        .collect()
}

/// The groups gnu-date .. awk-v, compiled once per run.
struct Groups {
    gnudate: Regex,
    gnudate_near: Regex,
    gnudu: Regex,
    gnudu_near: Regex,
    gnused: Regex,
    bash4: Regex,
    procsub: Regex,
    emptyarr: Regex,
    set_u: Regex,
    emptyarr_name: Regex,
    comment_line: Regex,
    awkv: Regex,
}

impl Groups {
    fn new() -> Groups {
        let re = |p: &str| Regex::new(p).expect("slice-2 pattern");
        Groups {
            gnudate: re(PAT_GNUDATE),
            gnudate_near: re(r"date( +-[A-Za-z-]+)* +-(v|j|jf|r|f)"),
            gnudu: re(PAT_GNUDU),
            gnudu_near: re(r"du( +-[A-Za-z-]+)* +-[A-Za-z]*(k|m|h)"),
            gnused: re(PAT_GNUSED),
            bash4: re(PAT_BASH4),
            procsub: re(PAT_PROCSUB_SOURCE),
            emptyarr: re(PAT_EMPTYARR),
            set_u: re(r"^set -[a-z]*u"),
            emptyarr_name: re(r#"in *"\$\{([A-Za-z_][A-Za-z0-9_]*)\[@\]\}""#),
            comment_line: re(r"^[[:space:]]*#"),
            awkv: re(r#"-v[[:space:]]*([A-Za-z_][A-Za-z0-9_]*)="?\$"#),
        }
    }

    /// The Lua's exempt_filter: a hit is dropped when its raw line carries the
    /// literal marker, or when `near` matches it or one of the next two lines.
    fn exempt(
        raw: &[&str],
        code: &[&str],
        re: &Regex,
        lit: &str,
        near: Option<&Regex>,
    ) -> Vec<String> {
        grep_n(code, re)
            .into_iter()
            .filter(|(n, _)| {
                let skip = near.is_some_and(|nr| {
                    raw[n - 1..(n + 2).min(raw.len())]
                        .iter()
                        .any(|l| nr.is_match(l))
                });
                !skip && !raw[n - 1].contains(lit)
            })
            .map(|h| h.1)
            .collect()
    }

    /// The Lua's awkv_sites: a `-v name=$...` whose name is split on "\n"
    /// within the next 20 lines.
    fn awkv_sites(&self, raw: &[&str]) -> Vec<String> {
        let mut out = Vec::new();
        for (i, s) in raw.iter().enumerate() {
            if self.comment_line.is_match(s) || s.contains("# awk-v-multiline: ok") {
                continue;
            }
            for c in self.awkv.captures_iter(s) {
                let m = c.get(1).map_or("", |m| m.as_str());
                let split = format!("split({m},");
                let hi = (i + 20).min(raw.len() - 1);
                if raw[i..=hi]
                    .iter()
                    .any(|l| l.contains(&split) && l.contains(r#""\n""#))
                {
                    out.push(format!("{}:{m}", i + 1));
                }
            }
        }
        out
    }

    /// Every group in the Lua's order; true when one refused the file.
    fn judge(
        &self,
        f: &str,
        src: &str,
        raw: &[&str],
        code: &[&str],
        err: &mut Vec<String>,
    ) -> bool {
        let mut bad = false;
        let mut report = |msg: &str, hits: Vec<String>, err: &mut Vec<String>| {
            if !hits.is_empty() {
                err.push(sub(msg, &[("f", f)]));
                err.extend(hits.into_iter().take(3));
                bad = true;
            }
        };
        let ex =
            |re: &Regex, lit: &str, near: Option<&Regex>| Self::exempt(raw, code, re, lit, near);
        report(
            M_GNUDATE,
            ex(&self.gnudate, "# gnu-date: ok", Some(&self.gnudate_near)),
            err,
        );
        report(
            M_GNUDU,
            ex(&self.gnudu, "# gnu-du: ok", Some(&self.gnudu_near)),
            err,
        );
        report(M_GNUSED, ex(&self.gnused, "# gnu-sed: ok", None), err);
        report(M_BASH4, ex(&self.bash4, "# bash4: ok", None), err);
        report(
            M_PROCSUB,
            ex(&self.procsub, "# procsub-source: ok", None),
            err,
        );
        let mut ea = Vec::new();
        if src.lines().any(|l| self.set_u.is_match(l)) {
            for h in ex(&self.emptyarr, "# maybe-empty: ok", None) {
                let arr = self
                    .emptyarr_name
                    .captures_iter(&h)
                    .last()
                    .and_then(|c| c.get(1))
                    .map_or("", |m| m.as_str())
                    .to_string();
                if arr.is_empty() {
                    continue;
                }
                let assigned = Regex::new(&format!(r"^[[:space:]]*{arr}=\(\)"))
                    .is_ok_and(|r| src.lines().any(|l| r.is_match(l)));
                if assigned {
                    ea.push(h);
                }
            }
        }
        report(M_EMPTYARR, ea, err);
        let av: Vec<String> = self
            .awkv_sites(raw)
            .into_iter()
            .map(|s| format!("  {f}:{s}"))
            .collect();
        report(M_AWKV, av, err);
        bad
    }
}

// ── slice 3 (2926-q637): the case-in-$( ) passes ───────────────────────────

const M_CASEINCS: &str = "[check-bash-dialect] UNPARENTHESISED case pattern inside $( ) in '$f' (bash 3.2 — the only bash macOS ships — ends the substitution at the pattern's ')' and the script does not parse; quoted \"$( )\" passes bash -n, then yields EMPTY or the rest of the line as the value; redded every Mac gate via 84f37ff24, 1413-8bee). Write EVERY arm as (pat), or call a function through $(f):";

/// Lua's `%s`, on a byte.
fn lua_space_b(c: u8) -> bool {
    matches!(c, b' ' | b'\t' | b'\n' | 0x0b | 0x0c | b'\r')
}

/// The Lua's `%f[%w_]word%f[^%w_]`: `word` as a whole ASCII word.
fn has_word(s: &str, word: &str) -> bool {
    let w = |c: u8| c.is_ascii_alphanumeric() || c == b'_';
    let b = s.as_bytes();
    s.match_indices(word)
        .any(|(p, _)| (p == 0 || !w(b[p - 1])) && b.get(p + word.len()).is_none_or(|c| !w(*c)))
}

/// The case-in-$( ) passes (case_in_cs_sites, ml_case_sites), compiled once.
struct CaseInCs {
    comment: Regex,
    esac: Regex,
    case_line: Regex,
    arm_tok: Regex,
    close_paren: Regex,
    cs_eol: Regex,
    in_word: Regex,
    blank: Regex,
    paren_arm: Regex,
    case_any: Regex,
    heredoc: Regex,
}

const CASE_MARKER: &str = "# case-in-cs: ok";

impl CaseInCs {
    fn new() -> CaseInCs {
        let re = |p: &str| Regex::new(p).expect("slice-3 pattern");
        CaseInCs {
            comment: re(r"^[[:space:]]*#"),
            esac: re(r"^[[:space:]]*esac([[:space:];)]|$)"),
            case_line: re(r"^[[:space:]]*case[[:space:]].*[[:space:]]in[[:space:]]*$"),
            arm_tok: re(r"^[[:space:]]*[^([:space:]#][^[:space:]]*\)"),
            close_paren: re(r"^[[:space:]]*\)"),
            cs_eol: re(PAT_CS_EOL),
            in_word: re(r"[[:space:]]in([[:space:]]|$)"),
            blank: re(r"^[[:space:]]*$"),
            paren_arm: re(r"^[[:space:]]*\([^)]*\)"),
            case_any: re(r"(^|[;&|(]|[[:space:]])case[[:space:]].*[[:space:]]in([[:space:]]|$)"),
            heredoc: re("<<(-?)[ \t\n\x0b\x0c\r]*['\"]?([A-Za-z_][A-Za-z0-9_]*)"),
        }
    }

    /// The Lua's arms_bad: an arm after `in` that does not open with '('.
    fn arms_bad(t: &str) -> bool {
        t.split(";;").any(|seg| {
            let seg = seg.trim_start_matches(lua_space);
            !(seg.is_empty() || seg.starts_with("esac") || seg.starts_with(')'))
                && !seg.starts_with('(')
        })
    }

    /// An arm token on a line inside an open case: its line when unparenthesised.
    fn arm_site(&self, s: &str) -> Option<(bool, usize)> {
        self.arm_tok.find(s).map(|m| {
            let tok = m.as_str();
            (!tok.contains("$(") && !tok.contains('='), m.end())
        })
    }

    /// The Lua's case_in_cs_sites: a `$(` and its case on ONE line, or a line
    /// ending in `$(` followed by a `case … in` line.
    fn sites(&self, raw: &[&str]) -> Vec<usize> {
        let mut out = Vec::new();
        let (mut in_case, mut cs_open) = (0usize, false);
        for (idx, s) in raw.iter().enumerate() {
            let nr = idx + 1;
            if self.comment.is_match(s) || s.contains(CASE_MARKER) {
                continue;
            }
            if in_case > 0 {
                if self.esac.is_match(s) {
                    in_case -= 1;
                    if in_case == 0 {
                        cs_open = false;
                    }
                } else if self.case_line.is_match(s) {
                    in_case += 1;
                } else if let Some((true, _)) = self.arm_site(s) {
                    out.push(nr);
                }
                continue;
            }
            if cs_open && self.close_paren.is_match(s) {
                cs_open = false;
            }
            if cs_open && self.case_line.is_match(s) {
                in_case = 1;
                continue;
            }
            if self.cs_eol.is_match(s) {
                cs_open = true;
                continue;
            }
            let b = s.as_bytes();
            let mut at = 0usize; // byte offset of `rest` in s
            while let Some(p) = s[at..].find("$(") {
                at += p + 2;
                let rest = &b[at..];
                let (mut cpos, mut depth) = (None, 1i32);
                let mut k = 0usize;
                while k < rest.len() && depth > 0 {
                    match rest[k] {
                        b'(' => depth += 1,
                        b')' => depth -= 1,
                        b'c' if rest.len() >= k + 5
                            && &rest[k..k + 4] == b"case"
                            && lua_space_b(rest[k + 4])
                            && (k == 0
                                || matches!(rest[k - 1], b';' | b'&' | b'|' | b'(')
                                || lua_space_b(rest[k - 1])) =>
                        {
                            cpos = Some(at + k + 5);
                            break;
                        }
                        _ => {}
                    }
                    k += 1;
                }
                if let Some(c) = cpos {
                    let after = &s[c..];
                    if let Some(m) = self.in_word.find(after) {
                        let tail = &after[m.end()..];
                        if self.blank.is_match(tail) {
                            in_case = 1;
                            break;
                        }
                        if Self::arms_bad(tail) {
                            out.push(nr);
                            break;
                        }
                    }
                }
            }
        }
        out
    }

    /// The Lua's cs_scan: carry the shell context stack across one line
    /// (N top / C `$(` / P `(` / S '…' / D "…").
    fn cs_scan(s: &[u8], st: &mut Vec<u8>) {
        let (mut i, l, mut prev) = (0usize, s.len(), b' ');
        let at = |k: usize, lit: &[u8]| s.get(k..k + lit.len()) == Some(lit);
        while i < l {
            let top = *st.last().expect("N frame");
            let next = if top == b'S' {
                s[i..].iter().position(|&c| c == b'\'')
            } else {
                s[i..]
                    .iter()
                    .position(|c| matches!(c, b'\\' | b'\'' | b'"' | b'#' | b'$' | b'(' | b')'))
            };
            let Some(j) = next.map(|n| n + i) else { break };
            if j > i {
                prev = s[j - 1];
                i = j;
            }
            let c = s[i];
            if top == b'S' {
                if c == b'\'' {
                    st.pop();
                }
                i += 1;
            } else if c == b'\\' {
                i += 2;
            } else if top == b'D' {
                if c == b'"' {
                    st.pop();
                    i += 1;
                } else if at(i, b"$((") {
                    st.extend(*b"PP");
                    i += 3;
                } else if at(i, b"$(") {
                    st.push(b'C');
                    i += 2;
                } else {
                    i += 1;
                }
            } else if c == b'\'' {
                st.push(b'S');
                i += 1;
            } else if c == b'"' {
                st.push(b'D');
                i += 1;
            } else if c == b'#' && (lua_space_b(prev) || matches!(prev, b';' | b'&' | b'|' | b'('))
            {
                break;
            } else if at(i, b"$((") {
                st.extend(*b"PP");
                i += 3;
            } else if at(i, b"$(") {
                st.push(b'C');
                i += 2;
            } else if c == b'(' {
                st.push(b'P');
                i += 1;
            } else {
                if c == b')' && (top == b'C' || top == b'P') {
                    st.pop();
                }
                i += 1;
            }
            prev = c;
        }
    }

    /// The Lua's ml_case_sites (1582-c32p): a case inside a `$(` left open at
    /// the end of a line, with heredoc bodies skipped.
    fn ml_sites(&self, raw: &[&str]) -> Vec<usize> {
        let mut out = Vec::new();
        let mut st: Vec<u8> = vec![b'N'];
        let (mut hd, mut hd_dash, mut in_case): (Option<String>, bool, usize) = (None, false, 0);
        for (idx, s0) in raw.iter().enumerate() {
            let nr = idx + 1;
            if let Some(h) = &hd {
                let t = if hd_dash {
                    s0.trim_start_matches('\t')
                } else {
                    s0
                };
                if t == h {
                    hd = None;
                }
                continue;
            }
            let mut s: String = (*s0).to_string();
            let top = *st.last().expect("N frame");
            let mut skip_scan = false;
            if (top == b'C' || top == b'P')
                && st.contains(&b'C')
                && !self.comment.is_match(&s)
                && !s.contains(CASE_MARKER)
            {
                if in_case > 0 {
                    if self.esac.is_match(&s) {
                        in_case -= 1;
                        skip_scan = true;
                    } else if self.case_line.is_match(&s) {
                        in_case += 1;
                        skip_scan = true;
                    } else if let Some((bad, end)) = self.arm_site(&s) {
                        if bad {
                            out.push(nr);
                        }
                        s = s[end..].to_string();
                    } else if let Some(m) = self.paren_arm.find(&s) {
                        s = s[m.end()..].to_string();
                    }
                } else if let Some(m) = self.case_any.find(&s) {
                    // s:sub(1, a): through the match's first byte (ASCII)
                    let a = m.start() + 1;
                    if !s[..a].contains(['\'', '"']) {
                        let tail = &s[m.end()..];
                        if self.blank.is_match(tail) {
                            in_case = 1;
                            skip_scan = true;
                        } else {
                            if Self::arms_bad(tail) {
                                out.push(nr);
                            }
                            let rest = tail.find("esac").map_or("", |e| &tail[e + 4..]);
                            s = format!("{}{rest}", &s[..a]);
                        }
                    }
                }
            }
            if !skip_scan {
                Self::cs_scan(s.as_bytes(), &mut st);
                let top = *st.last().expect("N frame");
                if s.contains("<<")
                    && !s.contains("<<<")
                    && top != b'S'
                    && top != b'D'
                    && let Some(c) = self.heredoc.captures(&s)
                {
                    hd = Some(c[2].to_string());
                    hd_dash = &c[1] == "-";
                }
            }
        }
        out
    }

    /// Both passes over one file, as the per-file loop and the images/ pass
    /// print them: the one-line sites, then the open-`$(` ones not already named.
    fn report(f: &str, sites: &[usize], err: &mut Vec<String>) -> bool {
        if sites.is_empty() {
            return false;
        }
        err.push(sub(M_CASEINCS, &[("f", f)]));
        err.extend(sites.iter().take(3).map(|n| format!("  {f}:{n}")));
        true
    }
}

// ── slice 4 (2927-8rnm): sed-brace, sed-i, stat-c (1553-x8js) ─────────────
//
// Line-based, like the rules above: a command word is found at a COMMAND
// POSITION (line start, after | ; & ( { ` ! or a keyword) outside quotes, so a
// string that MENTIONS "sed -i" is not an invocation. Its words are then read
// with shell quoting; a quoted script left open joins the following lines.
// Expansions ($x, ${x}, $(..)) read as '1': the rules judge the literal
// structure, never a value only known at run time. Everything here works on
// bytes with the Lua's 1-based indices shifted to 0-based, one for one.

const M_SEDBRACE: &str = "[check-bash-dialect] UNTERMINATED sed brace group in '$f' (BSD sed — the sed macOS ships — requires ';' or a newline before EVERY '}', including one closing a nested group; '{p}', '{n;s#a#b#}', '{s/x/y/}' and '{{p;}}' are fatal there: sed prints 'extra characters at the end of ... command', writes NOTHING, and a '> file' redirection leaves an EMPTY file that a cmp-only mutation check reads as a real mutation; 1545-qdb5, 1553-x8js). Write '{p;}', '{n;s#a#b#;}', '{{p;};}':";
const M_SEDI: &str = "[check-bash-dialect] SUFFIXLESS sed -i in '$f' (BSD sed takes the NEXT argument as the backup suffix, so 'sed -i EXPR file' reads the file name as the script and fails, or edits nothing; 'sed -i \"\" ...' is the BSD spelling and GNU reads the empty string as the script; 1127-waxf, 1553-x8js). Write 'sed EXPR f > f.tmp && mv f.tmp f', or 'sed -i.bak EXPR f && rm -f f.bak':";
const M_STATC: &str = "[check-bash-dialect] GNU-only stat -c in '$f' with no BSD 'stat -f' fallback in the same expression or function (BSD stat has no -c: it errors, the substitution is EMPTY, and a '|| echo \"\"' or a regex guard turns that into a quiet wrong answer — e.g. an orphaned lease never aged; 1553-x8js). Add '|| stat -f <bsd-format>' or use an mf_* helper from scripts/litmus-stdlib.sh:";
const M_SITE_NOTE: &str = "[check-bash-dialect] note: site allowlist entry '$key' matched nothing any more — shrink SITE_ALLOWLIST (1553-x8js burndown)";

/// 1553-x8js: SITE allowlist for the sed-brace / sed-i / stat-c rules, for a
/// site that is justified Linux-only or owned elsewhere and must not be edited
/// here. A line-level marker ('# stat-c: ok (reason)', '# sed-i: ok (reason)',
/// '# sed-brace: ok (reason)') is the house pattern when the file may be
/// edited; this table is for when it may not. Every entry carries a reason,
/// and an entry that matches nothing is reported, so the list can only shrink.
/// (key, reason), key = "<path>|<rule>|<literal substring of the offending
/// line>". Empty since 2861-4m38 (its one entry left with the retired .sh).
const SITE_ALLOWLIST: &[(&str, &str)] = &[];

const CMD_KEYWORDS: &[&[u8]] = &[
    b"then", b"do", b"else", b"if", b"elif", b"while", b"until", b"xargs", b"command", b"exec",
    b"time", b"env", b"!",
];

fn is_w(c: u8) -> bool {
    c.is_ascii_alphanumeric() || c == b'_'
}

fn find_byte(s: &[u8], b: u8, from: usize) -> Option<usize> {
    s.get(from..)?
        .iter()
        .position(|c| *c == b)
        .map(|p| p + from)
}

/// The Lua's command_sites: positions just past each `word` that starts a
/// command on line s (the Lua's j, 0-based).
fn command_sites(s: &[u8], word: &[u8]) -> Vec<usize> {
    let mut out = Vec::new();
    let mut ctx: Vec<u8> = vec![b'n']; // n(one) / s(ingle) / d(ouble) / '('
    let l = s.len();
    let (mut i, mut tokstart) = (0usize, true);
    let mut prevtok: Vec<u8> = Vec::new();
    let starts_cs = |i: usize| s.get(i..i + 2) == Some(b"$(");
    while i < l {
        let c = s[i];
        let q = *ctx.last().expect("ctx base");
        if q == b's' {
            if c == b'\'' {
                *ctx.last_mut().expect("ctx base") = b'n';
            }
            i += 1;
        } else if c == b'\\' {
            i += 2;
        } else if q == b'd' {
            if c == b'"' {
                *ctx.last_mut().expect("ctx base") = b'n';
                i += 1;
            } else if starts_cs(i) {
                ctx.push(b'n');
                ctx.push(b'(');
                tokstart = true;
                prevtok = b"(".to_vec();
                i += 2;
            } else {
                i += 1;
            }
        } else if c == b'\'' {
            *ctx.last_mut().expect("ctx base") = b's';
            tokstart = false;
            i += 1;
        } else if c == b'"' {
            *ctx.last_mut().expect("ctx base") = b'd';
            tokstart = false;
            i += 1;
        } else if c == b'#' && tokstart {
            break;
        } else if c == b')' && ctx.len() >= 2 && ctx[ctx.len() - 2] == b'(' {
            ctx.pop();
            ctx.pop();
            tokstart = false;
            prevtok = b")".to_vec();
            i += 1;
        } else if starts_cs(i) {
            ctx.push(b'(');
            ctx.push(b'n');
            tokstart = true;
            prevtok = b"(".to_vec();
            i += 2;
        } else if b"|;&({`".contains(&c) {
            tokstart = true;
            prevtok = vec![c];
            i += 1;
        } else if c == b' ' || c == b'\t' {
            tokstart = true;
            i += 1;
        } else if tokstart {
            let mut j = i;
            while j < l && !b" \t|;&(){}`'\"<>".contains(&s[j]) {
                j += 1;
            }
            let tok = &s[i..j];
            // tok:match("([^/]+)$") or tok
            let bare = match tok.iter().rposition(|c| *c == b'/') {
                Some(p) if p + 1 < tok.len() => &tok[p + 1..],
                _ => tok,
            };
            let assignment = prevtok
                .first()
                .is_some_and(|c| c.is_ascii_alphabetic() || *c == b'_')
                && prevtok
                    .iter()
                    .position(|c| !is_w(*c))
                    .is_some_and(|p| prevtok[p] == b'=');
            let atcmd = prevtok.is_empty()
                || prevtok.first().is_some_and(|c| b"|;&({`".contains(c))
                || CMD_KEYWORDS.contains(&prevtok.as_slice())
                || assignment;
            // tok:find("^[%w_./-]*/" .. word .. "$")
            let pathed = tok.len() > word.len()
                && tok.ends_with(word)
                && tok[tok.len() - word.len() - 1] == b'/'
                && tok[..tok.len() - word.len() - 1]
                    .iter()
                    .all(|c| is_w(*c) || b"./-".contains(c));
            if bare == word && atcmd && (bare == tok || pathed) {
                out.push(j);
            }
            prevtok = tok.to_vec();
            tokstart = false;
            if j == i {
                j = i + 1;
            }
            i = j;
        } else {
            i += 1;
        }
    }
    out
}

/// One shell word: its unquoted value and whether any of it was quoted.
#[derive(Debug, Clone, PartialEq)]
struct Word {
    v: Vec<u8>,
    q: bool,
}

/// `$(...)` from the '$' at i: the index just past its balancing ')' (or the end).
fn skip_cs(t: &[u8], i: usize) -> usize {
    let (mut depth, mut k) = (0i64, i + 1);
    loop {
        match t.get(k) {
            Some(b'(') => depth += 1,
            Some(b')') => depth -= 1,
            _ => {}
        }
        k += 1;
        if depth == 0 || k >= t.len() {
            return k;
        }
    }
}

/// The Lua's shell_words: the words from position p of the joined text t, and
/// whether a quote was left open.
fn shell_words(t: &[u8], p: usize) -> (Vec<Word>, bool) {
    let mut words = Vec::new();
    let (mut i, l) = (p, t.len());
    let at = |k: usize| t.get(k).copied();
    while i < l {
        while i < l
            && (t[i] == b' ' || t[i] == b'\t' || (t[i] == b'\\' && at(i + 1) == Some(b'\n')))
        {
            i += if t[i] == b'\\' { 2 } else { 1 };
        }
        if i >= l {
            break;
        }
        let c = t[i];
        if b"|;&)\n<>`#".contains(&c) {
            break;
        }
        if c.is_ascii_digit() {
            let k = i + t[i..].iter().take_while(|c| c.is_ascii_digit()).count();
            if matches!(at(k), Some(b'<' | b'>')) {
                break;
            }
        }
        let (mut v, mut quoted, start) = (Vec::new(), false, i);
        while i < l {
            let c = t[i];
            if c == b'\'' {
                let Some(e) = find_byte(t, b'\'', i + 1) else {
                    return (words, true);
                };
                v.extend_from_slice(&t[i + 1..e]);
                quoted = true;
                i = e + 1;
            } else if c == b'"' {
                quoted = true;
                i += 1;
                loop {
                    if i >= l {
                        return (words, true);
                    }
                    let d = t[i];
                    let nx = at(i + 1);
                    if d == b'"' {
                        i += 1;
                        break;
                    } else if d == b'\\' && nx.is_some_and(|x| b"\\\"$`\n".contains(&x)) {
                        if nx != Some(b'\n') {
                            v.push(t[i + 1]);
                        }
                        i += 2;
                    } else if d == b'$' && nx == Some(b'{') {
                        v.push(b'1');
                        i = find_byte(t, b'}', i).map_or(l, |e| e + 1);
                    } else if d == b'$' && nx == Some(b'(') {
                        v.push(b'1');
                        i = skip_cs(t, i);
                    } else if d == b'$' && nx.is_some_and(|x| is_w(x) || b"@#?*!-".contains(&x)) {
                        let rest = &t[i + 1..];
                        let n = if rest[0].is_ascii_alphabetic() || rest[0] == b'_' {
                            rest.iter().take_while(|c| is_w(**c)).count()
                        } else {
                            1
                        };
                        v.push(b'1');
                        i += 1 + n;
                    } else {
                        v.push(d);
                        i += 1;
                    }
                }
            } else if c == b'\\' {
                if let Some(x) = at(i + 1) {
                    v.push(x);
                }
                i += 2;
            } else if c == b'$' && at(i + 1) == Some(b'{') {
                v.push(b'1');
                i = find_byte(t, b'}', i).map_or(l, |e| e + 1);
            } else if c == b'$' && at(i + 1) == Some(b'(') {
                v.push(b'1');
                i = skip_cs(t, i);
            } else if b" \t|;&()\n<>`".contains(&c) {
                break;
            } else {
                v.push(c);
                i += 1;
            }
        }
        if i == start {
            // a bare '(' here: the Lua loops forever; stop instead
            break;
        }
        words.push(Word { v, q: quoted });
    }
    (words, false)
}

/// The words of each invocation of `word` on raw line n (joining up to 30
/// following lines while a quote is left open).
fn invocations(raw: &[&str], n: usize, word: &[u8]) -> Vec<Vec<Word>> {
    let mut out = Vec::new();
    for p in command_sites(raw[n].as_bytes(), word) {
        let mut t = raw[n].as_bytes().to_vec();
        let mut last = n;
        let (mut words, mut open) = shell_words(&t, p);
        while open && last < (n + 30).min(raw.len() - 1) {
            last += 1;
            t.push(b'\n');
            t.extend_from_slice(raw[last].as_bytes());
            (words, open) = shell_words(&t, p);
        }
        if !open {
            out.push(words);
        }
    }
    out
}

/// sed's argv: (scripts, the -i suffix if any, `-i ''` with the empty suffix
/// as the next word).
fn sed_argv(words: &[Word]) -> (Vec<Vec<u8>>, Option<Vec<u8>>, bool) {
    let (mut scripts, mut inplace, mut empty_next, mut explicit) = (Vec::new(), None, false, false);
    let mut operands: Vec<Vec<u8>> = Vec::new();
    let next = |k: usize| words.get(k + 1).map(|w| w.v.clone()).unwrap_or_default();
    let mut k = 0;
    while k < words.len() {
        let w = &words[k].v;
        if w == b"--" {
            operands.extend(words[k + 1..].iter().map(|w| w.v.clone()));
            break;
        } else if w.starts_with(b"--in-place") {
            inplace = Some(w.strip_prefix(b"--in-place=").unwrap_or(b"").to_vec());
        } else if w.starts_with(b"--expression=") {
            scripts.push(w[13..].to_vec());
            explicit = true;
        } else if w == b"--expression" {
            scripts.push(next(k));
            explicit = true;
            k += 1;
        } else if w.starts_with(b"--") {
        } else if w.len() >= 2 && w[0] == b'-' && !words[k].q {
            for j in 1..w.len() {
                let rest = &w[j + 1..];
                match w[j] {
                    b'i' => {
                        inplace = Some(rest.to_vec());
                        if rest.is_empty()
                            && words.get(k + 1).is_some_and(|n| n.v.is_empty() && n.q)
                        {
                            empty_next = true;
                        }
                        break;
                    }
                    b'e' => {
                        if rest.is_empty() {
                            scripts.push(next(k));
                            k += 1;
                        } else {
                            scripts.push(rest.to_vec());
                        }
                        explicit = true;
                        break;
                    }
                    b'f' => {
                        if rest.is_empty() {
                            k += 1;
                        }
                        explicit = true;
                        break;
                    }
                    _ => {}
                }
            }
        } else {
            operands.push(w.clone());
        }
        k += 1;
    }
    if !explicit && let Some(o) = operands.into_iter().next() {
        scripts.push(o);
    }
    (scripts, inplace, empty_next)
}

/// Does a sed script hold a '}' (or nested '}') not preceded by ';' or a
/// newline? BSD-fatal. Returns the offending fragment.
fn sed_brace_defect(s: &[u8]) -> Option<&[u8]> {
    let l = s.len();
    let at = |k: usize| s.get(k).copied();
    let (mut i, mut term) = (0usize, true);
    let nl_from = |k: usize| find_byte(s, b'\n', k).unwrap_or(l);
    // i points just past the opening delimiter
    let read_delimited = |i: &mut usize, delim: Option<u8>| {
        while *i < l {
            let c = s[*i];
            if c == b'\\' {
                *i += 2;
            } else if Some(c) == delim {
                *i += 1;
                return;
            } else {
                *i += 1;
            }
        }
    };
    let flags = |i: &mut usize| {
        while matches!(at(*i), Some(b'I' | b'M')) {
            *i += 1;
        }
    };
    let address = |i: &mut usize| -> bool {
        match at(*i) {
            Some(c) if c.is_ascii_digit() => {
                while at(*i).is_some_and(|c| c.is_ascii_digit() || c == b'~') {
                    *i += 1;
                }
            }
            Some(b'$') => *i += 1,
            Some(b'+' | b'~') => {
                *i += 1;
                while at(*i).is_some_and(|c| c.is_ascii_digit()) {
                    *i += 1;
                }
            }
            Some(b'/') => {
                *i += 1;
                read_delimited(i, Some(b'/'));
                flags(i);
            }
            Some(b'\\') if *i + 1 < l => {
                let d = at(*i + 1);
                *i += 2;
                read_delimited(i, d);
                flags(i);
            }
            _ => return false,
        }
        true
    };
    while i < l {
        let c = s[i];
        if c == b' ' || c == b'\t' {
            i += 1;
        } else if c == b';' || c == b'\n' {
            term = true;
            i += 1;
        } else if c == b'}' {
            if !term {
                return Some(&s[i.saturating_sub(12)..=i]);
            }
            term = false;
            i += 1;
        } else {
            if address(&mut i) {
                while at(i) == Some(b' ') {
                    i += 1;
                }
                if at(i) == Some(b',') {
                    i += 1;
                    while at(i) == Some(b' ') {
                        i += 1;
                    }
                    address(&mut i);
                }
            }
            while matches!(at(i), Some(b' ' | b'!')) {
                i += 1;
            }
            let Some(c) = at(i) else { break };
            match c {
                b'{' => {
                    term = true;
                    i += 1;
                }
                // an address before '}' is malformed anyway; judged above
                b'}' => {}
                b'#' => i = nl_from(i),
                b's' | b'y' => {
                    let d = at(i + 1);
                    i += 2;
                    read_delimited(&mut i, d);
                    read_delimited(&mut i, d);
                    if c == b's' {
                        while at(i).is_some_and(|c| b"gpiIeEmM".contains(&c) || c.is_ascii_digit())
                        {
                            i += 1;
                        }
                        if at(i) == Some(b'w') {
                            i = nl_from(i);
                        }
                    }
                    term = false;
                }
                b'a' | b'i' | b'c' => {
                    // text runs to the end of the line (and on, while lines end in '\')
                    let mut e = i;
                    i = loop {
                        match find_byte(s, b'\n', e + 1) {
                            Some(p) if s[p - 1] == b'\\' => e = p,
                            Some(p) => break p,
                            None => break l,
                        }
                    };
                    term = false;
                }
                b'b' | b't' | b'T' | b':' => {
                    let mut e = i + 1;
                    while e < l && s[e] != b';' && s[e] != b'\n' {
                        e += 1;
                    }
                    if s[i + 1..e].contains(&b'}') {
                        return Some(&s[i..e]);
                    }
                    i = e;
                    term = false;
                }
                b'r' | b'R' | b'w' | b'W' => {
                    i = nl_from(i);
                    term = false;
                }
                _ => {
                    i += 1;
                    term = false;
                    if matches!(c, b'q' | b'Q' | b'l' | b'L') {
                        while matches!(at(i), Some(b'0'..=b'9' | b' ')) {
                            i += 1;
                        }
                    }
                }
            }
        }
    }
    None
}

/// stat invocations on raw line n: (any GNU -c/--format/--printf, any BSD -f
/// format — a '-f' NOT followed by '-c', which is GNU's file-system mode).
fn stat_kinds(raw: &[&str], n: usize) -> (bool, bool) {
    let (mut gnu, mut bsd) = (false, false);
    for words in invocations(raw, n, b"stat") {
        for (k, w) in words.iter().enumerate() {
            let v = &w.v;
            if v.starts_with(b"--format") || v.starts_with(b"--printf") {
                gnu = true;
            } else if v.len() >= 2 && v[0] == b'-' && v[1].is_ascii_alphabetic() && !w.q {
                let f = v[1..].iter().position(|c| *c == b'f').map(|p| p + 1);
                let cpos = v[1..].iter().position(|c| *c == b'c').map(|p| p + 1);
                if let Some(c) = cpos
                    && f.is_none_or(|f| f > c)
                {
                    gnu = true;
                }
                if let Some(f) = f {
                    let nxt: &[u8] = if f + 1 < v.len() {
                        &v[f + 1..]
                    } else {
                        words.get(k + 1).map_or(b"", |w| w.v.as_slice())
                    };
                    if nxt.starts_with(b"-c") || nxt.starts_with(b"--format") {
                        gnu = true;
                    } else {
                        bsd = true;
                    }
                }
            }
        }
    }
    (gnu, bsd)
}

/// The sed/stat rules' compiled patterns.
struct X8js {
    func_head: Regex,
    func_kw: Regex,
    stat_gnu: Regex,
    marker_sedi: Regex,
    marker_brace: Regex,
    marker_statc: Regex,
}

impl X8js {
    fn new() -> X8js {
        let re = |p: &str| Regex::new(p).expect("slice-4 pattern");
        // Lua's %s, ASCII
        const S: &str = r"[ \t\n\x0B\x0C\r]";
        let marker = |name: &str| re(&format!(r"#[[:space:]]*{name}: ok \(.*[^[:space:]].*\)"));
        X8js {
            func_head: re(&format!(
                r"^({S}*)[A-Za-z_][A-Za-z0-9_:\-]*{S}*\(\){S}*\{{?{S}*$"
            )),
            func_kw: re(&format!(r"^({S}*)function{S}+[A-Za-z_][A-Za-z0-9_:\-]*")),
            stat_gnu: re(&format!(r"stat{S}.*(-[A-Za-z]*c|--format|--printf)")),
            marker_sedi: marker("sed-i"),
            marker_brace: marker("sed-brace"),
            marker_statc: marker("stat-c"),
        }
    }

    /// Lines (h, e) of the function enclosing line n; None at top level.
    fn enclosing_function(&self, raw: &[&str], n: usize) -> Option<(usize, usize)> {
        for h in (0..=n).rev() {
            let c = self
                .func_head
                .captures(raw[h])
                .or_else(|| self.func_kw.captures(raw[h]));
            if let Some(c) = c {
                let ind = c.get(1).map_or("", |m| m.as_str());
                for (e, l) in raw.iter().enumerate().skip(h + 1) {
                    if l.strip_prefix(ind).is_some_and(|r| r.starts_with('}')) {
                        if e >= n {
                            return Some((h, e));
                        }
                        break;
                    }
                }
                return None;
            }
        }
        None
    }

    /// The Lua's x8js_sites: (sed-brace, sed-i, stat-c) hits as "<n>:<line>".
    fn sites(
        &self,
        f: &str,
        raw: &[&str],
        hits: &mut std::collections::HashSet<&'static str>,
    ) -> (Vec<String>, Vec<String>, Vec<String>) {
        let fkey = f.strip_prefix("./").unwrap_or(f);
        let (mut brace, mut sedi, mut statc) = (Vec::new(), Vec::new(), Vec::new());
        let mut allowed = |rule: &str, line: &str| {
            for (k, _) in SITE_ALLOWLIST {
                let mut parts = k.splitn(3, '|');
                let (kf, kr, lit) = (parts.next(), parts.next(), parts.next());
                if kf == Some(fkey) && kr == Some(rule) && lit.is_some_and(|l| line.contains(l)) {
                    hits.insert(k);
                    return true;
                }
            }
            false
        };
        let mut cache: std::collections::HashMap<usize, (bool, bool)> = Default::default();
        let mut kinds = |n: usize| *cache.entry(n).or_insert_with(|| stat_kinds(raw, n));
        for (n, line) in raw.iter().enumerate() {
            if line.trim_start_matches(lua_space).starts_with('#') {
                continue;
            }
            if has_word(line, "sed") {
                for words in invocations(raw, n, b"sed") {
                    let (scripts, inplace, empty_next) = sed_argv(&words);
                    if inplace.is_some_and(|ip| ip.is_empty() || empty_next)
                        && !self.marker_sedi.is_match(line)
                        && !allowed("sed-i", line)
                    {
                        sedi.push(format!("{}:{line}", n + 1));
                    }
                    // several -e scripts are ONE script joined by newlines, as sed reads them
                    let sc = scripts.join(&b'\n');
                    if let Some(bad) = sc.contains(&b'}').then(|| sed_brace_defect(&sc)).flatten()
                        && !self.marker_brace.is_match(line)
                        && !allowed("sed-brace", line)
                    {
                        brace.push(format!(
                            "{}:{line}   <-- '{}'",
                            n + 1,
                            String::from_utf8_lossy(bad)
                        ));
                    }
                }
            }
            if has_word(line, "stat")
                && self.stat_gnu.is_match(line)
                && kinds(n).0
                && !self.marker_statc.is_match(line)
                && !allowed("stat-c", line)
            {
                let (lo, hi) = (n.saturating_sub(3), (n + 3).min(raw.len() - 1));
                let bsd_on = |j: usize, kinds: &mut dyn FnMut(usize) -> (bool, bool)| {
                    raw[j].contains("stat") && kinds(j).1
                };
                let mut found = (lo..=hi).any(|j| bsd_on(j, &mut kinds));
                if !found && let Some((fh, fe)) = self.enclosing_function(raw, n) {
                    found = (fh..=fe).any(|j| bsd_on(j, &mut kinds));
                }
                if !found {
                    statc.push(format!("{}:{line}", n + 1));
                }
            }
        }
        (brace, sedi, statc)
    }
}

// ── the decision ────────────────────────────────────────────────────────────

pub(crate) fn decide(root: &Path, env: &Env) -> Outcome {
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
    let g = Groups::new();
    let cs = CaseInCs::new();
    let x8 = X8js::new();
    let mut site_hits = std::collections::HashSet::new();

    let (mut unguarded, mut allowlisted_hits) = (0usize, 0usize);
    for f in &files {
        let base = f.rsplit('/').next().unwrap_or(f);
        let allowlisted = ALLOWLIST.contains(&base);
        let full = read(root, f);
        let src = full
            .as_deref()
            .filter(|s| allowlisted || trigger.is_match(s));
        let judged =
            base != "check-bash-dialect.sh" && !base.starts_with("test-check-bash-dialect");
        let mut file_bad = false;
        let mut cc_seen: Vec<usize> = Vec::new();
        if let Some(src) = src
            && judged
        {
            let guard = src.lines().take(40).any(|l| guard_re.is_match(l));
            let raw = lines_of(src);
            // the Lua's code_lines: each line cut at its first '#'
            let code: Vec<&str> = raw
                .iter()
                .map(|l| l.find('#').map_or(*l, |p| &l[..p]))
                .collect();
            let hits: Vec<String> = grep_n(&code, &main).into_iter().map(|h| h.1).collect();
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
            if g.judge(f, src, &raw, &code, &mut o.stderr) {
                file_bad = true;
            }
            cc_seen = cs.sites(&raw);
            if CaseInCs::report(f, &cc_seen, &mut o.stderr) {
                file_bad = true;
            }
        }
        // 1582-c32p: the open-$( case pass reads every file that has a `case`
        // and a `$(`, whatever the TRIGGER said, and names only lines the
        // one-line pass did not already name.
        if let Some(full) = full.as_deref()
            && judged
            && has_word(full, "case")
            && full.contains("$(")
        {
            let extra: Vec<usize> = cs
                .ml_sites(&lines_of(full))
                .into_iter()
                .filter(|n| !cc_seen.contains(n))
                .collect();
            if CaseInCs::report(f, &extra, &mut o.stderr) {
                file_bad = true;
            }
        }
        // 1553-x8js: the sed/stat rules read EVERY file, whatever the TRIGGER said.
        if let Some(full) = full.as_deref()
            && judged
            && (has_word(full, "sed") || has_word(full, "stat"))
        {
            let (xb, xi, xs) = x8.sites(f, &lines_of(full), &mut site_hits);
            for (msg, hits) in [(M_SEDBRACE, xb), (M_SEDI, xi), (M_STATC, xs)] {
                if !hits.is_empty() {
                    o.stderr.push(sub(msg, &[("f", f)]));
                    o.stderr.extend(hits.into_iter().take(3));
                    file_bad = true;
                }
            }
        }
        if file_bad {
            unguarded += 1;
        }
    }
    // 1582-c32p: images/**/*.sh are read for the case-in-$( ) rule ONLY (a
    // library a host SOURCES is parsed by /bin/bash 3.2 on a Mac).
    if !scan_dir_set {
        for f in walk(root, "images", ".sh").unwrap_or_default() {
            let Some(src) = read(root, &f) else { continue };
            if !(has_word(&src, "case") && src.contains("$(")) {
                continue;
            }
            let raw = lines_of(&src);
            let mut cc = cs.sites(&raw);
            for n in cs.ml_sites(&raw) {
                if !cc.contains(&n) {
                    cc.push(n);
                }
            }
            if CaseInCs::report(&f, &cc, &mut o.stderr) {
                unguarded += 1;
            }
        }
    }
    if !scan_dir_set {
        for (k, _) in SITE_ALLOWLIST {
            if !site_hits.contains(k) {
                o.stderr.push(sub(M_SITE_NOTE, &[("key", k)]));
            }
        }
    }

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
        let o = decide(&d, &Env::default());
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
    fn scan_refusals() {
        let d = scratch("empty");
        let env = Env {
            scan_files: Some("a b".into()),
            ..Env::default()
        };
        assert_eq!(
            decide(&d, &env).verdict,
            "blocked:bash-dialect:scan-files-multiple"
        );
        let env = Env {
            scan_dir: Some("nowhere".into()),
            ..Env::default()
        };
        let o = decide(&d, &env);
        assert_eq!(
            (o.verdict.as_str(), o.code),
            ("blocked:bash-dialect:scan-empty", 1)
        );
        let _ = std::fs::remove_dir_all(&d);
    }

    /// Slice 2: each group names its positive, honours its exemption, and
    /// prints after MAIN in the Lua's order.
    #[test]
    fn slice2_groups_name_positives_and_honour_exemptions() {
        let g = Groups::new();
        let judge = |src: &str| {
            let raw = lines_of(src);
            let code: Vec<&str> = raw
                .iter()
                .map(|l| l.find('#').map_or(*l, |p| &l[..p]))
                .collect();
            let mut err = Vec::new();
            let bad = g.judge("s/x.sh", src, &raw, &code, &mut err);
            (bad, err)
        };
        for (pos, head) in [
            ("t=$(date +%s%3N)\n", "GNU-date-ism"),
            ("n=$(du -sb d)\n", "GNU-du-ism"),
            ("sed 's/\\s//' f\n", "GNU-sed class"),
            ("read -r -N 3 x\n", "bash-4 builtin"),
            ("source <(printf X=1)\n", "SOURCED process substitution"),
            (
                "set -u\nl=()\nfor f in \"${l[@]}\"; do :; done\n",
                "EMPTY-ARRAY",
            ),
            (
                "awk -v t=\"$x\" 'BEGIN { split(t, T, \"\\n\") }'\n",
                "MULTI-LINE awk -v",
            ),
        ] {
            let (bad, err) = judge(pos);
            assert!(bad, "{pos}");
            assert!(
                err[0].contains(head) && err[0].contains("'s/x.sh'"),
                "{err:?}"
            );
        }
        assert_eq!(
            judge("t=$(date +%s%3N) # gnu-date: ok (x)\n"),
            (false, vec![])
        );
        assert_eq!(judge("du -sb d\ndu -sk d\n"), (false, vec![]));
        assert_eq!(
            judge("l=()\nfor f in \"${l[@]}\"; do :; done\n"),
            (false, vec![])
        );
        let (_, err) = judge("awk -v t=\"$x\" 'BEGIN { split(t, T, \"\\n\") }'\n");
        assert_eq!(err[1], "  s/x.sh:1:t");
    }

    /// Slice 3: the one-line pass, the open-$( pass (heredocs and quotes
    /// skipped), and the images/ pass, counted after the per-file loop.
    #[test]
    fn slice3_case_in_cs_passes() {
        let cs = CaseInCs::new();
        let one = |src: &str| cs.sites(&lines_of(src));
        let ml = |src: &str| cs.ml_sites(&lines_of(src));
        assert_eq!(one("x=$(case \"$1\" in /*) a ;; *) r ;; esac)\n"), vec![1]);
        assert!(one("x=$(case \"$1\" in (/*) a ;; (*) r ;; esac)\n").is_empty());
        assert_eq!(
            one("x=$(\n  case \"$1\" in\n    /*) a ;;\n  esac\n)\n"),
            vec![3]
        );
        assert!(one("x=$(case \"$1\" in /*) a ;; esac) # case-in-cs: ok (f)\n").is_empty());
        let open = "v=\"$(git log | while read -r a b; do\n  case \"$a\" in o | h) continue ;; esac\ndone)\"\n";
        assert!(one(open).is_empty());
        assert_eq!(ml(open), vec![2]);
        assert!(ml(&open.replace("in o | h)", "in (o | h)")).is_empty());
        // a heredoc body and a single-quoted $( never open one
        assert!(ml("cat <<EOF\nv=$(git x |\n  case a in b) ;; esac\nEOF\n").is_empty());
        assert!(ml("awk '$(x\n  case a in b) ;; esac\n'\n").is_empty());
        assert!(has_word("a case b", "case") && !has_word("cases", "case"));

        let d = scratch("images");
        std::fs::write(d.join("scripts/a.sh"), "echo ok\n").unwrap();
        std::fs::create_dir_all(d.join("images/x")).unwrap();
        std::fs::write(d.join("images/x/p.sh"), open).unwrap();
        let o = decide(&d, &Env::default());
        assert_eq!(o.verdict, "blocked:bash4-unguarded:1");
        assert!(o.stderr[1].contains("inside $( ) in 'images/x/p.sh'"));
        assert_eq!(o.stderr[2], "  images/x/p.sh:2");
        let env = Env {
            scan_dir: Some("scripts".into()),
            ..Env::default()
        };
        assert_eq!(decide(&d, &env).verdict, "ok:bash-dialect-clean");
        let _ = std::fs::remove_dir_all(&d);
    }

    /// Slice 4: sed-brace, sed-i and stat-c name their positives, honour
    /// their markers, and read shell words rather than mentions.
    #[test]
    fn slice4_sed_and_stat_rules() {
        let x = X8js::new();
        let mut hits = std::collections::HashSet::new();
        let mut run = |src: &str| x.sites("s/x.sh", &lines_of(src), &mut hits);
        let (b, _, _) = run("sed -n '/a/{p}' f\n");
        assert_eq!(b, vec!["1:sed -n '/a/{p}' f   <-- '/a/{p}'"]);
        assert!(run("sed -n '/a/{p;}' f\n").0.is_empty());
        assert!(run("sed -n '/a/{\np\n}' f\n").0.is_empty());
        assert!(
            run("sed -n '/a/{p}' f # sed-brace: ok (gnu only)\n")
                .0
                .is_empty()
        );
        assert_eq!(run("sed -n '/a/{p}' f # sed-brace: ok\n").0.len(), 1);
        assert_eq!(run("sed -i 's/a/b/' f\n").1, vec!["1:sed -i 's/a/b/' f"]);
        assert_eq!(run("sed -i '' 's/a/b/' f\n").1.len(), 1);
        assert!(
            run("sed -i.bak 's/a/b/' f\necho \"sed -i x\"\n")
                .1
                .is_empty()
        );
        assert_eq!(run("m=$(stat -c %Y f || echo '')\n").2.len(), 1);
        assert!(run("m=$(stat -c %Y f || stat -f %m f)\n").2.is_empty());
        assert!(
            run("f() {\n  stat -c %Y \"$1\"\n  :\n  :\n  :\n  :\n  stat -f %m \"$1\"\n}\n")
                .2
                .is_empty()
        );
        assert_eq!(run("t=$(stat -f -c %T d)\n").2.len(), 1);
        assert!(SITE_ALLOWLIST.iter().all(|(_, why)| !why.trim().is_empty()));
    }

    #[test]
    fn sub_replaces_dollar_and_braced_names() {
        assert_eq!(
            sub("a '$f' ${g} $h", &[("f", "x"), ("g", "y")]),
            "a 'x' y $h"
        );
    }
}
