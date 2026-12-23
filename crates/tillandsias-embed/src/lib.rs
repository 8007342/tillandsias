// @trace spec:user-runtime-lifecycle, spec:linux-native-portable-executable, spec:init-command
//! ORDER 1916-embd. The runtime assets the headless binary materializes.
//!
//! Default: embedded at build time (build.rs), so the binary is self-contained.
//! Feature `from-source` (headless `assets-from-source`, the dev loop): nothing
//! is embedded and nothing under the asset tree is watched, so editing a
//! cheatsheet costs no rustc work; [`runtime_assets`] reads the same files
//! (the same [`collect`] rules) from the source tree at first use. The root is
//! `TILLANDSIAS_ASSET_SOURCE_ROOT`, else the checkout this crate was built in.

// The embedded regime reads nothing at runtime: collect is build.rs's (by
// #[path]) and, here, only the from-source reader's and the tests'. Without
// the cfg every non-test build warns dead_code, which clippy -D warnings
// refuses (x86_64-pc-windows-gnu cross gate, 1916-embd). collect.rs carries
// its own allow(dead_code) for the tests, which use collect_all only.
#[cfg(any(test, feature = "from-source"))]
mod collect;

#[derive(Clone, Copy, Debug)]
pub struct EmbeddedRuntimeAsset {
    pub path: &'static str,
    pub bytes: &'static [u8],
    pub executable: bool,
}

include!(concat!(env!("OUT_DIR"), "/runtime_assets_generated.rs"));

/// True when this build embeds its assets (the release and gate regime).
pub const ASSETS_EMBEDDED: bool = !cfg!(feature = "from-source");

/// Every runtime asset, sorted by path.
#[cfg(not(feature = "from-source"))]
pub fn runtime_assets() -> &'static [EmbeddedRuntimeAsset] {
    EMBEDDED_RUNTIME_ASSETS
}

/// Every runtime asset, sorted by path, read once from the source tree.
#[cfg(feature = "from-source")]
pub fn runtime_assets() -> &'static [EmbeddedRuntimeAsset] {
    use std::sync::OnceLock;
    static ASSETS: OnceLock<Vec<EmbeddedRuntimeAsset>> = OnceLock::new();
    ASSETS.get_or_init(|| {
        let root = std::env::var_os("TILLANDSIAS_ASSET_SOURCE_ROOT")
            .map(std::path::PathBuf::from)
            .unwrap_or_else(|| std::path::PathBuf::from(env!("TILLANDSIAS_EMBED_REPO_ROOT")));
        collect::collect_all(&root)
            .into_iter()
            .map(|a| {
                let bytes = std::fs::read(&a.source)
                    .unwrap_or_else(|e| panic!("read {}: {e}", a.source.display()));
                EmbeddedRuntimeAsset {
                    path: Box::leak(a.dest.into_boxed_str()),
                    bytes: Box::leak(bytes.into_boxed_slice()),
                    executable: collect::is_executable(&a.source),
                }
            })
            .collect()
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    /// ORDER 1916-embd. The embedded regime serves every asset build.rs
    /// collected, byte for byte, without reading the tree: the source-root
    /// override points at a path that does not exist.
    ///
    /// 2984-hbht: it compares against build.rs's own snapshot of what it read
    /// (path, length, FNV-1a 64), NOT the live tree. The gate restages
    /// git-ignored files under images/ (policy-bin/.stamp, the router sidecar)
    /// between this crate's compile and its test run, and a live-tree compare
    /// went red only inside ./build.sh --check. Each source must still lie
    /// inside THIS checkout, so a binary built from another one fails. Keeping the embed current with
    /// the tree is cargo's rerun-if-changed, which build.rs emits per asset.
    #[cfg(not(feature = "from-source"))]
    #[test]
    fn embedded_regime_serves_every_asset_without_the_source_tree() {
        // SAFETY: this crate's tests are the only readers of this variable.
        unsafe { std::env::set_var("TILLANDSIAS_ASSET_SOURCE_ROOT", "/nonexistent/1916-embd") };
        let served = runtime_assets();
        const { assert!(ASSETS_EMBEDDED) };
        assert_eq!(
            served.len(),
            EMBEDDED_BUILD_SNAPSHOT.len(),
            "embedded count differs from what build.rs collected"
        );
        // memo 2984-hbht: a shared CARGO_TARGET_DIR once compiled ANOTHER
        // checkout's assets into this crate. Every source must be this one's.
        let root = std::path::PathBuf::from(
            std::env::var("CARGO_MANIFEST_DIR").expect("cargo sets CARGO_MANIFEST_DIR"),
        )
        .join("../..")
        .canonicalize()
        .expect("checkout root");
        for (s, (path, source, len, hash)) in served.iter().zip(EMBEDDED_BUILD_SNAPSHOT) {
            assert_eq!(s.path, *path);
            assert!(
                inside(&root, source),
                "{path} was embedded from {source}, outside this checkout {}",
                root.display()
            );
            assert_eq!(s.bytes.len(), *len, "{path}");
            assert_eq!(fnv1a64(s.bytes), *hash, "{path}");
        }
        for p in [
            "images/default/Containerfile",
            "tools/trace-viewer/index.html",
            "scripts/manage-cache.sh",
            "images/default/skills/advance-work-from-plan/SKILL.md",
            "images/default/research/INDEX.md",
        ] {
            assert!(served.iter().any(|a| a.path == p), "{p} is not served");
        }
        println!("ok:embedded-assets-serve-without-source:{}", served.len());
    }

    /// Whether an embedded source lies inside `root` (canonical when it exists).
    fn inside(root: &std::path::Path, source: &str) -> bool {
        let src = std::path::Path::new(source);
        src.canonicalize()
            .unwrap_or_else(|_| src.to_path_buf())
            .starts_with(root)
    }

    /// memo 2984-hbht: the check catches a source from a sibling checkout,
    /// including one whose name only extends this root's.
    #[test]
    fn a_source_from_another_checkout_is_caught() {
        let root = std::path::Path::new("/w/tillandsias");
        assert!(inside(root, "/w/tillandsias/images/default/Containerfile"));
        assert!(!inside(
            root,
            "/w/tillandsias-wt-2949-5itv/images/default/policy-bin/.stamp"
        ));
        assert!(!inside(root, "/elsewhere/images/x"));
    }

    #[cfg(not(feature = "from-source"))]
    fn fnv1a64(bytes: &[u8]) -> u64 {
        bytes.iter().fold(0xcbf2_9ce4_8422_2325, |h, b| {
            (h ^ u64::from(*b)).wrapping_mul(0x0000_0100_0000_01b3)
        })
    }

    /// The from-source regime reads the same list from the tree it is pointed at.
    #[cfg(feature = "from-source")]
    #[test]
    fn from_source_regime_embeds_nothing_and_reads_the_tree() {
        const { assert!(!ASSETS_EMBEDDED) };
        assert!(EMBEDDED_RUNTIME_ASSETS.is_empty());
        let root = std::path::Path::new(
            &std::env::var("CARGO_MANIFEST_DIR").expect("cargo sets CARGO_MANIFEST_DIR"),
        )
        .join("../..");
        assert_eq!(runtime_assets().len(), collect::collect_all(&root).len());
        println!("ok:from-source-assets:{}", runtime_assets().len());
    }
}
