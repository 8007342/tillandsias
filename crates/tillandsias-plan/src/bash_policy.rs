//! ORDER 1443-we89 — THE TEMPORARY BRIDGE: classify a raw Bash-tool command
//! before it runs.
//!
//! The damage of an unquoted heredoc happens in the shell before any file
//! exists to lint: on 2026-09-27 fragments lost their backticked spans to
//! `<<EOF`, and one run EXECUTED `openspec init` and `openspec update` in a
//! protected checkout. No decider can see that; only the tool boundary can. This
//! is the boundary check, for Claude Code's PreToolUse hook on the Bash tool,
//! until agents call the runtime directly (1443-8pur, 1443-r4cj) and the Bash
//! tool stops being the default door. RETIREMENT_CONDITION says when.
//!
//! LEXICAL, NOT A PARSER, over the eight measured shapes (bash cannot be trusted
//! to parse bash; 1252-r72q's tree-sitter lint is the future parser):
//!   1 unquoted heredoc whose body carries a backtick or `$(`       deny
//!   2 pipefail + a pipeline ending in `grep -q` (SIGPIPE verdict)  deny
//!   3 a check-/test- script's verdict read through `| tail -1`     deny
//!   4 credential mutation (gh auth login|refresh|token, …)         deny
//!   5 destructive classes: resets, recursive rm outside the
//!     working dir / TMPDIR / scratch, force-push to a protected ref ask (the
//!     policy floor's own classes, 1443-isrk; a forge's soft reset is allowed)
//!   6 a shell string crossing a boundary (wsl.exe … bash -c "…",
//!     bash -c "…") that carries a pipe, a backtick or `$(`         deny
//!   7 a token-shaped literal on the command line                  deny
//!   8 a whole-command-line kill (pkill -f, killall -r), directly or
//!     inside a shell string: it kills its own shell (1724-kcj4)   deny
//!   9 an agent merge: `gh pr merge` naming a licences/ head, or the
//!     merge (gh pr merge N, REST pulls/N/merge, GraphQL) whose head
//!     the hook resolves to licences/ or cannot resolve (2094-h3rq) deny
//! ANYTHING ELSE IS ALLOWED: a bridge that refuses what it does not understand
//! stops the fleet.

use crate::command_policy as cp;
use regex::Regex;
use std::path::{Path, PathBuf};

/// Printed by `--status` and pinned by the fixture.
pub const RETIREMENT_CONDITION: [&str; 3] = [
    "(a) 1443-8pur and 1443-r4cj are closed on every locus (agents call the runtime directly)",
    "(b) the audit shows zero deny and zero ask decisions from caller=pretooluse for 14 consecutive fleet days",
    "(c) the operator flips the Bash tool's default",
];

/// Closes every refusal the hook prints: it cancels the whole Bash call.
pub const NOTHING_RAN: &str = "note: nothing in this command ran, not only the part named above. If it held other commands, run them again on their own.";

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Verdict {
    Allow,
    Ask,
    Deny,
}

impl Verdict {
    pub fn as_str(self) -> &'static str {
        match self {
            Verdict::Allow => "allow",
            Verdict::Ask => "ask",
            Verdict::Deny => "deny",
        }
    }
}

#[derive(Debug, Clone)]
pub struct Classification {
    pub verdict: Verdict,
    /// The shape or class that decided; `allow` for an unmatched command.
    pub rule: String,
    /// One verdict line: refused:bash-policy:<rule> | consent:bash-policy:<class> | ok:bash-policy:allow
    pub token: String,
    pub why: Option<String>,
    pub remedy: Option<String>,
}

impl Classification {
    fn allow() -> Self {
        Classification {
            verdict: Verdict::Allow,
            rule: "allow".into(),
            token: "ok:bash-policy:allow".into(),
            why: None,
            remedy: None,
        }
    }
    fn deny(rule: &str, why: &str, remedy: &str) -> Self {
        Classification {
            verdict: Verdict::Deny,
            rule: rule.into(),
            token: format!("refused:bash-policy:{rule}"),
            why: Some(why.into()),
            remedy: Some(remedy.into()),
        }
    }
    fn ask(class: &str, why: String, remedy: String) -> Self {
        Classification {
            verdict: Verdict::Ask,
            rule: class.into(),
            token: format!("consent:bash-policy:{class}"),
            why: Some(why),
            remedy: Some(remedy),
        }
    }
}

/// Where the command runs and what counts as scratch.
#[derive(Debug, Clone)]
pub struct Context {
    pub cwd: PathBuf,
    pub host_kind: cp::HostKind,
    /// Roots under which a recursive rm needs no consent besides `cwd`:
    /// TMPDIR (or /tmp) and any TILLANDSIAS_PRETOOLUSE_SCRATCH entries.
    pub scratch: Vec<PathBuf>,
    pub protected: Vec<String>,
}

// ── lexing ──────────────────────────────────────────────────────────────────

#[derive(Debug, Default)]
struct Lexed {
    /// Pipelines; each is a list of stages; each stage is an argv.
    pipelines: Vec<Vec<Vec<String>>>,
    /// (quoted delimiter?, body) per heredoc.
    heredocs: Vec<(bool, String)>,
}

/// A small shell lexer: quotes, backslashes, `$(…)`/backticks kept inside
/// words, the operators | || && ; & and newline, and heredoc bodies.
fn lex(cmd: &str) -> Lexed {
    let chars: Vec<char> = cmd.chars().collect();
    let mut out = Lexed::default();
    let mut pipeline: Vec<Vec<String>> = Vec::new();
    let mut stage: Vec<String> = Vec::new();
    let mut word = String::new();
    let mut in_word = false;
    let mut pending: Vec<(String, bool, bool)> = Vec::new(); // (delim, quoted, strip_tabs)
    let mut expect_delim: Option<bool> = None; // Some(strip_tabs) right after << / <<-
    let mut i = 0;

    fn end_word(word: &mut String, in_word: &mut bool, stage: &mut Vec<String>) -> Option<String> {
        if *in_word {
            *in_word = false;
            let w = std::mem::take(word);
            stage.push(w.clone());
            return Some(w);
        }
        None
    }

    let flush_stage = |stage: &mut Vec<String>, pipeline: &mut Vec<Vec<String>>| {
        if !stage.is_empty() {
            pipeline.push(std::mem::take(stage));
        }
    };

    while i < chars.len() {
        let c = chars[i];
        match c {
            '\'' => {
                in_word = true;
                word.push('\'');
                i += 1;
                while i < chars.len() && chars[i] != '\'' {
                    word.push(chars[i]);
                    i += 1;
                }
                word.push('\'');
                i += 1;
            }
            '"' => {
                in_word = true;
                word.push('"');
                i += 1;
                while i < chars.len() && chars[i] != '"' {
                    if chars[i] == '\\' && i + 1 < chars.len() {
                        word.push(chars[i]);
                        i += 1;
                    }
                    word.push(chars[i]);
                    i += 1;
                }
                word.push('"');
                i += 1;
            }
            '\\' => {
                in_word = true;
                word.push('\\');
                if i + 1 < chars.len() {
                    word.push(chars[i + 1]);
                }
                i += 2;
            }
            '`' => {
                in_word = true;
                word.push('`');
                i += 1;
                while i < chars.len() && chars[i] != '`' {
                    word.push(chars[i]);
                    i += 1;
                }
                word.push('`');
                i += 1;
            }
            '$' if chars.get(i + 1) == Some(&'(') => {
                in_word = true;
                let mut depth = 0;
                while i < chars.len() {
                    let ch = chars[i];
                    word.push(ch);
                    if ch == '(' {
                        depth += 1;
                    } else if ch == ')' {
                        depth -= 1;
                        if depth == 0 {
                            i += 1;
                            break;
                        }
                    }
                    i += 1;
                }
            }
            '<' if chars.get(i + 1) == Some(&'<') && chars.get(i + 2) != Some(&'<') => {
                end_word(&mut word, &mut in_word, &mut stage);
                let strip = chars.get(i + 2) == Some(&'-');
                expect_delim = Some(strip);
                i += if strip { 3 } else { 2 };
            }
            ' ' | '\t' => {
                if let Some(w) = end_word(&mut word, &mut in_word, &mut stage)
                    && let Some(strip) = expect_delim.take()
                {
                    stage.pop();
                    let quoted = w.contains(['\'', '"', '\\']);
                    let d: String = w
                        .chars()
                        .filter(|c| !matches!(c, '\'' | '"' | '\\'))
                        .collect();
                    pending.push((d, quoted, strip));
                }
                i += 1;
            }
            '\n' => {
                if let Some(w) = end_word(&mut word, &mut in_word, &mut stage)
                    && let Some(strip) = expect_delim.take()
                {
                    stage.pop();
                    let quoted = w.contains(['\'', '"', '\\']);
                    let d: String = w
                        .chars()
                        .filter(|c| !matches!(c, '\'' | '"' | '\\'))
                        .collect();
                    pending.push((d, quoted, strip));
                }
                flush_stage(&mut stage, &mut pipeline);
                if !pipeline.is_empty() {
                    out.pipelines.push(std::mem::take(&mut pipeline));
                }
                i += 1;
                // Heredoc bodies start on the line after the operator.
                for (delim, quoted, strip) in pending.drain(..) {
                    let mut body = String::new();
                    while i < chars.len() {
                        let start = i;
                        while i < chars.len() && chars[i] != '\n' {
                            i += 1;
                        }
                        let line: String = chars[start..i].iter().collect();
                        i += 1;
                        let cmp = if strip {
                            line.trim_start_matches('\t')
                        } else {
                            line.as_str()
                        };
                        if cmp == delim {
                            break;
                        }
                        body.push_str(&line);
                        body.push('\n');
                    }
                    out.heredocs.push((quoted, body));
                }
            }
            '|' | '&' | ';' => {
                if let Some(w) = end_word(&mut word, &mut in_word, &mut stage)
                    && let Some(strip) = expect_delim.take()
                {
                    stage.pop();
                    let quoted = w.contains(['\'', '"', '\\']);
                    let d: String = w
                        .chars()
                        .filter(|c| !matches!(c, '\'' | '"' | '\\'))
                        .collect();
                    pending.push((d, quoted, strip));
                }
                let double = chars.get(i + 1) == Some(&c);
                flush_stage(&mut stage, &mut pipeline);
                if c == '|' && !double {
                    // a pipe: the next stage joins this pipeline
                } else if !pipeline.is_empty() {
                    out.pipelines.push(std::mem::take(&mut pipeline));
                }
                i += if double { 2 } else { 1 };
            }
            _ => {
                in_word = true;
                word.push(c);
                i += 1;
            }
        }
    }
    if let Some(w) = end_word(&mut word, &mut in_word, &mut stage)
        && expect_delim.is_some()
    {
        stage.pop();
        let _ = w;
    }
    flush_stage(&mut stage, &mut pipeline);
    if !pipeline.is_empty() {
        out.pipelines.push(pipeline);
    }
    out
}

