//! An AMD or Intel GPU on Linux for one Blender session (3123-4nhd).
//!
//! NVIDIA comes through CDI and WSL2 through /dev/dxg. Every other card is a
//! render node, /dev/dri/renderD*, which Mesa in the image drives. This module
//! picks one node, says how much memory is free behind it, and names the podman
//! options that hand over that node alone. The host is never changed: a node
//! this user cannot open is named, not chmod-ed.
//!
//! @trace spec:gpu-driver-guard, order:3123-4nhd

use std::path::{Path, PathBuf};

use crate::accel_probe::{GpuMemoryEvidence, largest_prefetchable_bar, memory_model_from_evidence};
use tillandsias_lemonade_relay::memory::display_reserve_bytes;

#[derive(Clone, Debug, PartialEq)]
pub(crate) struct RenderNode {
    pub path: PathBuf,
    /// Its PCI device in sysfs.
    device: PathBuf,
    pub discrete: bool,
}

/// What this computer offers besides CDI and WSL2.
#[derive(Debug, Default, PartialEq)]
pub(crate) struct Nodes {
    /// Nodes this user can open, a discrete card first.
    pub usable: Vec<RenderNode>,
    /// Nodes this user cannot open.
    pub locked: Vec<PathBuf>,
    /// An NVIDIA card is here. Its own driver has no Mesa part, so its node
    /// gives software drawing (measured on lenovinha 2026-12-31): CDI only.
    pub nvidia: bool,
}

fn number(p: &Path) -> Option<u64> {
    std::fs::read_to_string(p).ok()?.trim().parse().ok()
}

pub(crate) fn find() -> Nodes {
    find_at(Path::new("/dev/dri"), Path::new("/sys"))
}

fn find_at(dri: &Path, sys: &Path) -> Nodes {
    let (open, locked) = crate::engine_slots::usable_render_nodes(dri);
    let device = |p: &Path| {
        sys.join("class/drm")
            .join(p.file_name().unwrap_or_default())
            .join("device")
    };
    let is_nvidia = |p: &Path| {
        std::fs::read_link(device(p).join("driver")).is_ok_and(|d| d.ends_with("nvidia"))
    };
    let nvidia = open.iter().chain(&locked).any(|p| is_nvidia(p));
    let mut usable: Vec<_> = open
        .into_iter()
        .filter(|p| !is_nvidia(p))
        .map(|path| {
            let device = device(&path);
            let discrete = memory_model_from_evidence(&GpuMemoryEvidence {
                vram_total: number(&device.join("mem_info_vram_total")),
                vis_vram_total: number(&device.join("mem_info_vis_vram_total")),
                largest_prefetchable_bar: std::fs::read_to_string(device.join("resource"))
                    .ok()
                    .map(|s| largest_prefetchable_bar(&s)),
            }) == Some("discrete");
            RenderNode {
                path,
                device,
                discrete,
            }
        })
        .collect();
    usable.sort_by_key(|n| !n.discrete);
    Nodes {
        usable,
        locked: locked.into_iter().filter(|p| !is_nvidia(p)).collect(),
        nvidia,
    }
}

impl Nodes {
    /// Why Blender gets none of these.
    pub fn none_usable(&self) -> String {
        if let Some(p) = self.locked.first() {
            format!(
                "this computer has a graphics card, but your user may not open {}",
                p.display()
            )
        } else if self.nvidia {
            "this computer has an NVIDIA card, but no CDI file to pass it to a container; \
             nvidia-ctk cdi generate writes one"
                .into()
        } else {
            "this computer has no graphics card".into()
        }
    }
}

impl RenderNode {
    #[cfg(test)]
    pub fn named(name: &str) -> Self {
        RenderNode {
            path: Path::new("/dev/dri").join(name),
            device: PathBuf::new(),
            discrete: false,
        }
    }

    pub fn name(&self) -> String {
        self.path
            .file_name()
            .unwrap_or_default()
            .to_string_lossy()
            .into_owned()
    }

    /// The podman options: this node alone. One that is open to this user only
    /// through a group (0660 root:render) needs that group kept inside.
    pub fn args(&self) -> Vec<String> {
        use std::os::unix::fs::PermissionsExt;
        let mut a = vec!["--device".to_string(), self.path.display().to_string()];
        let open_to_all =
            std::fs::metadata(&self.path).is_ok_and(|m| m.permissions().mode() & 0o006 == 0o006);
        if !open_to_all {
            a.extend(["--group-add".into(), "keep-groups".into()]);
        }
        a
    }

