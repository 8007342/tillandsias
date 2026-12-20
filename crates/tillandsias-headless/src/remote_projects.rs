// @trace spec:remote-projects, spec:gh-auth-script
// @cheatsheet runtime/hashicorp-vault-tillandsias.md
//! GitHub project discovery and caching for tray's "Clone Project" feature.
//!
//! Queries GitHub API via `gh` inside the git image, filters projects based on
//! access, and caches results in memory with a 5-minute TTL to avoid repeated
//! container launches.

use serde::{Deserialize, Serialize};
use std::env;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, SystemTime, UNIX_EPOCH};
use tracing::{debug, warn};

/// Hard ceiling on a single containerized `gh` invocation. Cold container
/// create + Vault read + `gh auth login` + the GitHub API call realistically
/// finishes in a few seconds; anything past this is a stall (DNS/proxy/GitHub
/// hang). Without a bound, `command.output()` blocks the worker forever and —
/// because the tray latches `cloud_refresh_in_flight` for the duration — the
/// ☁️ Cloud submenu wedges on `(loading…)` and never refreshes again.
/// @trace spec:remote-projects, spec:tray-ux
const GH_INVOCATION_TIMEOUT: Duration = Duration::from_secs(25);

/// Budget for `gh repo clone` — unlike the metadata calls above it moves the
/// full repo pack, so it gets minutes, not seconds. Still bounded: a wedged
/// clone container must never hang the cloud-attach launch path forever.
/// @trace spec:remote-projects
const CLONE_INVOCATION_TIMEOUT: Duration = Duration::from_secs(600);

/// Cached GitHub project metadata.
#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct GitHubProject {
    pub name: String,
    pub owner: String,
    pub description: Option<String>,
    pub url: String,
    pub archived: bool,
}

impl GitHubProject {
    /// Canonical `owner/name` form (a.k.a. GitHub "name with owner" / NWO).
    ///
    /// This is the form accepted by `gh repo clone`. Note that
    /// [`Self::url`] is whatever the `gh api user/repos` JSON populated —
    /// for the `user/repos` endpoint that is the *API* URL
    /// (`https://api.github.com/repos/<owner>/<name>`), which `gh repo
    /// clone` cannot consume directly. Always prefer `nwo()` when invoking
    /// `gh repo clone`.
    pub fn nwo(&self) -> String {
        format!("{}/{}", self.owner, self.name)
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct CacheEntry {
    projects: Vec<GitHubProject>,
    cached_at: u64,
}

#[derive(Debug, Clone, Deserialize)]
struct GhRepoOwner {
    login: String,
}

#[derive(Debug, Clone, Deserialize)]
struct GhRepo {
    name: String,
    owner: GhRepoOwner,
    description: Option<String>,
    url: String,
    archived: bool,
}

const CACHE_TTL_SECS: u64 = 300;

static REMOTE_PROJECT_CACHE: OnceLock<Mutex<Option<CacheEntry>>> = OnceLock::new();

fn cache() -> &'static Mutex<Option<CacheEntry>> {
    REMOTE_PROJECT_CACHE.get_or_init(|| Mutex::new(None))
}

fn now_secs() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

fn is_cache_valid(cached_at: u64) -> bool {
    now_secs().saturating_sub(cached_at) < CACHE_TTL_SECS
}

const RUNTIME_VERSION: &str = include_str!("../../../VERSION");

fn git_image_tag() -> String {
    env::var("TILLANDSIAS_GIT_IMAGE").unwrap_or_else(|_| {
        // Fully-qualified, versioned tag matching what `tillandsias --init`
        // produces. A bare short name like `tillandsias-git:latest` would fail
        // under podman's `short-name-mode=enforcing` (e.g. Fedora Silverblue)
        // because there's no TTY to prompt for registry selection and no
        // `:latest` tag is ever produced.
        format!("localhost/tillandsias-git:v{}", RUNTIME_VERSION.trim())
    })
}

fn ensure_git_image_available(image: &str, debug: bool) -> Result<(), String> {
    #[cfg(test)]
    {
        let _ = image;
        let _ = debug;
        Ok(())
    }
    #[cfg(not(test))]
    {
        let root = crate::resolve_runtime_asset_root(RUNTIME_VERSION.trim(), debug)?;
        crate::ensure_image_exists(&root, "git", image, debug).map_err(|err| {
            format!("required git image {image} is absent and failed to build on demand: {err}")
        })
    }
}

/// Proxy-side counterpart of [`ensure_git_image_available`]: inert under
/// `cfg(test)` for the same reason, and separate from `crate::
/// ensure_proxy_running` on purpose.
///
/// Order 794-57bv. The git preflight above has been test-inert since it was
/// written, but the proxy preflight called `crate::ensure_proxy_running`
/// directly, so the same class walked back in through a different door: four
/// `remote_projects` unit tests reached the real image layer, `squid`'s
/// 6.9 -> 6.12 bump (782-9jfg) moved the proxy label, `ensure_image_exists`
/// saw `label_mismatch`, and all four raced the image's atomic rename. The
/// visible panic named a filesystem operation and never mentioned images.
///
/// The indirection is deliberate: `crate::ensure_proxy_running` also backs the
/// `Service::Proxy` satisfier and the `main.rs` startup chain, so a `cfg(test)`
/// arm inside IT would silently hollow out those tests too. Only this crate's
/// remote-project preflight is inert.
fn ensure_proxy_available(debug: bool) -> Result<(), String> {
    #[cfg(test)]
    {
        let _ = debug;
        Ok(())
    }
    #[cfg(not(test))]
    {
        crate::ensure_proxy_running(debug)
    }
}

/// Truncate a script body to a single-line preview suitable for an
/// `eprintln!` debug trace. Keeps roughly 80 chars so the diagnostic stays
/// glanceable.
fn debug_script_preview(script: &str) -> String {
    let flat: String = script.split_whitespace().collect::<Vec<_>>().join(" ");
    if flat.len() > 80 {
        // Walk back to the nearest char boundary so we never split a
        // multi-byte UTF-8 sequence. Our scripts are ASCII today, but
        // logs surface user-supplied target paths which can be UTF-8.
        let mut cut = 80;
        while cut > 0 && !flat.is_char_boundary(cut) {
            cut -= 1;
        }
        format!("{}…", &flat[..cut])
    } else {
        flat
    }
}

/// Print a redacted summary of a podman invocation. We never print the
/// token itself — only the secret *name* (which is fine to log) and a
/// truncated script preview. Extra args are echoed as-is.
fn debug_log_podman_invocation(
    op: &str,
    image: &str,
    secret_mounted: bool,
    script: &str,
    extra_args: &[&str],
) {
    eprintln!(
        "[tillandsias] gh: {op} image={image} secret_mounted={secret_mounted} script={:?}",
        debug_script_preview(script)
    );
    if !extra_args.is_empty() {
        // Args here are the positional `gh repo clone "$1" "$2"` arguments
        // (owner/name + target dir). Neither is sensitive.
        eprintln!("[tillandsias] gh: args={extra_args:?}");
    }
}

fn debug_log_podman_result(op: &str, status: &std::process::ExitStatus, stderr: &[u8]) {
    if status.success() {
        eprintln!("[tillandsias] gh: {op} ok status={status}");
    } else {
        let preview = String::from_utf8_lossy(stderr);
        let trimmed = if preview.len() > 400 {
            let mut cut = 400;
            while cut > 0 && !preview.is_char_boundary(cut) {
                cut -= 1;
            }
            format!("{}…", &preview[..cut])
        } else {
            preview.to_string()
        };
        eprintln!(
            "[tillandsias] gh: {op} FAILED status={status} stderr={:?}",
            trimmed.trim()
        );
    }
}

struct RemoteVaultLease {
    secret_name: String,
    #[cfg(feature = "vault")]
    _lease: Option<crate::vault_bootstrap::AppRoleSecretLease>,
}

impl RemoteVaultLease {
    fn acquire(debug: bool) -> Result<Self, String> {
        #[cfg(test)]
        {
            let _ = debug;
            Ok(Self {
                secret_name: "test-vault-token".to_string(),
                #[cfg(feature = "vault")]
                _lease: None,
            })
        }
        #[cfg(all(not(test), feature = "vault"))]
        {
            // Ensure Vault is online before minting the lease. Without this, a
            // Cloud-submenu open that lands before the tray's background vault
            // probe has finished would hit "Vault container is not running" and
            // surface a misleading "run --github-login" hint. @trace spec:remote-projects
            crate::vault_bootstrap::ensure_vault_running(debug)?;
            let instance = format!("remote-projects-{}", std::process::id());
            let lease =
                crate::vault_bootstrap::mint_approle_secret_lease("git-mirror", &instance, debug)?;
            let secret_name = lease.secret_name().to_string();
            Ok(Self {
                secret_name,
                _lease: Some(lease),
            })
        }
        #[cfg(all(not(test), not(feature = "vault")))]
        {
            let _ = debug;
            Err("vault feature not compiled; remote GitHub projects require Vault".to_string())
        }
    }

