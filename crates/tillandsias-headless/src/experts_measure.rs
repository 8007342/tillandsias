//! Order 2778-ui63: the HOST-side adapter that fills
//! [`tillandsias_core::experts_rungs::Measurement`] from what this process can
//! read, and the `--experts-plan` report (the active rung by name, every
//! skipped rung with its typed reason, and the probe records it read: 2778-47r5).
//!
//! Sources, each behind a seam so tests feed fixtures:
//! - devices: the accel probe's `CapabilityDocument` (discrete VRAM, memory
//!   model, NPU, usability), never re-probed here;
//! - RAM: `/proc/meminfo` text (`MemTotal`, `MemAvailable`);
//! - free VRAM: `nvidia-smi --query-gpu=memory.free` text, when present;
//! - what is loaded: the host Lemonade's `/api/v1/health` body.
//!
//! Vantage: a VM guest (the guest marker, `listen-vsock`, or the probe's side
//! `wsl2-guest`) or a container records itself as such, and the pure plan
//! refuses to size from it. The plan is for the side where the router runs.
//!
//! No machine name enters this file (litmus experts-rungs-no-host-names).
//!
//! @trace order:2778-ui63, order:2773-wubi, spec:inference-policy-router

use crate::accel_probe::CapabilityDocument;
use std::collections::BTreeMap;
use tillandsias_core::experts_probe::{DeviceVersions, MeasuredProbe, ProbeCache};
use tillandsias_core::experts_rungs::{
    Candidate, CatalogRole, DeviceKind, Lane, LoadedModel, MeasuredDevice, Measurement,
    ModelInventory, Vantage, default_catalog, derive,
};

/// `(MemTotal, MemAvailable)` in MiB from `/proc/meminfo` text.
pub(crate) fn parse_meminfo(body: &str) -> Option<(u64, u64)> {
    let kib = |key: &str| -> Option<u64> {
        body.lines()
            .find_map(|l| l.strip_prefix(key)?.strip_prefix(':'))
            .and_then(|v| v.split_whitespace().next()?.parse::<u64>().ok())
    };
    Some((kib("MemTotal")? / 1024, kib("MemAvailable")? / 1024))
}

/// ORDER 2843-w5bq: darwin has no `/proc/meminfo`. Build the same two lines
/// from `sysctl -n hw.memsize` (bytes) and `vm_stat` (pages), so
/// [`parse_meminfo`] and everything after it is unchanged. Available is
/// free + inactive + speculative pages: what macOS can hand out without
/// swapping (wired, active and compressed are not). None when either input
/// does not parse.
pub(crate) fn darwin_meminfo(memsize: &str, vm_stat: &str) -> Option<String> {
    let total = memsize.trim().parse::<u64>().ok().filter(|b| *b > 0)?;
    let page = vm_stat
        .lines()
        .next()?
        .split("page size of ")
        .nth(1)?
        .split_whitespace()
        .next()?
        .parse::<u64>()
        .ok()
        .filter(|p| *p > 0)?;
    let pages = |key: &str| -> Option<u64> {
        vm_stat
            .lines()
            .find_map(|l| l.strip_prefix(key)?.strip_prefix(':'))
            .and_then(|v| v.trim().trim_end_matches('.').parse::<u64>().ok())
    };
    let avail =
        (pages("Pages free")? + pages("Pages inactive")? + pages("Pages speculative")?) * page;
    Some(format!(
        "MemTotal: {} kB\nMemAvailable: {} kB\n",
        total / 1024,
        avail.min(total) / 1024
    ))
}

/// This side's memory as `/proc/meminfo` text: the file on Linux, the
/// [`darwin_meminfo`] synthesis on macOS, empty when neither answers.
fn read_meminfo_text() -> String {
    if let Ok(body) = std::fs::read_to_string("/proc/meminfo") {
        return body;
    }
    if cfg!(target_os = "macos") {
        let run = |cmd: &str, args: &[&str]| {
            std::process::Command::new(cmd)
                .args(args)
                .output()
                .ok()
                .filter(|o| o.status.success())
                .map(|o| String::from_utf8_lossy(&o.stdout).into_owned())
        };
        if let (Some(m), Some(v)) = (
            run("/usr/sbin/sysctl", &["-n", "hw.memsize"]),
            run("/usr/bin/vm_stat", &[]),
        ) {
            return darwin_meminfo(&m, &v).unwrap_or_default();
        }
    }
    String::new()
}

