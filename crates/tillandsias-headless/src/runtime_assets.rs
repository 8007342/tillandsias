// @trace spec:user-runtime-lifecycle, spec:linux-native-portable-executable, spec:init-command
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::collections::BTreeMap;
use std::fs;
#[cfg(unix)]
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use tillandsias_core::image_builder::{
    ImageBuildIdentity, ImageBuildSpec, image_build_identity as compute_image_build_identity,
};

// ORDER 1916-embd: generated and embedded by the tillandsias-embed crate.
pub(crate) use tillandsias_embed::EmbeddedRuntimeAsset;
use tillandsias_embed::runtime_assets as embedded_assets;

#[derive(Debug, Serialize, Deserialize)]
struct RuntimeAssetManifest {
    version: String,
    manifest_digest: String,
    #[serde(default)]
    materialized_at: String,
    file_count: usize,
    files: Vec<RuntimeAssetManifestFile>,
}

#[derive(Debug, Serialize, Deserialize)]
struct RuntimeAssetManifestFile {
    path: String,
    executable: bool,
    sha256: String,
}

pub(crate) fn runtime_data_dir() -> PathBuf {
    if let Ok(xdg) = std::env::var("XDG_DATA_HOME")
        && !xdg.trim().is_empty()
    {
        return PathBuf::from(xdg).join("tillandsias");
    }

    if let Ok(home) = std::env::var("HOME")
        && !home.trim().is_empty()
    {
        return PathBuf::from(home)
            .join(".local")
            .join("share")
            .join("tillandsias");
    }

    std::env::temp_dir().join("tillandsias-data")
}

pub(crate) fn runtime_asset_root(version: &str) -> PathBuf {
    runtime_data_dir().join("runtime").join(version)
}

pub(crate) fn ensure_runtime_assets(version: &str, debug: bool) -> Result<PathBuf, String> {
    let root = runtime_asset_root(version);
    if validate_runtime_assets(version, &root)? {
        if debug {
            eprintln!(
                "[tillandsias] runtime assets ready at {} ({})",
                root.display(),
                embedded_manifest_digest()
            );
        }
        return Ok(root);
    }

    materialize_runtime_assets(version, &root)?;
    if debug {
        eprintln!(
            "[tillandsias] materialized runtime assets at {} ({})",
            root.display(),
            embedded_manifest_digest()
        );
    }
    Ok(root)
}

pub(crate) fn validate_runtime_assets(version: &str, root: &Path) -> Result<bool, String> {
    let manifest_path = root.join("manifest.json");
    if !manifest_path.is_file() {
        return Ok(false);
    }

    let manifest_text = fs::read_to_string(&manifest_path)
        .map_err(|e| format!("Failed to read runtime asset manifest: {e}"))?;
    let manifest: RuntimeAssetManifest = match serde_json::from_str(&manifest_text) {
        Ok(manifest) => manifest,
        Err(_) => return Ok(false),
    };

    if manifest.version != version
        || manifest.manifest_digest != embedded_manifest_digest()
        || manifest.materialized_at.trim().is_empty()
        || manifest.file_count != embedded_assets().len()
    {
        return Ok(false);
    }

    for asset in embedded_assets() {
        let path = root.join(asset.path);
        let bytes = match fs::read(&path) {
            Ok(bytes) => bytes,
            Err(_) => return Ok(false),
        };
        if bytes.as_slice() != asset.bytes {
            return Ok(false);
        }
        #[cfg(unix)]
        {
            let mode = fs::metadata(&path)
                .map_err(|e| format!("Failed to read runtime asset metadata: {e}"))?
                .permissions()
                .mode();
            if asset.executable && mode & 0o111 == 0 {
                return Ok(false);
            }
        }
    }

    Ok(true)
}