/// A word with its quotes removed (for argv comparison, not for display).
fn unquote(w: &str) -> String {
    let mut out = String::new();
    let mut chars = w.chars().peekable();
    let mut in_single = false;
    let mut in_double = false;
    while let Some(c) = chars.next() {
        match c {
            '\'' if !in_double => in_single = !in_single,
            '"' if !in_single => in_double = !in_double,
            '\\' if !in_single => {
                if let Some(n) = chars.next() {
                    out.push(n);
                }
            }
            _ => out.push(c),
        }
    }
    out
}

fn argv_of(stage: &[String]) -> Vec<String> {
    stage
        .iter()
        .map(|w| unquote(w))
        // leading VAR=value assignments are not the program
        .skip_while(|w| {
            w.split_once('=')
                .map(|(k, _)| {
                    !k.is_empty() && k.chars().all(|c| c.is_ascii_alphanumeric() || c == '_')
                })
                .unwrap_or(false)
        })
        .collect()
}

// ── the shapes ───────────────────────────────────────────────────────────────

fn token_literal(cmd: &str) -> Option<String> {
    let re = Regex::new(
        r"(gh[pousr]_[A-Za-z0-9]{36,}|github_pat_[A-Za-z0-9_]{22,}|AKIA[0-9A-Z]{16}|sk-ant-[A-Za-z0-9_-]{20,}|xox[baprs]-[A-Za-z0-9-]{10,})",
    )
    .ok()?;
    re.find(cmd).map(|m| {
        let t = m.as_str();
        format!("{}…({} chars)", &t[..t.len().min(6)], t.len())
    })
}

fn sets_pipefail(cmd: &str) -> bool {
    Regex::new(r"(^|[;&|\n]|\s)set\s+(-[a-zA-Z]*o\s+pipefail|-o\s+pipefail)")
        .map(|re| re.is_match(cmd))
        .unwrap_or(false)
}

fn is_grep_quiet(argv: &[String]) -> bool {
    matches!(
        argv.first().map(|p| cp::program_name(p)).as_deref(),
        Some("grep" | "egrep" | "fgrep")
    ) && argv.iter().skip(1).any(|a| {
        a == "--quiet"
            || a == "--silent"
            || (a.starts_with('-') && !a.starts_with("--") && a[1..].contains('q'))
    })
}

fn is_tail_one(argv: &[String]) -> bool {
    if argv.first().map(|p| cp::program_name(p)).as_deref() != Some("tail") {
        return false;
    }
    let a: Vec<&str> = argv.iter().skip(1).map(String::as_str).collect();
    a.iter().enumerate().any(|(i, x)| {
        *x == "-1" || *x == "-n1" || *x == "--lines=1" || (*x == "-n" && a.get(i + 1) == Some(&"1"))
    })
}

/// The first stage's script basename, looking through `bash|sh <script>`.
fn verdict_script(argv: &[String]) -> Option<String> {
    let prog = cp::program_name(argv.first()?);
    let script = if matches!(prog.as_str(), "bash" | "sh" | "zsh" | "dash") {
        argv.iter().skip(1).find(|a| !a.starts_with('-'))?.clone()
    } else {
        argv.first()?.clone()
    };
    let base = Path::new(&script)
        .file_name()?
        .to_string_lossy()
        .to_string();
    (base.starts_with("check-") || base.starts_with("test-")).then_some(base)
}

/// A shell handed a command STRING that carries a pipe, a backtick or `$(`.
/// Returns the string's shell for the refusal. Plain strings are allowed.
fn string_crosses_boundary(stage: &[String]) -> Option<String> {
    let argv = argv_of(stage);
    let raw: Vec<&String> = stage.iter().collect();
    let shells = ["bash", "sh", "zsh", "dash", "ksh"];
    for (i, a) in argv.iter().enumerate() {
        let prog = cp::program_name(a);
        if !shells.contains(&prog.as_str()) {
            continue;
        }
        // `bash -c STR` / `bash -lc STR`: the string is the word after the flag.
        let mut j = i + 1;
        while j < argv.len() {
            let f = argv[j].as_str();
            if f.starts_with('-') && !f.starts_with("--") && f[1..].contains('c') {
                let s_raw = raw.get(j + 1 + (stage.len() - argv.len()))?;
                let s = s_raw.as_str();
                if s.contains('|') || s.contains('`') || s.contains("$(") {
                    let via = argv
                        .first()
                        .map(|p| cp::program_name(p))
                        .filter(|p| p.starts_with("wsl"))
                        .map(|p| format!("{p} … "))
                        .unwrap_or_default();
                    return Some(format!("{via}{prog} {f}"));
                }
                return None;
            }
            if !f.starts_with('-') {
                break;
            }
            j += 1;
        }
    }
    None
}

/// ORDER 1724-kcj4: a kill that matches WHOLE command lines (`pkill -f`,
/// `killall -r`) run from a shell whose own argv holds the pattern. The Bash
/// tool runs every command as `<shell> -c "<cmd>"`, so the pattern is always
/// in the caller's command line and the kill takes its own shell with it
/// (measured in the lakanoa forge: exit 144). `pgrep -f` only lists, so it is
/// the safe first step and stays allowed. Looks through the usual wrappers and,
/// to a small depth, into `bash -c "…"` strings.
fn self_matching_kill(argv: &[String], depth: u8) -> Option<String> {
    let mut i = 0;
    while i < argv.len() {
        match cp::program_name(&argv[i]).as_str() {
            "sudo" | "env" | "nohup" | "exec" | "command" => i += 1,
            "timeout" => {
                i += 1;
                while i < argv.len() && argv[i].starts_with('-') {
                    i += 1;
                }
                i += 1; // the duration
            }
            _ => break,
        }
        // env's and sudo's own options and VAR=value words are not the program
        while i < argv.len() && (argv[i].starts_with('-') || argv[i].contains('=')) {
            i += 1;
        }
    }
    let argv = argv.get(i..)?;
    let prog = cp::program_name(argv.first()?);
    let short_has =
        |a: &str, c: char| a.starts_with('-') && !a.starts_with("--") && a[1..].contains(c);
    let opts = argv.iter().skip(1).take_while(|a| a.as_str() != "--");
    match prog.as_str() {
        "pkill" => {
            let hit = opts.into_iter().any(|a| short_has(a, 'f') || a == "--full");
            return hit.then(|| "pkill -f".to_string());
        }
        "killall" => {
            let hit = opts
                .into_iter()
                .any(|a| short_has(a, 'r') || a == "--regexp");
            return hit.then(|| "killall -r".to_string());
        }
        _ => {}
    }
    if depth >= 3 || !cp::is_shell_string_call(argv) {
        return None;
    }
    let pos = argv.iter().position(|a| {
        let l = a.to_ascii_lowercase();
        l.starts_with('-') && !l.starts_with("--") && l[1..].contains('c')
    })?;
    let inner = argv.get(pos + 1)?;
    lex(inner)
        .pipelines
        .iter()
        .flatten()
        .find_map(|stage| self_matching_kill(&argv_of(stage), depth + 1))
}