/// One free-MiB figure per line of `nvidia-smi --query-gpu=memory.free
/// --format=csv,noheader,nounits`, in device order.
pub(crate) fn parse_nvidia_free(body: &str) -> Vec<u64> {
    body.lines()
        .filter_map(|l| l.trim().parse::<u64>().ok())
        .collect()
}

/// A loaded model as the host Lemonade reports it: (name, type, device).
pub(crate) fn parse_health_loaded(body: &str) -> Option<Vec<(String, String, String)>> {
    let v: serde_json::Value = serde_json::from_str(body).ok()?;
    let s = |m: &serde_json::Value, k: &str| {
        m.get(k).and_then(|x| x.as_str()).unwrap_or("").to_string()
    };
    Some(
        v.get("all_models_loaded")?
            .as_array()?
            .iter()
            .filter_map(|m| {
                Some((
                    m.get("model_name")?.as_str()?.to_string(),
                    s(m, "type"),
                    s(m, "device"),
                ))
            })
            .collect(),
    )
}

/// The vantage from the probe's `side` and the guest flag.
pub(crate) fn vantage_for(side: Option<&str>, vm_guest: bool) -> Vantage {
    match side {
        _ if vm_guest => Vantage::VmGuest,
        Some("wsl2-guest") => Vantage::VmGuest,
        Some("container") => Vantage::Container,
        _ => Vantage::Host,
    }
}

/// What the adapter reads, as plain text and flags (the fixture seam).
pub(crate) struct Readings<'a> {
    pub doc: &'a CapabilityDocument,
    pub meminfo: &'a str,
    pub nvidia_free: Option<&'a str>,
    pub health: Option<&'a str>,
    pub vm_guest: bool,
    /// RAM promised to a VM guest of this host (0 on Linux).
    pub reserved_mib: u64,
}

/// Pure: readings to a measurement.
pub(crate) fn measurement_from(r: &Readings, cat: &[Candidate]) -> Option<Measurement> {
    let (total, avail) = parse_meminfo(r.meminfo)?;
    let mut devices = vec![MeasuredDevice {
        id: "cpu".into(),
        kind: DeviceKind::Cpu,
        vendor: "unknown".into(),
        vram_total_mib: None,
        vram_free_mib: None,
        shared_ceiling_mib: None,
        delivered: true,
    }];
    let nvidia_free = r.nvidia_free.map(parse_nvidia_free).unwrap_or_default();
    let (mut g, mut n, mut nv) = (0usize, 0usize, 0usize);
    for d in &r.doc.devices {
        let vendor = d.vendor.to_ascii_lowercase();
        let (kind, id) = match d.device_class.as_str() {
            "gpu" if d.memory_model.as_deref() == Some("discrete") => {
                (DeviceKind::DiscreteGpu, format!("gpu{g}"))
            }
            "gpu" if vendor.contains("apple") => (DeviceKind::Metal, "metal".to_string()),
            "gpu" => (DeviceKind::IntegratedGpu, format!("gpu{g}")),
            "npu" => (DeviceKind::Npu, format!("npu{n}")),
            _ => continue,
        };
        match kind {
            DeviceKind::Npu => n += 1,
            DeviceKind::Metal => {}
            _ => g += 1,
        }
        let vram_total = (kind == DeviceKind::DiscreteGpu)
            .then(|| d.vram_gb.map(|v| (v * 1024.0) as u64))
            .flatten();
        let vram_free = if kind == DeviceKind::DiscreteGpu && vendor.contains("nvidia") {
            nv += 1;
            nvidia_free.get(nv - 1).copied()
        } else {
            None
        };
        devices.push(MeasuredDevice {
            id,
            kind,
            vendor,
            vram_total_mib: vram_total,
            vram_free_mib: vram_free,
            shared_ceiling_mib: None,
            delivered: d.usable,
        });
    }
    let first = |k: DeviceKind| devices.iter().find(|d| d.kind == k).map(|d| d.id.clone());
    let loaded = r
        .health
        .and_then(parse_health_loaded)
        .unwrap_or_default()
        .into_iter()
        .map(|(name, kind, dev)| {
            let c = cat.iter().find(|c| c.id == name);
            let device = match dev.as_str() {
                d if d.contains("gpu") => first(DeviceKind::DiscreteGpu)
                    .or_else(|| first(DeviceKind::Metal))
                    .or_else(|| first(DeviceKind::IntegratedGpu))
                    .unwrap_or_else(|| "cpu".into()),
                d if d.contains("npu") => first(DeviceKind::Npu).unwrap_or_else(|| "cpu".into()),
                _ => "cpu".into(),
            };
            // An embedder is the Experts lane's; anything else is not known
            // here and counts as the main lane's (never displaced). 2778-zczq
            // owns lane tags.
            let lane = if kind == "embedding" || c.is_some_and(|c| c.role == CatalogRole::Embedder)
            {
                Lane::Experts
            } else {
                Lane::Unknown
            };
            LoadedModel {
                id: name,
                resident_mib: c.map(|c| c.resident_mib(c.ctx_min, 1)).unwrap_or(0),
                resident_measured: false,
                device,
                lane,
            }
        })
        .collect::<Vec<_>>();
    // A discrete GPU with no free reading: its loaded models are what is used.
    for d in devices
        .iter_mut()
        .filter(|d| d.kind == DeviceKind::DiscreteGpu && d.vram_free_mib.is_none())
    {
        let used: u64 = loaded
            .iter()
            .filter(|l| l.device == d.id)
            .map(|l| l.resident_mib)
            .sum();
        d.vram_free_mib = d.vram_total_mib.map(|t| t.saturating_sub(used));
    }
    Some(Measurement {
        vantage: vantage_for(r.doc.host.side.as_deref(), r.vm_guest),
        ram_total_mib: total,
        ram_available_mib: avail,
        ram_reserved_mib: r.reserved_mib,
        devices,
        loaded,
    })
}

