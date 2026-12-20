//! ORDER 1488-m96k. The part of the old `vault_bootstrap` module that never
//! needed Vault: podman container-state probes, the tmpfs runtime-secret
//! paths, and the pure naming helpers. `vault_bootstrap` re-exports all of it,
//! and a build without the `vault` feature gets it under the same path, so
//! generic callers (container_deps, the proxy and inference checks) compile in
//! every feature set.
//!
//! @trace order:1488-m96k, spec:tillandsias-vault

#[cfg(feature = "vault")]
use std::fs;
use std::path::PathBuf;
use tillandsias_podman::podman_cmd_sync;

/// Dedicated bounded-reuse AppRole for the long-running git-mirror Vault Agent.
///
/// Ordinary roles keep one-use, 30-second SecretIDs. This role is the narrow
/// exception that can log in again after its client token reaches max_ttl;
/// the host destroys each issued SecretID by accessor on shutdown, while the
/// role's 48h server TTL bounds credentials orphaned by an uncatchable crash.
pub const GIT_MIRROR_AGENT_ROLE: &str = "git-mirror-agent";

/// LLM provider identifier for Vault key storage.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ProviderId {
    Anthropic,
    Openai,
    Gemini,
}

impl ProviderId {
    /// Stable Vault path segment (`secret/<segment>/api-key`).
    #[cfg(feature = "vault")]
    pub fn vault_segment(self) -> &'static str {
        match self {
            ProviderId::Anthropic => "anthropic",
            ProviderId::Openai => "openai",
            ProviderId::Gemini => "gemini",
        }
    }

    /// Human-readable name for log messages.
    #[cfg(feature = "vault")]
    pub fn display_name(self) -> &'static str {
        match self {
            ProviderId::Anthropic => "Anthropic",
            ProviderId::Openai => "OpenAI",
            ProviderId::Gemini => "Gemini",
        }
    }

    /// The environment variable name that the provider's CLI reads.
    ///
    /// NOTE (order 430): OpenAI maps to `CODEX_API_KEY`, not `OPENAI_API_KEY`.
    /// The CLI we run for the OpenAI provider is Codex, and Codex **ignores**
    /// `OPENAI_API_KEY` entirely. Verified empirically against codex-cli
    /// 0.144.4 with bogus keys and an empty `CODEX_HOME`:
    ///
    ///   OPENAI_API_KEY -> "Missing bearer or basic authentication in header"
    ///                     (the key is never sent — no auth header at all)
    ///   CODEX_API_KEY  -> "Incorrect API key provided: sk-bogus*****-111"
    ///                     (the key is used)
    ///
    /// Injecting `OPENAI_API_KEY` was worse than a no-op: the Codex entrypoint
    /// gated its Vault OAuth restore on that variable being empty, so setting
    /// it ALSO suppressed the restore, leaving the lane with no credential at
    /// all. Do not "fix" this back without re-running that experiment.
    ///
    /// `CODEX_API_KEY` is honoured only by `codex exec` — it is deliberately
    /// disabled in the TUI upstream.
    pub fn env_var(self) -> &'static str {
        match self {
            ProviderId::Anthropic => "ANTHROPIC_API_KEY",
            ProviderId::Openai => "CODEX_API_KEY",
            ProviderId::Gemini => "GEMINI_API_KEY",
        }
    }
}

/// 1118-fqfk: the unseal key is handed to the vault container as a file on
/// tmpfs, never as a podman secret. The operator ruled (2026-10-19) that no
/// unseal share is ever in plaintext on durable disk, and podman keeps
/// file-driver secrets, and every container's copy of one, under the
/// containers storage dir.
pub(crate) fn unseal_key_file_path() -> PathBuf {
    std::env::var_os("XDG_RUNTIME_DIR")
        .filter(|v| !v.is_empty())
        .map(PathBuf::from)
        .unwrap_or_else(|| PathBuf::from("/run"))
        .join("tillandsias")
        .join("vault-unseal")
        .join("key")
}