/// SHAPE 9 (order 2094-h3rq, coordinator ruling 2026-11-17): an agent merging
/// a licence pull request. The human merge of a `licences/<id>` PR in the
/// GitHub web UI IS the licence approval, so no agent may perform it.
/// - `gh pr merge` whose selector names a `licences/` head: refused here, from
///   the words alone ([`agent_merge`]).
/// - every other merge — `gh pr merge <n|url|branch|nothing>`, the REST
///   `pulls/<n>/merge` endpoint (any method or flags, through `gh api` or a
///   raw HTTP client) and GraphQL `mergePullRequest` /
///   `enablePullRequestAutoMerge` — is a [`MergeTarget`] whose head the HOOK
///   resolves through `gh` ([`merge_lookup_argv`]) before allowing it
///   ([`judge_merge`]). A lookup that fails or times out REFUSES (fail
///   closed); a head starting `licences/` refuses.
fn agent_merge(argv: &[String]) -> Option<String> {
    let i = argv.iter().position(|a| cp::program_name(a) == "gh")?;
    let rest = &argv[i + 1..];
    if rest.len() >= 2
        && rest[0] == "pr"
        && rest[1] == "merge"
        && let Some(head) = rest[2..].iter().find(|a| a.contains("licences/"))
    {
        return Some(format!("gh pr merge {head}"));
    }
    None
}

/// A merge whose head the hook must resolve before it can allow it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum MergeTarget {
    /// `gh pr merge <selector>` (`""` = the current branch's PR).
    PrCli {
        selector: String,
        repo: Option<String>,
    },
    /// REST `repos/<owner>/<name>/pulls/<n>/merge` (repo `None` when the path
    /// is the `{owner}/{repo}` placeholder form or relative).
    Rest {
        repo: Option<String>,
        number: String,
    },
    /// GraphQL merge; `node_id` is the pull request's node id when the
    /// command spells it literally.
    Graphql { node_id: Option<String> },
}

impl MergeTarget {
    fn label(&self) -> String {
        match self {
            MergeTarget::PrCli { selector, .. } if selector.is_empty() => {
                "gh pr merge (current branch)".into()
            }
            MergeTarget::PrCli { selector, .. } => format!("gh pr merge {selector}"),
            MergeTarget::Rest { number, .. } => format!("the merge API for pull {number}"),
            MergeTarget::Graphql { .. } => "GraphQL mergePullRequest".into(),
        }
    }
}

/// Every merge in `cmd` the hook must resolve (see [`agent_merge`]).
pub fn merge_targets(cmd: &str) -> Vec<MergeTarget> {
    let rest_path =
        Regex::new(r"(?:repos/([^/\s]+/[^/\s]+)/)?pulls/(\d+)/merge/?(?:\?.*)?$").expect("static");
    let node = Regex::new(r#"pullRequestId\s*:\s*\\?"([A-Za-z0-9_=-]+)\\?""#).expect("static");
    let mut out = Vec::new();
    for p in &lex(cmd).pipelines {
        for stage in p {
            let argv = argv_of(stage);
            if let Some(g) = argv.iter().find(|a| {
                a.contains("mergePullRequest") || a.contains("enablePullRequestAutoMerge")
            }) {
                out.push(MergeTarget::Graphql {
                    node_id: node.captures(g).map(|c| c[1].to_string()),
                });
                continue;
            }
            if let Some(c) = argv.iter().find_map(|a| rest_path.captures(a)) {
                let repo = c
                    .get(1)
                    .map(|m| m.as_str().to_string())
                    .filter(|r| !r.contains('{'));
                out.push(MergeTarget::Rest {
                    repo,
                    number: c[2].to_string(),
                });
                continue;
            }
            let Some(i) = argv.iter().position(|a| cp::program_name(a) == "gh") else {
                continue;
            };
            let rest = &argv[i + 1..];
            if rest.len() < 2 || rest[0] != "pr" || rest[1] != "merge" {
                continue;
            }
            let mut selector = String::new();
            let mut repo = None;
            let mut j = 2;
            while j < rest.len() {
                let a = rest[j].as_str();
                match a {
                    "-R" | "--repo" => {
                        repo = rest.get(j + 1).cloned();
                        j += 2;
                        continue;
                    }
                    "-b"
                    | "--body"
                    | "-F"
                    | "--body-file"
                    | "-t"
                    | "--subject"
                    | "--match-head-commit"
                    | "-A"
                    | "--author-email" => {
                        j += 2;
                        continue;
                    }
                    _ => {}
                }
                if let Some(r) = a.strip_prefix("--repo=") {
                    repo = Some(r.to_string());
                } else if !a.starts_with('-') && selector.is_empty() {
                    selector = a.to_string();
                }
                j += 1;
            }
            if selector.contains("licences/") {
                continue; // agent_merge refuses it from the words alone
            }
            out.push(MergeTarget::PrCli { selector, repo });
        }
    }
    out
}

/// The `gh` argv whose stdout is the target's head ref name, or `None` when
/// the command does not say enough to look it up (which refuses).
pub fn merge_lookup_argv(t: &MergeTarget) -> Option<Vec<String>> {
    let s = |x: &str| x.to_string();
    match t {
        MergeTarget::PrCli { selector, repo } => {
            let mut v = vec![s("pr"), s("view")];
            if !selector.is_empty() {
                v.push(selector.clone());
            }
            if let Some(r) = repo {
                v.extend([s("-R"), r.clone()]);
            }
            v.extend([s("--json"), s("headRefName"), s("--jq"), s(".headRefName")]);
            Some(v)
        }
        MergeTarget::Rest { repo, number } => {
            let mut v = vec![s("pr"), s("view"), number.clone()];
            if let Some(r) = repo {
                v.extend([s("-R"), r.clone()]);
            }
            v.extend([s("--json"), s("headRefName"), s("--jq"), s(".headRefName")]);
            Some(v)
        }
        MergeTarget::Graphql { node_id } => {
            let id = node_id.as_ref()?;
            Some(vec![
                s("api"),
                s("graphql"),
                s("-f"),
                format!("query={{node(id:\"{id}\"){{... on PullRequest{{headRefName}}}}}}"),
                s("--jq"),
                s(".data.node.headRefName"),
            ])
        }
    }
}

/// Judge a merge from its head lookup. `Err` (failed, timed out, or no
/// lookup possible) REFUSES: fail closed. An empty head refuses too.
pub fn judge_merge(t: &MergeTarget, lookup: Result<String, String>) -> Option<Classification> {
    let what = t.label();
    match lookup {
        Err(e) => Some(Classification::deny(
            "no-agent-merge",
            &format!(
                "`{what}`: the hook could not resolve the pull request's head to rule out a licence PR ({e}); it fails closed (2094-h3rq)"
            ),
            "retry when GitHub is reachable; and never merge a licences/ PR: give the user its URL and let them press Merge in the GitHub web UI",
        )),
        Ok(out) => {
            let head = out.lines().next().unwrap_or("").trim().to_string();
            if head.is_empty() {
                return judge_merge(t, Err("empty head ref".into()));
            }
            head.starts_with("licences/").then(|| {
                Classification::deny(
                    "no-agent-merge",
                    &format!(
                        "`{what}` merges head `{head}`, a licence PR: the human merge in the GitHub web UI is the approval (2094-h3rq)"
                    ),
                    "never merge a licence PR: give the user its URL and let them press Merge in the GitHub web UI",
                )
            })
        }
    }
}

/// How long the hook waits for `gh` to resolve a pull request's head.
pub const MERGE_LOOKUP_DEADLINE: std::time::Duration = std::time::Duration::from_secs(10);

/// Run `cmd` with stdin closed and return its stdout, or an error when it cannot
/// start, exits non-zero, or is still running at `deadline` (then it is killed).
/// The deadline is kept here, not by an external `timeout`: on Windows that name
/// resolves to System32's TIMEOUT.EXE, a pause command that rejects the
/// arguments, so every lookup failed and every merge was refused (3061-kvuj).
pub fn run_bounded(
    mut cmd: std::process::Command,
    deadline: std::time::Duration,
) -> Result<String, String> {
    use std::io::Read;
    let mut child = cmd
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::piped())
        .spawn()
        .map_err(|e| e.to_string())?;
    let mut out = child.stdout.take().expect("piped stdout");
    let mut err = child.stderr.take().expect("piped stderr");
    let out_t = std::thread::spawn(move || {
        let mut b = Vec::new();
        let _ = out.read_to_end(&mut b);
        b
    });
    let err_t = std::thread::spawn(move || {
        let mut b = Vec::new();
        let _ = err.read_to_end(&mut b);
        b
    });
    let start = std::time::Instant::now();
    let status = loop {
        match child.try_wait().map_err(|e| e.to_string())? {
            Some(st) => break st,
            None if start.elapsed() >= deadline => {
                let _ = child.kill();
                let _ = child.wait();
                return Err(format!(
                    "no answer within {} s; stopped",
                    deadline.as_secs()
                ));
            }
            None => std::thread::sleep(std::time::Duration::from_millis(20)),
        }
    };
    let stdout = out_t.join().unwrap_or_default();
    let stderr = err_t.join().unwrap_or_default();
    if !status.success() {
        return Err(format!(
            "exited {} {}",
            status.code().map_or("by signal".into(), |c| c.to_string()),
            String::from_utf8_lossy(&stderr).trim()
        ));
    }
    Ok(String::from_utf8_lossy(&stdout).into_owned())
}