/// The report with no probe records: every device at its unprobed default.
#[cfg(test)]
pub(crate) fn report(m: &Measurement) -> (serde_json::Value, bool) {
    let none = crate::experts_inventory::HostInventory::default();
    report_with(m, &ProbeCache::new(), &BTreeMap::new(), &none)
}

/// The report: `{measurement, plan | refusal, status_line, probe, inventory}`.
/// The plan reads the probe records (2778-47r5) fresh under the versions now,
/// and the host's inventory (2778-dy4p): a missing model is `needs-download`
/// with its size, a model outside the permissive licences is `excluded`.
pub(crate) fn report_with(
    m: &Measurement,
    cache: &ProbeCache,
    versions: &BTreeMap<String, DeviceVersions>,
    inventory: &crate::experts_inventory::HostInventory,
) -> (serde_json::Value, bool) {
    let probe = MeasuredProbe { cache, versions };
    let plan = derive(
        m,
        &inventory.catalog(cache),
        &probe,
        inventory as &dyn ModelInventory,
    );
    report_of(m, cache, versions, inventory, plan)
}

/// 2845-fkc3: the report of what launch would pick: [`derive_steady`] over
/// the saved plan memory, READ-ONLY (the memory is never written here), with
/// each role marked kept, admitted or stepped-down against the saved plan,
/// and any upgrade still waiting out its dwell.
pub(crate) fn report_steady(
    m: &Measurement,
    cache: &ProbeCache,
    versions: &BTreeMap<String, DeviceVersions>,
    inventory: &crate::experts_inventory::HostInventory,
    prev: &tillandsias_core::experts_rungs::PlanMemory,
    now: u64,
) -> (serde_json::Value, bool) {
    use tillandsias_core::experts_rungs::{Pick, derive_steady, role_changes, room_margin_mib};
    let probe = MeasuredProbe { cache, versions };
    let cat = inventory.catalog(cache);
    let r = derive_steady(m, &cat, &probe, inventory as &dyn ModelInventory, prev, now);
    let steady = r.as_ref().ok().map(|(p, mem)| {
        let roles: serde_json::Map<String, serde_json::Value> =
            role_changes(&cat, prev, &Pick::of(p))
                .iter()
                .map(|(role, c)| (role.to_string(), c.token().into()))
                .collect();
        serde_json::json!({
            "roles": roles,
            "room_margin_mib": room_margin_mib(m),
            "pending_upgrade": mem.candidate,
            "pending_since": mem.first_fit_at,
            "memory_written": false,
        })
    });
    let (mut v, ok) = report_of(m, cache, versions, inventory, r.map(|(p, _)| p));
    if let Some(s) = steady {
        v["steady"] = s;
    }
    (v, ok)
}