/// True when `path` is on tmpfs. Off Linux nothing can be asked, so the
/// caller's runtime dir is trusted.
#[cfg(unix)]
pub(crate) fn path_is_tmpfs(path: &std::path::Path) -> bool {
    #[cfg(target_os = "linux")]
    {
        use std::os::unix::ffi::OsStrExt;
        const TMPFS_MAGIC: i64 = 0x0102_1994;
        let Ok(c) = std::ffi::CString::new(path.as_os_str().as_bytes()) else {
            return false;
        };
        let mut st: libc::statfs = unsafe { std::mem::zeroed() };
        // SAFETY: a NUL-terminated path and a zeroed out-struct of the right type.
        let rc = unsafe { libc::statfs(c.as_ptr(), &mut st) };
        rc == 0 && st.f_type as i64 == TMPFS_MAGIC
    }
    #[cfg(not(target_os = "linux"))]
    {
        let _ = path;
        true
    }
}

/// `$XDG_RUNTIME_DIR/tillandsias`: the per-session tmpfs root that holds the
/// unseal key, the runtime secrets and (slice 2b) the CA key bytes. Unused
/// under test, where the CA key store stays off its real home.
#[cfg_attr(any(test, not(unix)), allow(dead_code))]
pub(crate) fn runtime_dir_tillandsias() -> PathBuf {
    unseal_key_file_path()
        .parent()
        .and_then(|d| d.parent())
        .expect("the runtime dir has a tillandsias directory")
        .to_path_buf()
}

/// 1118-fqfk slice 2a: where per-container credentials live for a container's
/// life. Podman file-driver secrets, and the copy podman keeps under every
/// container's userdata, are plaintext on durable disk; this directory is on
/// tmpfs and goes away with the session.
pub(crate) fn runtime_secret_path(name: &str) -> PathBuf {
    unseal_key_file_path()
        .parent()
        .and_then(|d| d.parent())
        .expect("the runtime dir has a tillandsias directory")
        .join("secrets")
        .join(name)
}

/// Write one runtime secret: a 0444 file in a 0700 tmpfs directory, replaced
/// atomically (write a sibling, then rename) so a concurrent reader never sees
/// half a credential. 0444 because the reader is whatever uid the container
/// maps, as podman's own secret mounts were readable; the 0700 directory keeps
/// every other host user out. Refuses off tmpfs.
#[cfg(all(unix, feature = "vault"))]
pub(crate) fn write_runtime_secret(name: &str, bytes: &[u8]) -> Result<PathBuf, String> {
    use std::io::Write;
    use std::os::unix::fs::{DirBuilderExt, OpenOptionsExt, PermissionsExt};
    if name.is_empty() || name.contains('/') || name.starts_with('.') {
        return Err(format!("invalid runtime secret name {name:?}"));
    }
    let path = runtime_secret_path(name);
    let dir = path.parent().expect("a runtime secret has a directory");
    fs::DirBuilder::new()
        .recursive(true)
        .mode(0o700)
        .create(dir)
        .map_err(|e| format!("create {}: {e}", dir.display()))?;
    fs::set_permissions(dir, fs::Permissions::from_mode(0o700))
        .map_err(|e| format!("chmod {}: {e}", dir.display()))?;
    if !path_is_tmpfs(dir) {
        return Err(format!(
            "refused:runtime-secret-not-tmpfs: {} is not on tmpfs, and {name} may not be \
             written to durable disk (1118-fqfk)\n  \
             why: a plaintext credential on disk outlives the container that needed it\n  \
             remedy: run tillandsias in a login session whose XDG_RUNTIME_DIR is the \
             per-user tmpfs (/run/user/<uid>)",
            dir.display()
        ));
    }
    let tmp = dir.join(format!(".{name}.{}", std::process::id()));
    let _ = fs::remove_file(&tmp);
    let mut file = fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o400)
        .open(&tmp)
        .map_err(|e| format!("create {}: {e}", tmp.display()))?;
    file.write_all(bytes)
        .map_err(|e| format!("write {}: {e}", tmp.display()))?;
    fs::set_permissions(&tmp, fs::Permissions::from_mode(0o444))
        .map_err(|e| format!("chmod {}: {e}", tmp.display()))?;
    fs::rename(&tmp, &path).map_err(|e| format!("rename to {}: {e}", path.display()))?;
    Ok(path)
}