    fn mount_arg(&self) -> String {
        // uid/gid ownership is load-bearing — see GIT_VAULT_TOKEN_SECRET_OPTS:
        // without it the git user can't read the root-owned 0400 secret and the
        // containerized `gh` fetch gets no GitHub token. @trace spec:remote-projects
        crate::vault_bootstrap::runtime_secret_volume(
            &self.secret_name,
            crate::GIT_VAULT_TOKEN_SECRET_OPTS,
        )
    }
}

/// The GitHub due-check before a gh call (1776-74hj). Inert under test, like
/// the lease: the tests never reach a live Vault.
fn github_token_fresh_before_gh(debug: bool) {
    #[cfg(all(not(test), feature = "vault"))]
    crate::vault_bootstrap::github_token_check_before_use(
        || crate::vault_bootstrap::github_token_due_check_live(debug),
        debug,
    );
    #[cfg(any(test, not(feature = "vault")))]
    let _ = debug;
}

// The hand-rolled `run_command_with_timeout` that lived here was deleted by
// order 714-4r6w: `SyncPodmanCommand::output_bounded` now provides the same
// thing for every podman call rather than for these two. Its design was the
// right one and was kept — drain stdout/stderr on dedicated threads so a large
// response cannot deadlock the wait loop, kill and reap on expiry, and do NOT
// join the readers on the timeout path. That last detail was independently
// rediscovered when the shared implementation hung its own test on a stub whose
// grandchild still held the pipe.

fn run_git_image_shell(script: &str, extra_args: &[&str], debug: bool) -> Result<String, String> {
    let image = git_image_tag();
    ensure_git_image_available(&image, debug)?;
    let vault_lease = RemoteVaultLease::acquire(debug)?;
    let vault_mount = vault_lease.mount_arg();
    // Order 1776-74hj: the lease has ensured Vault, so rotate a due token now,
    // before gh reads it, rather than wait for the scheduler's retry.
    github_token_fresh_before_gh(debug);
    // The gh call egresses through squid; self-heal a dead proxy (VM restart,
    // squid segfault — Exited(139) observed 2026-07-02) instead of failing
    // every probe/list until some other flow restarts it. Cheap fast-path
    // when the proxy is already up. Placed AFTER the lease acquire because
    // vault churn during acquire can tear the proxy down.
    // @trace spec:proxy-container, plan/issues/wire-tray-cloud-attach-2026-07-01.md
    ensure_proxy_available(debug)?;
    if debug {
        debug_log_podman_invocation("run_git_image_shell", &image, true, script, extra_args);
    }
    let mut command = tillandsias_podman::podman_cmd_sync();
    command.args([
        "run",
        "--rm",
        "--volume",
        &vault_mount,
        "--network",
        // Order 606-9wqd: enclave-only. This was dual-homed for "the direct
        // GitHub push", but the proxy env set below already routes that push,
        // and the egress leg is plain NAT with no destination scoping — measured
        // on two hosts, it reaches example.com and pypi.org just as readily as
        // api.github.com.
        //
        // The historical note said a proxied attempt "never resolved on a clean
        // rootless runtime". That was the old `bridge` name failing to RESOLVE,
        // not proof that proxying git is impossible: verified at runtime that
        // `git ls-remote` against GitHub succeeds from this exact posture while
        // non-allowlisted destinations are refused.
        "tillandsias-enclave",
        "--cap-drop=ALL",
        "--security-opt=no-new-privileges",
        "--security-opt=label=disable",
        "--userns=keep-id",
        "--env",
        "VAULT_ADDR=https://vault:8200",
        "--env",
        "CURL_CA_BUNDLE=/etc/tillandsias/ca.crt",
        "--volume",
        &format!(
            "{}/intermediate.crt:/etc/tillandsias/ca.crt:ro",
            tillandsias_core::ca_path::ca_dir()
        ),
    ]);
    // Pass the proxy env explicitly so `vault` is in no_proxy and vault-cli's
    // curl reaches https://vault:8200 directly. The global containers.conf
    // `[engine] env` on already-initialized hosts may carry a stale no_proxy
    // (written before the move to Vault service DNS) that omits `vault`; the
    // per-container --env overrides it. Without this, the Vault read fails with
    // "Could not resolve proxy: proxy".
    // @trace spec:proxy-container, plan/issues/vault-service-dns-no-proxy-2026-06-27.md
    let no_proxy = crate::enclave_no_proxy();
    command.args([
        "--env",
        "http_proxy=http://proxy:3128",
        "--env",
        "https_proxy=http://proxy:3128",
        "--env",
        "HTTP_PROXY=http://proxy:3128",
        "--env",
        "HTTPS_PROXY=http://proxy:3128",
        "--env",
        &format!("no_proxy={no_proxy}"),
        "--env",
        &format!("NO_PROXY={no_proxy}"),
    ]);
    command.args(["--entrypoint", "/bin/sh", &image, "-ceu", script, "gh"]);
    command.args(extra_args);

    // Order 714-4r6w: the wrapper now owns the bounded wait, so this call site
    // keeps its explicit budget but stops hand-rolling the enforcement.
    let output = command
        .output_bounded(GH_INVOCATION_TIMEOUT)
        .map_err(|e| format!("run_git_image_shell: {e}"))?;

    if debug {
        debug_log_podman_result("run_git_image_shell", &output.status, &output.stderr);
    }

    if !output.status.success() {
        let stderr = String::from_utf8_lossy(&output.stderr);
        return Err(format!(
            "containerized gh exited with status {}: {}",
            output.status,
            stderr.trim()
        ));
    }

    Ok(String::from_utf8_lossy(&output.stdout).to_string())
}

/// Probe GitHub auth end-to-end inside a container. Returns the GitHub login
/// name on success. Proves both that the token is present in Vault AND that it
/// is accepted by the GitHub API — a key-existence check alone cannot do this.
///
/// Uses the same containerized pattern as `fetch_github_projects` but hits only
/// `gh api user` (fast, ~1s) rather than the full repos endpoint.
///
/// @trace spec:tillandsias-vault, plan/issues/vault-credential-host-exposure-audit-2026-06-27.md
pub fn probe_github_username(debug: bool) -> Option<String> {
    let script = r#"
set -eu
export GH_PROMPT_DISABLED=1
TOKEN="$(vault-cli read -field=token secret/github/token)"
if [ -z "$TOKEN" ]; then
  echo "github token missing in Vault; run tillandsias --github-login" >&2
  exit 2
fi
printf '%s\n' "$TOKEN" | gh auth login --hostname github.com --with-token >/dev/null
gh api user --jq '[(.id|tostring), .login, (.name // "")] | @tsv'
"#;
    match run_git_image_shell(script, &[], debug) {
        // Order 1453-7rzd: the same one `/user` call now also yields the id and
        // display name the forge git identity is built from. The result is
        // cached on the host (public fields only, never the token) so a forge
        // launch reads it without a second container run.
        Ok(out) => {
            let user = crate::parse_app_user(out.trim())?;
            if let Some(path) = crate::app_user_cache_path() {
                let line = format!(
                    "{}\t{}\t{}\n",
                    user.id,
                    user.login,
                    user.name.as_deref().unwrap_or("")
                );
                if let Err(e) = std::fs::write(&path, line)
                    && debug
                {
                    eprintln!(
                        "[tillandsias] could not cache the App user at {}: {e}",
                        path.display()
                    );
                }
            }
            Some(user.login)
        }
        Err(e) => {
            if debug {
                eprintln!("[tillandsias] probe_github_username failed: {e}");
            }
            None
        }
    }
}

/// Definitive auth check: returns `true` iff the GitHub token in Vault is
/// present and accepted by the GitHub API. Launches a short-lived container —
/// use `vault_bootstrap::is_github_key_present` for high-frequency poll loops.
///
/// @trace spec:tillandsias-vault, spec:tray-minimal-ux
pub fn is_github_logged_in(debug: bool) -> bool {
    probe_github_username(debug).is_some()
}

/// ORDER 995-srbf — a credential observation that can tell INVALID from
/// COULD-NOT-ASK.
///
/// [`probe_github_username`] returns `None` for both, and the login poll used
/// it as a boolean. That conflation is why the truthful probe could not simply
/// be moved onto a cadence: a podman hiccup, a torn-down proxy or a cold image
/// would have logged the operator out, and a false demotion is far more visible
/// than the stale `LoggedIn` this packet is about. The spec already has a name
/// for the third state (`GithubUnreachable`); this is it, in code.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum CredentialObservation {
    /// The token was read from Vault AND accepted by the GitHub API.
    Valid(String),
    /// The API answered, and its answer was that this credential is no good —
    /// or Vault holds no token at all. Demote on this, and only this.
    Invalid(String),
    /// No answer was obtained. Says nothing about the credential, so it must
    /// NOT demote — but it must never be silent either, or a permanently
    /// broken probe becomes indistinguishable from a healthy one.
    Unreachable(String),
}