fn materialize_runtime_assets(version: &str, root: &Path) -> Result<(), String> {
    let parent = root
        .parent()
        .ok_or_else(|| "Runtime asset root has no parent".to_string())?;
    fs::create_dir_all(parent)
        .map_err(|e| format!("Failed to create runtime asset parent: {e}"))?;

    let tmp = parent.join(format!(".{}.tmp-{}", version, std::process::id()));
    if tmp.exists() {
        fs::remove_dir_all(&tmp)
            .map_err(|e| format!("Failed to remove stale runtime asset temp dir: {e}"))?;
    }
    fs::create_dir_all(&tmp)
        .map_err(|e| format!("Failed to create runtime asset temp dir: {e}"))?;

    for asset in embedded_assets() {
        write_asset(&tmp, asset)?;
    }

    let manifest = RuntimeAssetManifest {
        version: version.to_string(),
        manifest_digest: embedded_manifest_digest(),
        materialized_at: chrono::Utc::now().to_rfc3339(),
        file_count: embedded_assets().len(),
        files: embedded_assets()
            .iter()
            .map(|asset| RuntimeAssetManifestFile {
                path: asset.path.to_string(),
                executable: asset.executable,
                sha256: sha256_hex(asset.bytes),
            })
            .collect(),
    };
    let manifest_json = serde_json::to_string_pretty(&manifest)
        .map_err(|e| format!("Failed to serialize runtime asset manifest: {e}"))?;
    fs::write(tmp.join("manifest.json"), manifest_json)
        .map_err(|e| format!("Failed to write runtime asset manifest: {e}"))?;

    if root.exists() {
        fs::remove_dir_all(root)
            .map_err(|e| format!("Failed to replace existing runtime asset dir: {e}"))?;
    }
    fs::rename(&tmp, root).map_err(|e| {
        let _ = fs::remove_dir_all(&tmp);
        format!("Failed to publish runtime asset dir: {e}")
    })?;

    Ok(())
}

fn write_asset(root: &Path, asset: &EmbeddedRuntimeAsset) -> Result<(), String> {
    let rel = Path::new(asset.path);
    if rel.components().any(|c| {
        matches!(
            c,
            std::path::Component::ParentDir | std::path::Component::RootDir
        )
    }) {
        return Err(format!(
            "Invalid embedded runtime asset path: {}",
            asset.path
        ));
    }

    let dest = root.join(rel);
    if let Some(parent) = dest.parent() {
        fs::create_dir_all(parent)
            .map_err(|e| format!("Failed to create runtime asset directory: {e}"))?;
    }
    fs::write(&dest, asset.bytes)
        .map_err(|e| format!("Failed to write runtime asset {}: {e}", asset.path))?;

    #[cfg(unix)]
    {
        let mode = if asset.executable { 0o755 } else { 0o644 };
        fs::set_permissions(&dest, fs::Permissions::from_mode(mode))
            .map_err(|e| format!("Failed to set runtime asset permissions: {e}"))?;
    }

    Ok(())
}

pub(crate) fn root_manifest_digest(root: &Path) -> Result<String, String> {
    let manifest_text = fs::read_to_string(root.join("manifest.json"))
        .map_err(|e| format!("Failed to read runtime asset manifest: {e}"))?;
    let manifest: RuntimeAssetManifest = serde_json::from_str(&manifest_text)
        .map_err(|e| format!("Failed to parse runtime asset manifest: {e}"))?;
    Ok(manifest.manifest_digest)
}

pub(crate) fn image_identity(
    root: &Path,
    image_name: &str,
    version: &str,
    build_args: BTreeMap<String, String>,
    dependency_digests: BTreeMap<String, String>,
) -> Result<ImageBuildIdentity, String> {
    let rel = image_context_rel(image_name)?;
    let context = root.join(rel);
    if !context.is_dir() {
        return Err(format!(
            "Runtime image context not found for {image_name}: {}",
            context.display()
        ));
    }

    let containerfile = context.join(containerfile_name(image_name));
    let spec = ImageBuildSpec {
        image_name: image_name.to_string(),
        context_root: context,
        containerfile,
        build_args,
        dependency_digests,
        version: version.to_string(),
    };
    compute_image_build_identity(&spec).map_err(|e| e.to_string())
}

/// The Containerfile of `image_name`, inside its context dir.
pub(crate) fn containerfile_name(image_name: &str) -> String {
    match image_name {
        "forge-base" => "Containerfile.base".to_string(),
        "chromium-core" => "Containerfile.core".to_string(),
        "chromium-framework" => "Containerfile.framework".to_string(),
        // 1861-nmpp: every studio lane image shares images/studio (the front
        // and the registry copy), one Containerfile per studio.
        name => match studio_image_id(name) {
            Some(id) => format!("Containerfile.{id}"),
            None => "Containerfile".to_string(),
        },
    }
}