    /// Total and free bytes a render may use. A card that shares system memory
    /// never counts more than the free RAM, less a reserve for the desktop. A
    /// driver without counters (Intel's) is judged by RAM alone, and a discrete
    /// card without them is not judged.
    fn memory(&self, ram_total: Option<u64>, ram_free: Option<u64>) -> (Option<u64>, Option<u64>) {
        let read = |n: &str| number(&self.device.join(n));
        let Some(vram) = read("mem_info_vram_total") else {
            if self.discrete {
                return (None, None);
            }
            // Mesa lets such a card use half of the RAM.
            let total = ram_total.map(|t| t / 2);
            let free = ram_free
                .zip(total)
                .map(|(f, t)| f.saturating_sub(display_reserve_bytes(t * 2)).min(t));
            return (total, free);
        };
        let vram_free = read("mem_info_vram_used").map(|u| vram.saturating_sub(u));
        if self.discrete {
            return (Some(vram), vram_free);
        }
        let gtt = read("mem_info_gtt_total").unwrap_or(0);
        let gtt_free = gtt.saturating_sub(read("mem_info_gtt_used").unwrap_or(0));
        let gtt_free = ram_free.map_or(gtt_free, |f| gtt_free.min(f));
        let total = vram + gtt;
        (
            Some(total),
            vram_free.map(|v| (v + gtt_free).saturating_sub(display_reserve_bytes(total))),
        )
    }

    fn memory_now(&self) -> (Option<u64>, Option<u64>) {
        let m = std::fs::read_to_string("/proc/meminfo").unwrap_or_default();
        let total = m
            .lines()
            .find_map(|l| l.strip_prefix("MemTotal:"))
            .and_then(|r| r.split_whitespace().next()?.parse::<u64>().ok())
            .map(|kib| kib * 1024);
        self.memory(total, crate::gpu_queue::mem_available_bytes(&m))
    }
}

/// So that room is made, and judged, on the card the session will use.
impl crate::gpu_queue::VramMeter for RenderNode {
    fn free_bytes(&self) -> Option<u64> {
        self.memory_now().1
    }
    fn total_bytes(&self) -> Option<u64> {
        self.memory_now().0
    }
}

/// Run in the session's image before the session: it prints which driver
/// Blender really got. A device that attaches is no proof, because Mesa falls
/// back to software without an error.
pub(crate) const PROBE: &str = "import bpy, gpu\ngpu.init()\np = gpu.platform\n\
     print('tillandsias-gpu', p.device_type_get(), p.renderer_get(), sep='|')\n";

/// The renderer the probe named, or why the session would draw in software.
pub(crate) fn probed(stdout: &str) -> Result<String, String> {
    let line = stdout
        .lines()
        .find_map(|l| l.strip_prefix("tillandsias-gpu|"))
        .and_then(|l| l.split_once('|'));
    match line {
        Some(("SOFTWARE", r)) => Err(format!("Blender would still draw in software, with {r}")),
        Some((_, r)) => Ok(r.trim().to_string()),
        None => Err("Blender did not say which driver it would use".into()),
    }
}