/// The verdict is carried in STDOUT, not in the exit status.
///
/// The runner collapses every non-zero exit into one `Err(String)`, so an
/// exit-code protocol would have to be recovered by parsing that prose. A
/// verdict line keeps the classification in one place — the script, which is
/// the only context that can tell a 401 from a DNS failure — and leaves the
/// transport failures (image missing, proxy down, timeout, podman absent) as
/// the `Err` arm, which is exactly `Unreachable`.
///
/// `gh auth login --with-token` is deliberately NOT used: it validates against
/// the API itself, so a bad token fails there and a second classification site
/// appears. `GH_TOKEN` in the environment makes `gh api user` the single call
/// whose outcome is being classified.
const CREDENTIAL_VERDICT_SCRIPT: &str = r#"
set -u
export GH_PROMPT_DISABLED=1
verr="$(mktemp)"
TOKEN="$(vault-cli read -field=token secret/github/token 2>"$verr")"
rc=$?
# Exit 3 is a secret with no token field; a 404 is no secret at all.
if [ "$rc" -eq 3 ] || { [ "$rc" -ne 0 ] && grep -q 'returned error: 404' "$verr"; }; then
  echo "verdict=invalid reason=no-token-in-vault"
  exit 0
fi
if [ "$rc" -ne 0 ]; then
  echo "verdict=unreachable reason=vault-read-failed"
  exit 0
fi
if [ -z "$TOKEN" ]; then
  echo "verdict=invalid reason=no-token-in-vault"
  exit 0
fi
export GH_TOKEN="$TOKEN"
err="$(mktemp)"
if login="$(gh api user --jq .login 2>"$err")" && [ -n "$login" ]; then
  echo "verdict=valid login=$login"
  exit 0
fi
if grep -qE 'HTTP 40[13]|Bad credentials|401 Unauthorized' "$err"; then
  echo "verdict=invalid reason=api-rejected-credential"
  exit 0
fi
echo "verdict=unreachable reason=api-unanswered"
exit 0
"#;

/// ORDER 995-srbf — ask GitHub whether this credential still works.
///
/// This is the truthful probe the login poll was missing. It costs a podman
/// exec, so it belongs on a slow cadence or on a push refusal, never on a tick.
pub fn observe_github_credential(debug: bool) -> CredentialObservation {
    match run_git_image_shell(CREDENTIAL_VERDICT_SCRIPT, &[], debug) {
        Ok(out) => parse_credential_verdict(&out),
        Err(e) => CredentialObservation::Unreachable(format!("probe did not run: {e}")),
    }
}

/// ORDER 805-yc3r: who is signed in, for an answer the tray acts on. The plain
/// probe comes first (it also caches the App user); only when it has no name is
/// the second run spent on why: refused and could-not-ask are not the same.
pub fn resolve_github_login(debug: bool) -> CredentialObservation {
    match probe_github_username(debug) {
        Some(login) => CredentialObservation::Valid(login),
        None => observe_github_credential(debug),
    }
}

/// Parse the verdict line. Anything unrecognised is `Unreachable`: an
/// unparseable answer is an answer we did not get, and guessing `Invalid` from
/// it would demote on a script bug.
pub fn parse_credential_verdict(out: &str) -> CredentialObservation {
    let line = out
        .lines()
        .map(str::trim)
        .find(|l| l.starts_with("verdict="))
        .unwrap_or("");
    let field = |key: &str| -> Option<String> {
        line.split_whitespace()
            .find_map(|tok| tok.strip_prefix(key).map(str::to_string))
    };
    match field("verdict=").as_deref() {
        Some("valid") => match field("login=") {
            Some(login) if !login.is_empty() => CredentialObservation::Valid(login),
            // "valid" with no handle is not a usable valid: the handle IS the
            // evidence the API answered about an account.
            _ => CredentialObservation::Unreachable("valid verdict carried no login".to_string()),
        },
        Some("invalid") => CredentialObservation::Invalid(
            field("reason=").unwrap_or_else(|| "unspecified".to_string()),
        ),
        Some("unreachable") => CredentialObservation::Unreachable(
            field("reason=").unwrap_or_else(|| "unspecified".to_string()),
        ),
        _ => CredentialObservation::Unreachable(format!(
            "no verdict line in probe output ({} bytes)",
            out.len()
        )),
    }
}