/// 1861-nmpp: the registry id of a studio lane image `studio-<id>`.
pub(crate) fn studio_image_id(image_name: &str) -> Option<&str> {
    let id = image_name.strip_prefix("studio-")?;
    crate::studio::find(id).map(|_| id)
}

pub(crate) fn image_context_rel(image_name: &str) -> Result<&'static str, String> {
    match image_name {
        "forge-base" | "forge" => Ok("images/default"),
        "proxy" => Ok("images/proxy"),
        "git" => Ok("images/git"),
        "inference" => Ok("images/inference"),
        "web" => Ok("images/web"),
        "web-wrangler" => Ok("images/web-wrangler"),
        "router" => Ok("images/router"),
        "chromium-core" | "chromium-framework" => Ok("images/chromium"),
        // 1656-tjv4: the WebKit engine window, built on first use.
        "webkit" => Ok("images/webkit"),
        // 1637-5765: the opt-in Flutter toolchain, built on first use.
        "flutter" => Ok("images/flutter"),
        // 2959-c7x8: the opt-in Lean 4 toolchain, built on first use.
        "lean" => Ok("images/lean"),
        // 3037-sp91: the opt-in Blender (bpy) toolchain, built on first use.
        "blender" => Ok("images/blender"),
        // 1874-b9tg: local image generation, built on first use.
        "imagegen" => Ok("images/imagegen"),
        // 1874-zry8: the opt-in ComfyUI studio, built only when a project enables it.
        "imagegen-studio" => Ok("images/imagegen-studio"),
        // 1956-ucix: the CorridorKey 2.0 proof of concept, built on first use.
        "imagegen-corridorkey" => Ok("images/imagegen-corridorkey"),
        // 2055-grzz: the audio studio appliance, built on first use.
        "audio-studio" => Ok("images/audio-studio"),
        "vault" => Ok("images/vault"),
        // 3009-tau8: the nftables writer --mesh-login runs beside the node.
        "mesh-fw" => Ok("images/mesh-fw"),
        name if studio_image_id(name).is_some() => Ok("images/studio"),
        other => Err(format!("Unknown image type: {other}")),
    }
}

/// The embedded assets are compiled in, so their digest is a constant of the
/// process: 1920-lnch computes it once (it was 3 hashes of ~20 MB per
/// `--init`, ~10 ms each, measured on yoga 2026-11-03).
pub(crate) fn embedded_manifest_digest() -> String {
    static DIGEST: std::sync::OnceLock<String> = std::sync::OnceLock::new();
    DIGEST
        .get_or_init(|| {
            let t = std::time::Instant::now();
            let d = compute_embedded_manifest_digest();
            if std::env::var_os("TILLANDSIAS_DEBUG").is_some() {
                eprintln!(
                    "[tillandsias] embedded manifest digest computed ({} ms)",
                    t.elapsed().as_millis()
                );
            }
            d
        })
        .clone()
}

fn compute_embedded_manifest_digest() -> String {
    let mut hasher = Sha256::new();
    for asset in embedded_assets() {
        hasher.update(asset.path.as_bytes());
        hasher.update([0]);
        hasher.update([u8::from(asset.executable)]);
        hasher.update([0]);
        hasher.update(asset.bytes);
        hasher.update([0]);
    }
    let digest = hasher.finalize();
    hex_digest(&digest)
}

fn sha256_hex(bytes: &[u8]) -> String {
    let mut hasher = Sha256::new();
    hasher.update(bytes);
    let digest = hasher.finalize();
    hex_digest(&digest)
}

fn hex_digest(bytes: &[u8]) -> String {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut out = String::with_capacity(bytes.len() * 2);
    for byte in bytes {
        out.push(HEX[(byte >> 4) as usize] as char);
        out.push(HEX[(byte & 0x0f) as usize] as char);
    }
    out
}

/// Process-wide lock for tests that mutate environment variables.
///
/// `std::env::set_var` is process-global and unsound to race with `getenv`,
/// so EVERY env-mutating test in this crate must serialise on the SAME lock
/// (order 434). Moved to `crate::test_support::env_lock` (order 1437-5czv) so
/// every OTHER independent env mutex in the crate could be retired onto it
/// too; re-exported here so this call site keeps working unchanged.
#[cfg(test)]
pub(crate) use crate::test_support::env_lock;