#[cfg(not(unix))]
#[cfg(feature = "vault")]
pub(crate) fn write_runtime_secret(name: &str, _bytes: &[u8]) -> Result<PathBuf, String> {
    Err(format!(
        "runtime secret {name} needs a unix tmpfs runtime dir"
    ))
}

/// Overwrite a runtime secret with zeros and remove it.
#[cfg(feature = "vault")]
pub(crate) fn remove_runtime_secret(name: &str) {
    let path = runtime_secret_path(name);
    if let Ok(meta) = fs::metadata(&path) {
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let _ = fs::set_permissions(&path, fs::Permissions::from_mode(0o600));
        }
        let _ = fs::write(&path, vec![0u8; meta.len() as usize]);
        let _ = fs::remove_file(&path);
    }
}

/// The bind-mount source and target for runtime secret `name`, for the
/// `ContainerSpec::bind_mount` builder (which relabels shared, like `z`).
pub(crate) fn runtime_secret_bind(name: &str, opts: &str) -> (String, String) {
    let target = opts
        .split(',')
        .find_map(|kv| kv.strip_prefix("target="))
        .unwrap_or(name);
    (
        runtime_secret_path(name).display().to_string(),
        format!("/run/secrets/{target}"),
    )
}

/// The `--volume` value that hands runtime secret `name` to a container where
/// a podman `--secret name,<opts>` used to put it: `/run/secrets/<target>`,
/// with `target=` taken from `opts` (else the name). `z` relabels the tmpfs
/// file for SELinux-confined containers, as podman did for its secret mounts.
pub(crate) fn runtime_secret_volume(name: &str, opts: &str) -> String {
    let target = opts
        .split(',')
        .find_map(|kv| kv.strip_prefix("target="))
        .unwrap_or(name);
    format!(
        "{}:/run/secrets/{target}:ro,z",
        runtime_secret_path(name).display()
    )
}

pub(crate) fn container_exit_state(name: &str) -> Option<(String, i64)> {
    #[cfg(test)]
    let _turn = crate::runtime_assets::podman_turn()?;
    let out = podman_cmd_sync()
        .args([
            "inspect",
            "--format",
            "{{.State.Status}} {{.State.ExitCode}}",
            name,
        ])
        .output_bounded(tillandsias_podman::OperationKind::Inspect.default_budget())
        .ok()?;
    if !out.status.success() {
        return None;
    }
    let raw = String::from_utf8_lossy(&out.stdout);
    let mut parts = raw.split_whitespace();
    let status = parts.next()?.to_string();
    let code = parts.next()?.parse::<i64>().ok()?;
    Some((status, code))
}

/// Order 1784-skfj: whether `name` is running, or `None` when podman did not
/// answer (a budget kill, a spawn error, any failure that is not "no such
/// container"). [`container_running`] folds that `None` into `false`, which is
/// right for "should I start it?" and wrong for "did it die?": on the
/// v56.10.17.1 smoke a wedged podman made a live Vault read as dead and the
/// supervisor re-ensured it.
pub(crate) fn container_running_answer(name: &str) -> Option<bool> {
    #[cfg(test)]
    let _turn = crate::runtime_assets::podman_turn()?;
    let out = podman_cmd_sync()
        .args(["inspect", "--format", "{{.State.Running}}", name])
        .output_bounded(tillandsias_podman::OperationKind::Inspect.default_budget())
        .ok()?;
    if out.status.success() {
        return Some(String::from_utf8_lossy(&out.stdout).trim() == "true");
    }
    inspect_says_absent(&String::from_utf8_lossy(&out.stderr)).then_some(false)
}

