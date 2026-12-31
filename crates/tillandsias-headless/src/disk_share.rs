//! ORDER 3124-4qie: when space is short, the project over its share is named.
//!
//! @trace order:3124-4qie
//! (design: openspec/changes/host-resource-quotas, section 5)
//!
//! It only warns: no forge start is refused or delayed for it, and nothing is
//! deleted. Free space is one `statvfs`; use per project is counted only when
//! space is short, on a thread at the lowest priority, and kept 30 minutes.

use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::time::Duration;

const GIB: u64 = 1 << 30;
const KEEP_S: u64 = 30 * 60;
/// One notice about the same thing a day.
const AGAIN_S: u64 = 86_400;
/// A project holding less does not count as a holder.
const HOLDER: u64 = GIB;

/// What Tillandsias keeps per project, and what a person calls it.
const VOLUMES: [(&str, &str); 5] = [
    ("tillandsias-forge-cache-", "its cache"),
    ("tillandsias-mirror-", "its git mirror"),
    ("tillandsias-spec-index-", "its spec index"),
    ("tillandsias-imagegen-", "its pictures"),
    ("tillandsias-audio-", "its sounds"),
];
const LAYER: &str = "files inside its forge";

#[derive(Clone, Copy, Debug, PartialEq)]
struct Space {
    free: u64,
    total: u64,
}

impl Space {
    /// The same reserve as `tillandsias-plan disk-preflight`.
    fn reserve(self) -> u64 {
        (2 * GIB).max(self.total / 100 * 15)
    }
    fn short(self) -> bool {
        self.free < 2 * self.reserve()
    }
}

#[allow(clippy::unnecessary_cast)]
fn space_at(path: &Path) -> Option<Space> {
    use std::os::unix::ffi::OsStrExt;
    let c = std::ffi::CString::new(path.as_os_str().as_bytes()).ok()?;
    let mut st: libc::statvfs = unsafe { std::mem::zeroed() };
    if unsafe { libc::statvfs(c.as_ptr(), &mut st) } != 0 {
        return None;
    }
    let unit = st.f_frsize as u64;
    Some(Space {
        free: st.f_bavail as u64 * unit,
        total: st.f_blocks as u64 * unit,
    })
}

#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
struct Use {
    bytes: u64,
    largest: String,
    largest_bytes: u64,
}

impl Use {
    fn add(&mut self, bytes: u64, name: String, part: u64) {
        self.bytes += bytes;
        if part > self.largest_bytes {
            (self.largest, self.largest_bytes) = (name, part);
        }
    }
}

#[derive(Default, Serialize, Deserialize)]
struct Kept {
    #[serde(default)]
    counted_at: u64,
    #[serde(default)]
    projects: BTreeMap<String, Use>,
    /// The project last named ("" for "the disk is short"), and when.
    #[serde(default)]
    said: Option<(String, u64)>,
}

/// The project a per-project volume belongs to. The last two kinds end in a
/// lane's name, so they need the projects the first three named.
fn owner<'a>(volume: &str, known: &'a [String]) -> Option<(&'a str, &'static str)> {
    VOLUMES.iter().enumerate().find_map(|(i, (prefix, what))| {
        let rest = volume.strip_prefix(prefix)?;
        let p = known
            .iter()
            .filter(|p| rest == *p || (i > 2 && rest.starts_with(&format!("{p}-"))))
            .max_by_key(|p| p.len())?;
        Some((p.as_str(), *what))
    })
}