/// Process-wide lock for tests that repoint the `TILLANDSIAS_PODMAN_BIN` seam.
///
/// SAME REASON AS `env_lock`, ONE LEVEL DOWN, AND IT WAS LEARNED THE HARD WAY.
/// That var is a single process-global string, and THREE test modules write it:
/// `main.rs` (the fake-podman fixtures, which point it at a scratch script),
/// `accel_probe.rs` (which pins it to `/bin/false`), and `remote_projects.rs`
/// (which points it at a mock). Each module used to guard it with a mutex of
/// its OWN, and two independent mutexes serialise nothing — so a module that
/// held "the" seam lock could still have the var changed underneath it by a
/// different module holding a different lock.
///
/// The symptom was `delegated_result_fake_podman_covers_fresh_status_and_
/// exact_timeout_reap`: green 3/3 alone, red in the full suite on a 16-core
/// host, green at `--test-threads=1`, and NOT reproducible on a 20-core host —
/// core count decides the interleaving, not whether the defect is there. It
/// surfaced at a different assert from run to run (the exit-37 wrapper arm, the
/// removal/reap arm) because which arm is reached depends on when the foreign
/// write lands; one cause that reads as two bugs if the transcripts are
/// compared without this note. `status Some(1)` in a `podman rm` failure is the
/// fingerprint of `/bin/false` arriving from `accel_probe`.
///
/// Acquire this BEFORE `env_lock` wherever both are held, so the pair always
/// locks in one order.
///
/// The guard also marks the HOLDING THREAD (order 2696-sz78), so a podman
/// crossing can refuse a test thread that does not hold it: see
/// [`holds_podman_seam`]. Without that, a test that never meant to reach
/// podman (the MCP `tools/list` fixtures, through `studio_key::enabled` ->
/// `local_web_preview::inspect`) ran whatever binary another test had just
/// pointed the seam at, and wrote a stray `ps` into that test's stub log.
#[cfg(test)]
pub(crate) fn podman_seam_lock() -> PodmanSeamLock {
    let guard = PODMAN_SEAM.lock().unwrap_or_else(|e| e.into_inner());
    HOLDS_PODMAN_SEAM.with(|held| held.set(true));
    PodmanSeamLock { _guard: guard }
}

#[cfg(test)]
static PODMAN_SEAM: std::sync::Mutex<()> = std::sync::Mutex::new(());

#[cfg(test)]
thread_local! {
    static HOLDS_PODMAN_SEAM: std::cell::Cell<bool> = const { std::cell::Cell::new(false) };
}

/// The held podman seam. `!Send` (it wraps a `MutexGuard`), so it is dropped
/// on the thread that took it and the per-thread mark is cleared there.
#[cfg(test)]
pub(crate) struct PodmanSeamLock {
    _guard: std::sync::MutexGuard<'static, ()>,
}

#[cfg(test)]
impl Drop for PodmanSeamLock {
    fn drop(&mut self) {
        HOLDS_PODMAN_SEAM.with(|held| held.set(false));
    }
}

/// True only on a thread that currently holds [`podman_seam_lock`].
#[cfg(test)]
pub(crate) fn holds_podman_seam() -> bool {
    HOLDS_PODMAN_SEAM.with(|held| held.get())
}