/// The hook's resolution: run `gh` (bounded by MERGE_LOOKUP_DEADLINE) for each merge
/// target and judge it. `gh_program` is `gh` in production.
pub fn resolve_merges(cmd: &str, gh_program: &str) -> Option<Classification> {
    for t in merge_targets(cmd) {
        let lookup = match merge_lookup_argv(&t) {
            None => Err("the command does not name the pull request literally".to_string()),
            Some(argv) => {
                let mut c = std::process::Command::new(gh_program);
                c.args(&argv);
                run_bounded(c, MERGE_LOOKUP_DEADLINE).map_err(|e| format!("gh: {e}"))
            }
        };
        if let Some(c) = judge_merge(&t, lookup) {
            return Some(c);
        }
    }
    None
}

/// Expand a leading `~` and `$VAR` / `${VAR}` / `${VAR:-default}` from the
/// environment. `None` when the word depends on something the hook cannot know
/// before the shell runs: an unset variable, `$(…)`, a backtick, or `$` followed
/// by anything else (`$1`, `$@`).
fn expand_word(w: &str) -> Option<String> {
    if w.contains('`') || w.contains("$(") {
        return None;
    }
    let env = |k: &str| std::env::var(k).ok().filter(|v| !v.is_empty());
    let mut s = w.to_string();
    if s == "~" || s.starts_with("~/") {
        s = format!("{}{}", env("HOME")?, &s[1..]);
    }
    let mut out = String::with_capacity(s.len());
    let mut rest = s.as_str();
    while let Some(i) = rest.find('$') {
        out.push_str(&rest[..i]);
        rest = &rest[i + 1..];
        if let Some(body) = rest.strip_prefix('{') {
            let end = body.find('}')?;
            let inner = &body[..end];
            let (name, default) = match inner.split_once(":-") {
                Some((n, d)) => (n, Some(d)),
                None => (inner, None),
            };
            if name.is_empty() || !name.chars().all(|c| c.is_ascii_alphanumeric() || c == '_') {
                return None;
            }
            out.push_str(&match env(name) {
                Some(v) => v,
                None => default?.to_string(),
            });
            rest = &body[end + 1..];
        } else {
            let n = rest
                .find(|c: char| !(c.is_ascii_alphanumeric() || c == '_'))
                .unwrap_or(rest.len());
            if n == 0 || rest.as_bytes()[0].is_ascii_digit() {
                return None;
            }
            out.push_str(&env(&rest[..n])?);
            rest = &rest[n..];
        }
    }
    out.push_str(rest);
    Some(out)
}

/// Does an rm's target name a scratch root itself (lexically, trailing `/` and
/// `.` segments ignored)?
fn targets_a_scratch_root(argv: &[String], ctx: &Context) -> bool {
    let norm = |p: &Path| -> PathBuf {
        let mut out = PathBuf::new();
        for c in p.components() {
            match c {
                std::path::Component::CurDir => {}
                std::path::Component::ParentDir => {
                    out.pop();
                }
                other => out.push(other.as_os_str()),
            }
        }
        out
    };
    let roots: Vec<PathBuf> = ctx.scratch.iter().map(|r| norm(r)).collect();
    argv.iter()
        .skip(1)
        .filter(|a| !a.starts_with('-'))
        .map(|a| {
            let p = Path::new(a);
            norm(&if p.is_absolute() {
                p.to_path_buf()
            } else {
                ctx.cwd.join(p)
            })
        })
        .any(|t| roots.contains(&t))
}

fn floor_on(argv: &[String], ctx: &Context, workspace: &Path) -> Option<cp::Decision> {
    let req = cp::Request {
        argv: argv.to_vec(),
        cwd: ctx.cwd.clone(),
        workspace: workspace.to_path_buf(),
        host_kind: ctx.host_kind,
        regime: "hook".into(),
        caller: "pretooluse".into(),
        env: Vec::new(),
        script: None,
    };
    cp::floor_decide(&req, &ctx.protected)
}

/// A stage's leading `NAME=value` words, unquoted: the environment the
/// command it prefixes runs under, on top of the shell's own.
fn leading_assignments(stage: &[String]) -> Vec<(String, String)> {
    stage
        .iter()
        .map(|w| unquote(w))
        .map_while(|w| {
            let (k, v) = w.split_once('=')?;
            (!k.is_empty() && k.chars().all(|c| c.is_ascii_alphanumeric() || c == '_'))
                .then(|| (k.to_string(), v.to_string()))
        })
        .collect()
}

/// Whether the consent engine's env arm pre-authorises this stage's consent
/// class: a leading assignment wins over the hook's environment, as it does
/// for the command the shell runs. Bare metal by the context AND by evidence.
fn stage_env_preauthorises(
    stage: &[String],
    class: &str,
    host_kind: cp::HostKind,
    evidence: cp::HostKind,
) -> bool {
    if host_kind != cp::HostKind::BareMetal || evidence != cp::HostKind::BareMetal {
        return false;
    }
    let inline = leading_assignments(stage);
    let var = |name: &str| {
        inline
            .iter()
            .rev()
            .find(|(k, _)| k == name)
            .map(|(_, v)| v.clone())
            .or_else(|| std::env::var(name).ok())
    };
    cp::env_preauthorises(
        class,
        var("TILLANDSIAS_DESTRUCTIVE_RESET_OK").as_deref(),
        var("TILLANDSIAS_SKILL").as_deref(),
    )
}

/// ORDER 3122-3wc6: a stage as the shell sees it: the words it passes and reads,
/// and whether its stdout goes to a file. Works on RAW words, so a quoted `>`
/// stays an argument. `cat > plan/x.md <<'E'` WRITES that path; until this, the
/// rule below took the target for a file being read and refused the write.
fn split_redirects(stage: &[String]) -> (Vec<String>, bool) {
    #[derive(PartialEq)]
    enum Next {
        Word,
        Out(bool),
        In,
        Skip,
    }
    let mut words = Vec::new();
    let mut to_file = false;
    let mut next = Next::Word;
    for raw in stage {
        let mut rest = raw.as_str();
        while !rest.is_empty() {
            let op = redirect_at(rest);
            let (before, after) = rest.split_at(op.unwrap_or(rest.len()));
            // `2>`: digits touching the operator are its descriptor.
            let is_fd = op.is_some()
                && next == Next::Word
                && !before.is_empty()
                && before.chars().all(|c| c.is_ascii_digit());
            if !before.is_empty() && !is_fd {
                let w = unquote(before);
                match next {
                    Next::Out(true) if !w.starts_with("/dev/") && !w.starts_with("/proc/") => {
                        to_file = true
                    }
                    Next::Word | Next::In => words.push(w),
                    _ => {}
                }
                next = Next::Word;
            }
            if op.is_none() {
                break;
            }
            let run = after.chars().take_while(|c| *c == '>').count();
            if run > 0 {
                next = Next::Out(!is_fd || before == "1");
                rest = &after[run..];
            } else {
                let run = after.chars().take_while(|c| *c == '<').count();
                rest = &after[run..];
                // `<<<` takes a string, `<` a file that is read.
                next = if run == 1 { Next::In } else { Next::Skip };
            }
        }
    }
    (words, to_file)
}

/// The first unquoted `>` or `<` of a raw word. A `$(…)`, a backtick span and
/// a process substitution `<(…)` are not redirects of this stage.
fn redirect_at(raw: &str) -> Option<usize> {
    let mut quote: Option<char> = None;
    let mut depth = 0usize;
    let mut chars = raw.char_indices().peekable();
    while let Some((i, c)) = chars.next() {
        match (quote, c) {
            (Some('\''), '\'') => quote = None,
            (Some('\''), _) => {}
            (_, '\\') => {
                chars.next();
            }
            (Some(q), _) if q == c => quote = None,
            (Some(_), _) => {}
            (None, '\'' | '"' | '`') => quote = Some(c),
            (None, '(') => depth += 1,
            (None, ')') => depth = depth.saturating_sub(1),
            (None, '<' | '>') if depth == 0 && !matches!(chars.peek(), Some((_, '('))) => {
                return Some(i);
            }
            _ => {}
        }
    }
    None
}

