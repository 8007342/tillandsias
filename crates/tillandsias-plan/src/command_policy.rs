// @trace order:1443-isrk, spec:command-policies
//
// ORDER 1443-isrk — the COMMAND POLICY EVALUATOR: allow | deny | consent for one
// argv request, from a BUILT-IN floor plus a per-project seed that can only
// tighten it.
//
// Spec: openspec/changes/lua-command-runtime-and-policies/specs/command-policies/spec.md,
// re-scoped by the operator rulings of 2026-09-27 (plan fragment 1446-xqi6):
// the old `substrate-reset` class is split into `soft-reset` (pre-authorised in
// a forge) and `hard-reset` (never grantable in a forge), and `rm -rf` outside
// the workspace is `workspace-destroy`.
//
// THE FLOOR IS COMPILED IN. A seed (`.tillandsias/command-policies.yaml`) may
// add rules and may make a floor answer STRICTER; it may never make one looser.
// Two mechanisms hold that, deliberately redundant:
//   1. at EVALUATION the answer is the strictest of the floor's and every
//      matching seed rule's, so a looser seed rule cannot win even if it loads;
//   2. at LOAD a seed rule that would loosen a floor answer is REFUSED, loudly,
//      and the whole seed is dropped (`refused:policy-seed:cannot-loosen:<id>`),
//      so an attempt to loosen is visible instead of silently ineffective, and
//      the engine never answers from a PARTIAL seed.
//
// NO PROCESS SPAWNS, and the decision depends only on the request, the seed and
// the host-kind evidence, so the same argv gives the same answer on every host
// that shares those.
//
// Landed since this slice: the audit log and `policy audit` (1443-w9hf), and
// consent TOKENS with the smoke-skill env authorisation (1443-9f5w, the consent
// section below). STILL OUT, by name, so nobody reads a green as more: the
// fixture-regime filesystem scope and the measured default flip.
// `deny_after_quiet_days` is PARSED and validated here, but the
// default never flips in this slice: the flip reads the audit (1443-w9hf) and
// the operator confirms N before it flips anywhere.

use serde_yaml::Value;
use std::path::{Component, Path, PathBuf};

pub const SEED_RELATIVE_PATH: &str = ".tillandsias/command-policies.yaml";

/// Exit status of `policy eval` per decision.
pub const EXIT_ALLOW: i32 = 0;
pub const EXIT_DENY: i32 = 1;
pub const EXIT_CONSENT: i32 = 4;

// ── request ──────────────────────────────────────────────────────────────────

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum HostKind {
    BareMetal,
    Forge,
    Ci,
}

impl HostKind {
    pub fn parse(s: &str) -> Option<HostKind> {
        match s {
            "bare-metal" => Some(HostKind::BareMetal),
            "forge" => Some(HostKind::Forge),
            "ci" => Some(HostKind::Ci),
            _ => None,
        }
    }
    pub fn as_str(self) -> &'static str {
        match self {
            HostKind::BareMetal => "bare-metal",
            HostKind::Forge => "forge",
            HostKind::Ci => "ci",
        }
    }
    pub const ALL: [HostKind; 3] = [HostKind::BareMetal, HostKind::Forge, HostKind::Ci];
}

pub const REGIMES: [&str; 5] = ["interactive", "gate", "fixture", "hook", "relay"];

/// Where the host kind came from, and whether the sources agreed.
#[derive(Debug, Clone)]
pub struct HostKindReading {
    pub kind: HostKind,
    /// `flag`, `evidence` or `env`/`default` — what decided it.
    pub source: &'static str,
    /// Set when the sources disagree. A self-declared host kind is not a
    /// security fact (cheatsheets/concurrent-git/git-mirror-architecture-audit.md),
    /// so the disagreement is reported rather than resolved silently.
    pub disagreement: Option<String>,
}

/// The forge marker, baked into the forge image by `images/default/Containerfile`
/// (order 2354-5biy, operator ruling 2026-11-27, "B decides"): root-owned, mode
/// 0444, content `kind=forge`. A forge agent runs unprivileged and can neither
/// write it nor create it; a bare-metal user cannot create it without root.
pub const FORGE_MARKER_PATH: &str = "/etc/tillandsias/forge";

/// The launch record the launcher bind-mounts read-only ("A carries the
/// details"): `key=value` lines naming `kind`, `image`, `version`, `project`
/// and `launch_id`. It describes a forge; it never declares one.
pub const FORGE_RECORD_PATH: &str = "/run/tillandsias/forge-launch";

/// What [`FORGE_MARKER_PATH`] looked like on this host.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum MarkerState {
    /// No file at the path.
    Absent,
    /// A regular file, owned by uid 0, writable by nobody, saying `kind=forge`.
    Valid,
    /// Something is there but it is not the marker: a symlink, a file an
    /// unprivileged user owns or could write, or the wrong content. Never
    /// forge evidence; reported.
    Untrusted(&'static str),
}

/// Inspect the marker at `path` without following a symlink.
pub fn marker_state(path: &Path) -> MarkerState {
    let Ok(meta) = std::fs::symlink_metadata(path) else {
        return MarkerState::Absent;
    };
    if !meta.file_type().is_file() {
        return MarkerState::Untrusted("not-a-regular-file");
    }
    #[cfg(not(unix))]
    {
        // No forge is a native Windows process (SafeRoots::forge is a Linux
        // container layout), so nothing on this platform is forge evidence.
        let _ = meta;
        MarkerState::Untrusted("not-a-linux-container")
    }
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        if meta.uid() != 0 {
            return MarkerState::Untrusted("not-root-owned");
        }
        if meta.mode() & 0o222 != 0 {
            return MarkerState::Untrusted("writable");
        }
        match std::fs::read_to_string(path) {
            Ok(s) if record_field(&s, "kind") == Some("forge") => MarkerState::Valid,
            _ => MarkerState::Untrusted("content"),
        }
    }
}

/// The value of `key` in a `key=value` record (`/run/.containerenv`, the
/// forge marker, the launch record), quotes trimmed.
pub fn record_field<'a>(record: &'a str, key: &str) -> Option<&'a str> {
    record.lines().find_map(|l| {
        l.trim()
            .strip_prefix(key)
            .and_then(|r| r.strip_prefix('='))
            .map(|v| v.trim().trim_matches('"'))
            .filter(|v| !v.is_empty())
    })
}

/// Derive the host kind from evidence (order 2354-5biy, operator ruling
/// 2026-11-27).
///
/// **The marker decides.** [`FORGE_MARKER_PATH`], valid per [`marker_state`],
/// means `forge`, however the container started: the launcher, `podman exec`
/// or `queue.submit`. Nothing else makes a forge: not `TILLANDSIAS_HOST_KIND`,
/// not `/run/.containerenv` naming the forge image, not the launch record. A
/// forge is where `soft-reset` is pre-authorised, so anything that could claim
/// one would be a way round the consent.
///
/// **The record carries details.** When [`FORGE_RECORD_PATH`] is present with
/// the marker, its `kind` and `image` must agree with the marker and the
/// container record; a disagreement is reported. A record WITHOUT the marker is
/// not forge evidence: it is reported and the host stays as it otherwise reads.
///
/// `root` is accepted for the callers' convenience and deliberately NOT
/// consulted: evidence never comes from a file in the workspace (1467-c8qg).
pub fn read_host_kind(_root: &Path) -> HostKindReading {
    let env = std::env::var("TILLANDSIAS_HOST_KIND").ok();
    let containerenv = std::fs::read_to_string("/run/.containerenv").ok();
    let record = std::fs::read_to_string(FORGE_RECORD_PATH).ok();
    read_host_kind_from(
        env.as_deref(),
        containerenv.as_deref(),
        marker_state(Path::new(FORGE_MARKER_PATH)),
        record.as_deref(),
    )
}

/// The `image="…"` value of a `/run/.containerenv` record.
pub fn containerenv_image(record: &str) -> Option<&str> {
    record_field(record, "image")
}

/// Whether an image reference is the Tillandsias forge image
/// (`[registry/…/]tillandsias-forge[:tag][@digest]`), and nothing else:
/// `tillandsias-forge-base` is a build stage, never a running forge.
pub fn is_forge_image(image: &str) -> bool {
    let no_digest = image.split('@').next().unwrap_or("");
    let last = no_digest.rsplit('/').next().unwrap_or("");
    last.split(':').next() == Some("tillandsias-forge")
}

/// Pure half of [`read_host_kind`], so the rule is testable without a
/// container. `containerenv` and `record` are file contents, `None` when absent.
pub fn read_host_kind_from(
    env: Option<&str>,
    containerenv: Option<&str>,
    marker: MarkerState,
    record: Option<&str>,
) -> HostKindReading {
    let (kind, source, notes) = host_kind_parts(env, containerenv, marker, record);
    HostKindReading {
        kind,
        source,
        disagreement: join_notes(notes),
    }
}

/// The decision and its notes, kept as a list: a note may itself contain
/// "; ", so the joined `disagreement` cannot be split back (2444-vn38).
fn host_kind_parts(
    env: Option<&str>,
    containerenv: Option<&str>,
    marker: MarkerState,
    record: Option<&str>,
) -> (HostKind, &'static str, Vec<String>) {
    let env_kind = env.and_then(HostKind::parse);
    let image = containerenv.and_then(containerenv_image);
    let mut notes: Vec<String> = Vec::new();
    if let MarkerState::Untrusted(why) = marker {
        notes.push(format!(
            "{FORGE_MARKER_PATH} is present but untrusted ({why}); it is not forge evidence"
        ));
    }
    if marker == MarkerState::Valid {
        match (env, env_kind) {
            (Some(e), Some(k)) if k != HostKind::Forge => notes.push(format!(
                "TILLANDSIAS_HOST_KIND={e} but the forge marker is present"
            )),
            (Some(e), None) => notes.push(format!(
                "TILLANDSIAS_HOST_KIND={e} is not a host kind; the forge marker is present"
            )),
            _ => {}
        }
        if let Some(rec) = record {
            let rk = record_field(rec, "kind");
            if rk != Some("forge") {
                notes.push(format!(
                    "{FORGE_RECORD_PATH} says kind={} but the forge marker is present",
                    rk.unwrap_or("none")
                ));
            }
            if let (Some(ri), Some(ci)) = (record_field(rec, "image"), image)
                && ri != ci
            {
                notes.push(format!(
                    "{FORGE_RECORD_PATH} names image {ri} but /run/.containerenv names {ci}"
                ));
            }
        }
        return (HostKind::Forge, "marker", notes);
    }
    if record.is_some() {
        notes.push(format!(
            "{FORGE_RECORD_PATH} is present without the forge marker; a launch record is not \
             forge evidence"
        ));
    }
    if image.is_some_and(is_forge_image) {
        notes.push(format!(
            "/run/.containerenv names the forge image {} but the forge marker is absent; the \
             image name alone is not forge evidence",
            image.unwrap_or_default()
        ));
    }
    let fallback = if containerenv.is_some() {
        "container-other"
    } else {
        "default"
    };
    let (kind, source) = match (env, env_kind) {
        (Some(e), Some(HostKind::Forge)) => {
            notes.push(format!(
                "TILLANDSIAS_HOST_KIND={e} but the forge marker is absent; a forge is not \
                 self-declared"
            ));
            (HostKind::BareMetal, fallback)
        }
        (Some(_), Some(k)) => (k, "env"),
        (Some(e), None) => {
            notes.push(format!("TILLANDSIAS_HOST_KIND={e} is not a host kind"));
            (HostKind::BareMetal, fallback)
        }
        (None, _) => (HostKind::BareMetal, fallback),
    };
    (kind, source, notes)
}

/// ORDER 2444-vn38 — the `policy host-kind` report: what [`read_host_kind`]
/// decided and the evidence it read, one `key=value` line each, then one
/// `note=` line per ignored or disagreeing piece of evidence, then the verdict
/// `ok:policy-host-kind:<kind>:<source>`. Pure, so the lines are testable
/// without a container; the inputs are the same as [`read_host_kind_from`].
/// It reads; it never writes a file or an audit line, and it takes no
/// override: the point is to show what the policy engine itself will use.
pub fn host_kind_report(
    env: Option<&str>,
    containerenv: Option<&str>,
    marker: MarkerState,
    record: Option<&str>,
) -> Vec<String> {
    let (kind, source, notes) = host_kind_parts(env, containerenv, marker, record);
    let mut out = vec![
        format!("kind={}", kind.as_str()),
        format!("source={source}"),
        format!(
            "marker={}",
            match marker {
                MarkerState::Valid => "valid".to_string(),
                MarkerState::Absent => "absent".to_string(),
                MarkerState::Untrusted(why) => format!("untrusted:{why}"),
            }
        ),
        format!("marker_path={FORGE_MARKER_PATH}"),
    ];
    match record {
        None => out.push("record=absent".to_string()),
        Some(rec) => {
            out.push("record=present".to_string());
            for key in ["kind", "image", "version"] {
                out.push(format!(
                    "record_{key}={}",
                    record_field(rec, key).unwrap_or("none")
                ));
            }
        }
    }
    out.push(format!("record_path={FORGE_RECORD_PATH}"));
    out.push(format!(
        "containerenv_image={}",
        match containerenv {
            None => "absent",
            Some(c) => containerenv_image(c).unwrap_or("none"),
        }
    ));
    out.push(format!("env_host_kind={}", env.unwrap_or("unset")));
    out.extend(notes.iter().map(|n| format!("note={n}")));
    out.push(format!("ok:policy-host-kind:{}:{source}", kind.as_str()));
    out
}

/// [`host_kind_report`] over this host's real evidence, read exactly as
/// [`read_host_kind`] reads it.
pub fn host_kind_report_here() -> Vec<String> {
    let env = std::env::var("TILLANDSIAS_HOST_KIND").ok();
    let containerenv = std::fs::read_to_string("/run/.containerenv").ok();
    let record = std::fs::read_to_string(FORGE_RECORD_PATH).ok();
    host_kind_report(
        env.as_deref(),
        containerenv.as_deref(),
        marker_state(Path::new(FORGE_MARKER_PATH)),
        record.as_deref(),
    )
}

fn join_notes(notes: Vec<String>) -> Option<String> {
    (!notes.is_empty()).then(|| notes.join("; "))
}

#[derive(Debug, Clone)]
pub struct Request {
    pub argv: Vec<String>,
    pub cwd: PathBuf,
    /// The workspace a destroy is measured against (the repository root).
    pub workspace: PathBuf,
    pub host_kind: HostKind,
    pub regime: String,
    pub caller: String,
    /// What the child's environment adds to the base set (proc.run `env`, the
    /// run verb's --env). The fixture rules read GIT_DIR/GIT_COMMON_DIR here.
    pub env: Vec<(String, String)>,
    /// The repository-relative path of the `script run` script making the
    /// request, set by the Lua door from the runner's own argv (never by
    /// script code); `None` for every other door. Read only by
    /// [`standing_consent`].
    pub script: Option<String>,
}

// ── decision ────────────────────────────────────────────────────────────────

#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub enum Strictness {
    Allow = 0,
    Consent = 1,
    Deny = 2,
}