/// One podman call for a thread that may not hold the seam (order 2745-sgj7):
/// `None` while another test holds it, because `TILLANDSIAS_PODMAN_BIN` may then
/// be that test's stub. Otherwise the call goes ahead, and the returned guard
/// keeps a stub from being installed until it is dropped. A live test that runs
/// alone is therefore still answered, where a flat refusal would tell it that a
/// running container is stopped.
#[cfg(test)]
pub(crate) fn podman_turn() -> Option<Option<std::sync::MutexGuard<'static, ()>>> {
    if holds_podman_seam() {
        return Some(None);
    }
    match PODMAN_SEAM.try_lock() {
        Ok(guard) => Some(Some(guard)),
        Err(std::sync::TryLockError::Poisoned(e)) => Some(Some(e.into_inner())),
        Err(std::sync::TryLockError::WouldBlock) => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::runtime_assets::env_lock;

    #[test]
    fn embedded_assets_include_required_runtime_contexts() {
        let paths = embedded_assets()
            .iter()
            .map(|asset| asset.path)
            .collect::<std::collections::HashSet<_>>();

        for required in [
            "images/default/Containerfile.base",
            "images/default/Containerfile",
            "images/default/skills/advance-work-from-plan/SKILL.md",
            "images/proxy/allowlist.txt",
            "images/web-wrangler/Containerfile",
            "images/web-wrangler/package.json",
            "images/web-wrangler/package-lock.json",
            "images/web-wrangler/wrangler.lock.json",
            "images/web-wrangler/entrypoint.sh",
            "images/webkit/Containerfile",
            "images/webkit/webkit-window.js",
            "images/router/tillandsias-router-sidecar",
            "scripts/manage-cache.sh",
        ] {
            assert!(
                paths.contains(required),
                "missing embedded asset {required}"
            );
        }
    }

    /// ORDER 1767-5q4b. A browser window plays sound but never captures: the
    /// chromium-framework image installs a managed policy that denies audio,
    /// video and screen capture. Measured on yoga 2026-10-17 with this policy:
    /// getUserMedia({audio:true}) rejects NotAllowedError in 112 ms with no
    /// prompt, permissions report `denied`, and a CDP
    /// Browser.grantPermissions(audioCapture) does not lift it.
    #[test]
    fn the_chromium_framework_image_denies_capture_by_managed_policy() {
        let asset = |p: &str| {
            let a = embedded_assets()
                .iter()
                .find(|a| a.path == p)
                .unwrap_or_else(|| panic!("{p} is not embedded"));
            std::str::from_utf8(a.bytes).expect("utf-8").to_string()
        };
        let cf = asset("images/chromium/Containerfile.framework");
        assert!(
            cf.lines().any(|l| l.trim()
                == "COPY chromium-capture-policy.json /etc/chromium/policies/managed/tillandsias-capture.json"),
            "the framework image must install the capture policy into Chromium's managed policy dir"
        );
        let policy: serde_json::Value =
            serde_json::from_str(&asset("images/chromium/chromium-capture-policy.json"))
                .expect("the capture policy is JSON");
        for key in [
            "AudioCaptureAllowed",
            "VideoCaptureAllowed",
            "ScreenCaptureAllowed",
        ] {
            assert_eq!(
                policy[key],
                serde_json::json!(false),
                "{key} must be false: {policy}"
            );
        }
    }

    #[test]
    fn every_containerfile_copy_source_exists_in_embedded_assets() {
        let embedded_paths = embedded_assets()
            .iter()
            .map(|asset| asset.path)
            .collect::<std::collections::HashSet<_>>();

        // List of all containerfiles and their context directories
        let containerfiles = [
            ("images/default/Containerfile.base", "images/default"),
            ("images/default/Containerfile", "images/default"),
            ("images/proxy/Containerfile", "images/proxy"),
            ("images/git/Containerfile", "images/git"),
            ("images/inference/Containerfile", "images/inference"),
            ("images/web/Containerfile", "images/web"),
            ("images/web-wrangler/Containerfile", "images/web-wrangler"),
            ("images/router/Containerfile", "images/router"),
            ("images/chromium/Containerfile.core", "images/chromium"),
            ("images/chromium/Containerfile.framework", "images/chromium"),
            ("images/vault/Containerfile", "images/vault"),
            ("images/webkit/Containerfile", "images/webkit"),
            ("images/flutter/Containerfile", "images/flutter"),
            ("images/lean/Containerfile", "images/lean"),
            ("images/blender/Containerfile", "images/blender"),
            ("images/imagegen/Containerfile", "images/imagegen"),
            ("images/imagegen/Containerfile.cuda", "images/imagegen"),
            (
                "images/imagegen-studio/Containerfile",
                "images/imagegen-studio",
            ),
            (
                "images/imagegen-corridorkey/Containerfile",
                "images/imagegen-corridorkey",
            ),
            ("images/audio-studio/Containerfile", "images/audio-studio"),
        ];

        for (cf_rel_path, context_dir) in containerfiles {
            let cf_asset = embedded_assets()
                .iter()
                .find(|asset| asset.path == cf_rel_path)
                .unwrap_or_else(|| panic!("Containerfile asset not embedded: {cf_rel_path}"));

            let cf_content = std::str::from_utf8(cf_asset.bytes)
                .unwrap_or_else(|e| panic!("Containerfile {cf_rel_path} is not valid UTF-8: {e}"));

            for line in cf_content.lines() {
                let trimmed = line.trim();
                if trimmed.starts_with("COPY ") {
                    // `COPY --from=<stage|image>` sources come from another
                    // build stage, not the build context — the embedded-asset
                    // contract does not apply to them.
                    if trimmed
                        .split_whitespace()
                        .any(|token| token.starts_with("--from="))
                    {
                        continue;
                    }
                    let tokens = trimmed.split_whitespace().skip(1);
                    let mut sources = Vec::new();
                    let mut dest = None;

                    for token in tokens {
                        if token.starts_with("--") {
                            continue;
                        }
                        if let Some(d) = dest {
                            sources.push(d);
                        }
                        dest = Some(token);
                    }

                    assert!(!sources.is_empty(), "No sources found in COPY line: {line}");

                    for src in sources {
                        let clean_src = src.trim_matches(|c| c == '"' || c == '\'' || c == '/');
                        let expected_prefix = if clean_src.is_empty() {
                            format!("{context_dir}/")
                        } else {
                            format!("{context_dir}/{clean_src}")
                        };

                        let found = embedded_paths.iter().any(|path| {
                            if path == &expected_prefix {
                                true
                            } else {
                                path.starts_with(&format!("{expected_prefix}/"))
                            }
                        });

                        assert!(
                            found,
                            "Containerfile {cf_rel_path} COPY source {src} (resolved as {expected_prefix}) not found in embedded assets"
                        );
                    }
                }
            }
        }
    }

    /// 1920-lnch: the cached digest is the computed one, and stays put.
    #[test]
    fn the_embedded_digest_is_computed_once_and_matches_a_fresh_hash() {
        let first = embedded_manifest_digest();
        assert_eq!(first, compute_embedded_manifest_digest());
        assert_eq!(embedded_manifest_digest(), first);
        assert_eq!(first.len(), 64);
    }

    #[test]
    fn materialized_assets_repair_corruption() {
        let _guard = env_lock();
        let temp = tempfile::tempdir().expect("tempdir");
        let old_xdg = std::env::var_os("XDG_DATA_HOME");
        unsafe {
            std::env::set_var("XDG_DATA_HOME", temp.path());
        }

        let root = ensure_runtime_assets("test-version", false).expect("materialize");
        let asset = root.join("images/proxy/allowlist.txt");
        fs::write(&asset, "corrupt").expect("corrupt asset");
        assert!(!validate_runtime_assets("test-version", &root).expect("validate"));
        let repaired = ensure_runtime_assets("test-version", false).expect("repair");
        assert!(validate_runtime_assets("test-version", &repaired).expect("validate repaired"));

        unsafe {
            if let Some(value) = old_xdg {
                std::env::set_var("XDG_DATA_HOME", value);
            } else {
                std::env::remove_var("XDG_DATA_HOME");
            }
        }
    }
}