/// Classify one raw Bash-tool command.
/// ORDER 3073-2eep: in a FORGE, reading the plan, specs or docs with grep, rg
/// or cat is steered to the expert tools, which answer with citations. Returns
/// the path that matched. Never fires under a dependency tree (.lake/,
/// node_modules/, target/, vendor/, .git/), where no tool covers the files.
/// Words after a `#` are a comment, not arguments. A redirect's target is
/// written, not read, and a `cat` into a file is a write (3122-3wc6); a grep or
/// rg into a file is still a search by hand.
fn expert_tool_first(stage: &[String]) -> Option<String> {
    let (words, to_file) = split_redirects(stage);
    let argv = argv_of(&words);
    let prog = cp::program_name(argv.first()?);
    if to_file && prog == "cat" {
        return None;
    }
    if !matches!(prog.as_str(), "grep" | "egrep" | "fgrep" | "rg" | "cat") {
        return None;
    }
    const DEPS: [&str; 5] = [".lake/", "node_modules/", "target/", "vendor/", ".git/"];
    const STEERED: [&str; 4] = ["plan/", "openspec/", "cheatsheets/", "research/"];
    let mut hit = None;
    for w in argv.iter().skip(1) {
        if w.starts_with('#') {
            break;
        }
        if w.starts_with('-') {
            continue;
        }
        // Only project-relative paths: an absolute or ~ path (a skill.s SKILL.md,
        // a file outside the checkout) is nothing the expert tools index.
        if w.starts_with('/') || w.starts_with('~') || w.starts_with('$') {
            continue;
        }
        let p = w.trim_start_matches("./");
        if DEPS
            .iter()
            .any(|d| p.starts_with(d) || p.contains(&format!("/{d}")))
        {
            return None;
        }
        let dir = format!("{}/", p.trim_end_matches('/'));
        if hit.is_none()
            && (STEERED
                .iter()
                .any(|s| dir.starts_with(s) || p.contains(&format!("/{s}")))
                || p.ends_with(".md"))
        {
            hit = Some(w.clone());
        }
    }
    hit
}

/// The `# no-tool: <reason>` escape for [`expert_tool_first`]: the reason, when
/// the command's last line ends with one that is not empty.
fn no_tool_reason(cmd: &str) -> Option<String> {
    let last = cmd.trim_end().lines().last()?;
    let at = last.rfind("# no-tool:")?;
    let reason = last[at + "# no-tool:".len()..].trim();
    (!reason.is_empty()).then(|| reason.to_string())
}

pub fn classify(cmd: &str, ctx: &Context) -> Classification {
    if let Some(t) = token_literal(cmd) {
        return Classification::deny(
            "token-literal",
            &format!(
                "the command carries a token-shaped literal ({t}); it lands in the transcript, the shell history and any log that echoes the command"
            ),
            "read the secret from its channel instead (Vault, a file the operator wrote, a credential helper), never paste it into a command",
        );
    }
    let lexed = lex(cmd);

    if lexed
        .heredocs
        .iter()
        .any(|(quoted, body)| !quoted && (body.contains('`') || body.contains("$(")))
    {
        return Classification::deny(
            "unquoted-heredoc-executes-prose",
            "an unquoted heredoc EXECUTES every backtick and $( ) span in its body before the file exists (2026-09-27: backticked prose ran `openspec init` in a protected checkout)",
            "quote the delimiter (<<'EOF') so the body is literal, and fill in values afterwards (sed on a placeholder); or pass the text as a file with `tillandsias-plan run --stdin-file <path>`",
        );
    }

    let pipefail = sets_pipefail(cmd);
    for p in &lexed.pipelines {
        if p.len() < 2 {
            continue;
        }
        let last = argv_of(p.last().expect("len >= 2"));
        if pipefail && is_grep_quiet(&last) {
            return Classification::deny(
                "sigpipe-verdict-pipeline",
                "under pipefail, `grep -q` exits at its first match and the producer dies of SIGPIPE, so a MATCH can read as a failure (1252-fg9e)",
                "capture first and test the value: `out=$(producer)`, then `grep -q PAT <<<\"$out\"`; or use `tillandsias-plan run --json` and read the field",
            );
        }
        if is_tail_one(&last)
            && let Some(script) = verdict_script(&argv_of(&p[0]))
        {
            return Classification::deny(
                "verdict-through-tail",
                &format!(
                    "`{script} | tail -1` keeps the last line and drops the exit status, so a refusal that prints another line last reads as its verdict"
                ),
                "run the check directly and read its exit status and full verdict line; or `tillandsias-plan run --json -- <check>` and read the verdict field",
            );
        }
    }

    // Per stage: shell strings, then the policy floor's classes.
    let mut ask: Option<Classification> = None;
    let mut no_tool: Option<String> = None;
    for p in &lexed.pipelines {
        for stage in p {
            if let Some(how) = string_crosses_boundary(stage) {
                return Classification::deny(
                    "string-crosses-a-boundary",
                    &format!(
                        "`{how} \"…\"` hands a command STRING with a pipe, backtick or $( ) to another shell: quoting, globbing and SIGPIPE are decided by a shell nobody reads"
                    ),
                    "run the stages as separate commands, or put the pipeline in a script FILE and pass its path (`bash path/to/script.sh` is argv and allowed)",
                );
            }
            let mut argv = argv_of(stage);
            if argv.is_empty() {
                continue;
            }
            if let Some(how) = self_matching_kill(&argv, 0) {
                return Classification::deny(
                    "self-matching-kill-pattern",
                    &format!(
                        "`{how}` matches against whole command lines, and the shell running this command carries the pattern in its own argv, so it kills its own shell (exit 144, 1724-kcj4)"
                    ),
                    "find the process first, then kill it by PID, skipping your own shell: `pgrep -f PATTERN` lists candidates, `kill <pid>` ends the one you mean ($$ is your own shell)",
                );
            }
            if let Some(how) = agent_merge(&argv) {
                return Classification::deny(
                    "no-agent-merge",
                    &format!(
                        "`{how}` merges a licences/ pull request as an agent; the human merge in the GitHub web UI is the licence approval (2094-h3rq)"
                    ),
                    "never merge: give the user the PR URL and let them press Merge in the GitHub web UI",
                );
            }
            if ctx.host_kind == cp::HostKind::Forge
                && let Some(path) = expert_tool_first(stage)
            {
                // 3073-2eep: agent-facing wording approved by the operator 2026-12-24.
                match no_tool_reason(cmd) {
                    Some(reason) => no_tool = Some(reason),
                    None => {
                        return Classification::deny(
                            "expert-tool-first",
                            &format!(
                                "`{}` reads {path} by hand; the forge's expert tools answer that with citations and a freshness check",
                                cp::program_name(&argv[0])
                            ),
                            "ask instead: plan_answer or plan_query for the plan, spec_answer for openspec specs, experts_retrieve for code, docs and cheatsheets. If no tool covers this, end the command with `# no-tool: <reason>` and it runs (the reason is logged)",
                        );
                    }
                }
            }
            // A plain shell string is the bridge's business only in shape 6.
            if cp::is_shell_string_call(&argv) {
                continue;
            }
            // The hook sees the command BEFORE the shell expands it, so an rm
            // target like "$HOME" or ~/x would otherwise be judged as a literal
            // path under the working directory. Expand ~, $VAR, ${VAR} and
            // ${VAR:-default} from the environment; a target that cannot be
            // resolved statically (an unset variable, $(…)) asks.
            if cp::program_name(&argv[0]) == "rm" {
                let mut unresolved = None;
                for a in argv.iter_mut().skip(1) {
                    match expand_word(a) {
                        Some(e) => *a = e,
                        None => {
                            unresolved = Some(a.clone());
                            break;
                        }
                    }
                }
                // DENY, not ask (operator, 2026-09-28: an ask put a raw
                // `rm -rf $d` in front of the operator, who cannot judge an
                // agent's temp variable). The agent can always rewrite with a
                // literal path; only the floor's consent classes reach a human.
                if let Some(t) = unresolved {
                    return Classification::deny(
                        "unresolvable-rm-target",
                        &format!(
                            "an rm whose target `{}` cannot be resolved before the shell runs it, so what it deletes cannot be judged",
                            cp::redact(&t)
                        ),
                        "name the target as a literal path (under the working directory, $TMPDIR, /tmp or the agent scratchpad), or delete a mktemp dir with its literal path",
                    );
                }
            }
            let Some(d) = floor_on(&argv, ctx, &ctx.cwd) else {
                continue;
            };
            match d.strictness {
                cp::Strictness::Allow => {}
                cp::Strictness::Deny => {
                    let rule = if d.rule_id == "no-credential-mutation" {
                        "no-credential-mutation".to_string()
                    } else {
                        d.rule_id.clone()
                    };
                    return Classification::deny(
                        &rule,
                        d.why
                            .as_deref()
                            .unwrap_or("the policy floor refuses this command"),
                        d.remedy
                            .as_deref()
                            .unwrap_or("see `tillandsias-plan policy show`"),
                    );
                }
                cp::Strictness::Consent => {
                    // A recursive rm BENEATH TMPDIR or a scratch root needs no
                    // consent; a scratch root ITSELF always asks, even when it
                    // sits beneath another root ($TMPDIR under /tmp).
                    if d.rule_id == "workspace-destroy"
                        && !targets_a_scratch_root(&argv, ctx)
                        && ctx
                            .scratch
                            .iter()
                            .any(|root| floor_on(&argv, ctx, root).is_none())
                    {
                        continue;
                    }
                    // The smoke skills' env pre-authorisation (1462-qvxj):
                    // the same arm `policy eval` honours, read from the
                    // hook's environment and the stage's own leading
                    // assignments, on bare-metal evidence only.
                    if stage_env_preauthorises(
                        stage,
                        &d.rule_id,
                        ctx.host_kind,
                        cp::read_host_kind(&ctx.cwd).kind,
                    ) {
                        continue;
                    }
                    if ask.is_none() {
                        ask = Some(Classification::ask(
                            &d.rule_id,
                            format!(
                                "{} [consent class: {}]",
                                d.why.clone().unwrap_or_default(),
                                d.rule_id
                            ),
                            d.remedy.clone().unwrap_or_default(),
                        ));
                    }
                }
            }
        }
    }
    if let Some(a) = ask {
        return a;
    }
    match no_tool {
        // Logged under its reason, so the escape stays visible (3073-2eep).
        Some(reason) => Classification {
            rule: format!("no-tool:{reason}"),
            ..Classification::allow()
        },
        None => Classification::allow(),
    }
}

