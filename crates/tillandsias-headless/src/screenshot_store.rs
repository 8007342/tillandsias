//! ORDER 2065-9hfj: `browser.screenshot` hands the agent a file, not base64.
//!
//! The browser tools run on the host side; the agent reads files in its forge.
//! So the PNG is streamed into the calling lane's own forge, the one
//! `local_web_preview` proves belongs to it, and lands in the project's cache
//! volume. Every harness in the forge can read there, and /tmp is a small tmpfs.
//! Nothing in the request names a container, a path or a file.
//!
//! @trace spec:host-browser-mcp

use std::time::Duration;
use tillandsias_browser_mcp::server::{SavedScreenshot, ScreenshotStore};

/// In the project's cache volume (`forge_tool_cache_volume`), mounted in every
/// lane at this path.
const DIR: &str = "/home/forge/.cache/tillandsias-project/screenshots";
/// Old screenshots go by age and count, whichever comes first, on each save.
const KEEP_DAYS: u32 = 7;
const KEEP_COUNT: u32 = 50;

/// `$1` directory, `$2` file name, `$3` byte count, `$4` days, `$5` count. The
/// name appears only once the file is whole. Names start with the time, so
/// their order is their age. Pruning never fails a save.
const SAVE_SH: &str = r#"set -eu
mkdir -p "$1"; cd "$1"
trap 'rm -f -- ".$2.part"' EXIT
cat > ".$2.part"
[ "$(wc -c < ".$2.part")" -eq "$3" ] || { echo "only part of the image arrived" >&2; exit 4; }
mv -- ".$2.part" "$2"
{ find . -maxdepth 1 -type f \( -name 'shot-*.png' -o -name '.shot-*.png.part' \) -mtime "+$4" -exec rm -f -- {} +
  ls -1 | grep '^shot-.*\.png$' | sort -r | tail -n "+$(($5 + 1))" | while read -r f; do rm -f -- "$f"; done
} 2>/dev/null || true
"#;

fn save_args(dir: &str, name: &str, bytes: usize) -> Vec<String> {
    vec![
        "-c".into(),
        SAVE_SH.into(),
        "sh".into(),
        dir.into(),
        name.into(),
        bytes.to_string(),
        KEEP_DAYS.to_string(),
        KEEP_COUNT.to_string(),
    ]
}

/// `shot-<milliseconds>-<pid>-<n>.png`: sorts by time, and two windows shot in
/// the same millisecond do not share a name.
fn file_name() -> String {
    use std::sync::atomic::{AtomicU32, Ordering};
    static N: AtomicU32 = AtomicU32::new(0);
    let ms = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |d| d.as_millis());
    let n = N.fetch_add(1, Ordering::Relaxed);
    format!("shot-{ms:013}-{}-{n}.png", std::process::id())
}

fn size(png: &[u8]) -> Result<(u32, u32), String> {
    crate::imagegen_tool::png_facts(png)
        .map(|(w, h, _)| (w, h))
        .ok_or_else(|| "the browser returned no PNG".to_string())
}

/// Saves into the live forge of one lane.
pub(crate) struct LaneScreenshots {
    pub(crate) project: String,
    pub(crate) instance: String,
}

impl ScreenshotStore for LaneScreenshots {
    fn save(&self, png: &[u8]) -> Result<SavedScreenshot, String> {
        let (width, height) = size(png)?;
        let lane = crate::local_web_preview::resolve_live_source(&self.project, &self.instance)?;
        let name = file_name();
        let mut cmd = tillandsias_podman::podman_cmd_sync();
        cmd.args(["exec", "-i", &lane.forge_id, "sh"])
            .args(save_args(DIR, &name, png.len()));
        let out = cmd
            .output_bounded_with_stdin(png, Duration::from_secs(30))
            .map_err(|e| format!("writing in the forge failed: {e}"))?;
        if !out.status.success() {
            return Err(format!(
                "writing in the forge failed: {}",
                String::from_utf8_lossy(&out.stderr).trim()
            ));
        }
        Ok(SavedScreenshot {
            path: format!("{DIR}/{name}"),
            width,
            height,
        })
    }
}