#[cfg(test)]
mod image_context_parity {
    // 3029-mfwi: `--mesh-login` failed with "Unknown image type: mesh-fw"
    // because main.rs image_specs knew the image and this map did not, and
    // the detached ensure helper resolves through this one.
    #[test]
    fn every_image_main_builds_resolves_here() {
        let main = std::fs::read_to_string(
            std::path::PathBuf::from(
                std::env::var("CARGO_MANIFEST_DIR").expect("cargo sets CARGO_MANIFEST_DIR"),
            )
            .join("src/main.rs"),
        )
        .expect("read main.rs");
        let start = main.find("fn image_specs(").expect("image_specs exists");
        let body = &main[start..];
        let end = body.find("\n}\n").expect("image_specs ends");
        let mut seen = 0;
        for line in body[..end].lines() {
            let t = line.trim_start();
            if !t.starts_with('"') || !t.contains("=> \"images/") {
                continue;
            }
            for name in t.split("=>").next().unwrap().split('|') {
                let name = name.trim().trim_matches('"');
                seen += 1;
                assert!(
                    super::image_context_rel(name).is_ok(),
                    "image_specs builds {name} but image_context_rel does not know it"
                );
            }
        }
        assert!(
            seen >= 10,
            "parsed only {seen} image names from image_specs"
        );
    }
}