/// The context the hook runs in: cwd from the hook input, host kind from the
/// policy engine's three sources, scratch roots from TMPDIR and the env.
pub fn context_for(cwd: &Path) -> Context {
    context_from(
        cwd,
        std::env::var("TMPDIR").ok(),
        std::env::var("TILLANDSIAS_PRETOOLUSE_SCRATCH").ok(),
        darwin_user_temp_dir(),
    )
}

/// [`context_for`] with its environment passed in, so a test can name the
/// scratch roots instead of inheriting the test process's own TMPDIR.
pub fn context_from(
    cwd: &Path,
    tmpdir: Option<String>,
    extra: Option<String>,
    darwin_temp: Option<PathBuf>,
) -> Context {
    let root = crate::branch_discipline::find_root(cwd).unwrap_or_else(|| cwd.to_path_buf());
    // Scratch roots: $TMPDIR, and /tmp and /private/tmp on every platform
    // (coordinator ruling 2026-09-28, from macbookair's darwin run: TMPDIR is
    // /var/folders/…/T/ there, and an agent on a Mac must get the same answer
    // for /tmp as on Linux). Paths BENEATH a root are scratch; the roots
    // themselves still ask (the floor treats target == root as a destroy).
    let mut scratch = vec![PathBuf::from("/tmp"), PathBuf::from("/private/tmp")];
    if let Some(t) = tmpdir
        && !t.is_empty()
    {
        scratch.push(PathBuf::from(t.trim_end_matches('/')));
    }
    // ORDER 1621-bvb2. darwin's per-user temp dir is the OS's own TMPDIR, the
    // same class as /tmp (coordinator ruling 2026-10-11). An agent session can
    // run with TMPDIR elsewhere, and there, cleaning what a bare mktemp leaked
    // into /var/folders/…/T (1619-7i9r) went to the OPERATOR as a
    // workspace-destroy consent: 2 of the 3 real prompts measured 2026-10-11.
    // Beneath it is scratch; the dir itself, and /var/folders, still ask. Both
    // spellings: confstr says /var/…, a resolved path says /private/var/….
    if let Some(d) = darwin_temp {
        if let Ok(rest) = d.strip_prefix("/var") {
            scratch.push(Path::new("/private/var").join(rest));
        }
        scratch.push(d);
    }
    if let Some(extra) = extra {
        scratch.extend(
            extra
                .split(':')
                .filter(|s| !s.is_empty())
                .map(PathBuf::from),
        );
    }
    Context {
        cwd: cwd.to_path_buf(),
        host_kind: cp::read_host_kind(&root).kind,
        scratch,
        protected: cp::protected_refs(&root),
    }
}

/// `getconf DARWIN_USER_TEMP_DIR`, read with confstr(3) and no fork: the hook
/// runs on every Bash call. Trailing `/` trimmed; None off darwin or on error.
#[cfg(target_vendor = "apple")]
pub fn darwin_user_temp_dir() -> Option<PathBuf> {
    let mut buf = vec![0u8; 1024];
    // SAFETY: buf is valid for buf.len() bytes, and confstr writes at most that
    // many, NUL-terminated; a return of 0 (error) or more than the buffer
    // (truncated) is rejected before the bytes are read.
    let n = unsafe {
        libc::confstr(
            libc::_CS_DARWIN_USER_TEMP_DIR,
            buf.as_mut_ptr().cast(),
            buf.len(),
        )
    };
    if n == 0 || n > buf.len() {
        return None;
    }
    let s = std::ffi::CStr::from_bytes_until_nul(&buf)
        .ok()?
        .to_str()
        .ok()?;
    let s = s.trim_end_matches('/');
    (!s.is_empty()).then(|| PathBuf::from(s))
}

#[cfg(not(target_vendor = "apple"))]
pub fn darwin_user_temp_dir() -> Option<PathBuf> {
    None
}

/// Where the bridge's decisions go: the per-host policy AUDIT (1443-w9hf),
/// shared with every other evaluator decision, as caller=pretooluse.
pub fn log_path(workspace: &Path) -> PathBuf {
    cp::audit_log_path(workspace)
}

/// Record one bridge decision. Never the raw command (a command can carry a
/// secret no shape catches): the audit keeps its sha256 only. `ask` is
/// recorded as `consent`, the engine's word for the same thing.
pub fn log_decision(ctx: &Context, command: &str, verdict: &str, rule: &str, kill_switch: bool) {
    let decision = if verdict == "ask" { "consent" } else { verdict };
    let workspace =
        crate::branch_discipline::find_root(&ctx.cwd).unwrap_or_else(|| ctx.cwd.clone());
    cp::audit_bridge(
        &workspace,
        ctx.host_kind,
        command,
        rule,
        decision,
        kill_switch,
    );
}

/// (deny, ask, allow, kill_switch uses) for caller=pretooluse, from the audit.
pub fn status_counts(workspace: &Path) -> (usize, usize, usize, usize) {
    let text = std::fs::read_to_string(log_path(workspace)).unwrap_or_default();
    let (mut d, mut a, mut al, mut k) = (0, 0, 0, 0);
    for line in text.lines() {
        let Ok(v) = serde_json::from_str::<serde_json::Value>(line) else {
            continue;
        };
        if v.get("caller").and_then(|x| x.as_str()) != Some("pretooluse") {
            continue;
        }
        match v.get("decision").and_then(|x| x.as_str()) {
            Some("deny") => d += 1,
            Some("consent") | Some("ask") => a += 1,
            Some("allow") => al += 1,
            _ => {}
        }
        if v.get("kill_switch").and_then(|x| x.as_i64()) == Some(1) {
            k += 1;
        }
    }
    (d, a, al, k)
}

#[cfg(test)]
mod tests {
    #[cfg(windows)]
    fn shell(script: &str) -> std::process::Command {
        let mut c = std::process::Command::new("cmd");
        c.args(["/C", script]);
        c
    }
    #[cfg(not(windows))]
    fn shell(script: &str) -> std::process::Command {
        let mut c = std::process::Command::new("sh");
        c.args(["-c", script]);
        c
    }

    #[test]
    fn run_bounded_returns_stdout_without_an_external_timeout() {
        let out = super::run_bounded(shell("echo headref"), std::time::Duration::from_secs(10))
            .expect("a fast command answers");
        assert_eq!(out.trim(), "headref");
    }

    #[test]
    fn run_bounded_reports_a_non_zero_exit() {
        let e =
            super::run_bounded(shell("exit 3"), std::time::Duration::from_secs(10)).unwrap_err();
        assert!(e.starts_with("exited 3"), "{e}");
    }

    #[test]
    fn run_bounded_stops_a_command_past_its_deadline() {
        #[cfg(windows)]
        let slow = shell("ping -n 30 127.0.0.1 >NUL");
        #[cfg(not(windows))]
        let slow = shell("sleep 30");
        let t = std::time::Instant::now();
        let e = super::run_bounded(slow, std::time::Duration::from_secs(1)).unwrap_err();
        assert!(e.contains("no answer within 1 s"), "{e}");
        assert!(
            t.elapsed() < std::time::Duration::from_secs(10),
            "{:?}",
            t.elapsed()
        );
    }