impl Strictness {
    pub fn parse(s: &str) -> Option<Strictness> {
        match s {
            "allow" => Some(Strictness::Allow),
            "consent" => Some(Strictness::Consent),
            "deny" => Some(Strictness::Deny),
            _ => None,
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Decision {
    pub strictness: Strictness,
    /// The rule or class that decided; `default` for an unmatched request.
    pub rule_id: String,
    /// The stdout verdict line.
    pub token: String,
    pub why: Option<String>,
    pub remedy: Option<String>,
}

impl Decision {
    pub fn exit_code(&self) -> i32 {
        match self.strictness {
            Strictness::Allow => EXIT_ALLOW,
            Strictness::Deny => EXIT_DENY,
            Strictness::Consent => EXIT_CONSENT,
        }
    }

    fn allow(rule_id: &str, token: String) -> Decision {
        Decision {
            strictness: Strictness::Allow,
            rule_id: rule_id.to_string(),
            token,
            why: None,
            remedy: None,
        }
    }

    fn deny(rule_id: &str, token: String, why: &str, remedy: String) -> Decision {
        Decision {
            strictness: Strictness::Deny,
            rule_id: rule_id.to_string(),
            token,
            why: Some(why.to_string()),
            remedy: Some(remedy),
        }
    }

    fn consent(rule_id: &str, why: &str, remedy: String) -> Decision {
        Decision {
            strictness: Strictness::Consent,
            rule_id: rule_id.to_string(),
            token: format!("consent:policy:{rule_id}"),
            why: Some(why.to_string()),
            remedy: Some(remedy),
        }
    }
}

// ── argv helpers ─────────────────────────────────────────────────────────────

/// Program basename, lowercased, `.exe` stripped: `C:\x\GH.EXE` -> `gh`.
pub fn program_name(argv0: &str) -> String {
    let base = argv0.rsplit(['/', '\\']).next().unwrap_or(argv0);
    let lower = base.to_ascii_lowercase();
    lower.strip_suffix(".exe").unwrap_or(&lower).to_string()
}

/// The positional words after the program, skipping options and the values of
/// the options that take one (`git -C dir credential approve` -> `credential`,
/// `approve`). `--opt=value` carries its value inside the one argument.
fn positional_words<'a>(args: &'a [String], value_flags: &[&str]) -> Vec<&'a str> {
    let mut out = Vec::new();
    let mut i = 0;
    while i < args.len() {
        let a = args[i].as_str();
        if a == "--" {
            out.extend(args[i + 1..].iter().map(String::as_str));
            break;
        }
        if a.starts_with('-') && a.len() > 1 {
            if value_flags.contains(&a) {
                i += 2;
            } else {
                i += 1;
            }
            continue;
        }
        out.push(a);
        i += 1;
    }
    out
}

const GIT_VALUE_FLAGS: &[&str] = &["-C", "-c", "--git-dir", "--work-tree", "--namespace"];
const GH_VALUE_FLAGS: &[&str] = &["-R", "--repo", "--hostname", "-h"];
const PODMAN_VALUE_FLAGS: &[&str] = &[
    "--root",
    "--runroot",
    "--url",
    "--connection",
    "-c",
    "--log-level",
    "--storage-driver",
    "--cgroup-manager",
    "--identity",
];

/// Shells that turn one string argument into a command line. Handing them a
/// string reintroduces quoting, globbing and pipes, which is what argv-only
/// execution exists to delete (1252-fg9e). Moved here from lua_predicate.rs
/// (1443-isrk): the rule lives in the policy, and proc.run asks the policy.
pub const SHELL_PROGRAMS: &[&str] = &[
    "sh",
    "bash",
    "dash",
    "zsh",
    "ksh",
    "fish",
    "cmd",
    "powershell",
    "pwsh",
];

pub fn is_shell_string_call(argv: &[String]) -> bool {
    let Some(prog) = argv.first() else {
        return false;
    };
    if !SHELL_PROGRAMS.contains(&program_name(prog).as_str()) {
        return false;
    }
    argv.iter().skip(1).any(|a| {
        let a = a.to_ascii_lowercase();
        a == "-c"
            || a == "-lc"
            || a == "-ic"
            || a == "/c"
            || a == "/k"
            || a == "-command"
            || a == "-encodedcommand"
    })
}

/// Replace token-shaped literals with `<redacted:token>` before any argv text
/// reaches a refusal line (spec: every decision is audited with secrets
/// redacted; the refusal text obeys the same rule).
pub fn redact(s: &str) -> String {
    // ORDER 1443-w9hf: a PEM block (`-----BEGIN … PRIVATE KEY-----`) is
    // redacted from its header to the end of the text: a key's body spans
    // lines and has no single-token shape to stop at.
    if let Some(i) = s.find("-----BEGIN") {
        return format!("{}<redacted:pem>", redact(&s[..i]));
    }
    // AWS-style access key ids: AKIA/ASIA + 16 upper-case alphanumerics.
    let aws_redacted = {
        let mut out = String::with_capacity(s.len());
        let b = s.as_bytes();
        let mut i = 0;
        while i < b.len() {
            let is_key = (s[i..].starts_with("AKIA") || s[i..].starts_with("ASIA"))
                && b.len() >= i + 20
                && b[i + 4..i + 20]
                    .iter()
                    .all(|c| c.is_ascii_uppercase() || c.is_ascii_digit());
            if is_key {
                out.push_str("<redacted:token>");
                i += 20;
                continue;
            }
            let ch = s[i..].chars().next().unwrap();
            out.push(ch);
            i += ch.len_utf8();
        }
        out
    };
    let s: &str = &aws_redacted;
    const PREFIXES: &[&str] = &[
        "github_pat_",
        "ghp_",
        "gho_",
        "ghu_",
        "ghs_",
        "ghr_",
        "sk-ant-",
        "hvs.",
    ];
    let mut out = String::with_capacity(s.len());
    let mut rest = s;
    'outer: while !rest.is_empty() {
        for p in PREFIXES {
            if let Some(tail) = rest.strip_prefix(p) {
                let n = tail
                    .find(|c: char| {
                        !(c.is_ascii_alphanumeric() || c == '_' || c == '-' || c == '.')
                    })
                    .unwrap_or(tail.len());
                if n >= 8 {
                    out.push_str("<redacted:token>");
                    rest = &tail[n..];
                    continue 'outer;
                }
            }
        }
        let ch = rest.chars().next().unwrap();
        out.push(ch);
        rest = &rest[ch.len_utf8()..];
    }
    out
}

fn shown(argv: &[String]) -> String {
    redact(
        &argv
            .iter()
            .map(|a| {
                if a.is_empty() || a.contains([' ', '\t', '"', '\'']) {
                    format!("{a:?}")
                } else {
                    a.clone()
                }
            })
            .collect::<Vec<_>>()
            .join(" "),
    )
}

// ── the floor ────────────────────────────────────────────────────────────────

/// Every floor rule id, in evaluation order. A seed rule naming one of these as
/// its `id` is a statement about that floor rule and is held to the same
/// cannot-loosen check.
pub const FLOOR_RULES: [&str; 7] = [
    "no-shell-strings",
    "no-credential-mutation",
    "no-self-consent",
    "hard-reset",
    "soft-reset",
    "workspace-destroy",
    "force-push",
];

const CONSENT_GRANT: &str = "the operator runs it themselves, or grants this one run with \
    `tillandsias-plan policy consent grant <class> -- <this exact argv>` in their own terminal \
    on the host (never in a forge)";

/// The class of reset an argv is, if any. `--reset-guest` is SOFT on the Linux
/// launcher (`tillandsias`) and HARD on a guest regime (the Windows/macOS tray,
/// which owns a VM): the same flag, two blast radii (operator ruling 3,
/// 2026-09-27, host-state-lifecycle).
fn reset_class(req: &Request) -> Option<&'static str> {
    let prog = program_name(&req.argv[0]);
    let args = &req.argv[1..];
    let has = |f: &str| args.iter().any(|a| a == f);
    match prog.as_str() {
        "tillandsias" => {
            if has("--reset-state") || has("--reset-guest") {
                return Some("soft-reset");
            }
        }
        "tillandsias-tray" => {
            if has("--reset-guest") {
                return Some("hard-reset");
            }
            if has("--reset-state") {
                return Some("soft-reset");
            }
        }
        "podman" => {
            let w = positional_words(args, PODMAN_VALUE_FLAGS);
            if w.len() >= 2 && w[0] == "system" && w[1] == "reset" {
                return Some("soft-reset");
            }
        }
        "wsl" if has("--unregister") => {
            return Some("hard-reset");
        }
        _ => {}
    }
    None
}

/// The operator's STANDING consents to a floor class: each one names exactly
/// one script, one argv and one environment, and nothing else matches it.
///
/// ORDER 2469-qigv (operator, 2026-11-29: "You can have a standing consent for
/// that one test"). test-reset-flags-are-accepted runs `tillandsias
/// --reset-guest` under TILLANDSIAS_DESTRUCTIVE_RESET_OK=0, the path that
/// refuses and destroys nothing, to prove the flag passes the allow-list. Scope
/// is that fixture only: no general soft-reset exemption, and any other argv,
/// env or script still asks.
struct StandingConsent {
    script: &'static str,
    class: &'static str,
    /// argv after argv[0], whose basename must be `tillandsias`
    args: &'static [&'static str],
    env: (&'static str, &'static str),
}

const STANDING_CONSENTS: [StandingConsent; 1] = [StandingConsent {
    script: "scripts/lua/test-reset-flags-are-accepted.lua",
    class: "soft-reset",
    args: &["--reset-guest"],
    env: ("TILLANDSIAS_DESTRUCTIVE_RESET_OK", "0"),
}];

/// The value the CHILD sees for `key`: the LAST occurrence in `req.env`, since
/// a later entry overrides an earlier one when the command is built. Matching
/// any occurrence would let `[OK=0, OK=1]` pass on the 0 and run a real reset.
fn effective_env<'a>(req: &'a Request, key: &str) -> Option<&'a str> {
    req.env
        .iter()
        .rev()
        .find(|(k, _)| k == key)
        .map(|(_, v)| v.as_str())
}

/// argv[0], canonicalised (relative to the request's cwd), is the checkout's
/// own `target/{debug,release}/tillandsias` or the installed launcher
/// `$HOME/.local/bin/tillandsias`, also canonicalised. A basename check
/// admitted any planted `x/tillandsias` (coordinator review of #1765).
fn is_trusted_launcher(req: &Request) -> bool {
    let p = Path::new(&req.argv[0]);
    let p = if p.is_absolute() {
        p.to_path_buf()
    } else {
        req.cwd.join(p)
    };
    let Ok(bin) = p.canonicalize() else {
        return false;
    };
    let mut trusted = vec![
        req.workspace.join("target/debug/tillandsias"),
        req.workspace.join("target/release/tillandsias"),
    ];
    if let Some(home) = std::env::var_os("HOME") {
        trusted.push(PathBuf::from(home).join(".local/bin/tillandsias"));
    }
    trusted
        .iter()
        .filter_map(|t| t.canonicalize().ok())
        .any(|t| t == bin)
}

fn standing_consent(req: &Request, class: &str) -> Option<Decision> {
    let script = req.script.as_deref()?;
    if !is_trusted_launcher(req) {
        return None;
    }
    STANDING_CONSENTS
        .iter()
        .find(|sc| {
            sc.script == script
                && sc.class == class
                && req.argv[1..]
                    .iter()
                    .map(String::as_str)
                    .eq(sc.args.iter().copied())
                && effective_env(req, sc.env.0) == Some(sc.env.1)
        })
        .map(|_| {
            Decision::allow(
                class,
                format!("ok:policy:{class}:standing-consent:2469-qigv"),
            )
        })
}

/// `tillandsias-plan [--index p] policy consent grant …`: minting a consent
/// token (order 1443-9f5w). Only the operator mints, in their own terminal; an
/// agent door that could mint would make every consent class self-granted.
fn is_consent_grant(argv: &[String]) -> bool {
    if program_name(&argv[0]) != "tillandsias-plan" {
        return false;
    }
    let w = positional_words(&argv[1..], &["--index"]);
    w.len() >= 3 && w[0] == "policy" && w[1] == "consent" && w[2] == "grant"
}

/// The argv a launch wrapper runs: `nohup`, `setsid`, `exec`, `command`,
/// `sudo [opts]`, `env [opts] [NAME=value]…` and `timeout [opts] <duration>`
/// are skipped, so a sign-in started in the background (`nohup tillandsias
/// --github-login &`, the 2028-j4a7 incident's shape) is still seen.
fn unwrap_launcher(argv: &[String]) -> &[String] {
    let mut i = 0;
    while let Some(a) = argv.get(i) {
        match program_name(a).as_str() {
            "nohup" | "setsid" | "exec" | "command" | "sudo" | "env" => {
                i += 1;
                while argv
                    .get(i)
                    .is_some_and(|w| w.starts_with('-') || w.contains('='))
                {
                    i += 1;
                }
            }
            "timeout" => {
                i += 1;
                while let Some(w) = argv.get(i).filter(|w| w.starts_with('-')) {
                    // -k/-s and --kill-after/--signal take the next word
                    i += if matches!(w.as_str(), "-k" | "-s" | "--kill-after" | "--signal") {
                        2
                    } else {
                        1
                    };
                }
                i += 1; // the duration
            }
            _ => break,
        }
    }
    argv.get(i..).unwrap_or(&[])
}

/// copilot options that take the next word, so `copilot -p login` is a
/// prompt, not the login subcommand.
const COPILOT_VALUE_FLAGS: &[&str] = &[
    "-p",
    "--prompt",
    "--model",
    "--agent",
    "--add-dir",
    "--log-dir",
    "--log-level",
    "--config-dir",
];

fn is_credential_mutation(argv: &[String]) -> Option<&'static str> {
    let argv = unwrap_launcher(argv);
    let prog = program_name(argv.first()?);
    let args = &argv[1..];
    match prog.as_str() {
        "gh" => {
            let w = positional_words(args, GH_VALUE_FLAGS);
            if w.len() >= 2
                && w[0] == "auth"
                && matches!(w[1], "login" | "refresh" | "logout" | "token")
            {
                return Some("gh");
            }
        }
        "git" => {
            let w = positional_words(args, GIT_VALUE_FLAGS);
            if w.len() >= 2 && w[0] == "credential" && matches!(w[1], "approve" | "reject") {
                return Some("git");
            }
        }
        "vault" => {
            let w = positional_words(args, &[]);
            if w.first() == Some(&"login") {
                return Some("vault");
            }
        }
        // ORDER 2063-nfag: the vendor CLI's own sign-in. `copilot login`
        // stores its token in a plaintext file under COPILOT_HOME when no
        // credential store exists (every forge); the operator signs in with
        // `tillandsias --copilot-login`, which harvests straight to Vault.
        "copilot" => {
            let w = positional_words(args, COPILOT_VALUE_FLAGS);
            if matches!(w.first(), Some(&"login") | Some(&"logout")) {
                return Some("copilot");
            }
        }
        // ORDER 2028-j4a7: the launcher's and the trays' sign-in flags
        // (--github-login, --codex-login, --claude-login, --cloudflare-login,
        // --antigravity-login, ... and their --*-logout). Matched by shape so a
        // new provider's flag is covered the day it is added.
        "tillandsias"
        | "tillandsias-tray"
        | "tillandsias-macos-tray"
        | "tillandsias-windows-tray" => {
            let sign_in = args.iter().take_while(|a| a.as_str() != "--").any(|a| {
                let flag = a.split_once('=').map_or(a.as_str(), |(f, _)| f);
                flag.starts_with("--") && (flag.ends_with("-login") || flag.ends_with("-logout"))
            });
            if sign_in {
                return Some("tillandsias");
            }
        }
        _ => {}
    }
    None
}

/// ORDER 1760-nn6u. The index of the program `argv` actually runs and the
/// `NAME=value` assignments it runs under: `env [opts] [NAME=value]… prog …`
/// or `NAME=value… prog …`. `None` when no program follows. Extra strictness
/// is the safe side, so `env -i` still keeps the caller's additions.
fn env_prefix(argv: &[String]) -> (Option<usize>, Vec<(String, String)>) {
    let assignment = |w: &str| {
        let (k, v) = w.split_once('=')?;
        (!k.is_empty() && k.chars().all(|c| c.is_ascii_alphanumeric() || c == '_'))
            .then(|| (k.to_string(), v.to_string()))
    };
    let mut i = 0;
    if argv.first().is_some_and(|a| program_name(a) == "env") {
        i = 1;
        while let Some(a) = argv.get(i) {
            match a.as_str() {
                "-u" | "--unset" | "-C" | "--chdir" => i += 2,
                "--" => {
                    i += 1;
                    break;
                }
                _ if a.starts_with('-') && a.len() > 1 => i += 1,
                _ => break,
            }
        }
    }
    let mut env = Vec::new();
    while let Some(kv) = argv.get(i).and_then(|w| assignment(w)) {
        env.push(kv);
        i += 1;
    }
    ((i < argv.len()).then_some(i), env)
}

/// Is `p` itself a git directory (a bare repository, or a `.git`)? The same
/// shape git's own discovery accepts: HEAD, objects/ and refs/.
fn is_git_dir(p: &Path) -> bool {
    p.join("HEAD").is_file() && p.join("objects").is_dir() && p.join("refs").is_dir()
}