fn fetch_github_projects(debug: bool) -> Result<Vec<GitHubProject>, String> {
    let script = r#"
set -eu
export GH_PAGER=cat
export GH_PROMPT_DISABLED=1
TOKEN="$(vault-cli read -field=token secret/github/token)"
if [ -z "$TOKEN" ]; then
  echo "github token missing in Vault; run tillandsias --github-login" >&2
  exit 2
fi
printf '%s\n' "$TOKEN" | gh auth login --hostname github.com --with-token >/dev/null
exec gh api user/repos?per_page=100\&sort=pushed\&type=owner
"#;

    let stdout = run_git_image_shell(script, &[], debug)?;
    let repos: Vec<GhRepo> =
        serde_json::from_str(&stdout).map_err(|err| format!("invalid gh JSON: {err}"))?;

    Ok(repos
        .into_iter()
        .filter(|repo| !repo.archived)
        .map(|repo| GitHubProject {
            name: repo.name,
            owner: repo.owner.login,
            description: repo.description,
            url: repo.url,
            archived: repo.archived,
        })
        .collect())
}

fn discover_github_projects_inner(debug: bool) -> Result<Vec<GitHubProject>, String> {
    if let Ok(guard) = cache().lock()
        && let Some(entry) = guard.as_ref()
        && is_cache_valid(entry.cached_at)
    {
        debug!(
            "github_projects: loaded from in-memory cache ({} projects)",
            entry.projects.len()
        );
        return Ok(entry.projects.clone());
    }

    let projects = fetch_github_projects(debug)?;
    debug!("github_projects: discovered {} projects", projects.len());

    if let Ok(mut guard) = cache().lock() {
        *guard = Some(CacheEntry {
            projects: projects.clone(),
            cached_at: now_secs(),
        });
    }

    Ok(projects)
}

/// Discover GitHub projects using `gh` inside the git image.
///
/// Queries authenticated repositories, filters out archived repos, and
/// returns top projects by recent activity. Results are cached in memory with
/// a 5-minute TTL.
pub fn discover_github_projects() -> Vec<GitHubProject> {
    match discover_github_projects_inner(false) {
        Ok(projects) => projects,
        Err(err) => {
            warn!("github_projects: containerized gh failed: {}", err);
            Vec::new()
        }
    }
}

/// Discover GitHub projects and preserve the fetch error for callers that
/// need to surface it in the UI.
pub fn discover_github_projects_result() -> Result<Vec<GitHubProject>, String> {
    discover_github_projects_inner(false)
}

/// Same as [`discover_github_projects_result`] but emits `[tillandsias] gh:`
/// stderr breadcrumbs for every podman invocation when `debug == true`.
/// Token contents are NEVER logged — only secret names, the resolved image
/// tag, a truncated script preview, exit status, and (on failure) the first
/// 400 bytes of stderr.
pub fn discover_github_projects_result_with_debug(
    debug: bool,
) -> Result<Vec<GitHubProject>, String> {
    discover_github_projects_inner(debug)
}

/// Clear the cached remote project list.
pub fn invalidate_github_projects_cache() {
    if let Ok(mut guard) = cache().lock() {
        *guard = None;
    }
}

/// Normalize a GitHub repo identifier to the canonical `owner/name` form
/// (a.k.a. NWO — "name with owner") that `gh repo clone` accepts.
///
/// Accepts:
/// - `owner/name` — returned as-is.
/// - `https://github.com/owner/name(.git)?` — strips the host.
/// - `https://api.github.com/repos/owner/name` — the *API* URL form
///   emitted by `gh api user/repos`. Strips `/repos/` prefix. This is the
///   form that caused the original bug: it ends up with the literal path
///   `/repos/<owner>/<name>` after `gh` strips the host, which fails with
///   `invalid path: /repos/<owner>/<name>`.
///
/// Returns the input unchanged when it doesn't match any known shape so
/// callers that already pass a sane form aren't surprised.
fn normalize_repo_identifier(repo: &str) -> String {
    // API URL: https://api.github.com/repos/<owner>/<name>
    if let Some(rest) = repo
        .strip_prefix("https://api.github.com/repos/")
        .or_else(|| repo.strip_prefix("http://api.github.com/repos/"))
    {
        return rest.trim_end_matches('/').to_string();
    }
    // Web URL: https://github.com/<owner>/<name>(.git)?
    if let Some(rest) = repo
        .strip_prefix("https://github.com/")
        .or_else(|| repo.strip_prefix("http://github.com/"))
    {
        let stripped = rest.trim_end_matches('/').trim_end_matches(".git");
        return stripped.to_string();
    }
    repo.to_string()
}

/// Clone a project from a GitHub repository URL to a target directory.
///
/// Uses the git image so clone/auth flows remain inside the container that
/// owns GitHub credentials.
pub fn clone_project_from_github(repo_url: &str, target_path: &Path) -> Result<(), String> {
    clone_project_from_github_with_debug(repo_url, target_path, false)
}