    #[test]
    fn a_missing_gh_still_fails_closed() {
        let c = super::resolve_merges("gh pr merge 4", "gh-that-does-not-exist-3061")
            .expect("an unresolvable lookup must classify");
        assert_eq!(c.token, "refused:bash-policy:no-agent-merge");
    }

    use super::*;

    fn ctx() -> Context {
        Context {
            cwd: PathBuf::from("/work/proj"),
            host_kind: cp::HostKind::BareMetal,
            scratch: vec![PathBuf::from("/tmp")],
            protected: vec!["main".into(), "linux-next".into()],
        }
    }

    // ── order 3073-2eep: plan/spec/docs reads go through the expert tools ──
    fn forge() -> Context {
        Context {
            host_kind: cp::HostKind::Forge,
            ..ctx()
        }
    }

    #[test]
    fn a_forge_grep_over_the_plan_is_steered_to_the_expert_tools() {
        for cmd in [
            "grep -rn foo plan/",
            "rg 'Direction' plan/index.yaml",
            "cat openspec/specs/x/spec.md",
            "grep -n bar cheatsheets/a.md research/b.txt",
            "cat README.md",
            "git log -1 && grep -c x docs/notes.md",
        ] {
            let c = classify(cmd, &forge());
            assert_eq!(c.rule, "expert-tool-first", "{cmd}");
            assert_eq!(c.verdict, Verdict::Deny, "{cmd}");
            let r = c.remedy.unwrap_or_default();
            assert!(
                r.contains("plan_answer")
                    && r.contains("spec_answer")
                    && r.contains("experts_retrieve"),
                "{r}"
            );
            assert!(r.contains("# no-tool:"), "{r}");
        }
    }

    #[test]
    fn the_no_tool_comment_lets_it_through_and_names_its_reason() {
        let c = classify(
            "grep -rn foo plan/  # no-tool: counting lines for a report",
            &forge(),
        );
        assert_eq!(c.verdict, Verdict::Allow);
        assert_eq!(c.rule, "no-tool:counting lines for a report");
        // An empty reason is not an escape.
        assert_eq!(
            classify("grep -rn foo plan/ # no-tool:", &forge()).rule,
            "expert-tool-first"
        );
    }

    /// 3122-3wc6, both kinds. The refusal cancels the whole compound command,
    /// so a write read as a read silently skipped the commit after it.
    #[test]
    fn a_write_is_not_a_hand_read_and_a_read_still_is() {
        for cmd in [
            "cat > plan/x.md <<'E'\nbody\nE\ngit add -A && git commit -m x",
            "cat <<'E' > plan/x.md\nbody\nE\n",
            "cat >plan/x.md <<-'E'\nbody\nE\n",
            "cat <<'E'>plan/x.md\nbody\nE\n",
            "cat >> openspec/specs/x/spec.md <<'E'\nbody\nE\n",
            "cat 1> README.md <<'E'\nbody\nE\n",
            "cat > \"docs/a b.md\" <<'E'\nbody\nE\n",
            "cat part1.md part2.md > docs/whole.md",
            "cat a.txt > plan/x.md",
            "grep -n foo src/a.rs > plan/out.md",
            "rg foo src/ 2> plan/err.md",
        ] {
            assert_eq!(classify(cmd, &forge()).verdict, Verdict::Allow, "{cmd}");
        }
        for cmd in [
            "cat plan/x.md",
            "cat < plan/x.md",
            "cat <plan/index.yaml",
            "cat plan/x.md 2>/dev/null",
            "cat plan/x.md 2> /tmp/err",
            "cat plan/x.md >&2",
            "cat plan/x.md > /dev/stdout",
            "cat plan/x.md | head -5 > /tmp/y",
            "cat > /tmp/y <<'E'\nbody\nE\ncat plan/x.md",
            "grep '>' plan/x.md",
            "cat 'a>b.md'",
            "grep \\> plan/x.md",
            "grep \"a > b\" README.md",
            "grep -rn foo plan/ > /tmp/hits",
            "grep -f <(echo x) plan/x.md",
        ] {
            assert_eq!(classify(cmd, &forge()).rule, "expert-tool-first", "{cmd}");
        }
    }

    #[test]
    fn dependency_trees_other_tools_and_bare_metal_are_never_steered() {
        for cmd in [
            "grep -rn Gronwall .lake/packages/mathlib/",
            "rg foo node_modules/x/README.md",
            "grep -rn foo target/doc/x.md",
            "grep -rn foo src/",
            "sed -n 1,5p plan/index.yaml",
            "ls plan/",
            "cat ~/.claude/skills/x/SKILL.md",
            "cat /home/forge/.config-overlay/notes.md",
        ] {
            assert_eq!(classify(cmd, &forge()).verdict, Verdict::Allow, "{cmd}");
        }
        assert_eq!(
            classify("grep -rn foo plan/", &ctx()).verdict,
            Verdict::Allow
        );
    }
    #[test]
    fn heredoc_quoting_decides() {
        let bad = "cat > f <<EOF\nrun `openspec init` now\nEOF\n";
        assert_eq!(
            classify(bad, &ctx()).rule,
            "unquoted-heredoc-executes-prose"
        );
        let good = "cat > f <<'EOF'\nrun `openspec init` now\nEOF\n";
        assert_eq!(classify(good, &ctx()).verdict, Verdict::Allow);
    }

    #[test]
    fn pipelines() {
        let c = ctx();
        assert_eq!(
            classify("set -o pipefail; git log | grep -q x", &c).rule,
            "sigpipe-verdict-pipeline"
        );
        assert_eq!(classify("git log | grep -q x", &c).verdict, Verdict::Allow);
        assert_eq!(
            classify("bash scripts/check-foo.sh | tail -1", &c).rule,
            "verdict-through-tail"
        );
        assert_eq!(
            classify("printf %s \"$x\" | sort", &c).verdict,
            Verdict::Allow
        );
    }

    #[test]
    fn strings_and_floor() {
        let c = ctx();
        assert_eq!(
            classify("wsl.exe -d x -- bash -lc \"a | b\"", &c).rule,
            "string-crosses-a-boundary"
        );
        assert_eq!(
            classify("bash -c \"$(cat f)\"", &c).rule,
            "string-crosses-a-boundary"
        );
        assert_eq!(classify("bash -c \"echo hi\"", &c).verdict, Verdict::Allow);
        assert_eq!(
            classify("gh auth refresh", &c).rule,
            "no-credential-mutation"
        );
        assert_eq!(
            classify("git push --force origin linux-next", &c).verdict,
            Verdict::Ask
        );
        assert_eq!(
            classify("rm -rf /tmp/scratch-x", &c).verdict,
            Verdict::Allow
        );
        assert_eq!(classify("rm -rf /etc/x", &c).verdict, Verdict::Ask);
        assert_eq!(classify("git status", &c).verdict, Verdict::Allow);
    }

    /// ORDER 2028-j4a7. The Bash-tool hook refuses an agent-run sign-in flow, in
    /// the shapes the incident used (backgrounded, with its log redirected), and
    /// the refusal names the rule; read-only gh still runs.
    #[test]
    fn the_hook_refuses_agent_run_sign_in_flows() {
        let c = ctx();
        for cmd in [
            "tillandsias-tray --github-login > /tmp/login.log 2>&1 &",
            "nohup tillandsias --github-login &",
            "./target/release/tillandsias --codex-login",
            "tillandsias --claude-login",
            "tillandsias --cloudflare-login",
            "gh auth login --web",
            "gh auth refresh -s repo",
            "cd /x && tillandsias-tray --github-login",
            // 2063-nfag: the copilot lane's sign-in, both shapes.
            "tillandsias --copilot-login",
            "copilot login --device-code > /tmp/c.log 2>&1 &",
        ] {
            let k = classify(cmd, &c);
            assert_eq!(k.verdict, Verdict::Deny, "{cmd}");
            assert_eq!(
                k.token, "refused:bash-policy:no-credential-mutation",
                "{cmd}"
            );
            assert!(
                k.remedy
                    .as_deref()
                    .unwrap_or("")
                    .contains("OPERATOR signs in from the tray"),
                "{cmd}: {:?}",
                k.remedy
            );
        }
        for cmd in ["gh auth status", "gh pr view 999", "tillandsias --version"] {
            assert_eq!(classify(cmd, &c).verdict, Verdict::Allow, "{cmd}");
        }
    }

    /// ORDER 2094-h3rq: the human merge of a licences/ PR is the gate.
    #[test]
    fn a_licences_head_named_in_gh_pr_merge_is_refused_from_its_words() {
        let c = ctx();
        for cmd in [
            "gh pr merge licences/fish-audio-research-license --merge",
            "gh pr merge --squash licences/llama3",
            "cd /x && gh pr merge https://github.com/o/r/tree/licences/x",
        ] {
            let k = classify(cmd, &c);
            assert_eq!(k.verdict, Verdict::Deny, "{cmd}");
            assert_eq!(k.token, "refused:bash-policy:no-agent-merge", "{cmd}");
            assert!(merge_targets(cmd).is_empty(), "{cmd}");
        }
        for cmd in [
            "gh pr create --head licences/x --base main --title t --body-file b.md",
            "gh pr view 12 --json mergedBy,mergeCommit",
            "gh pr merge 12 --merge",
        ] {
            assert_eq!(classify(cmd, &c).verdict, Verdict::Allow, "{cmd}");
        }
    }