/// Read `du -xk -d2 <volume>/_data …` and `podman ps --size` into use per
/// project. The largest folder is one step deeper where most of it is there.
fn tally(du: &str, forges: &[(String, u64)]) -> BTreeMap<String, Use> {
    let rows: Vec<(u64, &str, &str)> = du
        .lines()
        .filter_map(|l| {
            let (k, path) = l.split_once('\t')?;
            let (before, inside) = path.split_once("/_data")?;
            let volume = before.rsplit('/').next()?;
            Some((
                k.parse::<u64>().ok()? * 1024,
                volume,
                inside.trim_start_matches('/'),
            ))
        })
        .collect();
    let mut known: Vec<String> = rows
        .iter()
        .filter_map(|r| VOLUMES[..3].iter().find_map(|v| r.1.strip_prefix(v.0)))
        .map(str::to_string)
        .collect();
    known.sort();
    known.dedup();
    let mut out: BTreeMap<String, Use> = BTreeMap::new();
    for (bytes, volume, _) in rows.iter().filter(|r| r.2.is_empty()) {
        let Some((project, what)) = owner(volume, &known) else {
            continue;
        };
        let biggest = |under: &dyn Fn(&str) -> bool| {
            rows.iter()
                .filter(|r| r.1 == *volume && !r.2.is_empty() && under(r.2))
                .max_by_key(|r| r.0)
        };
        let (mut name, mut part) = (what.to_string(), *bytes);
        if let Some(top) = biggest(&|p| !p.contains('/')).filter(|t| t.0 * 2 >= *bytes) {
            let at = format!("{}/", top.2);
            let deep = biggest(&|p| p.starts_with(&at)).filter(|d| d.0 * 2 >= top.0);
            let r = deep.unwrap_or(top);
            (name, part) = (format!("{} in {what}", r.2), r.0);
        }
        out.entry(project.into())
            .or_default()
            .add(*bytes, name, part);
    }
    for (container, bytes) in forges {
        let project = known
            .iter()
            .filter(|p| container.starts_with(&format!("tillandsias-{p}-forge")))
            .max_by_key(|p| p.len());
        if let Some(p) = project {
            out.entry(p.clone())
                .or_default()
                .add(*bytes, LAYER.into(), *bytes);
        }
    }
    out
}

fn gb(b: u64) -> String {
    format!("{:.1} GB", b as f64 / 1e9)
}

/// What to say, and about which project. The share is what may be used at all,
/// divided equally among the projects that hold something; one project alone
/// has no share to pass.
fn notice(space: Space, projects: &BTreeMap<String, Use>) -> Option<(String, String)> {
    if !space.short() {
        return None;
    }
    let holders: Vec<_> = projects.iter().filter(|p| p.1.bytes >= HOLDER).collect();
    let share = (space.total - space.reserve().min(space.total)) / holders.len().max(1) as u64;
    let over = holders
        .iter()
        .filter(|p| p.1.bytes > share)
        .max_by_key(|p| p.1.bytes)
        .filter(|_| holders.len() > 1);
    if let Some((name, u)) = over {
        return Some((
            name.to_string(),
            format!(
                "{} free. {name} uses {}, more than its share of {}. Its largest folder is {} ({}). Nothing was deleted.",
                gb(space.free),
                gb(u.bytes),
                gb(share),
                u.largest,
                gb(u.largest_bytes)
            ),
        ));
    }
    (space.free < space.reserve()).then(|| {
        (
            String::new(),
            format!(
                "The disk is short of space: {} of {} free. Nothing was deleted.",
                gb(space.free),
                gb(space.total)
            ),
        )
    })
}

/// Count, through podman's user namespace where files belong to other ids.
fn count(volumes: &Path) -> Option<BTreeMap<String, Use>> {
    let mut dirs: Vec<PathBuf> = std::fs::read_dir(volumes)
        .ok()?
        .flatten()
        .filter(|e| {
            let n = e.file_name();
            VOLUMES.iter().any(|v| n.to_string_lossy().starts_with(v.0))
        })
        .map(|e| e.path().join("_data"))
        .collect();
    dirs.sort();
    if dirs.is_empty() {
        return Some(BTreeMap::new());
    }
    let du = ["nice", "-n", "19", "du", "-xk", "-d2", "--"];
    let long = Duration::from_secs(600);
    let out = if unsafe { libc::geteuid() } == 0 {
        std::process::Command::new("timeout")
            .arg("600")
            .args(du)
            .args(&dirs)
            .stderr(std::process::Stdio::null())
            .output()
    } else {
        tillandsias_podman::podman_cmd_sync()
            .arg("unshare")
            .args(du)
            .args(&dirs)
            .output_bounded(long)
    }
    .ok()?;
    // A folder that vanished while it was read makes `du` exit 1; its other
    // lines are good.
    let text = String::from_utf8_lossy(&out.stdout).into_owned();
    if text.is_empty() {
        return None;
    }
    let ps = tillandsias_podman::podman_cmd_sync()
        .args(["ps", "-a", "--size", "--format", "json"])
        .output_bounded(long)
        .ok()?;
    let ps: serde_json::Value = serde_json::from_slice(&ps.stdout).unwrap_or_default();
    let forges: Vec<(String, u64)> = ps
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(|c| {
            Some((
                c["Names"][0].as_str()?.to_string(),
                c["Size"]["rwSize"].as_u64()?,
            ))
        })
        .collect();
    Some(tally(&text, &forges))
}