fn report_of(
    m: &Measurement,
    cache: &ProbeCache,
    versions: &BTreeMap<String, DeviceVersions>,
    inventory: &crate::experts_inventory::HostInventory,
    plan: Result<
        tillandsias_core::experts_rungs::Plan,
        tillandsias_core::experts_rungs::MeasurementRefusal,
    >,
) -> (serde_json::Value, bool) {
    let probe_section = crate::experts_probe_host::report_section(cache, versions);
    match plan {
        Ok(p) => (
            serde_json::json!({
                "status_line": p.status_line(),
                "needs_download": p.needs_download,
                "excluded": p.excluded,
                "inventory": inventory.report(),
                "measurement": m,
                // 2778-zczq: the actions through the router's admission, dry.
                "admission": crate::router_residency::dry_run(m, &p),
                "plan": p,
                "probe": probe_section,
            }),
            true,
        ),
        Err(e) => (
            serde_json::json!({"measurement": m, "refusal": e, "probe": probe_section}),
            false,
        ),
    }
}

/// Measure on this side: the measurement and the host Lemonade's health body
/// (its engine version keys probe records). `Err(exit code)` when RAM could
/// not be read.
pub(crate) fn read_measurement(tier: &str) -> Result<(Measurement, Option<String>), i32> {
    let doc = crate::accel_probe::load_or_probe(tier);
    let meminfo = read_meminfo_text();
    let nvidia = std::process::Command::new("nvidia-smi")
        .args(["--query-gpu=memory.free", "--format=csv,noheader,nounits"])
        .output()
        .ok()
        .filter(|o| o.status.success())
        .map(|o| String::from_utf8_lossy(&o.stdout).into_owned());
    // 2977-45dt: the host port, else inside the inference container.
    let health = match crate::lemonade_host::lemonade_call(
        "GET",
        "/api/v1/health",
        None,
        std::time::Duration::from_secs(5),
    ) {
        Ok((200, b)) => Some(b),
        Ok((c, _)) => {
            eprintln!("unreachable:experts-plan:lemonade:http-{c}");
            None
        }
        Err(e) => {
            eprintln!("unreachable:experts-plan:lemonade:{e}");
            None
        }
    };
    let readings = Readings {
        doc: &doc,
        meminfo: &meminfo,
        nvidia_free: nvidia.as_deref(),
        health: health.as_deref(),
        vm_guest: crate::host_profile::vm_guest(),
        reserved_mib: 0,
    };
    match measurement_from(&readings, &default_catalog()) {
        Some(m) => Ok((m, health)),
        None => {
            eprintln!(
                "blocked:experts-plan:no-memory-reading (neither /proc/meminfo nor sysctl+vm_stat answered on this side)"
            );
            Err(2)
        }
    }
}

/// 2977-45dt: a Lemonade that did not answer is NOT one with nothing loaded.
/// The report's `loaded` becomes `"unreachable"` and `lemonade` says why to look.
pub(crate) fn mark_unread_lemonade(v: &mut serde_json::Value, health_read: bool) {
    v["lemonade"] = serde_json::json!(if health_read { "read" } else { "unreachable" });
    if !health_read {
        if let Some(m) = v.get_mut("measurement").and_then(|m| m.as_object_mut()) {
            m.insert("loaded".into(), serde_json::json!("unreachable"));
        }
    }
}