    #[test]
    fn every_other_merge_form_is_a_target_the_hook_resolves() {
        let pr = |s: &str, r: Option<&str>| MergeTarget::PrCli {
            selector: s.into(),
            repo: r.map(String::from),
        };
        let rest = |r: Option<&str>, n: &str| MergeTarget::Rest {
            repo: r.map(String::from),
            number: n.into(),
        };
        for (cmd, want) in [
            ("gh pr merge 12 --merge", pr("12", None)),
            ("gh pr merge --squash -R o/r 12", pr("12", Some("o/r"))),
            ("gh pr merge --auto", pr("", None)),
            (
                "gh api -X PUT repos/o/r/pulls/12/merge",
                rest(Some("o/r"), "12"),
            ),
            ("gh api repos/o/r/pulls/12/merge", rest(Some("o/r"), "12")),
            (
                "gh api repos/{owner}/{repo}/pulls/9/merge -f x=y",
                rest(None, "9"),
            ),
            (
                "curl -X PUT https://api.github.com/repos/o/r/pulls/3/merge",
                rest(Some("o/r"), "3"),
            ),
            (
                "gh api graphql -f query='mutation{mergePullRequest(input:{pullRequestId:\"PR_kw1\"}){clientMutationId}}'",
                MergeTarget::Graphql {
                    node_id: Some("PR_kw1".into()),
                },
            ),
            (
                "gh api graphql -F query=@merge.graphql -f x=mergePullRequest",
                MergeTarget::Graphql { node_id: None },
            ),
        ] {
            assert_eq!(merge_targets(cmd), vec![want], "{cmd}");
        }
        assert!(merge_targets("gh pr view 12").is_empty());
        assert!(merge_targets("gh api repos/o/r/pulls/12").is_empty());
    }

    #[test]
    fn a_merge_is_judged_by_its_resolved_head_and_fails_closed() {
        let t = MergeTarget::Rest {
            repo: Some("o/r".into()),
            number: "12".into(),
        };
        // Forced error branch first: the guard is reached and refuses.
        let k = judge_merge(&t, Err("timed out".into())).expect("fail closed");
        assert_eq!(k.token, "refused:bash-policy:no-agent-merge");
        assert!(k.remedy.unwrap().contains("retry when GitHub is reachable"));
        assert!(judge_merge(&t, Ok(String::new())).is_some(), "empty head");
        let k = judge_merge(&t, Ok("licences/llama3\n".into())).expect("licence head");
        assert_eq!(k.token, "refused:bash-policy:no-agent-merge");
        assert!(judge_merge(&t, Ok("release/version-bump-1\n".into())).is_none());
        // A GraphQL merge that does not spell its node id cannot be looked up.
        assert!(merge_lookup_argv(&MergeTarget::Graphql { node_id: None }).is_none());
    }

    /// ORDER 1621-bvb2, with the roots named rather than inherited: beneath the
    /// darwin per-user temp dir is scratch (both spellings), and the dir itself
    /// and /var/folders still ask. Without the root (the pre-fix context), the
    /// same rm beneath it asked: the operator prompts measured 2026-10-11.
    #[test]
    fn darwin_user_temp_dir_is_a_scratch_root() {
        let t = "/var/folders/ab/cdef/T";
        let with = context_from(Path::new("/work/proj"), None, None, Some(PathBuf::from(t)));
        let without = context_from(Path::new("/work/proj"), None, None, None);
        let rm = |p: &str| format!("rm -rf {p}");
        assert_eq!(
            classify(&rm(&format!("{t}/x.abc")), &with).verdict,
            Verdict::Allow
        );
        assert_eq!(
            classify(&rm(&format!("/private{t}/x.abc")), &with).verdict,
            Verdict::Allow
        );
        assert_eq!(classify(&rm(t), &with).verdict, Verdict::Ask);
        assert_eq!(classify(&rm("/var/folders"), &with).verdict, Verdict::Ask);
        assert_eq!(
            classify(&rm(&format!("{t}/x.abc")), &without).verdict,
            Verdict::Ask
        );
    }

    /// The real confstr answer, on darwin: the exit criterion's own form,
    /// `rm -rf "$(getconf DARWIN_USER_TEMP_DIR)/x.abc"`, allows, while the dir
    /// and /var/folders ask, in one run. getconf is asked independently.
    #[cfg(target_vendor = "apple")]
    #[test]
    fn darwin_user_temp_dir_matches_getconf() {
        let out = std::process::Command::new("getconf")
            .arg("DARWIN_USER_TEMP_DIR")
            .output()
            .expect("getconf runs on darwin");
        let g = String::from_utf8_lossy(&out.stdout)
            .trim()
            .trim_end_matches('/')
            .to_string();
        let d = darwin_user_temp_dir().expect("confstr answers on darwin");
        assert_eq!(d, PathBuf::from(&g));
        let c = context_from(Path::new("/work/proj"), None, None, Some(d));
        assert_eq!(
            classify(&format!("rm -rf {g}/x.abc"), &c).verdict,
            Verdict::Allow
        );
        assert_eq!(classify(&format!("rm -rf {g}"), &c).verdict, Verdict::Ask);
        assert_eq!(classify("rm -rf /var/folders", &c).verdict, Verdict::Ask);
    }

    #[test]
    fn inline_smoke_env_preauthorises_soft_reset_on_bare_metal_only() {
        let bm = cp::HostKind::BareMetal;
        let stage = |cmd: &str| lex(cmd).pipelines[0][0].clone();
        let ok = stage(
            "TILLANDSIAS_DESTRUCTIVE_RESET_OK=1 TILLANDSIAS_SKILL=smoke-curl-install-and-test-e2e tillandsias --reset-state",
        );
        assert!(stage_env_preauthorises(&ok, "soft-reset", bm, bm));
        assert!(!stage_env_preauthorises(&ok, "hard-reset", bm, bm));
        assert!(!stage_env_preauthorises(
            &ok,
            "soft-reset",
            cp::HostKind::Forge,
            bm
        ));
        assert!(!stage_env_preauthorises(
            &ok,
            "soft-reset",
            bm,
            cp::HostKind::Forge
        ));
        let foreign = stage(
            "TILLANDSIAS_DESTRUCTIVE_RESET_OK=1 TILLANDSIAS_SKILL=some-other-skill tillandsias --reset-state",
        );
        assert!(!stage_env_preauthorises(&foreign, "soft-reset", bm, bm));
        let opt_out = stage(
            "TILLANDSIAS_DESTRUCTIVE_RESET_OK=0 TILLANDSIAS_SKILL=smoke-curl-install-and-test-e2e tillandsias --reset-state",
        );
        assert!(!stage_env_preauthorises(&opt_out, "soft-reset", bm, bm));
    }

    /// ORDER 1724-kcj4: a whole-command-line kill run from a shell that holds
    /// the pattern kills that shell (lakanoa, exit 144), directly or inside a
    /// `bash -c` string or a wrapper. Listing with pgrep, killing by name and
    /// killing by PID stay allowed, and so does text that only MENTIONS it.
    #[test]
    fn self_matching_kill_is_refused_and_pgrep_is_not() {
        let c = ctx();
        for cmd in [
            "pkill -f vite",
            "pkill -9f 'node server'",
            "pkill --full vite",
            "killall -r 'vi.*'",
            "killall --regexp vite",
            "bash -c \"pkill -f vite\"",
            "bash -lc 'sleep 1; pkill -f vite'",
            "sh -c \"bash -c 'pkill -f vite'\"",
            "sudo pkill -f vite",
            "timeout 5 pkill -f vite",
            "env FOO=1 pkill -f vite",
            "cd /tmp && pkill -f vite",
        ] {
            let got = classify(cmd, &c);
            assert_eq!(got.verdict, Verdict::Deny, "{cmd}");
            assert_eq!(got.rule, "self-matching-kill-pattern", "{cmd}");
            assert!(got.remedy.unwrap().contains("pgrep -f"), "{cmd}");
        }
        for cmd in [
            "pgrep -f vite",
            "pgrep -af 'node server'",
            "pkill vite",
            "pkill -x vite",
            "killall vite",
            "kill 4242",
            "bash -c \"pgrep -f vite\"",
            "grep -n 'pkill -f' notes.md",
            "echo pkill -f vite",
        ] {
            assert_eq!(classify(cmd, &c).verdict, Verdict::Allow, "{cmd}");
        }
    }
}