/// Lexically resolve `p` against `cwd` (no filesystem access: the target may
/// not exist, and a symlink check belongs to the fs verbs, not to argv policy).
fn lexical_abs(cwd: &Path, p: &str) -> PathBuf {
    let raw = if let Some(rest) = p.strip_prefix("~/") {
        std::env::var_os("HOME")
            .map(PathBuf::from)
            .unwrap_or_else(|| PathBuf::from("/"))
            .join(rest)
    } else if p == "~" {
        std::env::var_os("HOME")
            .map(PathBuf::from)
            .unwrap_or_else(|| PathBuf::from("/"))
    } else {
        let pb = PathBuf::from(p);
        if pb.is_absolute() { pb } else { cwd.join(pb) }
    };
    let mut out = PathBuf::new();
    for c in raw.components() {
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

/// `rm` with a recursive flag and at least one target outside the workspace.
/// A target AT the workspace root is outside too: removing the whole checkout
/// is not "inside" it.
fn destroy_target(req: &Request) -> Option<String> {
    if program_name(&req.argv[0]) != "rm" {
        return None;
    }
    let args = &req.argv[1..];
    let mut recursive = false;
    let mut targets = Vec::new();
    let mut after_dd = false;
    for a in args {
        if !after_dd && a == "--" {
            after_dd = true;
            continue;
        }
        if !after_dd && a.starts_with("--") {
            if a == "--recursive" {
                recursive = true;
            }
            continue;
        }
        if !after_dd && a.starts_with('-') && a.len() > 1 {
            if a[1..].contains(['r', 'R']) {
                recursive = true;
            }
            continue;
        }
        targets.push(a.as_str());
    }
    if !recursive {
        return None;
    }
    let ws = lexical_abs(Path::new("/"), &req.workspace.to_string_lossy());
    for t in targets {
        let abs = lexical_abs(&req.cwd, t);
        if abs == ws || !abs.starts_with(&ws) {
            return Some(abs.display().to_string());
        }
    }
    None
}

/// The protected refs a force-push may not rewrite without consent: the
/// default branch and every integration branch the project's branch-discipline
/// seed names, else `main` alone.
pub fn protected_refs(root: &Path) -> Vec<String> {
    let mut out = vec!["main".to_string()];
    let d = crate::branch_discipline::load(root, None);
    out.push(d.default_branch.clone());
    out.extend(d.integration.values().cloned());
    out.sort();
    out.dedup();
    out
}

fn force_push_target(req: &Request, protected: &[String]) -> Option<String> {
    if program_name(&req.argv[0]) != "git" {
        return None;
    }
    let args = &req.argv[1..];
    let w = positional_words(args, GIT_VALUE_FLAGS);
    if w.first() != Some(&"push") {
        return None;
    }
    let flag_force = args.iter().any(|a| {
        a == "-f" || a == "--force" || a.starts_with("--force-with-lease") || a == "--mirror"
    });
    // positional words after `push`: remote, then refspecs.
    for spec in w.iter().skip(2) {
        let plus = spec.starts_with('+');
        let spec = spec.trim_start_matches('+');
        let dst = spec.rsplit(':').next().unwrap_or(spec);
        let dst = dst.strip_prefix("refs/heads/").unwrap_or(dst);
        if (flag_force || plus) && protected.iter().any(|p| p == dst) {
            return Some(dst.to_string());
        }
    }
    None
}

/// The floor's answer, or `None` when no floor rule matches.
pub fn floor_decide(req: &Request, protected: &[String]) -> Option<Decision> {
    if req.argv.is_empty() {
        return None;
    }
    if is_shell_string_call(&req.argv) {
        return Some(Decision::deny(
            "no-shell-strings",
            "refused:policy:no-shell-strings".into(),
            "a shell given a command STRING reintroduces quoting, globbing and pipes \
             (argv-only execution, 1252-fg9e)",
            format!(
                "pass the program's own argv instead of `{}`: e.g. [\"git\", \"status\"]; \
                 a pipeline becomes two proc.run calls joined in Lua, and a script FILE \
                 given to the shell (`bash path/to/script.sh`) is argv and allowed",
                shown(&req.argv)
            ),
        ));
    }
    if let Some(tool) = is_credential_mutation(&req.argv) {
        let remedy = match tool {
            "gh" | "tillandsias" | "copilot" => {
                "agents never start or relay a sign-in flow: the OPERATOR signs in from \
                     the tray (2028-j4a7). Stop and report the credential step blocked; do \
                     not run the login, read its device code or relay it. A re-auth on one \
                     host evicts the token on every other (1025-a896); the read-only \
                     `gh auth status` is allowed"
            }
            "git" => {
                "git credentials are the operator's; git reads them through the \
                      configured helper, and an agent never approves or rejects one"
            }
            _ => {
                "Vault tokens come from the enclave's AppRole agent sink; an agent never \
                  runs `vault login`"
            }
        };
        return Some(Decision::deny(
            "no-credential-mutation",
            "refused:policy:no-credential-mutation".into(),
            "a credential mutation changes the operator's identity on this host \
             (credential channel, 982-sguu)",
            remedy.to_string(),
        ));
    }
    if is_consent_grant(&req.argv) {
        return Some(Decision::deny(
            "no-self-consent",
            "refused:policy:no-self-consent".into(),
            "a consent token is the OPERATOR's approval of one run; minted through an agent \
             door it would approve itself (operator ruling 3, 2026-09-27; order 1443-9f5w)",
            "ask the operator to run `tillandsias-plan policy consent grant <class> -- <argv…>` \
             in their own terminal on the host (in Claude Code the operator can prefix it \
             with `!`); never from a forge"
                .into(),
        ));
    }
    if let Some(class) = reset_class(req) {
        if let Some(d) = standing_consent(req, class) {
            return Some(d);
        }
        let forge = req.host_kind == HostKind::Forge;
        return Some(match (class, forge) {
            ("hard-reset", true) => Decision::deny(
                "hard-reset",
                "refused:policy:hard-reset:not-grantable-in-forge".into(),
                "a HARD reset destroys the guest and its operator data; operator ruling \
                 2026-09-27: it requires explicit approval each time, and never from a forge",
                "run it on the host, as the operator, with a per-run consent token".into(),
            ),
            ("hard-reset", false) => Decision::consent(
                "hard-reset",
                "a HARD reset destroys the guest and its operator data; operator ruling \
                 2026-09-27: explicit approval EACH TIME, and no environment variable \
                 pre-authorises it",
                format!("{CONSENT_GRANT}; there is no env override for this class"),
            ),
            (_, true) => Decision::allow(
                "soft-reset",
                "ok:policy:soft-reset:forge-preauthorised".into(),
            ),
            (_, false) => Decision::consent(
                "soft-reset",
                "a SOFT reset destroys containers, images and build state on this host \
                 (host-state-lifecycle); it is pre-authorised only in a forge",
                format!(
                    "{CONSENT_GRANT}; `TILLANDSIAS_DESTRUCTIVE_RESET_OK=0` makes the reset \
                     a plain init instead"
                ),
            ),
        });
    }
    if let Some(target) = destroy_target(req) {
        return Some(Decision::consent(
            "workspace-destroy",
            "a recursive rm outside the workspace destroys state the workspace does not own",
            format!(
                "remove only paths under {} , or {CONSENT_GRANT} (target: {})",
                req.workspace.display(),
                redact(&target)
            ),
        ));
    }
    if let Some(dst) = force_push_target(req, protected) {
        return Some(Decision::consent(
            "force-push",
            "a force-push rewrites a protected ref other hosts build on",
            format!(
                "push to a work ref (work/<order>) instead of rewriting `{dst}`, or \
                 {CONSENT_GRANT}"
            ),
        ));
    }
    None
}

// ── the fixture filesystem scope (order 1443-fpck) ──────────────────────────
//
// Under regime=fixture (TILLANDSIAS_POLICY_REGIME, which run-litmus-test.sh
// exports for every step) a fixture may not write into the REAL checkout's git
// dir, nor outside its declared scope (TILLANDSIAS_FIXTURE_SCOPE, a PATH-style
// list). 1442-22d2 fixed ONE fixture that minted a full-scope gate stamp in the
// real git dir; this makes the class unconstructible for every Lua write verb
// and every door that decides through here. The protected git dirs come from
// TILLANDSIAS_FIXTURE_GIT_DIRS (the runner exports `git rev-parse
// --absolute-git-dir` and `--git-common-dir`), else from the workspace's own
// `.git`, read without spawning git. A bash step is not an argv this engine
// sees; the runner guards those by comparing the real git dir's gate files
// around each step.

/// Rule ids that exist only under the fixture regime; a seed may not name
/// one with `allow`, exactly as for FLOOR_RULES.
pub const FIXTURE_RULES: [&str; 2] = ["fixture-writes-outside-scope", "fixture-gate-stamp-write"];
pub const FIXTURE_SCOPE_ENV: &str = "TILLANDSIAS_FIXTURE_SCOPE";
pub const FIXTURE_GIT_DIRS_ENV: &str = "TILLANDSIAS_FIXTURE_GIT_DIRS";

/// A path for comparison: lexically absolute, then the nearest EXISTING
/// ancestor canonicalized (so a symlink cannot walk a write into the git dir),
/// with the not-yet-existing tail re-appended.
fn resolve_for_compare(p: &Path) -> PathBuf {
    let abs = lexical_abs(Path::new("/"), &p.to_string_lossy());
    let mut probe = abs.clone();
    let mut tail: Vec<std::ffi::OsString> = Vec::new();
    while !probe.exists() {
        match (probe.file_name().map(|n| n.to_os_string()), probe.parent()) {
            (Some(name), Some(parent)) => {
                tail.push(name);
                probe = parent.to_path_buf();
            }
            _ => return abs,
        }
    }
    let mut out = probe.canonicalize().unwrap_or(probe);
    for n in tail.iter().rev() {
        out.push(n);
    }
    out
}

/// The git dir and common dir of the repository whose worktree contains
/// `start` (walking up to the first `.git`), read from the filesystem: a
/// `.git` directory, or a `.git` file's `gitdir:` line plus that dir's
/// `commondir`. Empty when `start` is in no repository.
pub fn git_dirs_of(start: &Path) -> Vec<PathBuf> {
    let mut dir = resolve_for_compare(start);
    loop {
        let dotgit = dir.join(".git");
        if dotgit.is_dir() {
            return vec![resolve_for_compare(&dotgit)];
        }
        if dotgit.is_file() {
            let Some(gd) = std::fs::read_to_string(&dotgit).ok().and_then(|s| {
                s.lines()
                    .find_map(|l| l.strip_prefix("gitdir:").map(|v| v.trim().to_string()))
            }) else {
                return Vec::new();
            };
            let gd = resolve_for_compare(&dir.join(gd));
            let mut out = vec![gd.clone()];
            if let Ok(c) = std::fs::read_to_string(gd.join("commondir")) {
                let common = resolve_for_compare(&gd.join(c.trim()));
                if !out.contains(&common) {
                    out.push(common);
                }
            }
            return out;
        }
        if !dir.pop() {
            return Vec::new();
        }
    }
}

/// What a fixture may write: inside `roots` (when any are declared) and never
/// under `git_dirs`.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct FixtureScope {
    pub roots: Vec<PathBuf>,
    pub git_dirs: Vec<PathBuf>,
}

impl FixtureScope {
    pub fn from_env(workspace: &Path) -> FixtureScope {
        let list = |var: &str| -> Vec<PathBuf> {
            std::env::var_os(var)
                .map(|v| {
                    std::env::split_paths(&v)
                        .filter(|p| p.is_absolute())
                        .map(|p| resolve_for_compare(&p))
                        .collect()
                })
                .unwrap_or_default()
        };
        let mut git_dirs = list(FIXTURE_GIT_DIRS_ENV);
        if git_dirs.is_empty() {
            git_dirs = git_dirs_of(workspace);
        }
        FixtureScope {
            roots: list(FIXTURE_SCOPE_ENV),
            git_dirs,
        }
    }

    fn shown_roots(&self) -> String {
        if self.roots.is_empty() {
            "a scratch directory (mktemp -d)".into()
        } else {
            self.roots
                .iter()
                .map(|r| r.display().to_string())
                .collect::<Vec<_>>()
                .join(", ")
        }
    }
}

/// A fixture's WRITE to `target` (fs.write, fs.mkdir, an rm target): refused
/// under the real git dir, or outside the declared scope.
pub fn fixture_write_decision(target: &Path, scope: &FixtureScope) -> Option<Decision> {
    let t = resolve_for_compare(target);
    let remedy = format!(
        "write inside the fixture's scratch scope ({}); a fixture that needs a git dir makes \
         its own there (git init, or git worktree add) and points the write at THAT one",
        scope.shown_roots()
    );
    if let Some(g) = scope.git_dirs.iter().find(|g| t.starts_with(g)) {
        return Some(Decision::deny(
            "fixture-writes-outside-scope",
            "refused:policy:fixture-writes-outside-scope".into(),
            &format!(
                "{} is inside the real checkout's git dir {}, where the gate stamp and pass \
                 token live; a fixture that writes there can mint a stamp no gate earned \
                 (1442-22d2)",
                t.display(),
                g.display()
            ),
            remedy,
        ));
    }
    if !scope.roots.is_empty() && !scope.roots.iter().any(|r| t.starts_with(r)) {
        return Some(Decision::deny(
            "fixture-writes-outside-scope",
            "refused:policy:fixture-writes-outside-scope".into(),
            &format!(
                "{} is outside the fixture's declared scope ({FIXTURE_SCOPE_ENV})",
                t.display()
            ),
            remedy,
        ));
    }
    None
}

/// The fixture regime's argv rules: `gate-stamp.sh write`, `git update-ref`,
/// `git push` and `rm` aimed at the real git dir.
pub fn fixture_decide(req: &Request, scope: &FixtureScope) -> Option<Decision> {
    if req.argv.is_empty() {
        return None;
    }
    let touches_real = |cwd: &Path| git_dirs_of(cwd).iter().any(|g| scope.git_dirs.contains(g));
    // gate-stamp.sh write, run directly or as a script argument to a shell.
    let prog = program_name(&req.argv[0]);
    let script_at = if prog == "gate-stamp.sh" {
        Some(0)
    } else if ["bash", "sh", "zsh"].contains(&prog.as_str()) {
        req.argv
            .iter()
            .position(|a| a.ends_with("gate-stamp.sh"))
            .filter(|&i| i > 0)
    } else {
        None
    };
    if let Some(i) = script_at
        && req.argv.get(i + 1).map(String::as_str) == Some("write")
        && touches_real(&req.cwd)
    {
        return Some(Decision::deny(
            "fixture-gate-stamp-write",
            "refused:policy:fixture-gate-stamp-write".into(),
            "a fixture ran `gate-stamp.sh write` against the real checkout, which mints the \
             stamp the pre-push hook and the land tool trust (1442-22d2: four relay lands \
             adopted a fixture's stamp and ran no gate)",
            format!(
                "run it with cwd in a scratch repository inside the fixture scope ({})",
                scope.shown_roots()
            ),
        ));
    }
    // ORDER 1760-nn6u: `env [-i] [NAME=value]… git …` and leading `NAME=value`
    // words run git with those variables; judge the git they run.
    let (git_at, mut env) = env_prefix(&req.argv);
    if git_at.is_some_and(|i| program_name(&req.argv[i]) == "git") {
        let args = &req.argv[git_at.unwrap_or(0) + 1..];
        let mut cwd = req.cwd.clone();
        env.extend(req.env.iter().cloned());
        let var = |name: &str| {
            env.iter()
                .rev()
                .find(|(k, _)| k == name)
                .map(|(_, v)| v.clone())
        };
        let mut git_dir: Option<PathBuf> = None;
        let mut i = 0;
        let mut sub: Option<&str> = None;
        while i < args.len() {
            let a = args[i].as_str();
            match a {
                "-C" => {
                    if let Some(p) = args.get(i + 1) {
                        cwd = lexical_abs(&cwd, p);
                    }
                    i += 2;
                }
                "--git-dir" => {
                    if let Some(p) = args.get(i + 1) {
                        git_dir = Some(lexical_abs(&cwd, p));
                    }
                    i += 2;
                }
                // Value-taking options other than the two above: skipping only
                // the flag read its VALUE as the subcommand, so the check below
                // never ran (`git --work-tree /x update-ref` passed).
                _ if GIT_VALUE_FLAGS.contains(&a)
                    || matches!(a, "--exec-path" | "--config-env" | "--super-prefix") =>
                {
                    i += 2
                }
                _ if a.starts_with("--git-dir=") => {
                    git_dir = Some(lexical_abs(&cwd, &a["--git-dir=".len()..]));
                    i += 1;
                }
                _ if a.starts_with('-') => i += 1,
                _ => {
                    sub = Some(a);
                    break;
                }
            }
        }
        // GIT_DIR names the repository like --git-dir (the flag wins); refs
        // shared across worktrees live in GIT_COMMON_DIR, so it is checked too.
        if git_dir.is_none() {
            git_dir = var("GIT_DIR").map(|g| lexical_abs(&cwd, &g));
        }
        let common = var("GIT_COMMON_DIR").map(|g| lexical_abs(&cwd, &g));
        if let Some(s @ ("update-ref" | "push")) = sub {
            let named_real = |g: &PathBuf| scope.git_dirs.contains(&resolve_for_compare(g));
            let real = common.as_ref().is_some_and(named_real)
                || match &git_dir {
                    Some(g) => named_real(g),
                    // A cwd that IS a git dir (a bare repo) is that repository;
                    // walking up from it would find the checkout's `.git`.
                    None if is_git_dir(&cwd) => named_real(&cwd),
                    None => touches_real(&cwd),
                };
            if real {
                return Some(Decision::deny(
                    "fixture-writes-outside-scope",
                    "refused:policy:fixture-writes-outside-scope".into(),
                    &format!(
                        "a fixture ran `git {s}` against the real checkout's repository; \
                         refs are shared state every other host and gate reads"
                    ),
                    format!(
                        "run it in a scratch repository inside the fixture scope ({}), \
                         e.g. `git -C \"$scratch\" {s} …`",
                        scope.shown_roots()
                    ),
                ));
            }
        }
    }
    if prog == "rm" {
        for a in req.argv[1..].iter().filter(|a| !a.starts_with('-')) {
            let t = lexical_abs(&req.cwd, a);
            if let Some(d) = fixture_write_decision(
                &t,
                &FixtureScope {
                    roots: Vec::new(),
                    git_dirs: scope.git_dirs.clone(),
                },
            ) {
                return Some(d);
            }
        }
    }
    None
}

// ── the seed ─────────────────────────────────────────────────────────────────

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum DefaultPolicy {
    Allow,
    Deny,
    /// Parsed and validated; not active in this slice (see the header).
    DenyAfterQuietDays(u32),
}

#[derive(Debug, Clone)]
pub struct SeedRule {
    pub id: String,
    pub program: String,
    /// Positional-word prefix after the program (options skipped).
    pub args: Vec<String>,
    /// Matches when ANY argv element equals one of these.
    pub any_arg: Vec<String>,
    pub decision: Strictness,
    pub host_kinds: Vec<HostKind>,
    pub why: Option<String>,
    pub remedy: Option<String>,
}

impl SeedRule {
    fn applies_to(&self, k: HostKind) -> bool {
        self.host_kinds.is_empty() || self.host_kinds.contains(&k)
    }

    fn matches(&self, req: &Request) -> bool {
        if !self.applies_to(req.host_kind) || req.argv.is_empty() {
            return false;
        }
        if program_name(&req.argv[0]) != self.program {
            return false;
        }
        let words = positional_words(&req.argv[1..], &[]);
        let all_words: Vec<&str> = req.argv[1..].iter().map(String::as_str).collect();
        // A prefix of the positional words, or (for flag-shaped args) of the raw argv.
        let prefix_ok = self.args.is_empty()
            || (words.len() >= self.args.len()
                && self.args.iter().zip(&words).all(|(a, w)| a == w))
            || (all_words.len() >= self.args.len()
                && self.args.iter().zip(&all_words).all(|(a, w)| a == w));
        let any_ok =
            self.any_arg.is_empty() || req.argv[1..].iter().any(|a| self.any_arg.contains(a));
        prefix_ok && any_ok
    }

    /// The representative argv a rule describes, for the load-time check.
    fn synth_argv(&self) -> Vec<String> {
        let mut v = vec![self.program.clone()];
        v.extend(self.args.iter().cloned());
        if let Some(a) = self.any_arg.first()
            && !v.contains(a)
        {
            v.push(a.clone());
        }
        v
    }
}

#[derive(Debug, Clone)]
pub struct Seed {
    pub default: DefaultPolicy,
    pub rules: Vec<SeedRule>,
}

/// Why a seed was not used. The engine then answers from the floor alone.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum SeedLoad {
    Absent,
    Loaded(usize),
    Refused(String),
}