/// What to say about the lines Mesa prints on an AMD chip newer than its LLVM:
/// 46 of them on yoga's gfx1152 (2026-12-31), in a render that ran on the card and was
/// fast, because Mesa compiles its shaders without LLVM there.
pub(crate) fn harmless_noise(renderer: &str) -> &'static str {
    if renderer.contains("radeonsi") {
        " Lines saying that LLVM does not support or recognize this processor are harmless."
    } else {
        ""
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::{PermissionsExt, symlink};

    const GIB: u64 = 1 << 30;

    /// A node: its number, driver, sysfs figures and mode.
    type Card<'a> = (u32, &'a str, &'a [(&'a str, u64)], u32);

    /// A computer with these cards.
    fn computer(nodes: &[Card]) -> (tempfile::TempDir, Nodes) {
        let t = tempfile::tempdir().unwrap();
        let dri = t.path().join("dri");
        std::fs::create_dir(&dri).unwrap();
        for (n, driver, files, mode) in nodes {
            let name = format!("renderD{n}");
            let dev = t.path().join("sys/class/drm").join(&name).join("device");
            std::fs::create_dir_all(&dev).unwrap();
            symlink(format!("/drivers/{driver}"), dev.join("driver")).unwrap();
            for (f, v) in *files {
                std::fs::write(dev.join(f), format!("{v}\n")).unwrap();
            }
            let node = dri.join(&name);
            std::fs::write(&node, "").unwrap();
            std::fs::set_permissions(&node, std::fs::Permissions::from_mode(*mode)).unwrap();
        }
        let found = find_at(&dri, &t.path().join("sys"));
        (t, found)
    }

    /// lenovinha's chip, with its real figures.
    const CEZANNE: &[(&str, u64)] = &[
        ("mem_info_vram_total", 2 * GIB),
        ("mem_info_vis_vram_total", 2 * GIB),
        ("mem_info_vram_used", 666_095_616),
        ("mem_info_gtt_total", 7_239_675_904),
        ("mem_info_gtt_used", 142_221_312),
    ];
    const DISCRETE: &[(&str, u64)] = &[
        ("mem_info_vram_total", 16 * GIB),
        ("mem_info_vis_vram_total", GIB / 4),
        ("mem_info_vram_used", 6 * GIB),
    ];

    #[test]
    fn a_discrete_card_comes_first_and_one_node_is_passed() {
        let (_t, n) = computer(&[
            (128, "amdgpu", CEZANNE, 0o666),
            (129, "amdgpu", DISCRETE, 0o600),
            (130, "nvidia", &[], 0o666),
        ]);
        let names: Vec<_> = n.usable.iter().map(RenderNode::name).collect();
        assert_eq!(names, ["renderD129", "renderD128"], "never NVIDIA's");
        assert!(n.nvidia && n.usable[0].discrete && !n.usable[1].discrete);
        let open = n.usable[1].args();
        assert_eq!(open.len(), 2);
        assert!(open[1].ends_with("/renderD128"));
        assert_eq!(n.usable[0].args()[2..], ["--group-add", "keep-groups"]);
    }

    #[test]
    fn the_reason_names_what_is_wrong() {
        let why = |nodes: &[Card]| computer(nodes).1.none_usable();
        assert_eq!(why(&[]), "this computer has no graphics card");
        assert!(why(&[(128, "nvidia", &[], 0o666)]).contains("no CDI file"));
        let (t, n) = computer(&[]);
        drop(t);
        let locked = Nodes {
            locked: vec!["/dev/dri/renderD128".into()],
            ..n
        };
        assert!(
            locked
                .none_usable()
                .contains("may not open /dev/dri/renderD128")
        );
    }

    /// yoga's 840M, idle: a render is asked to fit in half of what it can use,
    /// and does when the RAM is mostly free. The frame measured there took 1.2 GB.
    #[test]
    fn a_small_laptop_chip_has_room_when_the_ram_is_free() {
        let (_t, n) = computer(&[(
            128,
            "amdgpu",
            &[
                ("mem_info_vram_total", 536_870_912),
                ("mem_info_vis_vram_total", 536_870_912),
                ("mem_info_vram_used", 278_650_880),
                ("mem_info_gtt_total", 7_929_778_176),
                ("mem_info_gtt_used", 130_494_464),
            ],
            0o666,
        )]);
        let ram = 15_124 << 20;
        let (total, free) = n.usable[0].memory(Some(ram), Some(10 * GIB));
        assert!(free.unwrap() >= total.unwrap() / 2, "{free:?} of {total:?}");
        let (_, busy) = n.usable[0].memory(Some(ram), Some(2 * GIB));
        assert!(busy.unwrap() < total.unwrap() / 2, "{busy:?} of {total:?}");
    }

    #[test]
    fn a_shared_card_counts_free_ram_and_keeps_a_reserve() {
        let (_t, n) = computer(&[(128, "amdgpu", CEZANNE, 0o666)]);
        let node = &n.usable[0];
        let (total, plenty) = node.memory(Some(16 * GIB), Some(12 * GIB));
        assert_eq!(total, Some(2 * GIB + 7_239_675_904));
        let (_, tight) = node.memory(Some(16 * GIB), Some(GIB));
        let reserve = display_reserve_bytes(total.unwrap());
        assert_eq!(tight, Some(2 * GIB - 666_095_616 + GIB - reserve));
        assert!(plenty > tight);

        let (_t, n) = computer(&[(128, "amdgpu", DISCRETE, 0o666)]);
        let full = n.usable[0].memory(Some(16 * GIB), Some(GIB));
        assert_eq!(full, (Some(16 * GIB), Some(10 * GIB)), "its own memory");

        // Intel has no counters: half the RAM, and never more than is free.
        let (_t, n) = computer(&[(128, "xe", &[], 0o666)]);
        let (total, free) = n.usable[0].memory(Some(16 * GIB), Some(5 * GIB));
        assert_eq!(total, Some(8 * GIB));
        assert_eq!(free, Some(5 * GIB - display_reserve_bytes(16 * GIB)));
        assert_eq!(n.usable[0].memory(None, None), (None, None));
    }

    #[test]
    fn only_a_real_driver_passes_the_probe() {
        let amd = "noise\ntillandsias-gpu|AMD|AMD Radeon Graphics (radeonsi, renoir)\n";
        assert_eq!(
            probed(amd).unwrap(),
            "AMD Radeon Graphics (radeonsi, renoir)"
        );
        let soft = probed("tillandsias-gpu|SOFTWARE|llvmpipe (LLVM 15.0.6)\n").unwrap_err();
        assert!(soft.contains("still draw in software") && soft.contains("llvmpipe"));
        assert!(probed("").is_err());
        assert!(
            harmless_noise("AMD Radeon Graphics (radeonsi, gfx1152, ACO)").contains("harmless")
        );
        assert_eq!(harmless_noise("Mesa Intel(R) Graphics"), "");
    }
}