/// The parts of the host this needs, so that a test can say what they answer.
struct Host<'a> {
    space: &'a dyn Fn() -> Option<Space>,
    count: &'a dyn Fn() -> Option<BTreeMap<String, Use>>,
    say: &'a dyn Fn(&str),
    kept: PathBuf,
    now: u64,
}

fn look_with(h: &Host) {
    let Some(space) = (h.space)().filter(|s| s.short()) else {
        return;
    };
    let mut kept: Kept = std::fs::read(&h.kept)
        .ok()
        .and_then(|b| serde_json::from_slice(&b).ok())
        .unwrap_or_default();
    if h.now.saturating_sub(kept.counted_at) >= KEEP_S {
        let Some(projects) = (h.count)() else {
            return;
        };
        (kept.projects, kept.counted_at) = (projects, h.now);
    }
    if let Some((about, text)) = notice(space, &kept.projects) {
        let new = kept
            .said
            .as_ref()
            .is_none_or(|(who, at)| *who != about || h.now.saturating_sub(*at) >= AGAIN_S);
        if new {
            (h.say)(&text);
            kept.said = Some((about, h.now));
        }
    }
    let part = h.kept.with_extension(format!("part{}", std::process::id()));
    let _ = serde_json::to_vec(&kept)
        .map_err(std::io::Error::other)
        .and_then(|b| std::fs::write(&part, b))
        .and_then(|()| std::fs::rename(&part, &h.kept));
}