impl SeedLoad {
    pub fn verdict(&self) -> String {
        match self {
            SeedLoad::Absent => "ok:policy-seed:absent".into(),
            SeedLoad::Loaded(n) => format!("ok:policy-seed:loaded:{n}-rules"),
            SeedLoad::Refused(r) => format!("refused:policy-seed:{r}"),
        }
    }
}

fn str_list(v: Option<&Value>, what: &str) -> Result<Vec<String>, String> {
    match v {
        None | Some(Value::Null) => Ok(Vec::new()),
        Some(Value::Sequence(s)) => s
            .iter()
            .map(|x| {
                x.as_str()
                    .map(str::to_string)
                    .ok_or_else(|| format!("invalid:{what}-not-strings"))
            })
            .collect(),
        Some(_) => Err(format!("invalid:{what}-not-a-list")),
    }
}

/// Parse a seed document. Structural errors are refusals, never partial loads.
pub fn parse_seed(text: &str) -> Result<Seed, String> {
    let doc: Value = serde_yaml::from_str(text).map_err(|_| "unparseable".to_string())?;
    let map = doc.as_mapping().ok_or("invalid:not-a-mapping")?;
    for k in map.keys() {
        let k = k.as_str().unwrap_or("");
        if !["version", "default", "rules"].contains(&k) {
            return Err(format!("invalid:unknown-key:{k}"));
        }
    }
    match doc.get("version").and_then(Value::as_u64) {
        Some(1) => {}
        _ => return Err("invalid:version".into()),
    }
    let default = match doc.get("default") {
        None | Some(Value::Null) => DefaultPolicy::Allow,
        Some(Value::String(s)) if s == "allow" => DefaultPolicy::Allow,
        Some(Value::String(s)) if s == "deny" => DefaultPolicy::Deny,
        Some(Value::Mapping(m)) => {
            let n = m
                .get(Value::from("deny_after_quiet_days"))
                .and_then(Value::as_u64)
                .filter(|n| (1..=365).contains(n))
                .ok_or("invalid:default")?;
            if m.len() != 1 {
                return Err("invalid:default".into());
            }
            DefaultPolicy::DenyAfterQuietDays(n as u32)
        }
        Some(_) => return Err("invalid:default".into()),
    };
    let mut rules = Vec::new();
    if let Some(rs) = doc.get("rules") {
        let rs = rs.as_sequence().ok_or("invalid:rules-not-a-list")?;
        for r in rs {
            let m = r.as_mapping().ok_or("invalid:rule-not-a-mapping")?;
            for k in m.keys() {
                let k = k.as_str().unwrap_or("");
                if ![
                    "id",
                    "program",
                    "args",
                    "any_arg",
                    "decision",
                    "host_kinds",
                    "why",
                    "remedy",
                ]
                .contains(&k)
                {
                    return Err(format!("invalid:rule-unknown-key:{k}"));
                }
            }
            let id = r
                .get("id")
                .and_then(Value::as_str)
                .filter(|s| !s.is_empty())
                .ok_or("invalid:rule-without-id")?
                .to_string();
            let program = r
                .get("program")
                .and_then(Value::as_str)
                .map(program_name)
                .ok_or_else(|| format!("invalid:rule-without-program:{id}"))?;
            let decision = r
                .get("decision")
                .and_then(Value::as_str)
                .and_then(Strictness::parse)
                .ok_or_else(|| format!("invalid:rule-decision:{id}"))?;
            let host_kinds = str_list(r.get("host_kinds"), "host_kinds")?
                .iter()
                .map(|s| HostKind::parse(s).ok_or_else(|| format!("invalid:host-kind:{s}")))
                .collect::<Result<Vec<_>, _>>()?;
            rules.push(SeedRule {
                id,
                program,
                args: str_list(r.get("args"), "args")?,
                any_arg: str_list(r.get("any_arg"), "any_arg")?,
                decision,
                host_kinds,
                why: r.get("why").and_then(Value::as_str).map(str::to_string),
                remedy: r.get("remedy").and_then(Value::as_str).map(str::to_string),
            });
        }
    }
    Ok(Seed { default, rules })
}

/// The cannot-loosen check. For every rule and every host kind it applies to,
/// the floor's answer to the argv the rule describes must not be stricter than
/// the rule's own decision; and a rule whose `id` names a floor rule is held to
/// that floor rule's answer for the same argv. The first violation names the
/// FLOOR rule it would loosen.
pub fn check_cannot_loosen(
    seed: &Seed,
    protected: &[String],
    workspace: &Path,
) -> Result<(), String> {
    for r in &seed.rules {
        for k in HostKind::ALL {
            if !r.applies_to(k) {
                continue;
            }
            let req = Request {
                argv: r.synth_argv(),
                cwd: workspace.to_path_buf(),
                workspace: workspace.to_path_buf(),
                host_kind: k,
                regime: "interactive".into(),
                caller: "seed-load".into(),
                env: Vec::new(),
                script: None,
            };
            if let Some(f) = floor_decide(&req, protected)
                && f.strictness > r.decision
            {
                return Err(format!("cannot-loosen:{}", f.rule_id));
            }
        }
        if (FLOOR_RULES.contains(&r.id.as_str()) || FIXTURE_RULES.contains(&r.id.as_str()))
            && r.decision == Strictness::Allow
        {
            // Naming a floor rule and allowing it is a loosening whether or not
            // the synthesised argv happens to reach that rule.
            return Err(format!("cannot-loosen:{}", r.id));
        }
    }
    Ok(())
}

/// Load the seed at `seed_path` (default `<root>/.tillandsias/command-policies.yaml`).
pub fn load_seed(
    root: &Path,
    seed_path: Option<&Path>,
    protected: &[String],
) -> (Option<Seed>, SeedLoad) {
    let path = seed_path
        .map(Path::to_path_buf)
        .unwrap_or_else(|| root.join(SEED_RELATIVE_PATH));
    let text = match std::fs::read_to_string(&path) {
        Ok(t) => t,
        Err(e)
            if seed_path.is_none()
                && e.kind() == std::io::ErrorKind::NotFound
                && std::fs::symlink_metadata(&path)
                    .is_err_and(|e| e.kind() == std::io::ErrorKind::NotFound) =>
        {
            return (None, SeedLoad::Absent);
        }
        Err(_) => return (None, SeedLoad::Refused("unreadable".into())),
    };
    let seed = match parse_seed(&text) {
        Ok(s) => s,
        Err(e) => return (None, SeedLoad::Refused(e)),
    };
    if let Err(e) = check_cannot_loosen(&seed, protected, root) {
        return (None, SeedLoad::Refused(e));
    }
    let n = seed.rules.len();
    (Some(seed), SeedLoad::Loaded(n))
}

// ── evaluation ───────────────────────────────────────────────────────────────

/// The answer for one request: the strictest of the floor's and every matching
/// seed rule's; the seed's default when nothing matched. Ties go to the floor.
/// Inspect one validated request AND append the decision to the per-host audit
/// log. Inspection never resolves consent or modifies the consent store.
/// File-backed callers must use `decide_loaded` so a refused load cannot become
/// an absent seed. Execution doors use `decide_execution` immediately before spawn.
pub fn evaluate(req: &Request, seed: Option<&Seed>, protected: &[String]) -> Decision {
    let d = decide(req, seed, protected);
    audit_decision(req, &d, None);
    d
}

/// Read-only decision for a file-backed seed. A refused seed is NOT absence:
/// refusing the whole request preserves project restrictions after corruption.
pub fn decide_loaded(
    req: &Request,
    seed: Option<&Seed>,
    load: &SeedLoad,
    protected: &[String],
) -> Decision {
    if let SeedLoad::Refused(reason) = load {
        return Decision::deny(
            "policy-seed",
            load.verdict(),
            &format!("the project command policy seed was refused: {reason}"),
            format!("repair the command policy seed at {SEED_RELATIVE_PATH} before executing"),
        );
    }
    decide(req, seed, protected)
}

/// The execution-only decision. This may spend one isolated/operator token;
/// callers must act on it, not use it for previews or policy inspection.
/// Audit separately when the execution door knows the run identity.
pub fn decide_execution(
    req: &Request,
    seed: Option<&Seed>,
    load: &SeedLoad,
    protected: &[String],
    ctx: &ConsentCtx,
) -> Decision {
    let d = decide_loaded(req, seed, load, protected);
    if d.strictness == Strictness::Consent {
        resolve_consent(req, d, ctx)
    } else {
        d
    }
}

/// The decision alone, with no side effect.
pub fn decide(req: &Request, seed: Option<&Seed>, protected: &[String]) -> Decision {
    // The fixture regime's rules are denies and nothing is stricter, so they
    // answer first (1443-fpck).
    if req.regime == "fixture"
        && let Some(d) = fixture_decide(req, &FixtureScope::from_env(&req.workspace))
    {
        return d;
    }
    let mut best = floor_decide(req, protected);
    if let Some(seed) = seed {
        for r in seed.rules.iter().filter(|r| r.matches(req)) {
            let stricter = best.as_ref().is_none_or(|b| r.decision > b.strictness);
            if !stricter {
                continue;
            }
            let why = r
                .why
                .clone()
                .unwrap_or_else(|| format!("seed rule `{}` in {SEED_RELATIVE_PATH}", r.id));
            let remedy = r.remedy.clone().unwrap_or_else(|| {
                format!(
                    "change or remove seed rule `{}` in {SEED_RELATIVE_PATH}",
                    r.id
                )
            });
            best = Some(match r.decision {
                Strictness::Allow => Decision::allow(&r.id, format!("ok:policy:allow:{}", r.id)),
                Strictness::Deny => {
                    Decision::deny(&r.id, format!("refused:policy:{}", r.id), &why, remedy)
                }
                Strictness::Consent => Decision::consent(&r.id, &why, remedy),
            });
        }
    }
    if let Some(d) = best {
        return d;
    }
    match seed.map(|s| &s.default) {
        Some(DefaultPolicy::Deny) => Decision::deny(
            "default-deny",
            "refused:policy:default-deny".into(),
            "the project seed denies a request no rule matches",
            format!(
                "add a rule for `{}` to {SEED_RELATIVE_PATH} (program, args, decision: allow)",
                program_name(&req.argv[0])
            ),
        ),
        _ => Decision::allow("default", "ok:policy:allow:default".into()),
    }
}

// ── consent (order 1443-9f5w) ───────────────────────────────────────────────
//
// Operator ruling 3, 2026-09-27: "Forges should keep pre-authorizing SOFT RESET
// always. HARD RESET should require explicit approval each time." A consent
// answer becomes an allow in exactly three ways, and the audit records which
// (`consent_source`):
//   forge-policy  soft-reset in a forge (floor_decide answers allow itself);
//   env           soft-reset on bare metal when TILLANDSIAS_DESTRUCTIVE_RESET_OK=1
//                 AND TILLANDSIAS_SKILL names a registered smoke skill
//                 (methodology.yaml destructive_reset_policy): never hard-reset,
//                 never any other class;
//   token         a per-run token the OPERATOR minted on this host with
//                 `policy consent grant <class> -- <argv…>`: bound to the host,
//                 the class, the EXACT argv (its sha256) and an expiry, spent by
//                 the first matching run through an atomic rename, so two racing
//                 runs cannot both spend it.
// Tokens count only where the host-kind EVIDENCE says bare metal, never on the
// strength of `--host-kind` or the variable alone. Minting is refused in a
// forge or CI, and the floor denies `policy consent grant` through every agent
// door (no-self-consent), so an agent cannot approve itself.
//
// NOT A SECRET, BY NAME: a token is a file in the operator's runtime dir, and a
// process running as the same uid could write one. The gate stops an agent's
// mistake and a peer's instruction, not a hostile process on the operator's
// account.

/// The floor's consent classes, the only ones a token or the env can satisfy.
/// A project seed's own consent rules stay consent: the operator runs those.
pub const CONSENT_CLASSES: [&str; 4] = [
    "soft-reset",
    "hard-reset",
    "workspace-destroy",
    "force-push",
];

/// methodology.yaml, the skills whose `destructive_reset_policy` pre-authorises
/// the substrate reset.
pub const REGISTERED_SMOKE_SKILLS: [&str; 2] = [
    "smoke-curl-install-and-test-e2e",
    "build-install-and-smoke-test-e2e",
];

pub const CONSENT_DEFAULT_TTL_SECS: i64 = 30 * 60;
pub const CONSENT_MAX_TTL_SECS: i64 = 24 * 60 * 60;
const CONSUMED_LEDGER: &str = "consumed.jsonl";

/// TILLANDSIAS_CONSENT_DIR, else $XDG_RUNTIME_DIR/tillandsias/consent, else
/// $HOME/.cache/tillandsias/consent. Rebuilt from its components, so a folder
/// given with forward slashes on Windows does not print a mixed token path
/// (2451-wpth).
pub fn consent_dir() -> PathBuf {
    consent_dir_as_given().components().collect()
}

fn consent_dir_as_given() -> PathBuf {
    for (var, tail) in [
        ("TILLANDSIAS_CONSENT_DIR", None),
        ("XDG_RUNTIME_DIR", Some(["tillandsias", "consent"])),
    ] {
        if let Ok(p) = std::env::var(var)
            && !p.is_empty()
        {
            let mut out = PathBuf::from(p);
            for t in tail.into_iter().flatten() {
                out.push(t);
            }
            return out;
        }
    }
    let home = std::env::var("HOME").unwrap_or_else(|_| "/tmp".into());
    PathBuf::from(home)
        .join(".cache")
        .join("tillandsias")
        .join("consent")
}

/// This host's name, lowercased, with no process spawned.
pub fn this_host() -> String {
    #[cfg(unix)]
    {
        let mut buf = [0u8; 256];
        // SAFETY: `buf` is valid for `buf.len()` bytes; a truncated name is cut
        // at the first NUL or the buffer's end below.
        let rc = unsafe { libc::gethostname(buf.as_mut_ptr().cast(), buf.len()) };
        if rc == 0 {
            let n = buf.iter().position(|&b| b == 0).unwrap_or(buf.len());
            if n > 0 {
                return String::from_utf8_lossy(&buf[..n]).to_lowercase();
            }
        }
    }
    #[cfg(windows)]
    {
        if let Ok(h) = std::env::var("COMPUTERNAME")
            && !h.is_empty()
        {
            return h.to_lowercase();
        }
    }
    "unknown-host".into()
}

pub fn argv_digest(argv: &[String]) -> String {
    crate::host_verbs::sha256_hex(argv.join("\0").as_bytes())
}

/// Everything consent reads, gathered once so the rules are testable without
/// the process environment.
#[derive(Debug, Clone)]
pub struct ConsentCtx {
    pub dir: PathBuf,
    pub host: String,
    pub now: chrono::DateTime<chrono::Utc>,
    /// The host kind from EVIDENCE (read_host_kind), never from a flag.
    pub evidence: HostKind,
    pub skill: Option<String>,
    pub reset_ok: Option<String>,
}

impl ConsentCtx {
    pub fn from_env(workspace: &Path) -> ConsentCtx {
        ConsentCtx {
            dir: consent_dir(),
            host: this_host(),
            now: chrono::Utc::now(),
            evidence: read_host_kind(workspace).kind,
            skill: std::env::var("TILLANDSIAS_SKILL").ok(),
            reset_ok: std::env::var("TILLANDSIAS_DESTRUCTIVE_RESET_OK").ok(),
        }
    }
}

/// Why minting is refused here, or None. `env_kind` is TILLANDSIAS_HOST_KIND
/// as set: a forge is refused on the variable OR the evidence, the stricter of
/// the two, because refusing is the safe error.
pub fn grant_refusal(env_kind: Option<&str>, evidence: HostKind) -> Option<&'static str> {
    let env = env_kind.and_then(HostKind::parse);
    if evidence == HostKind::Forge || env == Some(HostKind::Forge) {
        return Some("refused:consent:not-grantable-in-forge");
    }
    if evidence == HostKind::Ci || env == Some(HostKind::Ci) {
        return Some("refused:consent:not-grantable-in-ci");
    }
    None
}