/// podman's refusal for a name it has no object for.
pub(crate) fn inspect_says_absent(stderr: &str) -> bool {
    stderr.to_ascii_lowercase().contains("no such")
}

pub(crate) fn container_running(name: &str) -> bool {
    #[cfg(test)]
    let Some(_turn) = crate::runtime_assets::podman_turn() else {
        return false;
    };
    let out = podman_cmd_sync()
        .args(["inspect", "--format", "{{.State.Running}}", name])
        .output_bounded(tillandsias_podman::OperationKind::Inspect.default_budget());
    match out {
        Ok(o) if o.status.success() => String::from_utf8_lossy(&o.stdout).trim() == "true",
        _ => false,
    }
}

/// Minted per-host push policy: `update` on the exact
/// `ssh-client-signer/sign/host-<host>` path and nothing else (D12 shape).
pub fn host_push_policy_name(host: &str) -> String {
    format!("ssh-host-push-{host}")
}

/// The per-host client-signer ROLE name, deliberately the same string as its
/// policy, for the same one-role-one-policy visibility the lane side uses.
pub fn host_push_role_name(host: &str) -> String {
    host_push_policy_name(host)
}

/// Opaque per-project mirror hostname `git-<mirror-id>` (24 chars, a single
/// valid DNS label). The DNS swap point itself is
/// `git_mirror_service_identity` (main.rs, order 659-8faj); this derivation
/// exists so the Vault-side artifacts (host role `allowed_domains`, host-cert
/// principal) name exactly the hostname that function will emit once the
/// opaque identity is wired through it.
pub fn mirror_service_hostname(mirror_id: &str) -> String {
    format!("git-{mirror_id}")
}

/// Name of the minted per-project lane-signer policy (D12).
pub fn mirror_lane_signer_policy_name(mirror_id: &str) -> String {
    format!("ssh-lane-signer-{mirror_id}")
}

/// AppRole name for one lane's ssh-agent sidecar (D6). Deliberately the SAME
/// string as [`mirror_lane_signer_policy_name`]: the design names both the
/// auth binding and the policy `ssh-lane-signer-<mirror-id>`, and a shared
/// name makes the one-role-one-policy pairing visible in every Vault listing.
pub fn mirror_lane_signer_role_name(mirror_id: &str) -> String {
    mirror_lane_signer_policy_name(mirror_id)
}

/// What the OS keychain can say about the unseal share (order 1437-qza3).
/// Without Vault there is no keyring client, so only `Unreachable` is built
/// (vault_absent::probe_keyring_share).
#[cfg_attr(
    any(not(target_os = "linux"), not(feature = "vault")),
    allow(dead_code)
)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum KeyringShare {
    /// The keychain answered and holds a valid 32-byte share.
    Present,
    /// The keychain answered and has no valid share.
    Absent,
    /// The keychain could not be asked: no secret service, a locked keyring,
    /// or a timeout. These cannot be told apart from here (1265-8qr6).
    Unreachable,
}

/// The reset's Vault disposition, one of the three named tokens in
/// host-state-lifecycle (order 1437-qza3, aligned to 1443-bs9z). The tokens
/// are an INTERFACE: fixtures and the tray read them, so do not respell them.
///
/// A SOFT reset never deletes the store under ANY disposition. The
/// disposition only decides what the reset ANNOUNCES; for
/// `AbsentReinitAtInit` the next `--init`'s partial-init guard is what
/// re-initialises the store, with its own loud line.
#[cfg_attr(not(target_os = "linux"), allow(dead_code))]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ResetVaultDisposition {
    /// `Verified:KEEP` — the keyring answered and holds a 32-byte share.
    VerifiedKeep,
    /// `Unverified:KEEP` — the keyring could not be asked. Not evidence of an
    /// absent share, so the store is kept unverified (operator 2026-09-27:
    /// "Unverified:KEEP is ok for a soft reset").
    UnverifiedKeep,
    /// `Absent:REINIT-AT-INIT` — the keyring answered and holds no share, so
    /// the store cannot be unsealed and is re-initialised at the next init.
    AbsentReinitAtInit,
}