#[cfg(all(test, unix))]
mod tests {
    use super::*;
    use std::io::Write;

    /// Runs the real script as the forge would, on a scratch directory.
    fn save(dir: &std::path::Path, name: &str, body: &[u8], claim: usize) -> (bool, String) {
        let mut child = std::process::Command::new("sh")
            .args(save_args(dir.to_str().unwrap(), name, claim))
            .stdin(std::process::Stdio::piped())
            .stderr(std::process::Stdio::piped())
            .spawn()
            .unwrap();
        child.stdin.take().unwrap().write_all(body).unwrap();
        let out = child.wait_with_output().unwrap();
        (
            out.status.success(),
            String::from_utf8_lossy(&out.stderr).into_owned(),
        )
    }

    fn names(dir: &std::path::Path) -> Vec<String> {
        let mut v: Vec<String> = std::fs::read_dir(dir)
            .unwrap()
            .map(|e| e.unwrap().file_name().to_string_lossy().into_owned())
            .collect();
        v.sort();
        v
    }

    #[test]
    fn screenshot_store_saves_whole_files_and_keeps_the_newest() {
        let tmp = tempfile::tempdir().unwrap();
        let dir = tmp.path().join("cache/screenshots");
        let (ok, err) = save(&dir, "shot-0000000000001-a.png", b"\x89PNG\x00\r\n", 7);
        assert!(ok, "{err}");
        assert_eq!(
            std::fs::read(dir.join("shot-0000000000001-a.png")).unwrap(),
            b"\x89PNG\x00\r\n"
        );
        // Part of an image is refused and leaves nothing behind.
        let (ok, err) = save(&dir, "shot-0000000000002-a.png", b"abc", 9);
        assert!(!ok && err.contains("only part"), "{err}");
        assert_eq!(names(&dir), ["shot-0000000000001-a.png"]);

        // Count: 50 stay, the oldest name goes first. Other files are not ours.
        std::fs::write(dir.join("notes.txt"), "mine").unwrap();
        for i in 2..=50 {
            std::fs::write(dir.join(format!("shot-{i:013}-a.png")), "x").unwrap();
        }
        assert!(save(&dir, "shot-0000000000099-a.png", b"new", 3).0);
        let left = names(&dir);
        assert_eq!(left.len(), 51, "{left:?}");
        assert!(left.contains(&"notes.txt".to_string()));
        assert!(!left.contains(&"shot-0000000000001-a.png".to_string()));
        assert!(left.contains(&"shot-0000000000099-a.png".to_string()));

        // Age: 8 days old goes although there is room for it.
        let old = std::time::SystemTime::now() - Duration::from_secs(9 * 86_400);
        for n in ["shot-0000000000050-a.png", "notes.txt"] {
            std::fs::File::options()
                .write(true)
                .open(dir.join(n))
                .unwrap()
                .set_modified(old)
                .unwrap();
        }
        std::fs::remove_file(dir.join("shot-0000000000040-a.png")).unwrap();
        std::fs::remove_file(dir.join("shot-0000000000041-a.png")).unwrap();
        assert!(save(&dir, "shot-0000000000100-a.png", b"new", 3).0);
        let left = names(&dir);
        assert!(!left.contains(&"shot-0000000000050-a.png".to_string()));
        assert!(left.contains(&"notes.txt".to_string()));
    }

    #[test]
    fn screenshot_store_reads_the_size_and_refuses_what_is_not_a_png() {
        let mut png = b"\x89PNG\r\n\x1a\n\0\0\0\x0dIHDR".to_vec();
        png.extend(1080u32.to_be_bytes());
        png.extend(2400u32.to_be_bytes());
        png.extend([8, 2, 0, 0, 0, 0, 0, 0, 0]);
        assert_eq!(size(&png), Ok((1080, 2400)));
        assert!(size(b"not a png").is_err());
    }

    #[test]
    fn screenshot_store_names_sort_by_time_and_do_not_collide() {
        let (a, b) = (file_name(), file_name());
        assert!(a.starts_with("shot-") && a.ends_with(".png"), "{a}");
        assert_ne!(a, b);
        assert!(!a.contains(['/', ' ']));
    }
}