/// Look once, beside a starting forge. Returns at once; says nothing on the
/// terminal, which belongs to the agent from here on.
pub(crate) fn look(container: &str) {
    if !container.contains("-forge") {
        return;
    }
    let _ = std::thread::Builder::new()
        .name("disk-share".into())
        .spawn(|| {
            let Some(root) = crate::image_build_scope::graph_root() else {
                return;
            };
            look_with(&Host {
                space: &|| space_at(Path::new(root)),
                count: &|| count(&Path::new(root).join("volumes")),
                say: &|text| {
                    tracing::warn!(spec = "disk-usage-detection", "{text}");
                    let _ = std::process::Command::new("notify-send")
                        .args(["--app-name=Tillandsias", "--urgency=normal"])
                        .args(["Tillandsias: disk space is short", text])
                        .stdin(std::process::Stdio::null())
                        .stdout(std::process::Stdio::null())
                        .stderr(std::process::Stdio::null())
                        .status();
                },
                kept: tillandsias_core::config::state_dir().join("disk-share.json"),
                now: std::time::SystemTime::now()
                    .duration_since(std::time::UNIX_EPOCH)
                    .map_or(0, |d| d.as_secs()),
            });
        });
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::cell::{Cell, RefCell};

    const T: u64 = 100 * GIB; // reserve 15 GiB, short under 30 GiB

    fn uses(list: &[(&str, u64)]) -> BTreeMap<String, Use> {
        list.iter()
            .map(|(p, g)| {
                let mut u = Use::default();
                u.add(g * GIB, "sessions in its cache".into(), g * GIB / 2);
                (p.to_string(), u)
            })
            .collect()
    }

    #[test]
    fn disk_share_the_project_over_its_share_is_named_with_its_largest_folder() {
        let s = Space {
            free: 20 * GIB,
            total: T,
        };
        let (who, text) = notice(s, &uses(&[("a", 60), ("b", 5), ("c", 2)])).unwrap();
        assert_eq!(who, "a");
        assert!(
            text.contains("a uses 64.4 GB") && text.contains("sessions in its cache"),
            "{text}"
        );
        // Nobody over it, and still above the reserve: nothing to say.
        assert_eq!(notice(s, &uses(&[("a", 20), ("b", 20)])), None);
        // Small holders do not shrink the others' share.
        assert_eq!(
            notice(s, &uses(&[("a", 40), ("b", 40), ("c", 0), ("d", 0)])),
            None
        );
    }

    #[test]
    fn disk_share_one_project_alone_is_told_only_that_the_disk_is_short() {
        let full = Space {
            free: 5 * GIB,
            total: T,
        };
        let (who, text) = notice(full, &uses(&[("a", 90)])).unwrap();
        assert!(who.is_empty() && !text.contains("share"), "{text}");
        assert_eq!(
            notice(
                Space {
                    free: 20 * GIB,
                    total: T
                },
                &uses(&[("a", 90)])
            ),
            None
        );
    }

    #[test]
    fn disk_share_nothing_is_counted_while_there_is_room_and_nobody_is_nagged() {
        let dir = tempfile::tempdir().unwrap();
        let (counts, said) = (Cell::new(0), RefCell::new(Vec::new()));
        let who = Cell::new("a");
        let run = |free: u64, now: u64| {
            look_with(&Host {
                space: &|| {
                    Some(Space {
                        free: free * GIB,
                        total: T,
                    })
                },
                count: &|| {
                    counts.set(counts.get() + 1);
                    Some(uses(&[(who.get(), 60), ("z", 2)]))
                },
                say: &|t| said.borrow_mut().push(t.to_string()),
                kept: dir.path().join("k.json"),
                now,
            })
        };
        let t = 1_800_000_000;
        run(40, t);
        assert_eq!((counts.get(), said.borrow().len()), (0, 0));
        assert_eq!(std::fs::read_dir(dir.path()).unwrap().count(), 0);
        run(20, t);
        run(20, t + 60);
        assert_eq!(
            (counts.get(), said.borrow().len()),
            (1, 1),
            "kept, and said once"
        );
        run(20, t + KEEP_S);
        assert_eq!((counts.get(), said.borrow().len()), (2, 1));
        who.set("b");
        run(20, t + 2 * KEEP_S);
        assert_eq!(said.borrow().len(), 2, "another project is news");
        run(20, t + 2 * KEEP_S + AGAIN_S);
        assert_eq!(said.borrow().len(), 3, "a day later it is said again");
    }

    #[test]
    fn disk_share_reads_du_and_podman_into_projects() {
        let du = "\
700\t/s/volumes/tillandsias-forge-cache-film/_data/sessions/old
900\t/s/volumes/tillandsias-forge-cache-film/_data/sessions
1000\t/s/volumes/tillandsias-forge-cache-film/_data
50\t/s/volumes/tillandsias-mirror-film/_data
30\t/s/volumes/tillandsias-spec-index-film-two/_data
400\t/s/volumes/tillandsias-imagegen-film-two-default/_data
8\t/s/volumes/tillandsias-imagegen-gone-default/_data
";
        let forges = [
            ("tillandsias-film-two-forge-claude".to_string(), 9 * 1024),
            ("tillandsias-vault".to_string(), 1 << 40),
        ];
        let t = tally(du, &forges);
        assert_eq!(t.keys().collect::<Vec<_>>(), ["film", "film-two"]);
        assert_eq!(
            (t["film"].bytes, t["film"].largest.as_str()),
            (1050 * 1024, "sessions/old in its cache")
        );
        assert_eq!(
            (t["film-two"].bytes, t["film-two"].largest.as_str()),
            (439 * 1024, "its pictures")
        );
    }

    /// This computer's real volumes: `--ignored --nocapture`.
    #[test]
    #[ignore]
    fn disk_share_live_count() {
        let root = Path::new(crate::image_build_scope::graph_root().unwrap());
        let (s, t) = (space_at(root).unwrap(), std::time::Instant::now());
        let u = count(&root.join("volumes")).unwrap();
        eprintln!("{s:?} in {:?}\n{u:#?}\n{:?}", t.elapsed(), notice(s, &u));
    }
}