/// Mint one token. Returns its path and expiry. The caller has checked
/// [`grant_refusal`] and that `argv` is of `class` on this host.
pub fn consent_grant(
    ctx: &ConsentCtx,
    class: &str,
    argv: &[String],
    ttl_secs: i64,
) -> std::io::Result<(PathBuf, chrono::DateTime<chrono::Utc>)> {
    let until = ctx.now + chrono::Duration::seconds(ttl_secs);
    std::fs::create_dir_all(&ctx.dir)?;
    #[cfg(unix)]
    {
        use std::os::unix::fs::PermissionsExt;
        std::fs::set_permissions(&ctx.dir, std::fs::Permissions::from_mode(0o700))?;
    }
    let id = format!(
        "{class}-{}-{}",
        ctx.now.format("%Y%m%dT%H%M%S%.9fZ"),
        std::process::id()
    );
    let token = serde_json::json!({
        "version": 1,
        "id": id,
        "class": class,
        "host": ctx.host,
        "argv_digest": argv_digest(argv),
        "argv_shown": shown(argv),
        "granted_at": ctx.now.to_rfc3339_opts(chrono::SecondsFormat::Secs, true),
        "expires_at": until.to_rfc3339_opts(chrono::SecondsFormat::Secs, true),
    });
    let path = ctx.dir.join(format!("{id}.json"));
    let mut opts = std::fs::OpenOptions::new();
    opts.write(true).create_new(true);
    #[cfg(unix)]
    {
        use std::os::unix::fs::OpenOptionsExt;
        opts.mode(0o600);
    }
    use std::io::Write;
    let mut f = opts.open(&path)?;
    writeln!(f, "{token}")?;
    Ok((path, until))
}

/// What the store held for one request.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum TokenCheck {
    /// A matching token was spent; its id.
    Consumed(String),
    /// Only unusable tokens: foreign-host, expired and malformed ones were
    /// deleted; argv-mismatch ones are kept (they approve a different run).
    Invalid(&'static str),
    /// No token of this class. `replayed_at` when this exact argv already
    /// spent one, so the answer can say a token is single-use.
    NoToken { replayed_at: Option<String> },
}

/// Spend a token for `class` and `argv`, if one is valid. SIDE EFFECT: only on
/// a path that then proceeds (decide_execution, the run door), never inspection.
pub fn consent_consume(ctx: &ConsentCtx, class: &str, argv: &[String]) -> TokenCheck {
    let digest = argv_digest(argv);
    let mut paths: Vec<PathBuf> = match std::fs::read_dir(&ctx.dir) {
        Ok(rd) => rd
            .flatten()
            .map(|e| e.path())
            .filter(|p| {
                p.extension().is_some_and(|x| x == "json")
                    && p.file_name()
                        .and_then(|n| n.to_str())
                        .is_some_and(|n| n.starts_with(&format!("{class}-")))
            })
            .collect(),
        Err(_) => Vec::new(),
    };
    paths.sort();
    let mut invalid: Option<&'static str> = None;
    for p in paths {
        let t: Option<serde_json::Value> = std::fs::read_to_string(&p)
            .ok()
            .and_then(|s| serde_json::from_str(&s).ok());
        let field = |k: &str| {
            t.as_ref()
                .and_then(|t| t.get(k))
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_string()
        };
        let expires = chrono::DateTime::parse_from_rfc3339(&field("expires_at"))
            .ok()
            .map(|d| d.with_timezone(&chrono::Utc));
        let unusable = if t.is_none() || field("class") != class || expires.is_none() {
            Some("malformed")
        } else if field("host") != ctx.host {
            Some("foreign-host")
        } else if expires.is_some_and(|e| e <= ctx.now) {
            Some("expired")
        } else {
            None
        };
        if let Some(reason) = unusable {
            let _ = std::fs::remove_file(&p);
            invalid.get_or_insert(reason);
            continue;
        }
        if field("argv_digest") != digest {
            invalid.get_or_insert("argv-mismatch");
            continue;
        }
        // Spend it: the rename is the claim, so a racing run that loses finds
        // no file and moves on.
        let claimed = p.with_extension(format!("spent-{}", std::process::id()));
        if std::fs::rename(&p, &claimed).is_err() {
            continue;
        }
        let _ = std::fs::remove_file(&claimed);
        let id = field("id");
        let line = serde_json::json!({
            "id": id,
            "class": class,
            "argv_digest": digest,
            "consumed_at": ctx.now.to_rfc3339_opts(chrono::SecondsFormat::Secs, true),
        });
        if let Ok(mut f) = std::fs::OpenOptions::new()
            .create(true)
            .append(true)
            .open(ctx.dir.join(CONSUMED_LEDGER))
        {
            use std::io::Write;
            let _ = writeln!(f, "{line}");
        }
        return TokenCheck::Consumed(id);
    }
    if let Some(reason) = invalid {
        return TokenCheck::Invalid(reason);
    }
    let replayed_at = std::fs::read_to_string(ctx.dir.join(CONSUMED_LEDGER))
        .ok()
        .and_then(|s| {
            s.lines()
                .filter_map(|l| serde_json::from_str::<serde_json::Value>(l).ok())
                .rfind(|v| {
                    v.get("argv_digest").and_then(|x| x.as_str()) == Some(digest.as_str())
                        && v.get("class").and_then(|x| x.as_str()) == Some(class)
                })
                .and_then(|v| {
                    v.get("consumed_at")
                        .and_then(|x| x.as_str())
                        .map(String::from)
                })
        });
    TokenCheck::NoToken { replayed_at }
}

/// The smoke skills' env arm (1443-9f5w), alone: a SOFT reset with an explicit
/// `TILLANDSIAS_DESTRUCTIVE_RESET_OK=1` and `TILLANDSIAS_SKILL` naming a
/// registered smoke skill. Unset is not `1`: a skill name alone never
/// authorises a wipe. The caller owns the bare-metal check. Shared with the
/// Bash-tool bridge (1462-qvxj), which may use this arm and never the token
/// arm: a token is spent by the run that proceeds, and the hook does not run.
pub fn env_preauthorises(class: &str, reset_ok: Option<&str>, skill: Option<&str>) -> bool {
    class == "soft-reset"
        && reset_ok == Some("1")
        && skill.is_some_and(|s| REGISTERED_SMOKE_SKILLS.contains(&s))
}

/// Turn a floor consent answer into an allow when the env mapping or a token
/// satisfies it; otherwise the same consent (never a new ASK: only the floor's
/// classes reach here, and a failed token is a refusal, not a question).
pub fn resolve_consent(req: &Request, d: Decision, ctx: &ConsentCtx) -> Decision {
    if d.strictness != Strictness::Consent || !CONSENT_CLASSES.contains(&d.rule_id.as_str()) {
        return d;
    }
    if req.host_kind != HostKind::BareMetal || ctx.evidence != HostKind::BareMetal {
        return d;
    }
    let class = d.rule_id.clone();
    if env_preauthorises(&class, ctx.reset_ok.as_deref(), ctx.skill.as_deref()) {
        return Decision::allow(
            "soft-reset",
            "ok:policy:soft-reset:env-preauthorised".into(),
        );
    }
    match consent_consume(ctx, &class, &req.argv) {
        TokenCheck::Consumed(_) => Decision::allow(&class, format!("ok:policy:{class}:consented")),
        TokenCheck::Invalid(reason) => Decision::deny(
            &class,
            format!("refused:consent:invalid:{reason}"),
            match reason {
                "argv-mismatch" => {
                    "the consent token for this class approves a DIFFERENT argv; a token \
                     approves exactly the run it was minted for"
                }
                "expired" => "the consent token for this class expired unused and was deleted",
                "foreign-host" => {
                    "the consent token was minted on another host and was deleted; consent \
                     is per host"
                }
                _ => "an unreadable consent token was deleted",
            },
            format!(
                "the operator mints a fresh one for exactly this run: `tillandsias-plan policy \
                 consent grant {class} -- {}`",
                shown(&req.argv)
            ),
        ),
        TokenCheck::NoToken {
            replayed_at: Some(ts),
        } => Decision {
            why: Some(format!(
                "{}; a consent token for this exact argv was already spent at {ts}, and each \
                 run needs its own",
                d.why.as_deref().unwrap_or("consent required")
            )),
            ..d
        },
        TokenCheck::NoToken { replayed_at: None } => d,
    }
}

/// `consent_source` for the audit, read off the decision's verdict token.
pub fn consent_source(d: &Decision) -> Option<&'static str> {
    if d.strictness != Strictness::Allow {
        return None;
    }
    if d.token.ends_with(":forge-preauthorised") {
        Some("forge-policy")
    } else if d.token.ends_with(":env-preauthorised") {
        Some("env")
    } else if d.token.ends_with(":consented") {
        Some("token")
    } else {
        None
    }
}

// ── the audit log (order 1443-w9hf) ─────────────────────────────────────────
//
// One JSONL line per decision, so the bridge hook's retirement condition
// (1443-we89: zero deny/ask from caller=pretooluse for 14 fleet days) and the
// "refusal storm" of a wrong rule are numbers. Per host, under .cache
// (gitignored); NEVER the shared timing path (1204-3s2s). The argv itself is
// not recorded: argv_digest is its sha256, and argv_shown is the argv passed
// through redact() first, so a line cannot carry a token.

pub const AUDIT_BASENAME: &str = "command-policy-audit.jsonl";

/// TILLANDSIAS_POLICY_AUDIT_LOG, else <checkout>/.cache/metrics/ when
/// `workspace` is a TILLANDSIAS checkout (a `.git` directory and the metrics
/// rule, scripts/metrics-log-path.sh, whose .gitignore covers .cache/), else
/// $HOME/.cache/tillandsias/metrics/. 1788-qlwq slice 7: any other project in a
/// forge got an untracked .cache/ in its root from the Bash-policy hook.
pub fn audit_log_path(workspace: &Path) -> PathBuf {
    if let Ok(p) = std::env::var("TILLANDSIAS_POLICY_AUDIT_LOG")
        && !p.is_empty()
    {
        return PathBuf::from(p);
    }
    if workspace.join(".git").is_dir()
        && workspace
            .join("scripts")
            .join("metrics-log-path.sh")
            .is_file()
    {
        return workspace
            .join(".cache")
            .join("metrics")
            .join(AUDIT_BASENAME);
    }
    let home = std::env::var("HOME").unwrap_or_else(|_| "/tmp".into());
    PathBuf::from(home)
        .join(".cache")
        .join("tillandsias")
        .join("metrics")
        .join(AUDIT_BASENAME)
}

// ORDER 2430-s7ii: the log grew without bound (8.8 GB on macuahuitl, 1.9 GB on yoga
// at ~32 MB/day), and `policy audit` read all of it into memory. Past a size cap the
// live file is RENAMED to a timestamped generation beside it (atomic: an appender
// holding the old descriptor finishes into the generation, nothing is lost). A
// generation is removed only when the total is over a cap AND it is entirely older
// than AUDIT_PRUNE_AGE, so the 14-day retirement window (1443-we89) is never pruned.
const AUDIT_MAX_BYTES: u64 = 256 * 1024 * 1024;
const AUDIT_TOTAL_MAX_BYTES: u64 = 4 * 1024 * 1024 * 1024;
const AUDIT_PRUNE_AGE: std::time::Duration = std::time::Duration::from_secs(30 * 24 * 3600);

fn env_bytes(name: &str, default: u64) -> u64 {
    std::env::var(name)
        .ok()
        .and_then(|v| v.parse::<u64>().ok())
        .filter(|n| *n > 0)
        .unwrap_or(default)
}

/// The rotated generations of `path`, oldest first (their names sort by time).
pub fn audit_generations(path: &Path) -> Vec<PathBuf> {
    let (Some(dir), Some(base)) = (path.parent(), path.file_name().and_then(|n| n.to_str())) else {
        return Vec::new();
    };
    let prefix = format!("{base}.");
    let mut out: Vec<PathBuf> = std::fs::read_dir(dir)
        .into_iter()
        .flatten()
        .flatten()
        .filter_map(|e| {
            let n = e.file_name().to_str()?.to_string();
            n.starts_with(&prefix).then(|| e.path())
        })
        .collect();
    out.sort();
    out
}

/// Rotate `path` when it has reached `max`, then prune generations while the total is
/// over `total_max`, oldest first, but only generations last written before `now - age`.
pub fn audit_rotate(
    path: &Path,
    max: u64,
    total_max: u64,
    age: std::time::Duration,
    now: std::time::SystemTime,
) {
    let Ok(meta) = std::fs::metadata(path) else {
        return;
    };
    if meta.len() < max {
        return;
    }
    let stamp = chrono::DateTime::<chrono::Utc>::from(now).format("%Y%m%dT%H%M%S%.6fZ");
    let mut target = path.as_os_str().to_owned();
    target.push(format!(".{stamp}-{}", std::process::id()));
    if std::fs::rename(path, &target).is_err() {
        return;
    }
    let gens = audit_generations(path);
    let mut total: u64 = gens
        .iter()
        .filter_map(|g| std::fs::metadata(g).ok())
        .map(|m| m.len())
        .sum();
    for g in &gens {
        if total <= total_max {
            break;
        }
        let Ok(m) = std::fs::metadata(g) else {
            continue;
        };
        let old = m
            .modified()
            .ok()
            .and_then(|t| now.duration_since(t).ok())
            .is_some_and(|d| d > age);
        if !old {
            break; // generations sort by time: everything after this one is younger
        }
        if std::fs::remove_file(g).is_ok() {
            total = total.saturating_sub(m.len());
        }
    }
}

fn audit_append(path: &Path, line: &serde_json::Value) {
    if cfg!(test) || std::env::var("TILLANDSIAS_POLICY_AUDIT").as_deref() == Ok("off") {
        return;
    }
    if let Some(dir) = path.parent() {
        let _ = std::fs::create_dir_all(dir);
    }
    audit_rotate(
        path,
        env_bytes("TILLANDSIAS_POLICY_AUDIT_MAX_BYTES", AUDIT_MAX_BYTES),
        env_bytes(
            "TILLANDSIAS_POLICY_AUDIT_TOTAL_MAX_BYTES",
            AUDIT_TOTAL_MAX_BYTES,
        ),
        AUDIT_PRUNE_AGE,
        std::time::SystemTime::now(),
    );
    use std::io::Write;
    if let Ok(mut f) = std::fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(path)
    {
        let _ = writeln!(f, "{line}");
    }
}

fn decision_word(s: Strictness) -> &'static str {
    match s {
        Strictness::Allow => "allow",
        Strictness::Deny => "deny",
        Strictness::Consent => "consent",
    }
}

/// Append one evaluator decision. `run_id` is the executor's run identity when
/// the decision guarded a spawn that happened.
pub fn audit_decision(req: &Request, d: &Decision, run_id: Option<&str>) {
    let argv_digest = crate::host_verbs::sha256_hex(req.argv.join("\0").as_bytes());
    let consent_source = consent_source(d);
    let line = serde_json::json!({
        "ts": crate::host_verbs::now_rfc3339(),
        "run_id": run_id,
        "host_kind": req.host_kind.as_str(),
        "regime": req.regime,
        "caller": req.caller,
        "program": req.argv.first().map(|p| program_name(p)),
        "argv_digest": argv_digest,
        "argv_shown": shown(&req.argv),
        "rule_id": d.rule_id,
        "decision": decision_word(d.strictness),
        "consent_source": consent_source,
    });
    audit_append(&audit_log_path(&req.workspace), &line);
}

/// Append one Bash-tool bridge decision (order 1443-we89, caller=pretooluse).
/// The raw command is never recorded: only its digest (a command can carry a
/// secret no shape catches). `decision` is allow | consent | deny.
pub fn audit_bridge(
    workspace: &Path,
    host_kind: HostKind,
    command: &str,
    rule_id: &str,
    decision: &str,
    kill_switch: bool,
) {
    let line = serde_json::json!({
        "ts": crate::host_verbs::now_rfc3339(),
        "run_id": serde_json::Value::Null,
        "host_kind": host_kind.as_str(),
        "regime": "hook",
        "caller": "pretooluse",
        "program": "bash",
        "argv_digest": crate::host_verbs::sha256_hex(command.as_bytes()),
        "argv_shown": serde_json::Value::Null,
        "rule_id": rule_id,
        "decision": decision,
        "consent_source": serde_json::Value::Null,
        "kill_switch": if kill_switch { 1 } else { 0 },
    });
    audit_append(&audit_log_path(workspace), &line);
}

/// One summary row: (rule_id, decision) -> count.
pub type AuditRow = ((String, String), usize);

/// Count the log's lines per (rule_id, decision), optionally only those newer
/// than `since`, and optionally for one caller. `None` when there is no log.
pub fn audit_summary(
    path: &Path,
    since: Option<chrono::Duration>,
    caller: Option<&str>,
) -> Option<Vec<AuditRow>> {
    use std::io::BufRead;
    // 2430-s7ii: every rotated generation, then the live file, streamed line by line
    // (read_to_string held all of an 8.8 GB log in memory). None only when NONE exists.
    let mut files = audit_generations(path);
    files.push(path.to_path_buf());
    let readers: Vec<_> = files
        .iter()
        .filter_map(|f| std::fs::File::open(f).ok())
        .collect();
    if readers.is_empty() {
        return None;
    }
    let cutoff = since.map(|d| chrono::Utc::now() - d);
    let mut counts: std::collections::BTreeMap<(String, String), usize> =
        std::collections::BTreeMap::new();
    for line in readers
        .into_iter()
        .flat_map(|f| std::io::BufReader::new(f).lines().map_while(Result::ok))
    {
        let line = line.as_str();
        let Ok(v) = serde_json::from_str::<serde_json::Value>(line) else {
            continue;
        };
        if let Some(c) = caller
            && v.get("caller").and_then(|x| x.as_str()) != Some(c)
        {
            continue;
        }
        if let Some(cut) = cutoff {
            let ts = v
                .get("ts")
                .and_then(|x| x.as_str())
                .and_then(|s| chrono::DateTime::parse_from_rfc3339(s).ok());
            match ts {
                Some(t) if t >= cut => {}
                _ => continue,
            }
        }
        let rule = v.get("rule_id").and_then(|x| x.as_str()).unwrap_or("?");
        let dec = v.get("decision").and_then(|x| x.as_str()).unwrap_or("?");
        *counts
            .entry((rule.to_string(), dec.to_string()))
            .or_default() += 1;
    }
    Some(counts.into_iter().collect())
}