/// Same as [`clone_project_from_github`] but emits `[tillandsias] gh:`
/// stderr breadcrumbs for the podman invocation when `debug == true`.
/// Token contents are NEVER logged — only the resolved image tag, secret
/// mount status, a truncated script preview, the normalized `owner/name`,
/// the exit status, and (on failure) the first 400 bytes of stderr.
pub fn clone_project_from_github_with_debug(
    repo_url: &str,
    target_path: &Path,
    debug: bool,
) -> Result<(), String> {
    // The container needs to write `target_path` from inside its own
    // filesystem. Without a bind-mount, `gh repo clone owner/name
    // /home/<user>/src/<repo>` fails with "could not create leading
    // directories ... Permission denied" because that host path doesn't
    // exist inside the container. We identity-map the *parent* directory
    // (e.g. `/home/<user>/src`) so the clone destination resolves to a
    // writable, host-shared path. Combined with `--userns=keep-id`, the
    // in-container UID 1000 == host UID 1000, so the cloned tree is owned
    // by the host user directly with no chown needed.
    let parent = target_path
        .parent()
        .ok_or_else(|| format!("target path {target_path:?} has no parent dir"))?;
    std::fs::create_dir_all(parent)
        .map_err(|err| format!("failed to create parent dir: {}", err))?;
    let parent_str = parent.to_string_lossy().to_string();
    let bind_mount = format!("{parent_str}:{parent_str}:rw");

    // Clone into a temp directory then atomically rename to the target.
    // This prevents concurrent --cloud resolves from corrupting each other's
    // .git (R8 — checkout-and-fetch-atomicity, order 163). The podman bind
    // mount of `parent` gives both paths equal access inside the container.
    let tmp_dir = {
        let nonce = format!(
            "{:016x}",
            SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap_or_default()
                .as_nanos()
        );
        let mut tmp = target_path.as_os_str().to_os_string();
        tmp.push(".tmp.");
        tmp.push(&nonce);
        PathBuf::from(tmp)
    };

    let nwo = normalize_repo_identifier(repo_url);
    let image = git_image_tag();
    let repo_dir = tmp_dir.to_string_lossy().to_string();
    let script = r#"
set -eu
export GH_PAGER=cat
export GH_PROMPT_DISABLED=1
TOKEN="$(vault-cli read -field=token secret/github/token)"
if [ -z "$TOKEN" ]; then
  echo "github token missing in Vault; run tillandsias --github-login" >&2
  exit 2
fi
printf '%s\n' "$TOKEN" | gh auth login --hostname github.com --with-token >/dev/null
exec gh repo clone "$1" "$2"
"#;
    ensure_git_image_available(&image, debug)?;
    let vault_lease = RemoteVaultLease::acquire(debug)?;
    let vault_mount = vault_lease.mount_arg();
    // Order 1776-74hj: the lease has ensured Vault, so rotate a due token now,
    // before gh reads it, rather than wait for the scheduler's retry.
    github_token_fresh_before_gh(debug);

    // AFTER the lease: acquiring it may rebuild/recreate the Vault container
    // (image digest moved) which rotates the TLS secrets and tears the proxy
    // down. The clone egresses through squid, so (re)ensure the proxy as the
    // LAST step before the container runs. Idempotent fast-path when up.
    // @trace spec:proxy-container, plan/issues/wire-tray-cloud-attach-2026-07-01.md
    ensure_proxy_available(debug)?;

    if debug {
        if nwo != repo_url {
            eprintln!("[tillandsias] gh: normalized repo identifier {repo_url:?} -> {nwo:?}");
        }
        eprintln!(
            "[tillandsias] gh: clone bind-mount {parent_str:?} (identity-mapped, rw) target={repo_dir:?}"
        );
        debug_log_podman_invocation(
            "clone_project_from_github",
            &image,
            true,
            script,
            &[nwo.as_str(), repo_dir.as_str()],
        );
    }

    let mut command = tillandsias_podman::podman_cmd_sync();
    command.args([
        "run",
        "--rm",
        "--volume",
        &vault_mount,
        "--network",
        // Order 606-9wqd: enclave-only, proxy-routed — see run_git_image_shell.
        "tillandsias-enclave",
        "--cap-drop=ALL",
        "--security-opt=no-new-privileges",
        "--env",
        "VAULT_ADDR=https://vault:8200",
        "--env",
        "CURL_CA_BUNDLE=/etc/tillandsias/ca.crt",
        "--volume",
        &format!(
            "{}/intermediate.crt:/etc/tillandsias/ca.crt:ro",
            tillandsias_core::ca_path::ca_dir()
        ),
        "--security-opt=label=disable",
        "--userns=keep-id",
        "-v",
        &bind_mount,
    ]);
    // Proxy-exemption pattern (orders 116/118/119): pass the proxy env
    // explicitly so `vault` is in no_proxy — identical to run_git_image_shell
    // above. Without it the global containers.conf proxy env routes vault-cli's
    // https://vault:8200 through squid, which resets the CONNECT, vault-cli
    // exits empty, and `gh auth login --with-token` blocks on stdin forever
    // (the "cloning ... hangs" e2e failure, 2026-07-02).
    // @trace spec:proxy-container, plan/issues/wire-tray-cloud-attach-2026-07-01.md
    let no_proxy = crate::enclave_no_proxy();
    command.args([
        "--env",
        "http_proxy=http://proxy:3128",
        "--env",
        "https_proxy=http://proxy:3128",
        "--env",
        "HTTP_PROXY=http://proxy:3128",
        "--env",
        "HTTPS_PROXY=http://proxy:3128",
        "--env",
        &format!("no_proxy={no_proxy}"),
        "--env",
        &format!("NO_PROXY={no_proxy}"),
    ]);
    command.args([
        "--entrypoint",
        "/bin/sh",
        &image,
        "-ceu",
        script,
        "gh",
        &nwo,
        &repo_dir,
    ]);
    // Bounded like every other containerized gh call — a wedged clone must
    // never hang the launch path forever. Clones move real data, so the
    // budget is larger than GH_INVOCATION_TIMEOUT.
    let output = command
        .output_bounded(CLONE_INVOCATION_TIMEOUT)
        .map_err(|e| format!("clone_project_from_github: {e}"))?;

    if debug {
        debug_log_podman_result("clone_project_from_github", &output.status, &output.stderr);
    }

    if !output.status.success() {
        let stderr = String::from_utf8_lossy(&output.stderr);
        let _ = std::fs::remove_dir_all(&tmp_dir);
        return Err(format!(
            "containerized gh repo clone exited with status {}: {}",
            output.status,
            stderr.trim()
        ));
    }

    // Atomically rename the temp checkout into the final target path.
    // If another process already created the target, reclaim the temp dir.
    if let Err(e) = std::fs::rename(&tmp_dir, target_path) {
        let _ = std::fs::remove_dir_all(&tmp_dir);
        if e.kind() == std::io::ErrorKind::AlreadyExists
            || e.kind() == std::io::ErrorKind::DirectoryNotEmpty
        {
            // Concurrent clone finished first. Our temp is cleaned up above;
            // the winning clone's .tillandsias is at target_path already.
            debug!(
                "github_project_clone: concurrent clone won; reusing {:?}",
                target_path
            );
            return Ok(());
        }
        return Err(format!("atomic rename failed: {e}"));
    }

    let tillandsias_dir = target_path.join(".tillandsias");
    std::fs::create_dir_all(&tillandsias_dir)
        .map_err(|err| format!("failed to create .tillandsias dir: {}", err))?;

    let config_path = tillandsias_dir.join("config.toml");
    let config_content = r#"# Tillandsias project configuration
[runtime]
# Agent selection: opencode, opencode-web, or claude
agent = "opencode-web"

[container]
# Container image to use (usually tillandsias-forge)
image = "tillandsias-forge"
"#;

    std::fs::write(&config_path, config_content)
        .map_err(|err| format!("failed to write config.toml: {}", err))?;

    debug!(
        "github_project_clone: cloned {} to {:?}",
        repo_url, target_path
    );
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    /// ORDER 995-srbf — the parser must never invent an `Invalid`.
    ///
    /// `Invalid` is the only verdict that demotes, so every unclear input has
    /// to land in `Unreachable`. The hostile cases here are the ones that would
    /// log the operator out on a script bug.
    #[test]
    fn a_credential_verdict_is_never_guessed_into_a_demotion() {
        use CredentialObservation::*;
        assert_eq!(
            parse_credential_verdict("verdict=valid login=octocat\n"),
            Valid("octocat".to_string())
        );
        assert_eq!(
            parse_credential_verdict("verdict=invalid reason=api-rejected-credential\n"),
            Invalid("api-rejected-credential".to_string())
        );
        assert!(matches!(
            parse_credential_verdict("verdict=unreachable reason=api-unanswered\n"),
            Unreachable(_)
        ));

        // Nothing at all — the probe ran and said nothing.
        assert!(matches!(parse_credential_verdict(""), Unreachable(_)));
        // Noise with no verdict line.
        assert!(matches!(
            parse_credential_verdict("gh: something went wrong\nretrying\n"),
            Unreachable(_)
        ));
        // A verdict word that is not one of ours.
        assert!(matches!(
            parse_credential_verdict("verdict=probably\n"),
            Unreachable(_)
        ));
        // "valid" with no handle is NOT a usable valid: the handle is the
        // evidence that the API answered about an account.
        assert!(matches!(
            parse_credential_verdict("verdict=valid\n"),
            Unreachable(_)
        ));
        assert!(matches!(
            parse_credential_verdict("verdict=valid login=\n"),
            Unreachable(_)
        ));
        // Leading noise must not hide a real verdict.
        assert_eq!(
            parse_credential_verdict("warning: cgroup\nverdict=invalid reason=no-token-in-vault\n"),
            Invalid("no-token-in-vault".to_string())
        );
    }
    #[cfg(unix)]
    use std::os::unix::fs::symlink;

    // Order 793-a62g. Five tests below rewrite the PROCESS-GLOBAL PATH /
    // TILLANDSIAS_GIT_IMAGE / TILLANDSIAS_PODMAN_BIN variables and politely
    // restore them afterwards — which is correct in isolation and useless in
    // parallel, because cargo runs them as threads in one process. They
    // already take `crate::runtime_assets::env_lock()` (order 434) right
    // after; this file's OWN redundant second lock (order 1437-5czv) is gone
    // — two independent mutexes do not serialize anything against each
    // other, or against the crate's other four locks that shared neither.
    use tempfile::tempdir;

    fn install_podman_mock() -> tempfile::TempDir {
        let dir = tempdir().expect("tempdir");
        #[cfg(unix)]
        {
            let mock = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
                .join("../../scripts/test-support/podman-mock.sh");
            symlink(&mock, dir.path().join("podman")).expect("podman symlink");
        }
        dir
    }

    #[test]
    fn git_image_tag_defaults_to_fully_qualified_versioned_tag() {
        // Recover from poison rather than panic: this mutex only serializes
        // access to shared env vars across tests in this module, so one
        // test's unrelated panic must not cascade-fail every test that
        // acquires the lock afterward.
        let _guard = crate::runtime_assets::env_lock();
        // Ensure no override is leaking from a previous test.
        unsafe { std::env::remove_var("TILLANDSIAS_GIT_IMAGE") };
        let tag = git_image_tag();
        // Fully qualified to dodge podman's short-name resolution prompt on
        // hosts (e.g. Silverblue) that enforce short-name-mode without a TTY.
        assert!(
            tag.starts_with("localhost/tillandsias-git:v"),
            "expected fully-qualified versioned git image tag, got {tag}"
        );
        // Versioned: must match what `tillandsias --init` produces.
        assert_ne!(tag, "localhost/tillandsias-git:v", "missing version suffix");
        assert_ne!(tag, "tillandsias-git:latest", "regressed to short name");
    }

    #[test]
    fn remote_project_paths_preflight_git_and_proxy() {
        let whole = include_str!(concat!(
            env!("CARGO_MANIFEST_DIR"),
            "/src/remote_projects.rs"
        ));
        // Cut the test module off BEFORE searching. Every needle below also
        // appears verbatim in this test, and the `clone` slice used to run to
        // end-of-file — so its assertion was satisfied by the assertion above
        // it rather than by the function it names, and could not fail. Order
        // 794-57bv; each of the four assertions was mutation-checked against
        // the production call site after this bound was added.
        let source = whole
            .split("#[cfg(test)]\nmod tests")
            .next()
            .expect("production source above the test module");
        assert!(
            !source.contains("fn remote_project_paths_preflight_git_and_proxy"),
            "test module leaked into the production slice; the bound above is wrong"
        );

        // Take ONE item, ending at the first column-0 `}`. The previous bound
        // was the name of a neighbouring function — `fn run_command_with_timeout`,
        // which no longer exists in this file, so `split` matched nothing, the
        // slice ran on past `clone_project_from_github_with_debug`, and the
        // runner assertion was satisfied by the CLONE function's preflight.
        // Deleting the runner's own call left the test green.
        let item = |header: &str| -> &str {
            let at = source
                .find(header)
                .unwrap_or_else(|| panic!("{header} not found in production source"));
            let rest = &source[at..];
            let end = rest.find("\n}\n").map(|i| i + 3).unwrap_or(rest.len());
            &rest[..end]
        };

        let runner = item("fn run_git_image_shell");
        assert!(
            !runner.contains("pub fn clone_project_from_github_with_debug"),
            "runner slice swallowed the clone function; the end bound is wrong"
        );
        assert!(
            runner.contains("ensure_git_image_available(&image, debug)?"),
            "remote project listing must build the git image before podman run"
        );
        assert!(
            runner.contains("ensure_proxy_available(debug)?"),
            "remote project listing must preflight the proxy through the \
             test-inert wrapper, not crate::ensure_proxy_running (794-57bv)"
        );

        // Order 1776-74hj: the tray's first rotation check runs before Vault
        // is up, so a launch with an expired token reached gh with it (HTTP
        // 401 for a minute, v56.10.17.1 smoke). The runner asks for a due-check
        // AFTER the lease has ensured Vault and BEFORE gh reads the token.
        let at = |needle: &str| {
            runner
                .find(needle)
                .unwrap_or_else(|| panic!("run_git_image_shell lacks `{needle}`"))
        };
        let lease = at("RemoteVaultLease::acquire(debug)?");
        let due_check = at("github_token_fresh_before_gh(debug)");
        let podman = at("podman_cmd_sync()");
        assert!(
            lease < due_check && due_check < podman,
            "the GitHub due-check must run between the Vault lease and the gh \
             container (1776-74hj)"
        );

        let clone = item("pub fn clone_project_from_github_with_debug");
        let clone_at = |needle: &str| {
            clone
                .find(needle)
                .unwrap_or_else(|| panic!("clone_project_from_github_with_debug lacks `{needle}`"))
        };
        assert!(
            clone_at("RemoteVaultLease::acquire(debug)?")
                < clone_at("github_token_fresh_before_gh(debug)")
                && clone_at("github_token_fresh_before_gh(debug)") < clone_at("podman_cmd_sync()"),
            "the cloud clone must run the GitHub due-check between the Vault \
             lease and the gh container (1776-74hj)"
        );
        assert!(
            clone.contains("ensure_git_image_available(&image, debug)?"),
            "cloud attach clone must build the git image before podman run"
        );
        assert!(
            clone.contains("ensure_proxy_available(debug)?"),
            "cloud attach clone must preflight the proxy through the \
             test-inert wrapper, not crate::ensure_proxy_running (794-57bv)"
        );
    }

    #[test]
    fn test_is_cache_valid() {
        let now = now_secs();
        assert!(is_cache_valid(now));
        assert!(is_cache_valid(now - 100));
        assert!(!is_cache_valid(now - 600));
    }

    #[test]
    fn test_cache_invalidation() {
        // Recover from poison rather than panic: this mutex only serializes
        // access to shared env vars across tests in this module, so one
        // test's unrelated panic must not cascade-fail every test that
        // acquires the lock afterward.
        let _guard = crate::runtime_assets::env_lock();
        invalidate_github_projects_cache();
        let mut guard = cache().lock().expect("cache lock");
        *guard = Some(CacheEntry {
            projects: vec![GitHubProject {
                name: "cached".to_string(),
                owner: "owner".to_string(),
                description: None,
                url: "https://github.com/owner/cached".to_string(),
                archived: false,
            }],
            cached_at: now_secs(),
        });
        drop(guard);

        invalidate_github_projects_cache();
        assert!(cache().lock().expect("cache lock").is_none());
    }

    #[test]
    fn discover_projects_uses_containerized_gh() {
        // Recover from poison rather than panic: this mutex only serializes
        // access to shared env vars across tests in this module, so one
        // test's unrelated panic must not cascade-fail every test that
        // acquires the lock afterward.
        let _seam = crate::runtime_assets::podman_seam_lock();
        let _guard = crate::runtime_assets::env_lock();
        let podman_dir = install_podman_mock();
        let original_path = std::env::var_os("PATH");
        let original_bin = std::env::var_os("TILLANDSIAS_PODMAN_BIN");
        let mock_path = format!(
            "{}:{}",
            podman_dir.path().display(),
            original_path
                .as_ref()
                .map(|p| p.to_string_lossy().to_string())
                .unwrap_or_default()
        );
        unsafe { std::env::set_var("PATH", mock_path) };
        unsafe { std::env::set_var("TILLANDSIAS_GIT_IMAGE", "mock-image") };
        unsafe { std::env::set_var("TILLANDSIAS_PODMAN_BIN", podman_dir.path().join("podman")) };
        invalidate_github_projects_cache();

        let projects = discover_github_projects_result().expect("containerized gh fetch");
        assert_eq!(projects.len(), 1);
        assert_eq!(projects[0].name, "forge");
        assert_eq!(projects[0].owner, "8007342");
        assert!(!projects[0].archived);

        if let Some(path) = original_path {
            unsafe { std::env::set_var("PATH", path) };
        }
        if let Some(bin) = original_bin {
            unsafe { std::env::set_var("TILLANDSIAS_PODMAN_BIN", bin) };
        } else {
            unsafe { std::env::remove_var("TILLANDSIAS_PODMAN_BIN") };
        }
        unsafe { std::env::remove_var("TILLANDSIAS_GIT_IMAGE") };
        invalidate_github_projects_cache();
    }

    #[test]
    fn clone_project_uses_containerized_gh() {
        // Recover from poison rather than panic: this mutex only serializes
        // access to shared env vars across tests in this module, so one
        // test's unrelated panic must not cascade-fail every test that
        // acquires the lock afterward.
        let _seam = crate::runtime_assets::podman_seam_lock();
        let _guard = crate::runtime_assets::env_lock();
        let podman_dir = install_podman_mock();
        let original_path = std::env::var_os("PATH");
        let original_bin = std::env::var_os("TILLANDSIAS_PODMAN_BIN");
        let mock_path = format!(
            "{}:{}",
            podman_dir.path().display(),
            original_path
                .as_ref()
                .map(|p| p.to_string_lossy().to_string())
                .unwrap_or_default()
        );
        unsafe { std::env::set_var("PATH", mock_path) };
        unsafe { std::env::set_var("TILLANDSIAS_GIT_IMAGE", "mock-image") };
        unsafe { std::env::set_var("TILLANDSIAS_PODMAN_BIN", podman_dir.path().join("podman")) };

        let clone_root = tempdir().expect("clone tempdir");
        let target = clone_root.path().join("forge");
        clone_project_from_github("https://github.com/8007342/forge", &target)
            .expect("containerized clone");

        assert!(
            target.join(".git").exists(),
            "mock clone should create .git"
        );
        assert!(target.join(".tillandsias/config.toml").exists());

        if let Some(path) = original_path {
            unsafe { std::env::set_var("PATH", path) };
        }
        if let Some(bin) = original_bin {
            unsafe { std::env::set_var("TILLANDSIAS_PODMAN_BIN", bin) };
        } else {
            unsafe { std::env::remove_var("TILLANDSIAS_PODMAN_BIN") };
        }
        unsafe { std::env::remove_var("TILLANDSIAS_GIT_IMAGE") };
    }

    #[test]
    fn normalize_repo_identifier_handles_known_shapes() {
        // API URL (the bug-causing case from `gh api user/repos`)
        assert_eq!(
            normalize_repo_identifier("https://api.github.com/repos/8007342/lakanoa"),
            "8007342/lakanoa"
        );
        // Web URL with and without .git
        assert_eq!(
            normalize_repo_identifier("https://github.com/8007342/forge"),
            "8007342/forge"
        );
        assert_eq!(
            normalize_repo_identifier("https://github.com/8007342/forge.git"),
            "8007342/forge"
        );
        // Trailing slash
        assert_eq!(
            normalize_repo_identifier("https://github.com/8007342/forge/"),
            "8007342/forge"
        );
        // Already-canonical owner/name passes through.
        assert_eq!(normalize_repo_identifier("8007342/forge"), "8007342/forge");
    }

    #[test]
    fn github_project_nwo_returns_owner_slash_name() {
        let project = GitHubProject {
            name: "lakanoa".to_string(),
            owner: "8007342".to_string(),
            description: None,
            // Intentionally an API URL — this is what `gh api user/repos`
            // returns, and what triggered the original `invalid path:
            // /repos/8007342/lakanoa` error.
            url: "https://api.github.com/repos/8007342/lakanoa".to_string(),
            archived: false,
        };
        assert_eq!(project.nwo(), "8007342/lakanoa");
    }

    /// The original bug: `gh api user/repos` emits API URLs like
    /// `https://api.github.com/repos/<owner>/<name>`. Passing that to
    /// `gh repo clone` produced `invalid path: /repos/<owner>/<name>`.
    /// This test pins the fix: whatever shape the caller hands in, the
    /// `podman run … gh repo clone` invocation must receive the canonical
    /// `owner/name` form.
    #[test]
    fn clone_normalizes_api_url_to_owner_name() {
        // Recover from poison rather than panic: this mutex only serializes
        // access to shared env vars across tests in this module, so one
        // test's unrelated panic must not cascade-fail every test that
        // acquires the lock afterward.
        let _seam = crate::runtime_assets::podman_seam_lock();
        let _guard = crate::runtime_assets::env_lock();
        let podman_dir = install_podman_mock();
        let state_dir = tempdir().expect("state tempdir");
        let original_path = std::env::var_os("PATH");
        let original_state = std::env::var_os("LITMUS_PODMAN_STATE_DIR");
        let original_bin = std::env::var_os("TILLANDSIAS_PODMAN_BIN");
        let mock_path = format!(
            "{}:{}",
            podman_dir.path().display(),
            original_path
                .as_ref()
                .map(|p| p.to_string_lossy().to_string())
                .unwrap_or_default()
        );
        unsafe { std::env::set_var("PATH", mock_path) };
        unsafe { std::env::set_var("TILLANDSIAS_GIT_IMAGE", "mock-image") };
        unsafe { std::env::set_var("LITMUS_PODMAN_STATE_DIR", state_dir.path()) };
        unsafe { std::env::set_var("TILLANDSIAS_PODMAN_BIN", podman_dir.path().join("podman")) };

        let clone_root = tempdir().expect("clone tempdir");
        let target = clone_root.path().join("lakanoa");
        clone_project_from_github("https://api.github.com/repos/8007342/lakanoa", &target)
            .expect("containerized clone with API URL");

        let captured_repo = std::fs::read_to_string(state_dir.path().join("last_clone_repo_arg"))
            .expect("mock should record repo arg");
        assert_eq!(
            captured_repo.trim(),
            "8007342/lakanoa",
            "gh repo clone must receive owner/name, not the API URL"
        );

        if let Some(path) = original_path {
            unsafe { std::env::set_var("PATH", path) };
        }
        if let Some(state) = original_state {
            unsafe { std::env::set_var("LITMUS_PODMAN_STATE_DIR", state) };
        } else {
            unsafe { std::env::remove_var("LITMUS_PODMAN_STATE_DIR") };
        }
        if let Some(bin) = original_bin {
            unsafe { std::env::set_var("TILLANDSIAS_PODMAN_BIN", bin) };
        } else {
            unsafe { std::env::remove_var("TILLANDSIAS_PODMAN_BIN") };
        }
        unsafe { std::env::remove_var("TILLANDSIAS_GIT_IMAGE") };
    }

    /// Regression test for the "Permission denied" failure on Silverblue
    /// v0.2.260522.5: `gh repo clone owner/name /home/<user>/src/<repo>`
    /// failed inside the container with `could not create leading
    /// directories ... Permission denied` because the host path wasn't
    /// bind-mounted. Fix: identity-map the *parent* of the target into
    /// the container with `-v <parent>:<parent>:rw` and align UIDs with
    /// `--userns=keep-id`. SELinux relabeling is disabled via
    /// `--security-opt=label=disable` to match the other enclave
    /// containers (`build_git_run_args` and friends).
    #[test]
    fn clone_uses_host_parent_bindmount() {
        // Recover from poison rather than panic: this mutex only serializes
        // access to shared env vars across tests in this module, so one
        // test's unrelated panic must not cascade-fail every test that
        // acquires the lock afterward.
        let _seam = crate::runtime_assets::podman_seam_lock();
        let _guard = crate::runtime_assets::env_lock();
        let podman_dir = install_podman_mock();
        let state_dir = tempdir().expect("state tempdir");
        let original_path = std::env::var_os("PATH");
        let original_state = std::env::var_os("LITMUS_PODMAN_STATE_DIR");
        let original_bin = std::env::var_os("TILLANDSIAS_PODMAN_BIN");
        let mock_path = format!(
            "{}:{}",
            podman_dir.path().display(),
            original_path
                .as_ref()
                .map(|p| p.to_string_lossy().to_string())
                .unwrap_or_default()
        );
        unsafe { std::env::set_var("PATH", mock_path) };
        unsafe { std::env::set_var("TILLANDSIAS_GIT_IMAGE", "mock-image") };
        unsafe { std::env::set_var("LITMUS_PODMAN_STATE_DIR", state_dir.path()) };
        unsafe { std::env::set_var("TILLANDSIAS_PODMAN_BIN", podman_dir.path().join("podman")) };

        let clone_root = tempdir().expect("clone tempdir");
        let target = clone_root.path().join("lakanoa");
        let parent = clone_root.path().to_string_lossy().to_string();
        let expected_bind = format!("{parent}:{parent}:rw");

        clone_project_from_github("8007342/lakanoa", &target)
            .expect("containerized clone with bind-mount");

        let captured_args = std::fs::read_to_string(state_dir.path().join("last_clone_run_args"))
            .expect("mock should record full arg vector");
        let args: Vec<&str> = captured_args.lines().collect();

        assert!(
            args.contains(&"--userns=keep-id"),
            "podman run must pass --userns=keep-id so in-container UID 1000 == host UID; got args: {args:?}"
        );
        assert!(
            args.contains(&"--security-opt=label=disable"),
            "podman run must disable SELinux label relabeling on the bind-mount; got args: {args:?}"
        );
        // `-v` is followed by the bind-mount spec as the next arg.
        let v_index = args.iter().position(|a| *a == "-v").unwrap_or_else(|| {
            panic!("podman run must include `-v` bind-mount flag; got args: {args:?}")
        });
        let bind_spec = args
            .get(v_index + 1)
            .unwrap_or_else(|| panic!("`-v` must be followed by a mount spec; got args: {args:?}"));
        assert_eq!(
            *bind_spec, expected_bind,
            "bind-mount must identity-map the host parent dir as rw"
        );
        // Order 163 (atomic clone, R8): the container clones into a
        // `<target>.tmp.<nonce>` staging path inside the bind-mounted
        // parent, not `target` directly — `clone_project_from_github` then
        // atomically renames the staging dir onto `target` on success. The
        // positional arg podman/gh actually saw must be that staging path
        // (still inside the bind-mounted parent so the container can write
        // it), and the real `target` must exist for real once the call
        // returns (proving the rename happened).
        let captured_target =
            std::fs::read_to_string(state_dir.path().join("last_clone_target_arg"))
                .expect("mock should record target arg");
        let captured_target = captured_target.trim();
        let target_str = target.to_string_lossy();
        assert!(
            captured_target.starts_with(&format!("{target_str}.tmp.")),
            "clone target arg should be target's atomic-clone staging path (target.tmp.<nonce>); got {captured_target:?}, target was {target_str:?}"
        );
        assert!(
            target.join(".git").is_dir(),
            "target dir must exist (post-rename) after a successful clone; target was {target:?}"
        );

        if let Some(path) = original_path {
            unsafe { std::env::set_var("PATH", path) };
        }
        if let Some(state) = original_state {
            unsafe { std::env::set_var("LITMUS_PODMAN_STATE_DIR", state) };
        } else {
            unsafe { std::env::remove_var("LITMUS_PODMAN_STATE_DIR") };
        }
        if let Some(bin) = original_bin {
            unsafe { std::env::set_var("TILLANDSIAS_PODMAN_BIN", bin) };
        } else {
            unsafe { std::env::remove_var("TILLANDSIAS_PODMAN_BIN") };
        }
        unsafe { std::env::remove_var("TILLANDSIAS_GIT_IMAGE") };
    }

    /// 1742-zg7r: a rejected token must say why. `gh auth login` under
    /// `set -eu` with its stderr sent to /dev/null exited 1 with an EMPTY
    /// reason, so `cloud refresh: gh invocation failed` named nothing while
    /// the access token had simply expired. Only stdout is discarded now.
    #[test]
    fn gh_auth_login_keeps_its_stderr_so_a_failure_names_its_reason() {
        // source-pin-ok: the scripts are string literals run in a container;
        // their redirection text is the contract and no function exposes it.
        let src = include_str!("remote_projects.rs");
        let prod = src.split("\n#[cfg(test)]\nmod tests {").next().unwrap();
        let logins: Vec<&str> = prod
            .lines()
            .filter(|l| l.contains("| gh auth login") && l.contains("--with-token"))
            .collect();
        assert_eq!(logins.len(), 3, "the three gh scripts each log in once");
        for l in logins {
            assert!(!l.contains("2>&1"), "gh auth login discards its error: {l}");
        }
    }

    #[test]
    fn debug_log_helpers_redact_token_but_show_shape() {
        // Sanity check: the script preview compresses whitespace and caps
        // length so the auth-login `vault-cli read ...` line is visible
        // without dumping a multi-line block to stderr.
        let preview = debug_script_preview(
            "
set -eu
export GH_PAGER=cat
	vault-cli read -field=token secret/github/token | gh auth login --hostname github.com --with-token >/dev/null 2>&1
exec gh repo clone \"$1\" \"$2\"
",
        );
        // Compressed to single-line; UTF-8 ellipsis appended if truncated.
        assert!(!preview.contains('\n'));
        // 80-byte slice + 3-byte UTF-8 ellipsis = at most 83 bytes.
        assert!(
            preview.len() <= 83,
            "script preview should be glanceable: got {} bytes",
            preview.len()
        );
        // Always shows the *name* (safe to log) — the token contents live
        // inside the file, never in the script string.
        assert!(preview.contains("secret/github/token"));
    }
}