/// `--experts-plan`: measure on this side and print the plan, with the probe
/// records it read. Runs no probe. Exit 0 with a plan, 3 when the measurement
/// is refused (not host-side), 2 when RAM could not be read.
pub(crate) fn run_cli(tier: &str) -> i32 {
    let (m, health) = match read_measurement(tier) {
        Ok(x) => x,
        Err(code) => return code,
    };
    let cache = crate::experts_probe_host::load_cache();
    let versions = crate::experts_probe_host::versions_now(&m, health.as_deref());
    let inventory = crate::experts_inventory::read_host_inventory();
    // 2845-fkc3: what launch would pick, read-only over the saved memory.
    let prev = crate::experts_probe_host::load_plan_memory();
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0);
    let (mut v, ok) = report_steady(&m, &cache, &versions, &inventory, &prev, now);
    mark_unread_lemonade(&mut v, health.is_some());
    // 2656-qc8s: whether the N (Intel NPU, OpenVINO) placement row applies.
    v["npu_placement"] = crate::npu_placement::host_report();
    println!("{}", serde_json::to_string_pretty(&v).unwrap_or_default());
    if ok {
        0
    } else {
        eprintln!(
            "refused:experts-plan:not-host-side (measure where the Local Router runs, not inside a VM or forge)"
        );
        3
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    // 2977-45dt: an unreachable Lemonade never reads as nothing loaded.
    #[test]
    fn an_unreachable_lemonade_is_reported_unreachable_not_empty() {
        let mut v = serde_json::json!({"measurement": {"loaded": []}});
        mark_unread_lemonade(&mut v, false);
        assert_eq!(v["measurement"]["loaded"], serde_json::json!("unreachable"));
        assert_eq!(v["lemonade"], serde_json::json!("unreachable"));
        let mut r = serde_json::json!({"measurement": {"loaded": []}});
        mark_unread_lemonade(&mut r, true);
        assert_eq!(r["measurement"]["loaded"], serde_json::json!([]));
        assert_eq!(r["lemonade"], serde_json::json!("read"));
    }
    use crate::accel_probe::{DeviceRecord, HostInfo};

    fn device(
        class: &str,
        vendor: &str,
        memory_model: Option<&str>,
        vram_gb: Option<f64>,
        usable: bool,
    ) -> DeviceRecord {
        DeviceRecord {
            device_class: class.into(),
            vendor: vendor.into(),
            name: "fixture".into(),
            device_node: None,
            fw_version: None,
            driver: None,
            usable,
            unusable_reason: None,
            policy_unscheduled: None,
            lanes: vec![],
            memory_bandwidth_gbps: None,
            memory_bandwidth_source: "unknown".into(),
            cpu_flags: None,
            cpu_cores: None,
            system_ram_gb: None,
            name_source: None,
            memory_model: memory_model.map(str::to_string),
            vram_gb,
        }
    }

    fn doc(devices: Vec<DeviceRecord>, side: &str) -> CapabilityDocument {
        CapabilityDocument {
            schema_version: crate::accel_probe::SCHEMA_VERSION,
            legacy_tier: "cpu".into(),
            devices,
            engines: vec![],
            measurements: vec![],
            host: HostInfo {
                is_battery_present: None,
                kernel_release: "fixture".into(),
                host_id: "fixture".into(),
                host_id_source: "input".into(),
                host_kind: "linux".into(),
                side: Some(side.into()),
            },
            timestamp: "2026-12-11T00:00:00Z".into(),
            probe_identity: None,
            enumeration_gaps: vec![],
            hardware_fingerprint: None,
            render_nodes: vec![],
            envelope_source: None,
        }
    }

    const MEMINFO_13G: &str =
        "MemTotal:       13631488 kB\nMemFree:  1000 kB\nMemAvailable:    9728000 kB\n";

    /// 2843-w5bq: captured text from a 16 GiB M-series Mac (2026-12-12).
    const VM_STAT_16G: &str = "Mach Virtual Memory Statistics: (page size of 16384 bytes)\nPages free:                                   388111.\nPages active:                                 134849.\nPages inactive:                               195071.\nPages speculative:                              1772.\nPages throttled:                                   0.\nPages wired down:                             174247.\n";

    #[test]
    fn darwin_meminfo_is_meminfo_shaped_and_parses() {
        let text = darwin_meminfo("17179869184\n", VM_STAT_16G).expect("parses");
        // (388111 + 195071 + 1772) * 16384 bytes = 9139 MiB available
        assert_eq!(parse_meminfo(&text), Some((16384, 9139)));
        assert_eq!(darwin_meminfo("", VM_STAT_16G), None);
        assert_eq!(darwin_meminfo("17179869184", "no header\n"), None);
        let no_inactive = VM_STAT_16G.replace("Pages inactive", "Pages gone");
        assert_eq!(darwin_meminfo("17179869184", &no_inactive), None);
    }

    /// Runs only on a Mac: the live readers answer and the planner gets RAM.
    #[cfg(target_os = "macos")]
    #[test]
    fn darwin_reads_real_memory() {
        let (total, avail) = parse_meminfo(&read_meminfo_text()).expect("darwin memory");
        assert!(total >= 1024 && avail <= total, "{total} {avail}");
    }

    #[test]
    fn meminfo_and_nvidia_parse() {
        assert_eq!(parse_meminfo(MEMINFO_13G), Some((13312, 9500)));
        assert_eq!(parse_meminfo("MemTotal: 5 kB\n"), None);
        assert_eq!(parse_nvidia_free("7800\n 512 \nbad\n"), vec![7800, 512]);
    }

    #[test]
    fn a_dgpu_plus_undelivered_igpu_host_measures_and_plans() {
        let d = doc(
            vec![
                device("cpu", "amd", None, None, true),
                device("gpu", "nvidia", Some("discrete"), Some(8.0), true),
                device("gpu", "amd", Some("unified"), None, false),
            ],
            "native-linux",
        );
        let health = r#"{"all_models_loaded":[
            {"model_name":"Qwen3-4B-Instruct-2507-GGUF","type":"llm","device":"gpu"},
            {"model_name":"Qwen3-Embedding-0.6B-GGUF","type":"embedding","device":"gpu"}]}"#;
        let r = Readings {
            doc: &d,
            meminfo: MEMINFO_13G,
            nvidia_free: Some("4000\n"),
            health: Some(health),
            vm_guest: false,
            reserved_mib: 0,
        };
        let m = measurement_from(&r, &default_catalog()).unwrap();
        assert_eq!(m.vantage, Vantage::Host);
        assert_eq!(m.ram_total_mib, 13312);
        let gpu0 = m.devices.iter().find(|d| d.id == "gpu0").unwrap();
        assert_eq!(
            (gpu0.kind, gpu0.vram_total_mib, gpu0.vram_free_mib),
            (DeviceKind::DiscreteGpu, Some(8192), Some(4000))
        );
        let gpu1 = m.devices.iter().find(|d| d.id == "gpu1").unwrap();
        assert_eq!(
            (gpu1.kind, gpu1.delivered),
            (DeviceKind::IntegratedGpu, false)
        );
        assert_eq!(m.loaded.len(), 2);
        assert_eq!(m.loaded[0].lane, Lane::Unknown);
        assert_eq!(m.loaded[1].lane, Lane::Experts);
        let (v, ok) = report(&m);
        assert!(ok);
        // The loaded main model is kept, never displaced.
        assert_eq!(v["plan"]["main"]["already_loaded"], serde_json::json!(true));
        assert!(
            v["status_line"]
                .as_str()
                .unwrap()
                .starts_with("experts-rung=")
        );
    }

    #[test]
    fn a_guest_or_container_measurement_is_refused() {
        let d = doc(vec![], "wsl2-guest");
        let r = Readings {
            doc: &d,
            meminfo: MEMINFO_13G,
            nvidia_free: None,
            health: None,
            vm_guest: false,
            reserved_mib: 0,
        };
        let m = measurement_from(&r, &default_catalog()).unwrap();
        assert_eq!(m.vantage, Vantage::VmGuest);
        assert!(!report(&m).1);
        assert_eq!(vantage_for(Some("native-linux"), true), Vantage::VmGuest);
        assert_eq!(vantage_for(Some("container"), false), Vantage::Container);
        assert_eq!(vantage_for(Some("native-linux"), false), Vantage::Host);
    }

    /// What exists today: the role-map profile is chosen from OS and tier, so
    /// an 8 GB and a 64 GB CPU-only Linux host get the same profile and the
    /// same fixed limits (memory is not an input). The measured plan differs.
    #[test]
    fn todays_profile_ignores_memory_and_the_plan_does_not() {
        use crate::host_profile::host_profile_for;
        let small = host_profile_for(None, "linux", "cpu", false, Some(8.0));
        let large = host_profile_for(None, "linux", "cpu", false, Some(64.0));
        assert_eq!(small, large, "today: one profile for both");
        let d = doc(vec![device("cpu", "amd", None, None, true)], "native-linux");
        let plan_for = |meminfo: &str| {
            let r = Readings {
                doc: &d,
                meminfo,
                nvidia_free: None,
                health: None,
                vm_guest: false,
                reserved_mib: 0,
            };
            report(&measurement_from(&r, &default_catalog()).unwrap()).0
        };
        let p8 = plan_for("MemTotal: 8388608 kB\nMemAvailable: 5734400 kB\n");
        let p64 = plan_for("MemTotal: 67108864 kB\nMemAvailable: 51200000 kB\n");
        assert_ne!(p8["plan"]["active_rung"], p64["plan"]["active_rung"]);
        assert_ne!(p8["plan"]["main"]["model"], p64["plan"]["main"]["model"]);
    }

    /// 2778-dy4p, FORGE-ROUTER-8 "a missing explainer": the host inventory
    /// (a Lemonade /api/v1/models fixture) lacks the explain-small models, so
    /// the report names the rung needs-download with the size, the next rung
    /// down answers, and the dry-run admission makes no call for it.
    #[test]
    fn a_missing_explainer_is_reported_needs_download_with_its_size() {
        let d = doc(vec![device("cpu", "amd", None, None, true)], "native-linux");
        let r = Readings {
            doc: &d,
            meminfo: "MemTotal: 67108864 kB\nMemAvailable: 51200000 kB\n",
            nvidia_free: None,
            health: None,
            vm_guest: false,
            reserved_mib: 0,
        };
        let m = measurement_from(&r, &default_catalog()).unwrap();
        let models = r#"{"data":[{"id":"Qwen3-14B-GGUF","downloaded":true},{"id":"Qwen3-4B-Instruct-2507-GGUF","downloaded":true},{"id":"Qwen3.5-2B-GGUF","downloaded":true},{"id":"Qwen3-Embedding-0.6B-GGUF","downloaded":true},{"id":"Qwen3.5-0.8B-GGUF","downloaded":false}]}"#;
        let inv = crate::experts_inventory::HostInventory::from_bodies(Some(models), None);
        let (v, ok) = report_with(&m, &ProbeCache::new(), &BTreeMap::new(), &inv);
        assert!(ok);
        let small = v["plan"]["rungs"]
            .as_array()
            .unwrap()
            .iter()
            .find(|r| r["rung"] == "explain-small")
            .unwrap()
            .clone();
        assert_eq!(small["reason"], "needs-download", "{small}");
        assert_eq!(small["model"], "Qwen3.5-0.8B-GGUF");
        assert_eq!(small["download_bytes"], 731 * 1024 * 1024);
        assert_eq!(
            v["needs_download"],
            serde_json::json!([{"role": "explain-small", "model": "Qwen3.5-0.8B-GGUF", "bytes": 731u64 * 1024 * 1024}])
        );
        assert_eq!(v["plan"]["active_rung"], "excerpts");
        assert!(
            v["status_line"]
                .as_str()
                .unwrap()
                .contains("explain-small:needs-download")
        );
        assert_eq!(v["inventory"]["sources"], serde_json::json!(["lemonade"]));
        // The router's dry run: no call for a missing model, and no pull.
        let calls = v["admission"]["calls"].as_array().unwrap();
        assert!(!calls.is_empty());
        for c in calls {
            let c = c.as_str().unwrap();
            assert!(
                !c.contains("0.8B") && !c.contains("1.7B") && !c.contains("pull"),
                "{c}"
            );
        }
        assert_eq!(
            v["admission"]["residency"]["needs_download"][0]["model"],
            "Qwen3.5-0.8B-GGUF"
        );
    }

    /// The core's permissive list is the register's (imagegen_tiers).
    #[test]
    fn the_core_permissive_list_is_the_register() {
        assert_eq!(
            tillandsias_core::experts_rungs::PERMISSIVE_LICENCES,
            crate::imagegen_tiers::PERMISSIVE_LICENCES
        );
    }
}