/// `24h`, `7d`, `30m`, `90s` -> a duration.
pub fn parse_since(s: &str) -> Option<chrono::Duration> {
    let (n, unit) = s.split_at(s.len().checked_sub(1)?);
    let n: i64 = n.parse().ok()?;
    Some(match unit {
        "s" => chrono::Duration::seconds(n),
        "m" => chrono::Duration::minutes(n),
        "h" => chrono::Duration::hours(n),
        "d" => chrono::Duration::days(n),
        _ => return None,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    // ── 2430-s7ii: the audit log rotates by size and keeps its window ────────────────
    fn audit_dir(tag: &str) -> PathBuf {
        let d = crate::test_scratch::dir(format!("audit-rotate-{tag}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&d);
        std::fs::create_dir_all(&d).unwrap();
        d
    }
    fn line(rule: &str) -> String {
        format!(
            "{{\"ts\":\"{}\",\"caller\":\"c\",\"rule_id\":\"{rule}\",\"decision\":\"deny\"}}\n",
            chrono::Utc::now().to_rfc3339()
        )
    }
    fn backdate(p: &Path, secs: u64) {
        let f = std::fs::OpenOptions::new().write(true).open(p).unwrap();
        f.set_modified(std::time::SystemTime::now() - std::time::Duration::from_secs(secs))
            .unwrap();
    }
    const DAY: u64 = 24 * 3600;

    #[test]
    fn audit_rotates_at_the_cap_and_loses_no_line() {
        let d = audit_dir("cap");
        let p = d.join(AUDIT_BASENAME);
        std::fs::write(&p, line("a").repeat(10)).unwrap();
        audit_rotate(
            &p,
            1 << 20,
            u64::MAX,
            AUDIT_PRUNE_AGE,
            std::time::SystemTime::now(),
        );
        assert!(
            p.exists() && audit_generations(&p).is_empty(),
            "under the cap nothing rotates"
        );
        audit_rotate(
            &p,
            16,
            u64::MAX,
            AUDIT_PRUNE_AGE,
            std::time::SystemTime::now(),
        );
        let g = audit_generations(&p);
        assert!(
            !p.exists(),
            "at the cap the live file is renamed, so the next append starts it empty"
        );
        assert_eq!(g.len(), 1);
        assert_eq!(
            std::fs::read_to_string(&g[0]).unwrap().lines().count(),
            10,
            "every line is in the generation"
        );
    }

    #[test]
    fn audit_prune_never_removes_a_young_generation_however_large() {
        let d = audit_dir("young");
        let p = d.join(AUDIT_BASENAME);
        for i in 0..3 {
            std::fs::write(&p, line(&format!("r{i}")).repeat(50)).unwrap();
            audit_rotate(&p, 16, 1, AUDIT_PRUNE_AGE, std::time::SystemTime::now());
        }
        assert_eq!(
            audit_generations(&p).len(),
            3,
            "total over the cap, but all inside the window: keep all"
        );
    }

    #[test]
    fn audit_prune_removes_an_old_generation_over_the_total_cap() {
        let d = audit_dir("old");
        let p = d.join(AUDIT_BASENAME);
        std::fs::write(&p, line("old").repeat(50)).unwrap();
        audit_rotate(
            &p,
            16,
            u64::MAX,
            AUDIT_PRUNE_AGE,
            std::time::SystemTime::now(),
        );
        let old = audit_generations(&p).remove(0);
        backdate(&old, 40 * DAY);
        std::fs::write(&p, line("new").repeat(50)).unwrap();
        audit_rotate(&p, 16, 1, AUDIT_PRUNE_AGE, std::time::SystemTime::now());
        let g = audit_generations(&p);
        assert_eq!(
            g.len(),
            1,
            "the 40-day-old generation goes once the total is over the cap"
        );
        assert!(
            std::fs::read_to_string(&g[0]).unwrap().contains("\"new\""),
            "the young one stays"
        );
    }

    #[test]
    fn audit_summary_reads_every_generation_and_the_live_file() {
        let d = audit_dir("summary");
        let p = d.join(AUDIT_BASENAME);
        std::fs::write(&p, line("x").repeat(3)).unwrap();
        audit_rotate(
            &p,
            16,
            u64::MAX,
            AUDIT_PRUNE_AGE,
            std::time::SystemTime::now(),
        );
        std::fs::write(&p, line("x").repeat(2)).unwrap();
        let rows = audit_summary(&p, Some(chrono::Duration::days(14)), None).unwrap();
        let n: usize = rows
            .iter()
            .filter(|((r, _), _)| r == "x")
            .map(|(_, n)| *n)
            .sum();
        assert_eq!(n, 5, "3 rotated + 2 live: the window spans the rotation");
    }

    fn req(argv: &[&str], k: HostKind) -> Request {
        Request {
            argv: argv.iter().map(|s| s.to_string()).collect(),
            cwd: PathBuf::from("/work/repo"),
            workspace: PathBuf::from("/work/repo"),
            host_kind: k,
            regime: "interactive".into(),
            caller: "test".into(),
            env: Vec::new(),
            script: None,
        }
    }
    fn prot() -> Vec<String> {
        vec!["main".into(), "linux-next".into()]
    }
    fn tok(argv: &[&str], k: HostKind) -> String {
        evaluate(&req(argv, k), None, &prot()).token
    }

    #[test]
    fn credential_mutations_are_denied_and_status_is_not() {
        for a in [
            &["gh", "auth", "refresh"][..],
            &["gh", "--repo", "x/y", "auth", "login"],
            &["/usr/bin/gh", "auth", "token"],
            &["git", "-C", "/r", "credential", "approve"],
            &["vault", "login", "-method=token"],
        ] {
            assert_eq!(
                tok(a, HostKind::Forge),
                "refused:policy:no-credential-mutation",
                "{a:?}"
            );
        }
        assert_eq!(
            tok(&["gh", "auth", "status"], HostKind::Forge),
            "ok:policy:allow:default"
        );
    }

    /// ORDER 2028-j4a7. An agent ran `tillandsias-tray --github-login` and relayed
    /// the device code; every sign-in flow is the operator's, from the tray.
    #[test]
    fn agent_run_sign_in_flows_are_denied_and_read_only_calls_are_not() {
        for a in [
            &["tillandsias-tray", "--github-login"][..],
            &["tillandsias", "--github-login", "--with-token"],
            &["./target/release/tillandsias", "--codex-login"],
            &["tillandsias", "--claude-login"],
            &["tillandsias", "--cloudflare-login"],
            &["tillandsias", "--cloudflare-logout"],
            &["tillandsias", "--huggingface-login"],
            &["tillandsias", "--huggingface-logout"],
            &["tillandsias", "--antigravity-login"],
            &["TILLANDSIAS-WINDOWS-TRAY.EXE", "--github-login"],
            &["tillandsias-macos-tray", "--github-login=x"],
            &["gh", "auth", "login"],
            &["gh", "auth", "refresh", "-s", "repo"],
            &["nohup", "tillandsias", "--github-login"],
            &["env", "FOO=1", "gh", "auth", "login"],
            &[
                "timeout",
                "-k",
                "5",
                "60",
                "tillandsias-tray",
                "--github-login",
            ],
        ] {
            for k in [HostKind::Forge, HostKind::BareMetal] {
                assert_eq!(
                    tok(a, k),
                    "refused:policy:no-credential-mutation",
                    "{a:?} on {k:?}"
                );
            }
        }
        for a in [
            &["gh", "auth", "status"][..],
            &["gh", "pr", "view", "1"],
            &["tillandsias", "--version"],
            &["tillandsias", "--diagnose"],
            &["tillandsias-plan", "status", "2028-j4a7"],
        ] {
            assert_eq!(tok(a, HostKind::Forge), "ok:policy:allow:default", "{a:?}");
        }
    }

    /// ORDER 2063-nfag. The copilot lane's sign-in is the operator's
    /// `tillandsias --copilot-login` (device code, token straight to Vault).
    /// An agent running the vendor CLI's own `copilot login` would leave the
    /// token in a plaintext file under COPILOT_HOME, so it is refused too;
    /// running copilot itself is not.
    #[test]
    fn an_agent_run_copilot_login_is_denied_and_running_copilot_is_not() {
        for a in [
            &["tillandsias", "--copilot-login"][..],
            &["copilot", "login"],
            &["copilot", "login", "--device-code"],
            &["/usr/local/bin/copilot", "login", "--with-token"],
            &["copilot", "logout"],
            &["nohup", "copilot", "login"],
            &["env", "COPILOT_HOME=/tmp/x", "copilot", "login"],
        ] {
            for k in [HostKind::Forge, HostKind::BareMetal] {
                assert_eq!(
                    tok(a, k),
                    "refused:policy:no-credential-mutation",
                    "{a:?} on {k:?}"
                );
            }
        }
        for a in [
            &["copilot", "--version"][..],
            &["copilot", "-p", "explain login flows"],
            &["copilot", "-p", "login"],
            &["copilot", "help", "environment"],
            &["copilot", "--resume"],
        ] {
            assert_eq!(tok(a, HostKind::Forge), "ok:policy:allow:default", "{a:?}");
        }
    }

    #[test]
    fn shell_strings_are_denied_and_a_script_file_is_not() {
        assert_eq!(
            tok(&["bash", "-c", "a | b"], HostKind::BareMetal),
            "refused:policy:no-shell-strings"
        );
        assert_eq!(
            tok(&["PWSH.EXE", "-Command", "x"], HostKind::BareMetal),
            "refused:policy:no-shell-strings"
        );
        assert_eq!(
            tok(&["bash", "scripts/x.sh"], HostKind::BareMetal),
            "ok:policy:allow:default"
        );
    }

    /// ORDER 2469-qigv: the standing consent matches its one script, argv and
    /// env, and every neighbour of that triple still asks.
    #[test]
    fn standing_consent_is_scoped_to_one_script_argv_and_env() {
        let ws = tempfile::tempdir().unwrap();
        let evil = tempfile::tempdir().unwrap();
        for d in [ws.path().join("target/debug"), evil.path().to_path_buf()] {
            std::fs::create_dir_all(&d).unwrap();
            std::fs::write(d.join("tillandsias"), b"").unwrap();
        }
        let fx = "scripts/lua/test-reset-flags-are-accepted.lua";
        const OK: &str = "TILLANDSIAS_DESTRUCTIVE_RESET_OK";
        let t = |argv: &[&str], script: Option<&str>, env: &[&str]| {
            let mut r = req(argv, HostKind::BareMetal);
            r.workspace = ws.path().to_path_buf();
            r.cwd = ws.path().to_path_buf();
            r.script = script.map(str::to_string);
            r.env = env
                .iter()
                .map(|v| (OK.to_string(), v.to_string()))
                .collect();
            evaluate(&r, None, &prot()).token
        };
        let good = ws.path().join("target/debug/tillandsias");
        let bin = good.to_str().unwrap();
        let ask = "consent:policy:soft-reset";
        let yes = "ok:policy:soft-reset:standing-consent:2469-qigv";
        assert_eq!(t(&[bin, "--reset-guest"], Some(fx), &["0"]), yes);
        assert_eq!(
            t(
                &["target/debug/tillandsias", "--reset-guest"],
                Some(fx),
                &["0"]
            ),
            yes,
            "a cwd-relative spelling of the same file"
        );
        assert_eq!(
            t(&[bin, "--reset-guest"], Some(fx), &["1"]),
            ask,
            "OK=1 is a real reset"
        );
        assert_eq!(
            t(&[bin, "--reset-guest"], Some(fx), &["0", "1"]),
            ask,
            "the child sees the LAST value: [OK=0, OK=1] is OK=1"
        );
        assert_eq!(
            t(&[bin, "--reset-guest"], Some(fx), &["1", "0"]),
            yes,
            "last value 0"
        );
        assert_eq!(t(&[bin, "--reset-guest"], Some(fx), &[]), ask, "OK unset");
        let planted = evil.path().join("tillandsias");
        assert_eq!(
            t(
                &[planted.to_str().unwrap(), "--reset-guest"],
                Some(fx),
                &["0"]
            ),
            ask,
            "a planted binary with the launcher's basename"
        );
        assert_eq!(
            t(
                &["/nonexistent/tillandsias", "--reset-guest"],
                Some(fx),
                &["0"]
            ),
            ask
        );
        assert_eq!(
            t(&[bin, "--reset-state"], Some(fx), &["0"]),
            ask,
            "--reset-state provisions"
        );
        assert_eq!(
            t(&[bin, "--reset-guest", "--x"], Some(fx), &["0"]),
            ask,
            "argv is exact"
        );
        assert_eq!(
            t(
                &[bin, "--reset-guest"],
                Some("scripts/lua/other.lua"),
                &["0"]
            ),
            ask
        );
        assert_eq!(
            t(&[bin, "--reset-guest"], None, &["0"]),
            ask,
            "no script: another door"
        );
        assert_eq!(t(&["podman", "system", "reset"], Some(fx), &["0"]), ask);
        assert_eq!(
            t(&["tillandsias-tray", "--reset-guest"], Some(fx), &["0"]),
            "consent:policy:hard-reset"
        );
    }

    #[test]
    fn resets_split_soft_and_hard_per_host_kind() {
        assert_eq!(
            tok(
                &["podman", "system", "reset", "--force"],
                HostKind::BareMetal
            ),
            "consent:policy:soft-reset"
        );
        assert_eq!(
            tok(&["podman", "system", "reset", "--force"], HostKind::Forge),
            "ok:policy:soft-reset:forge-preauthorised"
        );
        assert_eq!(
            tok(&["tillandsias", "--reset-state"], HostKind::Forge),
            "ok:policy:soft-reset:forge-preauthorised"
        );
        assert_eq!(
            tok(&["tillandsias-tray", "--reset-guest"], HostKind::BareMetal),
            "consent:policy:hard-reset"
        );
        assert_eq!(
            tok(&["tillandsias-tray.exe", "--reset-guest"], HostKind::Forge),
            "refused:policy:hard-reset:not-grantable-in-forge"
        );
        assert_eq!(
            tok(&["wsl", "--unregister", "d"], HostKind::BareMetal),
            "consent:policy:hard-reset"
        );
        assert_eq!(
            tok(&["podman", "ps"], HostKind::BareMetal),
            "ok:policy:allow:default"
        );
    }

    #[test]
    fn exit_codes_follow_the_decision() {
        assert_eq!(
            evaluate(
                &req(&["gh", "auth", "login"], HostKind::Forge),
                None,
                &prot()
            )
            .exit_code(),
            1
        );
        assert_eq!(
            evaluate(
                &req(&["podman", "system", "reset"], HostKind::BareMetal),
                None,
                &prot()
            )
            .exit_code(),
            4
        );
        assert_eq!(
            evaluate(&req(&["git", "status"], HostKind::BareMetal), None, &prot()).exit_code(),
            0
        );
    }

    #[test]
    fn rm_outside_the_workspace_needs_consent_and_inside_does_not() {
        assert_eq!(
            tok(&["rm", "-rf", "/etc"], HostKind::BareMetal),
            "consent:policy:workspace-destroy"
        );
        assert_eq!(
            tok(&["rm", "-rf", "../other"], HostKind::BareMetal),
            "consent:policy:workspace-destroy"
        );
        assert_eq!(
            tok(&["rm", "-rf", "."], HostKind::BareMetal),
            "consent:policy:workspace-destroy"
        );
        assert_eq!(
            tok(&["rm", "-rf", "target/x"], HostKind::BareMetal),
            "ok:policy:allow:default"
        );
        assert_eq!(
            tok(&["rm", "/etc/x"], HostKind::BareMetal),
            "ok:policy:allow:default"
        );
    }

    #[test]
    fn force_push_to_a_protected_ref_needs_consent() {
        assert_eq!(
            tok(
                &["git", "push", "--force", "origin", "linux-next"],
                HostKind::BareMetal
            ),
            "consent:policy:force-push"
        );
        assert_eq!(
            tok(
                &["git", "push", "origin", "+HEAD:refs/heads/main"],
                HostKind::BareMetal
            ),
            "consent:policy:force-push"
        );
        assert_eq!(
            tok(
                &["git", "push", "--force", "origin", "work/1443-isrk"],
                HostKind::BareMetal
            ),
            "ok:policy:allow:default"
        );
        assert_eq!(
            tok(
                &["git", "push", "origin", "linux-next"],
                HostKind::BareMetal
            ),
            "ok:policy:allow:default"
        );
    }

    #[test]
    fn host_kind_report_names_the_decision_and_its_evidence() {
        use MarkerState::{Absent, Untrusted, Valid};
        const FORGE: &str = "image=\"localhost/tillandsias-forge:v56.11.28.1\"\n";
        const REC: &str =
            "kind=forge\nimage=localhost/tillandsias-forge:v56.11.28.1\nversion=56.11.28.1\n";
        let has = |lines: &[String], l: &str| lines.iter().any(|x| x == l);
        let notes = |lines: &[String]| lines.iter().filter(|x| x.starts_with("note=")).count();

        // Valid marker + agreeing record: forge, decided by the marker, no notes.
        let r = host_kind_report(None, Some(FORGE), Valid, Some(REC));
        for l in [
            "kind=forge",
            "source=marker",
            "marker=valid",
            "record=present",
            "record_kind=forge",
            "record_image=localhost/tillandsias-forge:v56.11.28.1",
            "record_version=56.11.28.1",
            "containerenv_image=localhost/tillandsias-forge:v56.11.28.1",
            "env_host_kind=unset",
        ] {
            assert!(has(&r, l), "missing {l}: {r:?}");
        }
        assert_eq!(notes(&r), 0, "{r:?}");
        assert_eq!(r.last().unwrap(), "ok:policy-host-kind:forge:marker");

        // Untrusted marker: not a forge, and the reason is printed.
        let r = host_kind_report(None, None, Untrusted("writable"), None);
        assert!(has(&r, "kind=bare-metal") && has(&r, "marker=untrusted:writable"));
        assert!(has(&r, "record=absent") && has(&r, "containerenv_image=absent"));
        assert!(
            r.iter()
                .any(|l| l.starts_with("note=") && l.contains("untrusted (writable)"))
        );
        assert_eq!(r.last().unwrap(), "ok:policy-host-kind:bare-metal:default");

        // A record without the marker is reported and ignored.
        let r = host_kind_report(None, Some(FORGE), Absent, Some(REC));
        assert!(has(&r, "kind=bare-metal") && has(&r, "marker=absent"));
        assert!(
            r.iter()
                .any(|l| l.starts_with("note=") && l.contains("present without the forge marker"))
        );
        assert!(
            r.iter()
                .any(|l| l.starts_with("note=") && l.contains("image name alone"))
        );
        assert_eq!(notes(&r), 2, "{r:?}");

        // The env disagreeing with a valid marker: still forge, the note names it.
        let r = host_kind_report(Some("bare-metal"), Some(FORGE), Valid, Some(REC));
        assert!(has(&r, "kind=forge") && has(&r, "env_host_kind=bare-metal"));
        assert!(
            r.iter()
                .any(|l| l
                    == "note=TILLANDSIAS_HOST_KIND=bare-metal but the forge marker is present")
        );
        // ...and a self-declared forge without the marker is refused, with a note.
        let r = host_kind_report(Some("forge"), None, Absent, None);
        assert!(has(&r, "kind=bare-metal"));
        assert!(
            r.iter()
                .any(|l| l.starts_with("note=") && l.contains("not self-declared"))
        );

        // The record disagreeing with the marker on kind and image.
        let bad = "kind=other\nimage=localhost/elsewhere:v1\n";
        let r = host_kind_report(None, Some(FORGE), Valid, Some(bad));
        assert!(
            has(&r, "kind=forge") && has(&r, "record_kind=other") && has(&r, "record_version=none")
        );
        assert_eq!(notes(&r), 2, "{r:?}");
    }

    #[test]
    fn a_forge_is_not_self_declared() {
        use MarkerState::{Absent, Untrusted, Valid};
        const FORGE: &str = "engine=\"podman-5.8.7\"\nname=\"forge-x\"\nimage=\"localhost/tillandsias-forge:v0.5.1\"\nrootless=1\n";
        const TOOLBOX: &str = "engine=\"podman-5.8.7\"\nname=\"tillandsias-builder\"\nimage=\"registry.fedoraproject.org/fedora-toolbox:44\"\nrootless=1\n";
        let r = read_host_kind_from(Some("forge"), None, Absent, None);
        assert_eq!(r.kind, HostKind::BareMetal);
        assert!(r.disagreement.is_some());
        // 2354-5biy: the image name alone no longer makes a forge.
        let r = read_host_kind_from(None, Some(FORGE), Absent, None);
        assert_eq!(r.kind, HostKind::BareMetal);
        assert!(r.disagreement.is_some());
        let r = read_host_kind_from(Some("forge"), Some(FORGE), Absent, None);
        assert_eq!(r.kind, HostKind::BareMetal);
        assert_eq!(
            read_host_kind_from(None, None, Absent, None).kind,
            HostKind::BareMetal
        );
        // Presence is not evidence: a toolbox, an empty record, a base stage.
        let r = read_host_kind_from(None, Some(TOOLBOX), Absent, None);
        assert_eq!((r.kind, r.source), (HostKind::BareMetal, "container-other"));
        let r = read_host_kind_from(Some("forge"), Some(TOOLBOX), Absent, None);
        assert_eq!(r.kind, HostKind::BareMetal);
        assert!(r.disagreement.is_some());
        assert_eq!(
            read_host_kind_from(None, Some(""), Absent, None).kind,
            HostKind::BareMetal
        );
        // An untrusted marker (a user-owned or writable file) is not evidence.
        let r = read_host_kind_from(
            Some("forge"),
            Some(FORGE),
            Untrusted("not-root-owned"),
            None,
        );
        assert_eq!(r.kind, HostKind::BareMetal);
        assert!(r.disagreement.unwrap().contains("untrusted"));
        // The marker decides, and a contrary variable is reported, not obeyed.
        let r = read_host_kind_from(Some("bare-metal"), Some(FORGE), Valid, None);
        assert_eq!((r.kind, r.source), (HostKind::Forge, "marker"));
        assert!(r.disagreement.is_some());
        assert!(is_forge_image("tillandsias-forge"));
        assert!(is_forge_image(
            "localhost/tillandsias-forge:latest@sha256:ab"
        ));
        assert!(!is_forge_image("localhost/tillandsias-forge-base:v1"));
        assert!(!is_forge_image("docker.io/evil/not-tillandsias-forge:v1"));
        assert_eq!(
            read_host_kind_from(Some("ci"), None, Absent, None).kind,
            HostKind::Ci
        );
    }

    // ── 2354-5biy exit criteria (operator ruling 2026-11-27) ────────────────
    const LAUNCH: &str = "kind=forge\nimage=localhost/tillandsias-forge:v0.5.1\nversion=0.5.1\nproject=tillandsias\nlaunch_id=abc\n";

    #[test]
    fn an_unprivileged_forge_reports_forge_from_the_marker_alone() {
        // podman exec / queue.submit: no variable, no image in the record,
        // no launch record. The marker alone decides.
        let r = read_host_kind_from(None, Some("rootless=1\n"), MarkerState::Valid, None);
        assert_eq!((r.kind, r.source), (HostKind::Forge, "marker"));
        assert!(r.disagreement.is_none());
        let r = read_host_kind_from(None, None, MarkerState::Valid, Some(LAUNCH));
        assert_eq!(r.kind, HostKind::Forge);
        assert!(r.disagreement.is_none(), "{:?}", r.disagreement);
    }

    #[test]
    fn a_launch_record_must_agree_with_the_marker() {
        const CENV: &str = "image=\"localhost/tillandsias-forge:v0.5.2\"\n";
        let r = read_host_kind_from(None, Some(CENV), MarkerState::Valid, Some(LAUNCH));
        assert_eq!(r.kind, HostKind::Forge);
        assert!(r.disagreement.unwrap().contains("names image"));
        let r = read_host_kind_from(None, None, MarkerState::Valid, Some("kind=bare-metal\n"));
        assert_eq!(r.kind, HostKind::Forge);
        assert!(r.disagreement.unwrap().contains("kind=bare-metal"));
    }

    #[test]
    fn bare_metal_with_a_forged_record_and_no_marker_stays_bare_metal() {
        let r = read_host_kind_from(None, None, MarkerState::Absent, Some(LAUNCH));
        assert_eq!(r.kind, HostKind::BareMetal);
        assert!(r.disagreement.unwrap().contains("not forge evidence"));
        let r = read_host_kind_from(Some("forge"), None, MarkerState::Absent, Some(LAUNCH));
        assert_eq!(r.kind, HostKind::BareMetal);
    }

    #[test]
    fn hard_reset_is_denied_in_a_marked_forge_with_the_variable_unset() {
        let kind = read_host_kind_from(None, None, MarkerState::Valid, None).kind;
        let d = floor_decide(&req(&["tillandsias-tray", "--reset-guest"], kind), &[])
            .expect("the floor answers a reset");
        assert_eq!(d.token, "refused:policy:hard-reset:not-grantable-in-forge");
    }

    #[test]
    fn the_in_forge_grant_refusal_holds_with_the_variable_unset() {
        let kind = read_host_kind_from(None, None, MarkerState::Valid, None).kind;
        assert_eq!(
            grant_refusal(None, kind),
            Some("refused:consent:not-grantable-in-forge")
        );
    }

    #[cfg(unix)]
    #[test]
    fn marker_state_trusts_only_a_root_owned_unwritable_file() {
        use std::os::unix::fs::PermissionsExt;
        let dir = tempfile::tempdir().unwrap();
        let p = dir.path().join("forge");
        assert_eq!(marker_state(&p), MarkerState::Absent);
        std::fs::write(&p, "kind=forge\n").unwrap();
        std::fs::set_permissions(&p, std::fs::Permissions::from_mode(0o444)).unwrap();
        // The test runs unprivileged, so the file it wrote is not root's.
        assert_eq!(marker_state(&p), MarkerState::Untrusted("not-root-owned"));
        let l = dir.path().join("link");
        std::os::unix::fs::symlink(&p, &l).unwrap();
        assert_eq!(
            marker_state(&l),
            MarkerState::Untrusted("not-a-regular-file")
        );
        // A root-owned file with the wrong content is not the marker either.
        let etc = Path::new("/etc/hostname");
        if let Ok(m) = std::fs::metadata(etc) {
            use std::os::unix::fs::MetadataExt;
            if m.uid() == 0 && m.mode() & 0o222 == 0 {
                assert_eq!(marker_state(etc), MarkerState::Untrusted("content"));
            }
        }
    }
    #[test]
    fn a_seed_that_loosens_is_refused_whole_and_one_that_tightens_applies() {
        let loosen = "version: 1\nrules:\n  - id: let-me\n    program: gh\n    args: [auth, refresh]\n    decision: allow\n";
        let s = parse_seed(loosen).unwrap();
        assert_eq!(
            check_cannot_loosen(&s, &prot(), Path::new("/work/repo")),
            Err("cannot-loosen:no-credential-mutation".into())
        );
        let by_id = "version: 1\nrules:\n  - id: soft-reset\n    program: podman\n    args: [system, reset]\n    decision: allow\n    host_kinds: [forge]\n";
        let s = parse_seed(by_id).unwrap();
        assert_eq!(
            check_cannot_loosen(&s, &prot(), Path::new("/work/repo")),
            Err("cannot-loosen:soft-reset".into())
        );
        let tighten = "version: 1\nrules:\n  - id: no-soft-reset-in-forge\n    program: podman\n    args: [system, reset]\n    decision: deny\n    host_kinds: [forge]\n";
        let s = parse_seed(tighten).unwrap();
        assert!(check_cannot_loosen(&s, &prot(), Path::new("/work/repo")).is_ok());
        let d = evaluate(
            &req(&["podman", "system", "reset", "--force"], HostKind::Forge),
            Some(&s),
            &prot(),
        );
        assert_eq!(d.token, "refused:policy:no-soft-reset-in-forge");
    }

    #[test]
    fn a_looser_seed_rule_cannot_win_at_evaluation_either() {
        // Belt and braces: even a seed that skipped the load check cannot loosen.
        let s = Seed {
            default: DefaultPolicy::Allow,
            rules: vec![SeedRule {
                id: "x".into(),
                program: "gh".into(),
                args: vec!["auth".into()],
                any_arg: vec![],
                decision: Strictness::Allow,
                host_kinds: vec![],
                why: None,
                remedy: None,
            }],
        };
        let d = evaluate(
            &req(&["gh", "auth", "login"], HostKind::BareMetal),
            Some(&s),
            &prot(),
        );
        assert_eq!(d.token, "refused:policy:no-credential-mutation");
    }

    #[test]
    fn default_deny_names_the_rule_to_add_and_quiet_days_does_not_flip() {
        let s = parse_seed("version: 1\ndefault: deny\n").unwrap();
        let d = evaluate(&req(&["make"], HostKind::BareMetal), Some(&s), &prot());
        assert_eq!(d.token, "refused:policy:default-deny");
        assert!(d.remedy.unwrap().contains("make"));
        let s = parse_seed("version: 1\ndefault: {deny_after_quiet_days: 14}\n").unwrap();
        assert_eq!(s.default, DefaultPolicy::DenyAfterQuietDays(14));
        assert_eq!(
            evaluate(&req(&["make"], HostKind::BareMetal), Some(&s), &prot()).token,
            "ok:policy:allow:default"
        );
        assert!(parse_seed("version: 1\ndefault: {deny_after_quiet_days: 0}\n").is_err());
        assert!(parse_seed("version: 1\nbogus: 1\n").is_err());
    }

    #[test]
    fn tokens_never_reach_refusal_text() {
        let d = evaluate(
            &req(
                &["bash", "-c", "echo ghp_abcdefghijklmnopqrstuvwxyz0123"],
                HostKind::BareMetal,
            ),
            None,
            &prot(),
        );
        let r = d.remedy.unwrap();
        assert!(!r.contains("ghp_abc"), "{r}");
        assert!(r.contains("<redacted:token>"), "{r}");
    }

    // ── consent (order 1443-9f5w) ───────────────────────────────────────────

    fn ctx(dir: &Path, evidence: HostKind) -> ConsentCtx {
        ConsentCtx {
            dir: dir.to_path_buf(),
            host: "hosta".into(),
            now: chrono::DateTime::parse_from_rfc3339("2026-09-28T12:00:00Z")
                .unwrap()
                .with_timezone(&chrono::Utc),
            evidence,
            skill: None,
            reset_ok: None,
        }
    }
    fn sv(a: &[&str]) -> Vec<String> {
        a.iter().map(|s| s.to_string()).collect()
    }
    const HARD: &[&str] = &["wsl", "--unregister", "tillandsias"];
    const SOFT: &[&str] = &["podman", "system", "reset", "--force"];

    fn resolve(argv: &[&str], c: &ConsentCtx) -> Decision {
        let r = req(argv, HostKind::BareMetal);
        let d = decide(&r, None, &prot());
        resolve_consent(&r, d, c)
    }

    #[test]
    fn a_token_approves_one_run_of_its_exact_argv_and_a_replay_asks_again() {
        let t = tempfile::tempdir().unwrap();
        let c = ctx(t.path(), HostKind::BareMetal);
        assert_eq!(resolve(HARD, &c).token, "consent:policy:hard-reset");
        let (path, until) = consent_grant(&c, "hard-reset", &sv(HARD), 1800).unwrap();
        assert_eq!(until.to_rfc3339(), "2026-09-28T12:30:00+00:00");
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = std::fs::metadata(&path).unwrap().permissions().mode() & 0o777;
            assert_eq!(mode, 0o600);
        }
        let d = resolve(HARD, &c);
        assert_eq!(d.token, "ok:policy:hard-reset:consented");
        assert_eq!(consent_source(&d), Some("token"));
        assert!(!path.exists(), "a spent token is gone");
        let again = resolve(HARD, &c);
        assert_eq!(again.token, "consent:policy:hard-reset");
        assert_eq!(again.exit_code(), EXIT_CONSENT);
        assert!(
            again
                .why
                .unwrap()
                .contains("already spent at 2026-09-28T12:00:00Z")
        );
    }

    #[test]
    fn a_different_argv_is_refused_by_name_and_the_token_survives_for_its_own_run() {
        let t = tempfile::tempdir().unwrap();
        let c = ctx(t.path(), HostKind::BareMetal);
        let (path, _) = consent_grant(&c, "hard-reset", &sv(HARD), 1800).unwrap();
        let d = resolve(&["wsl", "--unregister", "other-distro"], &c);
        assert_eq!(d.token, "refused:consent:invalid:argv-mismatch");
        assert_eq!(d.exit_code(), EXIT_DENY);
        assert!(
            d.remedy
                .unwrap()
                .contains("consent grant hard-reset -- wsl --unregister other-distro")
        );
        assert!(path.exists());
        assert_eq!(resolve(HARD, &c).token, "ok:policy:hard-reset:consented");
    }

    #[test]
    fn a_foreign_host_or_expired_token_is_refused_and_deleted() {
        let t = tempfile::tempdir().unwrap();
        let mut other = ctx(t.path(), HostKind::BareMetal);
        other.host = "hostb".into();
        let (p1, _) = consent_grant(&other, "hard-reset", &sv(HARD), 1800).unwrap();
        let c = ctx(t.path(), HostKind::BareMetal);
        assert_eq!(
            resolve(HARD, &c).token,
            "refused:consent:invalid:foreign-host"
        );
        assert!(!p1.exists());

        let (p2, _) = consent_grant(&c, "hard-reset", &sv(HARD), 60).unwrap();
        let mut later = c.clone();
        later.now += chrono::Duration::seconds(61);
        assert_eq!(
            resolve(HARD, &later).token,
            "refused:consent:invalid:expired"
        );
        assert!(!p2.exists());
    }

    #[test]
    fn a_token_is_never_honoured_without_bare_metal_evidence() {
        let t = tempfile::tempdir().unwrap();
        let bare = ctx(t.path(), HostKind::BareMetal);
        let (path, _) = consent_grant(
            &bare,
            "workspace-destroy",
            &sv(&["rm", "-rf", "/srv/x"]),
            1800,
        )
        .unwrap();
        let in_forge = ctx(t.path(), HostKind::Forge);
        let r = req(&["rm", "-rf", "/srv/x"], HostKind::BareMetal);
        let d = resolve_consent(&r, decide(&r, None, &prot()), &in_forge);
        assert_eq!(d.token, "consent:policy:workspace-destroy");
        // Nor on the strength of a CLAIMED kind: the evidence says bare metal
        // but the request says ci.
        let r_ci = req(&["rm", "-rf", "/srv/x"], HostKind::Ci);
        let d = resolve_consent(&r_ci, decide(&r_ci, None, &prot()), &bare);
        assert_eq!(d.strictness, Strictness::Consent);
        assert!(path.exists(), "an unhonoured token is not spent");
        // Hard reset in a forge is a floor DENY, which no token reaches.
        let r_f = req(HARD, HostKind::Forge);
        let d = resolve_consent(&r_f, decide(&r_f, None, &prot()), &in_forge);
        assert_eq!(d.token, "refused:policy:hard-reset:not-grantable-in-forge");
    }

    #[test]
    fn the_smoke_skill_env_preauthorises_soft_reset_only() {
        let t = tempfile::tempdir().unwrap();
        let mut c = ctx(t.path(), HostKind::BareMetal);
        c.reset_ok = Some("1".into());
        assert_eq!(
            resolve(SOFT, &c).token,
            "consent:policy:soft-reset",
            "no skill: asks"
        );
        c.skill = Some("some-other-skill".into());
        assert_eq!(resolve(SOFT, &c).token, "consent:policy:soft-reset");
        for s in REGISTERED_SMOKE_SKILLS {
            c.skill = Some(s.into());
            let d = resolve(SOFT, &c);
            assert_eq!(d.token, "ok:policy:soft-reset:env-preauthorised");
            assert_eq!(consent_source(&d), Some("env"));
            assert_eq!(
                resolve(HARD, &c).token,
                "consent:policy:hard-reset",
                "never hard-reset"
            );
            assert_eq!(
                resolve(&["rm", "-rf", "/srv/x"], &c).token,
                "consent:policy:workspace-destroy"
            );
        }
        c.reset_ok = Some("0".into());
        assert_eq!(
            resolve(SOFT, &c).token,
            "consent:policy:soft-reset",
            "=0 opts out"
        );
    }

    /// ORDER 2444-vn38 (from 1467-c8qg's arm 2). The grant takes its forge
    /// evidence from `ConsentCtx::from_env(workspace)`, and `grant_refusal`
    /// refuses a forge. A workspace holding a planted forge marker must give the
    /// same evidence as an empty one, so planting cannot turn a bare-metal grant
    /// into `not-grantable-in-forge`. The Lua fixture cannot run the grant (its
    /// door refuses self-consent before spawning), so the property is held here,
    /// on the grant's own evidence path. It holds in any regime, but it can go
    /// red only where the host itself is not a forge (in a forge both sides read
    /// forge). The red control (a read_host_kind that trusts <root>/etc/tillandsias/forge)
    /// was run under `unshare -rm` with a tmpfs over /etc: FAILED as it should.
    #[test]
    fn a_planted_workspace_marker_does_not_change_the_grants_evidence() {
        let planted = tempfile::tempdir().unwrap();
        let empty = tempfile::tempdir().unwrap();
        std::fs::write(
            planted.path().join(".forge-startup-context.md"),
            "# Forge Startup Context\n\n**Project**: planted\n",
        )
        .unwrap();
        std::fs::create_dir_all(planted.path().join("etc/tillandsias")).unwrap();
        std::fs::write(planted.path().join("etc/tillandsias/forge"), "kind=forge\n").unwrap();
        let p = ConsentCtx::from_env(planted.path()).evidence;
        let e = ConsentCtx::from_env(empty.path()).evidence;
        assert_eq!(
            p, e,
            "a planted workspace changed the grant's host-kind evidence"
        );
        assert_eq!(
            grant_refusal(None, p),
            grant_refusal(None, e),
            "a planted workspace changed whether the grant is refused"
        );
    }

    #[test]
    fn minting_is_refused_in_a_forge_or_ci_by_variable_or_evidence() {
        assert_eq!(
            grant_refusal(Some("forge"), HostKind::BareMetal),
            Some("refused:consent:not-grantable-in-forge")
        );
        assert_eq!(
            grant_refusal(None, HostKind::Forge),
            Some("refused:consent:not-grantable-in-forge")
        );
        assert_eq!(
            grant_refusal(Some("bare-metal"), HostKind::Forge),
            Some("refused:consent:not-grantable-in-forge")
        );
        assert_eq!(
            grant_refusal(Some("ci"), HostKind::Ci),
            Some("refused:consent:not-grantable-in-ci")
        );
        assert_eq!(grant_refusal(None, HostKind::BareMetal), None);
    }

    #[test]
    fn an_agent_door_cannot_mint_consent() {
        for a in [
            &[
                "tillandsias-plan",
                "policy",
                "consent",
                "grant",
                "hard-reset",
                "--",
                "wsl",
            ][..],
            &[
                "/x/target/release/tillandsias-plan",
                "--index",
                "p",
                "policy",
                "consent",
                "grant",
            ],
        ] {
            for k in HostKind::ALL {
                assert_eq!(tok(a, k), "refused:policy:no-self-consent", "{a:?} {k:?}");
            }
        }
        assert_eq!(
            tok(
                &["tillandsias-plan", "policy", "eval", "--", "git", "status"],
                HostKind::BareMetal
            ),
            "ok:policy:allow:default"
        );
    }

    #[test]
    fn consent_source_names_all_three_ways_and_nothing_else() {
        let t = tempfile::tempdir().unwrap();
        let c = ctx(t.path(), HostKind::Forge);
        let r = req(SOFT, HostKind::Forge);
        let d = resolve_consent(&r, decide(&r, None, &prot()), &c);
        assert_eq!(consent_source(&d), Some("forge-policy"));
        assert_eq!(
            consent_source(&decide(
                &req(&["git", "status"], HostKind::Forge),
                None,
                &prot()
            )),
            None
        );
        assert_eq!(
            consent_source(&decide(&req(HARD, HostKind::BareMetal), None, &prot())),
            None
        );
    }

    // ── fixture scope (order 1443-fpck) ─────────────────────────────────────

    fn fixture_repo() -> (tempfile::TempDir, PathBuf, FixtureScope) {
        let t = tempfile::tempdir().unwrap();
        let root = t.path().canonicalize().unwrap();
        std::fs::create_dir_all(root.join("repo/.git")).unwrap();
        std::fs::create_dir_all(root.join("repo/scratch/inner/.git")).unwrap();
        let scope = FixtureScope {
            roots: vec![root.join("repo/scratch")],
            git_dirs: vec![root.join("repo/.git")],
        };
        (t, root, scope)
    }
    fn freq(argv: &[&str], cwd: &Path) -> Request {
        Request {
            argv: argv.iter().map(|s| s.to_string()).collect(),
            cwd: cwd.to_path_buf(),
            workspace: cwd.to_path_buf(),
            host_kind: HostKind::BareMetal,
            regime: "fixture".into(),
            caller: "test".into(),
            env: Vec::new(),
            script: None,
        }
    }

    #[test]
    fn a_fixture_write_into_the_git_dir_or_out_of_scope_is_refused() {
        let (_t, root, scope) = fixture_repo();
        let d =
            fixture_write_decision(&root.join("repo/.git/tillandsias-gate-stamp"), &scope).unwrap();
        assert_eq!(d.token, "refused:policy:fixture-writes-outside-scope");
        assert!(d.why.unwrap().contains("real checkout's git dir"));
        // `..` cannot walk back into it.
        let sneaky = root.join("repo/scratch/../.git/x");
        assert!(fixture_write_decision(&sneaky, &scope).is_some());
        assert!(fixture_write_decision(&root.join("repo/elsewhere"), &scope).is_some());
        assert!(fixture_write_decision(&root.join("repo/scratch/new/file"), &scope).is_none());
        // A scratch repo's own git dir inside the scope is the fixture's own.
        assert!(
            fixture_write_decision(&root.join("repo/scratch/inner/.git/stamp"), &scope).is_none()
        );
    }

    #[test]
    fn fixture_argv_rules_target_the_real_repo_only() {
        let (_t, root, scope) = fixture_repo();
        let repo = root.join("repo");
        let inner = root.join("repo/scratch/inner");
        let stamp = ["bash", "scripts/gate-stamp.sh", "write", "--scope", "full"];
        assert_eq!(
            fixture_decide(&freq(&stamp, &repo), &scope)
                .unwrap()
                .rule_id,
            "fixture-gate-stamp-write"
        );
        assert!(fixture_decide(&freq(&stamp, &inner), &scope).is_none());
        assert!(
            fixture_decide(
                &freq(&["bash", "scripts/gate-stamp.sh", "verify"], &repo),
                &scope
            )
            .is_none()
        );
        for g in [
            &["git", "update-ref", "refs/heads/x", "HEAD"][..],
            &["git", "-c", "a=b", "push", "origin", "x"],
        ] {
            assert_eq!(
                fixture_decide(&freq(g, &repo), &scope).unwrap().rule_id,
                "fixture-writes-outside-scope",
                "{g:?}"
            );
            assert!(fixture_decide(&freq(g, &inner), &scope).is_none(), "{g:?}");
        }
        // -C redirects to the real repo from inside the scope.
        let via_c = ["git", "-C", "../..", "update-ref", "refs/heads/x", "HEAD"];
        assert!(fixture_decide(&freq(&via_c, &inner), &scope).is_some());
        assert!(fixture_decide(&freq(&["git", "status"], &repo), &scope).is_none());
        assert!(fixture_decide(&freq(&["rm", "-f", ".git/index.lock"], &repo), &scope).is_some());
        assert!(fixture_decide(&freq(&["rm", "-rf", "scratch/tmp"], &repo), &scope).is_none());
    }

    // ORDER 1760-nn6u. Measured on yoga 2026-10-17: `--git-dir <dir>` (two
    // arguments) and GIT_DIR in the child's environment wrote refs into the
    // protected git dir while `-C` and `--git-dir=` were refused. Every way of
    // telling git the directory must be judged the same.
    fn freq_env(argv: &[&str], cwd: &Path, env: &[(&str, &str)]) -> Request {
        let mut r = freq(argv, cwd);
        r.env = env
            .iter()
            .map(|(k, v)| (k.to_string(), v.to_string()))
            .collect();
        r
    }

    #[test]
    fn every_spelling_of_the_git_dir_is_judged_alike() {
        let (_t, root, scope) = fixture_repo();
        let inner = root.join("repo/scratch/inner");
        let real = root.join("repo/.git");
        let real_s = real.display().to_string();
        let denied = |r: Request| {
            fixture_decide(&r, &scope)
                .map(|d| d.rule_id)
                .unwrap_or_default()
                == "fixture-writes-outside-scope"
        };
        let gd_eq = format!("--git-dir={real_s}");
        let env_gd = format!("GIT_DIR={real_s}");
        let env_cd = format!("GIT_COMMON_DIR={real_s}");
        for (name, argv, env) in [
            (
                "-C",
                vec!["git", "-C", "../..", "update-ref", "refs/x", "HEAD"],
                vec![],
            ),
            (
                "--git-dir=",
                vec!["git", gd_eq.as_str(), "update-ref", "refs/x", "HEAD"],
                vec![],
            ),
            (
                "--git-dir <abs>",
                vec![
                    "git",
                    "--git-dir",
                    real_s.as_str(),
                    "update-ref",
                    "refs/x",
                    "HEAD",
                ],
                vec![],
            ),
            (
                "--git-dir <rel>",
                vec![
                    "git",
                    "--git-dir",
                    "../../.git",
                    "update-ref",
                    "refs/x",
                    "HEAD",
                ],
                vec![],
            ),
            (
                "--work-tree + --git-dir",
                vec![
                    "git",
                    "--work-tree",
                    "/tmp",
                    "--git-dir",
                    real_s.as_str(),
                    "update-ref",
                    "refs/x",
                    "HEAD",
                ],
                vec![],
            ),
            (
                "--work-tree hides the subcommand",
                vec![
                    "git",
                    "--work-tree",
                    "/tmp",
                    "-C",
                    "../..",
                    "update-ref",
                    "refs/x",
                    "HEAD",
                ],
                vec![],
            ),
            (
                "push via --git-dir <abs>",
                vec!["git", "--git-dir", real_s.as_str(), "push", "origin", "x"],
                vec![],
            ),
            (
                "env GIT_DIR (request env)",
                vec!["git", "update-ref", "refs/x", "HEAD"],
                vec![("GIT_DIR", real_s.as_str())],
            ),
            (
                "env GIT_COMMON_DIR (request env)",
                vec!["git", "update-ref", "refs/x", "HEAD"],
                vec![("GIT_COMMON_DIR", real_s.as_str())],
            ),
            (
                "`env GIT_DIR=x git …`",
                vec![
                    "env",
                    env_gd.as_str(),
                    "git",
                    "update-ref",
                    "refs/x",
                    "HEAD",
                ],
                vec![],
            ),
            (
                "`env -i GIT_COMMON_DIR=x git …`",
                vec![
                    "env",
                    "-i",
                    env_cd.as_str(),
                    "git",
                    "update-ref",
                    "refs/x",
                    "HEAD",
                ],
                vec![],
            ),
            (
                "`GIT_DIR=x git …` as argv",
                vec![env_gd.as_str(), "git", "update-ref", "refs/x", "HEAD"],
                vec![],
            ),
        ] {
            assert!(
                denied(freq_env(&argv, &inner, &env)),
                "{name}: {argv:?} env={env:?} was not refused"
            );
        }
        // The same spellings aimed at the fixture's OWN scratch repo are allowed.
        let own = inner.join(".git").display().to_string();
        let own_eq = format!("--git-dir={own}");
        for argv in [
            vec!["git", "update-ref", "refs/x", "HEAD"],
            vec!["git", own_eq.as_str(), "update-ref", "refs/x", "HEAD"],
            vec![
                "git",
                "--git-dir",
                own.as_str(),
                "update-ref",
                "refs/x",
                "HEAD",
            ],
            vec!["git", "--work-tree", "/tmp", "update-ref", "refs/x", "HEAD"],
        ] {
            assert!(
                fixture_decide(&freq(&argv, &inner), &scope).is_none(),
                "{argv:?}"
            );
        }
        assert!(
            fixture_decide(
                &freq_env(
                    &["git", "update-ref", "refs/x", "HEAD"],
                    &inner,
                    &[("GIT_DIR", own.as_str())]
                ),
                &scope
            )
            .is_none()
        );
        // A read is never refused, however the directory is named.
        assert!(
            fixture_decide(
                &freq(&["git", "--git-dir", real_s.as_str(), "log"], &inner),
                &scope
            )
            .is_none()
        );
    }

    #[test]
    fn a_bare_scratch_repo_inside_the_checkout_is_the_fixtures_own() {
        // The false positive: `git -C <bare repo>` was judged by walking up to
        // the first `.git`, which for a bare repo is the CHECKOUT's.
        let (_t, root, scope) = fixture_repo();
        let bare = root.join("repo/scratch/mirror.git");
        for d in ["objects", "refs"] {
            std::fs::create_dir_all(bare.join(d)).unwrap();
        }
        std::fs::write(bare.join("HEAD"), "ref: refs/heads/main\n").unwrap();
        let b = bare.display().to_string();
        let repo = root.join("repo");
        assert!(
            fixture_decide(
                &freq(
                    &["git", "-C", b.as_str(), "update-ref", "refs/x", "HEAD"],
                    &repo
                ),
                &scope
            )
            .is_none()
        );
        assert!(
            fixture_decide(
                &freq(&["git", "update-ref", "refs/x", "HEAD"], &bare),
                &scope
            )
            .is_none()
        );
        // A plain directory inside the checkout still resolves to the real repo.
        assert!(
            fixture_decide(
                &freq(
                    &["git", "-C", "scratch", "update-ref", "refs/x", "HEAD"],
                    &repo
                ),
                &scope
            )
            .is_some()
        );
    }

    #[test]
    fn a_seed_may_not_allow_a_fixture_rule() {
        let seed = parse_seed(
            "version: 1\nrules:\n  - id: fixture-gate-stamp-write\n    program: bash\n    decision: allow\n",
        )
        .unwrap();
        assert_eq!(
            check_cannot_loosen(&seed, &[], Path::new("/work/repo")),
            Err("cannot-loosen:fixture-gate-stamp-write".into())
        );
    }

    #[test]
    fn git_dirs_of_reads_a_linked_worktree_without_git() {
        let t = tempfile::tempdir().unwrap();
        let root = t.path().canonicalize().unwrap();
        let common = root.join("main/.git");
        let wt_gd = common.join("worktrees/wt");
        std::fs::create_dir_all(&wt_gd).unwrap();
        std::fs::write(wt_gd.join("commondir"), "../..\n").unwrap();
        std::fs::create_dir_all(root.join("wt/sub")).unwrap();
        std::fs::write(
            root.join("wt/.git"),
            format!("gitdir: {}\n", wt_gd.display()),
        )
        .unwrap();
        assert_eq!(git_dirs_of(&root.join("wt/sub")), vec![wt_gd, common]);
    }
}