#[cfg_attr(not(target_os = "linux"), allow(dead_code))]
impl ResetVaultDisposition {
    /// The token, exactly as the spec spells it.
    pub fn token(self) -> &'static str {
        match self {
            Self::VerifiedKeep => "Verified:KEEP",
            Self::UnverifiedKeep => "Unverified:KEEP",
            Self::AbsentReinitAtInit => "Absent:REINIT-AT-INIT",
        }
    }

    /// The announcement line, verbatim from the host-state-lifecycle table.
    pub fn announcement(self) -> &'static str {
        match self {
            Self::VerifiedKeep => {
                "reset: Vault store kept (Verified:KEEP) — share vault-shamir-share-v1 present"
            }
            Self::UnverifiedKeep => {
                "reset: keyring unreachable — Vault store kept unverified (Unverified:KEEP); it \
                 unseals at next init if the share is there, else init re-initialises it and \
                 says so"
            }
            Self::AbsentReinitAtInit => {
                "reset: no unlocking keyring holds vault-shamir-share-v1 — the Vault store cannot \
                 survive this reset and will be re-initialised at next init"
            }
        }
    }
}

/// Operator ruling 2026-09-27: "the presence of an unlocking keyring should be
/// a requirement to survive the vault store." Decided by asking the keyring
/// alone: an unreachable keyring is not evidence of an absent share.
#[cfg_attr(not(target_os = "linux"), allow(dead_code))]
pub fn reset_vault_disposition(keyring: KeyringShare) -> ResetVaultDisposition {
    match keyring {
        KeyringShare::Present => ResetVaultDisposition::VerifiedKeep,
        KeyringShare::Unreachable => ResetVaultDisposition::UnverifiedKeep,
        KeyringShare::Absent => ResetVaultDisposition::AbsentReinitAtInit,
    }
}

/// Order 1770-z575: the Cloudflare store's ONE answer to "Vault is stopped":
/// start the Vault enclave alone (ensure_vault_running builds or reuses the
/// single vault image, then launches and unseals it), never the full `--init`
/// image set. MEASURED on macuahuitl, v56.10.16.2, no tray running: the read
/// refused vault-unavailable and its remedy sent the operator to `--init`,
/// which rebuilt every image and froze the desktop, while the write path
/// already knew how to start Vault by itself.
/// 2000-camv: a read-only process (`--cloud-usage`) never starts Vault: a
/// start from a hook's environment re-minted the host CA under the running
/// Vault. It reports the stopped Vault instead.
#[cfg(any(test, feature = "vault"))]
pub(crate) fn vault_up_or_start_unless(
    read_only: bool,
    running: impl FnOnce() -> bool,
    start: impl FnOnce() -> Result<(), String>,
) -> Result<(), String> {
    if running() {
        return Ok(());
    }
    if read_only {
        return Err("vault-unavailable:not-running".into());
    }
    eprintln!(
        "note:cloudflare-store:vault-not-running:starting-the-vault-enclave-only (no other image is built or started)"
    );
    start().map_err(|_| "vault-start-failed".to_string())
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Order 430 / 1488-m96k: Codex reads CODEX_API_KEY and ignores
    /// OPENAI_API_KEY, so the OpenAI provider must hand it CODEX_API_KEY.
    #[test]
    fn the_openai_provider_hands_codex_codex_api_key() {
        assert_eq!(ProviderId::Openai.env_var(), "CODEX_API_KEY");
        assert_ne!(ProviderId::Openai.env_var(), "OPENAI_API_KEY");
        assert_eq!(ProviderId::Anthropic.env_var(), "ANTHROPIC_API_KEY");
        assert_eq!(ProviderId::Gemini.env_var(), "GEMINI_API_KEY");
    }
}
