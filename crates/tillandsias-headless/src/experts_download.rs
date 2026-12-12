//! Order 2825-pfzq: the HOST router downloads a role model the Experts plan
//! reports `needs-download`, when — and only when — all of these hold:
//!
//! - its licence class is ungated and on the permissive list
//!   ([`licence_admits`] / `PERMISSIVE_LICENCES`). A `gated:*` class, or an
//!   `open:*` class off the list, is refused by name and never fetched: there
//!   is no licence click-through; anything else is the operator's
//!   accept-licence decision;
//! - its resident size fits the measured host budget;
//! - the host is not on battery and not on a metered connection, WHEN THE OS
//!   CAN TELL. An unknown power or metered state does not block: the download
//!   proceeds and the state is logged `power:unknown` / `metered:unknown`
//!   (the condition reads "if the OS says so").
//!
//! Operator approval, 2026-12-12 (plan row 2825-pfzq). NOT approved, and not
//! done here: any gated, research-only or other non-permissive terms; turning
//! the Windows relay on by default.
//!
//! Behaviour: one download at a time (a flock, then a sequential loop);
//! resumable (a `.part` file, continued with `Range`); the sha256 is checked
//! when the pin table has one and a mismatch deletes the part; nothing is
//! loaded or unloaded here, so the main model is never evicted. The in-forge
//! router still refuses `/api/pull` with 403 `host_owns_load`
//! (images/default/opencode-router.mjs): this path exists on the host only.
//!
//! Output is machine tokens only (see [`Verdict::token`]); no new sentence.
//! A Hugging Face token, when one is stored, is used only by the production
//! transport towards huggingface.co and is never logged.
//!
//! @trace order:2825-pfzq, order:2778-dy4p, order:2773-wubi, spec:inference-policy-router

use std::fs;
use std::io::{Read, Write};
use std::net::{TcpStream, ToSocketAddrs};
use std::path::{Path, PathBuf};
use std::time::Duration;

use tillandsias_core::experts_rungs::{Candidate, licence_admits};

// ------------------------------------------------------------ power / metered

/// What the OS says about power and the network. `None` is "the OS did not
/// say" and never blocks a download.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub(crate) struct PowerState {
    pub on_battery: Option<bool>,
    pub metered: Option<bool>,
}

/// The seam: the real OS probe, or a fixture.
pub(crate) trait PowerProbe {
    fn read(&self) -> PowerState;
}

/// The real probe for this OS.
pub(crate) struct OsPowerProbe;

impl PowerProbe for OsPowerProbe {
    #[cfg(target_os = "linux")]
    fn read(&self) -> PowerState {
        let nmcli = std::process::Command::new("nmcli")
            .args(["-t", "-f", "GENERAL.METERED", "dev", "show"])
            .output()
            .ok()
            .filter(|o| o.status.success())
            .map(|o| String::from_utf8_lossy(&o.stdout).into_owned());
        PowerState {
            on_battery: linux_on_battery(Path::new("/sys/class/power_supply")),
            metered: nmcli.as_deref().and_then(parse_nmcli_metered),
        }
    }

    /// Windows and macOS: not read yet. Unknown never blocks.
    #[cfg(not(target_os = "linux"))]
    fn read(&self) -> PowerState {
        PowerState::default()
    }
}

/// Linux: from `/sys/class/power_supply/*/{type,online,status}`. A `Mains`
/// (or USB/USB-C) supply online is AC: not on battery. No supply online and a
/// `Battery` that is `Discharging` is on battery. No supply at all, or nothing
/// conclusive, is unknown.
#[cfg_attr(not(target_os = "linux"), allow(dead_code))]
pub(crate) fn linux_on_battery(root: &Path) -> Option<bool> {
    let rd = |p: PathBuf| fs::read_to_string(p).ok().map(|s| s.trim().to_string());
    let mut ac_seen = false;
    let mut ac_online = false;
    let mut discharging = false;
    for e in fs::read_dir(root).ok()?.flatten() {
        let d = e.path();
        match rd(d.join("type")).as_deref() {
            Some("Battery") => {
                if rd(d.join("status")).as_deref() == Some("Discharging") {
                    discharging = true;
                }
            }
            Some("Mains") | Some("USB") | Some("USB_C") | Some("USB_PD") => {
                ac_seen = true;
                if rd(d.join("online")).as_deref() == Some("1") {
                    ac_online = true;
                }
            }
            _ => {}
        }
    }
    if ac_online {
        Some(false)
    } else if discharging || ac_seen {
        // A mains supply that reports offline, or a discharging battery.
        Some(true)
    } else {
        None
    }
}

/// `nmcli -t -f GENERAL.METERED dev show`: one `GENERAL.METERED:<v>` line per
/// device, `<v>` in `yes`, `yes (guessed)`, `no`, `no (guessed)`, `unknown`.
/// Any `yes` is metered; otherwise any `no` is not; otherwise unknown.
#[cfg_attr(not(target_os = "linux"), allow(dead_code))]
pub(crate) fn parse_nmcli_metered(body: &str) -> Option<bool> {
    let vals: Vec<&str> = body
        .lines()
        .filter_map(|l| l.strip_prefix("GENERAL.METERED:"))
        .map(str::trim)
        .collect();
    if vals.iter().any(|v| v.starts_with("yes")) {
        Some(true)
    } else if vals.iter().any(|v| v.starts_with("no")) {
        Some(false)
    } else {
        None
    }
}

// ------------------------------------------------------------------ verdicts

/// The typed outcome for one model. Machine tokens only.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum Verdict {
    Started {
        model: String,
        bytes: u64,
    },
    Done {
        model: String,
    },
    RefusedLicence {
        model: String,
        licence: String,
    },
    RefusedGated {
        model: String,
    },
    RefusedDoesNotFit {
        model: String,
        need_mib: u64,
        budget_mib: u64,
    },
    RefusedShaMismatch {
        model: String,
    },
    WaitingOnBattery {
        model: String,
    },
    WaitingMetered {
        model: String,
    },
    Failed {
        model: String,
        reason: String,
    },
}

impl Verdict {
    pub(crate) fn token(&self) -> String {
        match self {
            Verdict::Started { model, bytes } => format!("download:started:{model}:{bytes}"),
            Verdict::Done { model } => format!("download:done:{model}"),
            Verdict::RefusedLicence { model, licence } => {
                format!("download:refused:licence:{model}:{licence}")
            }
            Verdict::RefusedGated { model } => format!("download:refused:gated:{model}"),
            Verdict::RefusedDoesNotFit {
                model,
                need_mib,
                budget_mib,
            } => format!("download:refused:does-not-fit:{model}:{need_mib}/{budget_mib}"),
            Verdict::RefusedShaMismatch { model } => {
                format!("download:refused:sha-mismatch:{model}")
            }
            Verdict::WaitingOnBattery { model } => format!("download:waiting:on-battery:{model}"),
            Verdict::WaitingMetered { model } => format!("download:waiting:metered:{model}"),
            Verdict::Failed { model, reason } => format!("download:failed:{model}:{reason}"),
        }
    }
}

/// The pure gate: `Ok(())` means download; `Err` is the refusal or wait.
/// Order: licence first (a gated model is refused whatever else holds), then
/// size, then power and network.
pub(crate) fn admit(c: &Candidate, budget_mib: u64, power: PowerState) -> Result<(), Verdict> {
    let model = c.id.clone();
    if c.licence.starts_with("gated:") {
        return Err(Verdict::RefusedGated { model });
    }
    if !licence_admits(&c.licence) {
        let licence = if c.licence.is_empty() {
            "unknown".to_string()
        } else {
            c.licence.clone()
        };
        return Err(Verdict::RefusedLicence { model, licence });
    }
    let need_mib = c.resident_mib(c.ctx_min, 1);
    if need_mib > budget_mib {
        return Err(Verdict::RefusedDoesNotFit {
            model,
            need_mib,
            budget_mib,
        });
    }
    if power.on_battery == Some(true) {
        return Err(Verdict::WaitingOnBattery { model });
    }
    if power.metered == Some(true) {
        return Err(Verdict::WaitingMetered { model });
    }
    Ok(())
}

/// The unknown-state log lines (`power:unknown`, `metered:unknown`).
pub(crate) fn unknown_notes(p: PowerState) -> Vec<&'static str> {
    let mut v = Vec::new();
    if p.on_battery.is_none() {
        v.push("power:unknown");
    }
    if p.metered.is_none() {
        v.push("metered:unknown");
    }
    v
}

// ------------------------------------------------------------------ fetching

/// A pinned file for a model: where to fetch it and, when known, its digest.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Pin {
    pub model: String,
    pub url: String,
    pub file: String,
    pub bytes: u64,
    /// Lower-case hex; `None` when the pin table has no digest.
    pub sha256: Option<String>,
}

/// The shipped pin table. Empty: no digest is shipped that was not taken
/// from a verified download. A model without a pin is pulled through the
/// host Lemonade's own `/api/v1/pull` ([`LemonadePull`]).
pub(crate) const SHIPPED_PINS: &[Pin] = &[];

/// Fetches bytes from `offset` onwards into `part` (appending). The seam.
pub(crate) trait RangeFetch {
    fn fetch_from(&self, url: &str, part: &Path, offset: u64) -> Result<(), String>;
}

/// Plain HTTP/1.1 with `Range: bytes=<offset>-`, by host NAME. Used for an
/// `http://` pin (the fixture's fake registry, a LAN mirror). Never sends a
/// credential.
pub(crate) struct HttpRange;

impl RangeFetch for HttpRange {
    fn fetch_from(&self, url: &str, part: &Path, offset: u64) -> Result<(), String> {
        let rest = url
            .strip_prefix("http://")
            .ok_or_else(|| "scheme".to_string())?;
        let (authority, path) = rest.split_at(rest.find('/').unwrap_or(rest.len()));
        let path = if path.is_empty() { "/" } else { path };
        let (host, port) = match authority.rsplit_once(':') {
            Some((h, p)) => (h, p.parse::<u16>().map_err(|_| "port".to_string())?),
            None => (authority, 80),
        };
        let addr = (host, port)
            .to_socket_addrs()
            .map_err(|e| format!("resolve:{e}"))?
            .next()
            .ok_or_else(|| "resolve".to_string())?;
        let mut s = TcpStream::connect_timeout(&addr, Duration::from_secs(10))
            .map_err(|e| format!("connect:{e}"))?;
        s.set_read_timeout(Some(Duration::from_secs(60))).ok();
        let req = format!(
            "GET {path} HTTP/1.1\r\nHost: {authority}\r\nRange: bytes={offset}-\r\nConnection: close\r\n\r\n"
        );
        s.write_all(req.as_bytes()).map_err(|e| e.to_string())?;
        // Read the head byte by byte up to the blank line, then stream.
        let mut head = Vec::new();
        let mut b = [0u8; 1];
        while !head.ends_with(b"\r\n\r\n") {
            if s.read(&mut b).map_err(|e| e.to_string())? == 0 {
                return Err("short-head".into());
            }
            head.push(b[0]);
            if head.len() > 16 * 1024 {
                return Err("head-too-long".into());
            }
        }
        let head = String::from_utf8_lossy(&head);
        let code: u16 = head
            .split_whitespace()
            .nth(1)
            .and_then(|c| c.parse().ok())
            .ok_or_else(|| "malformed".to_string())?;
        let mut f = fs::OpenOptions::new()
            .create(true)
            .append(true)
            .open(part)
            .map_err(|e| format!("{}: {e}", part.display()))?;
        match code {
            206 => {}
            // The server ignored the Range: start over.
            200 => {
                f.set_len(0).map_err(|e| e.to_string())?;
            }
            c => return Err(format!("http-{c}")),
        }
        std::io::copy(&mut s, &mut f).map_err(|e| e.to_string())?;
        Ok(())
    }
}

/// Production `https://` pins: curl in the enclave proxy container with
/// `--continue-at -` (resumes the part), through the squid allowlist; the
/// stored HF token goes only to huggingface.co and is never logged.
pub(crate) struct ProxyRange;

impl RangeFetch for ProxyRange {
    fn fetch_from(&self, url: &str, part: &Path, _offset: u64) -> Result<(), String> {
        use crate::imagegen_models::Transport;
        crate::imagegen_models::ProxyTransport::for_this_build().fetch(url, part, &mut |_| {})
    }
}

/// Production: `http://` pins (a LAN mirror) by [`HttpRange`]; every other
/// scheme through the enclave proxy ([`ProxyRange`]).
pub(crate) struct ByScheme;

impl RangeFetch for ByScheme {
    fn fetch_from(&self, url: &str, part: &Path, offset: u64) -> Result<(), String> {
        if url.starts_with("http://") {
            HttpRange.fetch_from(url, part, offset)
        } else {
            ProxyRange.fetch_from(url, part, offset)
        }
    }
}

/// Download one pin into `dir`: resume `<file>.part`, verify, rename.
pub(crate) fn fetch_pin(pin: &Pin, dir: &Path, fetch: &dyn RangeFetch) -> Verdict {
    let model = pin.model.clone();
    let fail = |reason: String| Verdict::Failed {
        model: model.clone(),
        reason: reason.replace(':', "-"),
    };
    if let Err(e) = fs::create_dir_all(dir) {
        return fail(e.to_string());
    }
    let dest = dir.join(&pin.file);
    if dest.exists() {
        return Verdict::Done { model };
    }
    let part = dir.join(format!("{}.part", pin.file));
    let offset = fs::metadata(&part).map(|m| m.len()).unwrap_or(0);
    if offset > pin.bytes {
        let _ = fs::remove_file(&part);
        return fetch_pin(pin, dir, fetch);
    }
    if offset < pin.bytes
        && let Err(e) = fetch.fetch_from(&pin.url, &part, offset)
    {
        return fail(e);
    }
    if let Some(want) = &pin.sha256 {
        match crate::imagegen_models::sha256_file(&part) {
            Ok(got) if got.eq_ignore_ascii_case(want) => {}
            Ok(_) => {
                let _ = fs::remove_file(&part);
                return Verdict::RefusedShaMismatch { model };
            }
            Err(e) => return fail(e),
        }
    }
    match fs::rename(&part, &dest) {
        Ok(()) => Verdict::Done { model },
        Err(e) => fail(e.to_string()),
    }
}

/// A model with no pin: ask the host Lemonade to pull it (it owns its model
/// store and resumes its own partial downloads). Host and port are a seam.
pub(crate) struct LemonadePull {
    pub host: String,
    pub port: u16,
}

impl LemonadePull {
    fn pull(&self, model: &str) -> Verdict {
        let body = serde_json::json!({ "model_name": model }).to_string();
        match crate::lemonade_host::http_call(
            &self.host,
            self.port,
            "POST",
            "/api/v1/pull",
            Some(&body),
            Duration::from_secs(3600),
        ) {
            Ok((200, _)) => Verdict::Done {
                model: model.into(),
            },
            Ok((c, _)) => Verdict::Failed {
                model: model.into(),
                reason: format!("http-{c}"),
            },
            Err(e) => Verdict::Failed {
                model: model.into(),
                reason: e.replace(':', "-"),
            },
        }
    }
}

/// Everything the run needs, as seams.
pub(crate) struct Ctx<'a> {
    pub budget_mib: u64,
    pub power: &'a dyn PowerProbe,
    pub pins: &'a [Pin],
    pub dir: &'a Path,
    pub fetch: &'a dyn RangeFetch,
    pub lemonade: &'a LemonadePull,
}

/// For each needs-download candidate, in order and one at a time: admit, then
/// fetch. Returns every token emitted, in order.
pub(crate) fn run(cands: &[Candidate], ctx: &Ctx) -> Vec<String> {
    let mut out = Vec::new();
    let _ = fs::create_dir_all(ctx.dir);
    // One download at a time on this host, across processes.
    let _lock = match crate::imagegen_models::FileLock::acquire(&ctx.dir.join(".download.lock")) {
        Ok(l) => l,
        Err(e) => {
            out.push(format!("download:failed:lock:{}", e.replace(':', "-")));
            return out;
        }
    };
    let power = ctx.power.read();
    out.extend(unknown_notes(power).into_iter().map(String::from));
    for c in cands {
        if let Err(v) = admit(c, ctx.budget_mib, power) {
            out.push(v.token());
            continue;
        }
        let pin = ctx
            .pins
            .iter()
            .find(|p| p.model.eq_ignore_ascii_case(&c.id));
        let bytes = pin.map(|p| p.bytes).unwrap_or(c.download_bytes);
        out.push(
            Verdict::Started {
                model: c.id.clone(),
                bytes,
            }
            .token(),
        );
        let v = match pin {
            Some(p) => fetch_pin(p, ctx.dir, ctx.fetch),
            None => ctx.lemonade.pull(&c.id),
        };
        out.push(v.token());
    }
    out
}

/// `--experts-download`: measure, plan, and fetch what the plan reports
/// needs-download. Host-side only (the plan refuses a VM or forge vantage).
pub(crate) fn run_cli(tier: &str) -> i32 {
    use tillandsias_core::experts_probe::MeasuredProbe;
    use tillandsias_core::experts_rungs::{ModelInventory, default_catalog, derive};
    let (m, health) = match crate::experts_measure::read_measurement(tier) {
        Ok(x) => x,
        Err(code) => return code,
    };
    let cache = crate::experts_probe_host::load_cache();
    let versions = crate::experts_probe_host::versions_now(&m, health.as_deref());
    let inventory = crate::experts_inventory::read_host_inventory();
    let catalog = default_catalog();
    let probe = MeasuredProbe {
        cache: &cache,
        versions: &versions,
    };
    let plan = match derive(&m, &catalog, &probe, &inventory as &dyn ModelInventory) {
        Ok(p) => p,
        Err(_) => {
            println!("download:refused:not-host-side");
            return 3;
        }
    };
    let gpu_mib = m
        .devices
        .iter()
        .filter_map(|d| d.vram_free_mib.or(d.vram_total_mib))
        .max()
        .unwrap_or(0);
    let budget_mib = plan.budget.ram_budget_mib.max(gpu_mib);
    let cands: Vec<Candidate> = plan
        .needs_download
        .iter()
        .filter_map(|n| catalog.iter().find(|c| c.id == n.model).cloned())
        .collect();
    let dir = tillandsias_core::cache_root::cache_root()
        .join("models")
        .join("experts");
    let lemonade = LemonadePull {
        host: crate::lemonade_host::PROBE_HOST.into(),
        port: crate::lemonade_host::PROBE_PORT,
    };
    let fetch: &dyn RangeFetch = &ByScheme;
    let ctx = Ctx {
        budget_mib,
        power: &OsPowerProbe,
        pins: SHIPPED_PINS,
        dir: &dir,
        fetch,
        lemonade: &lemonade,
    };
    for t in run(&cands, &ctx) {
        println!("{t}");
    }
    0
}

#[cfg(test)]
mod tests {
    //! The fixture (litmus `experts-permissive-auto-download`): a fake
    //! registry on `localhost`, by name. No real model, no real router.
    use super::*;
    use sha2::{Digest, Sha256};
    use std::net::TcpListener;
    use std::sync::{Arc, Mutex};
    use tillandsias_core::experts_rungs::CatalogRole;

    struct Fixed(PowerState);
    impl PowerProbe for Fixed {
        fn read(&self) -> PowerState {
            self.0
        }
    }
    const AC_UNMETERED: PowerState = PowerState {
        on_battery: Some(false),
        metered: Some(false),
    };

    fn cand(id: &str, licence: &str, weights_mib: u64) -> Candidate {
        Candidate {
            id: id.into(),
            role: CatalogRole::Embedder,
            rung: None,
            quant: "Q4_K_M".into(),
            weights_mib,
            kv_mib_per_1k: 0,
            overhead_mib: 0,
            ctx_max: 2048,
            ctx_min: 2048,
            download_bytes: 0,
            licence: licence.into(),
        }
    }

    /// A fake registry: serves `body` at any path, honouring `Range`, and
    /// records the Range headers it saw. Bound to `localhost` by name.
    fn registry(body: Vec<u8>) -> (u16, Arc<Mutex<Vec<String>>>) {
        let l = TcpListener::bind("localhost:0").expect("bind localhost");
        let port = l.local_addr().unwrap().port();
        let seen = Arc::new(Mutex::new(Vec::new()));
        let seen2 = seen.clone();
        std::thread::spawn(move || {
            for s in l.incoming().flatten() {
                let mut s = s;
                let mut head = Vec::new();
                let mut b = [0u8; 1];
                while !head.ends_with(b"\r\n\r\n") && s.read(&mut b).unwrap_or(0) == 1 {
                    head.push(b[0]);
                }
                let head = String::from_utf8_lossy(&head).to_string();
                let from = head
                    .lines()
                    .find_map(|l| l.strip_prefix("Range: bytes="))
                    .and_then(|r| r.trim_end_matches('-').parse::<usize>().ok());
                seen2
                    .lock()
                    .unwrap()
                    .push(from.map(|f| f.to_string()).unwrap_or_default());
                let (code, slice) = match from {
                    Some(f) => ("206 Partial Content", &body[f.min(body.len())..]),
                    None => ("200 OK", &body[..]),
                };
                let _ = write!(
                    s,
                    "HTTP/1.1 {code}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                    slice.len()
                );
                let _ = s.write_all(slice);
            }
        });
        (port, seen)
    }

    fn sha(b: &[u8]) -> String {
        Sha256::digest(b)
            .iter()
            .map(|x| format!("{x:02x}"))
            .collect()
    }

    fn pin(model: &str, port: u16, body: &[u8], sha256: Option<String>) -> Pin {
        Pin {
            model: model.into(),
            url: format!("http://localhost:{port}/{model}/resolve/main/model.gguf"),
            file: format!("{model}.gguf"),
            bytes: body.len() as u64,
            sha256,
        }
    }

    fn no_lemonade() -> LemonadePull {
        // Nothing listens here; a test that reached it would fail loudly.
        LemonadePull {
            host: "localhost".into(),
            port: 1,
        }
    }

    fn go(c: &[Candidate], pins: &[Pin], power: PowerState, dir: &Path) -> Vec<String> {
        let lem = no_lemonade();
        let probe = Fixed(power);
        run(
            c,
            &Ctx {
                budget_mib: 4096,
                power: &probe,
                pins,
                dir,
                fetch: &HttpRange,
                lemonade: &lem,
            },
        )
    }

    #[test]
    fn arm1_permissive_fitting_model_downloads_with_name_and_size() {
        let body = b"GGUF-fake-weights-permissive".repeat(64);
        let (port, _) = registry(body.clone());
        let d = tempfile::tempdir().unwrap();
        let p = pin("Fake-Embed-GGUF", port, &body, Some(sha(&body)));
        let out = go(
            &[cand("Fake-Embed-GGUF", "open:apache-2.0", 100)],
            &[p],
            AC_UNMETERED,
            d.path(),
        );
        assert_eq!(
            out,
            vec![
                format!("download:started:Fake-Embed-GGUF:{}", body.len()),
                "download:done:Fake-Embed-GGUF".to_string()
            ]
        );
        assert_eq!(
            fs::read(d.path().join("Fake-Embed-GGUF.gguf")).unwrap(),
            body
        );
    }

    #[test]
    fn arm2_negative_controls_gated_licence_oversized_are_refused_by_name() {
        let (port, seen) = registry(b"never".to_vec());
        let d = tempfile::tempdir().unwrap();
        let pins: Vec<Pin> = ["Gated-GGUF", "NonCommercial-GGUF", "Huge-GGUF"]
            .iter()
            .map(|m| pin(m, port, b"never", None))
            .collect();
        let out = go(
            &[
                cand("Gated-GGUF", "gated:llama3-community", 100),
                cand("NonCommercial-GGUF", "open:cc-by-nc-4.0", 100),
                cand("Huge-GGUF", "open:mit", 9000),
            ],
            &pins,
            AC_UNMETERED,
            d.path(),
        );
        assert_eq!(
            out,
            vec![
                "download:refused:gated:Gated-GGUF",
                "download:refused:licence:NonCommercial-GGUF:open:cc-by-nc-4.0",
                "download:refused:does-not-fit:Huge-GGUF:9000/4096",
            ]
        );
        assert!(
            seen.lock().unwrap().is_empty(),
            "the registry saw a request"
        );
        assert_eq!(fs::read_dir(d.path()).unwrap().count(), 1, "only the lock");
    }

    #[test]
    fn arm3_on_battery_waits() {
        let d = tempfile::tempdir().unwrap();
        let out = go(
            &[cand("Fake-Embed-GGUF", "open:apache-2.0", 100)],
            &[],
            PowerState {
                on_battery: Some(true),
                metered: Some(false),
            },
            d.path(),
        );
        assert_eq!(out, vec!["download:waiting:on-battery:Fake-Embed-GGUF"]);
    }

    #[test]
    fn arm4_metered_waits() {
        let d = tempfile::tempdir().unwrap();
        let out = go(
            &[cand("Fake-Embed-GGUF", "open:apache-2.0", 100)],
            &[],
            PowerState {
                on_battery: Some(false),
                metered: Some(true),
            },
            d.path(),
        );
        assert_eq!(out, vec!["download:waiting:metered:Fake-Embed-GGUF"]);
    }

    #[test]
    fn arm5_unknown_power_proceeds_and_logs() {
        let body = b"unknown-power-weights".to_vec();
        let (port, _) = registry(body.clone());
        let d = tempfile::tempdir().unwrap();
        let p = pin("Fake-Embed-GGUF", port, &body, None);
        let out = go(
            &[cand("Fake-Embed-GGUF", "open:mit", 100)],
            &[p],
            PowerState::default(),
            d.path(),
        );
        assert_eq!(out[0], "power:unknown");
        assert_eq!(out[1], "metered:unknown");
        assert_eq!(out[3], "download:done:Fake-Embed-GGUF");
    }

    #[test]
    fn arm6_resumes_a_partial_download_with_range() {
        let body: Vec<u8> = (0..5000u32).map(|i| (i % 251) as u8).collect();
        let (port, seen) = registry(body.clone());
        let d = tempfile::tempdir().unwrap();
        fs::write(d.path().join("Fake-Embed-GGUF.gguf.part"), &body[..1234]).unwrap();
        let p = pin("Fake-Embed-GGUF", port, &body, Some(sha(&body)));
        let out = go(
            &[cand("Fake-Embed-GGUF", "open:apache-2.0", 100)],
            &[p],
            AC_UNMETERED,
            d.path(),
        );
        assert_eq!(out.last().unwrap(), "download:done:Fake-Embed-GGUF");
        assert_eq!(*seen.lock().unwrap(), vec!["1234".to_string()]);
        assert_eq!(
            fs::read(d.path().join("Fake-Embed-GGUF.gguf")).unwrap(),
            body
        );
    }

    #[test]
    fn arm7_sha_mismatch_is_refused_and_nothing_kept() {
        let body = b"tampered-weights".to_vec();
        let (port, _) = registry(body.clone());
        let d = tempfile::tempdir().unwrap();
        let p = pin(
            "Fake-Embed-GGUF",
            port,
            &body,
            Some(sha(b"the real weights")),
        );
        let out = go(
            &[cand("Fake-Embed-GGUF", "open:apache-2.0", 100)],
            &[p],
            AC_UNMETERED,
            d.path(),
        );
        assert_eq!(
            out.last().unwrap(),
            "download:refused:sha-mismatch:Fake-Embed-GGUF"
        );
        assert!(!d.path().join("Fake-Embed-GGUF.gguf").exists());
        assert!(!d.path().join("Fake-Embed-GGUF.gguf.part").exists());
    }

    #[test]
    fn arm8_forge_router_still_refuses_pull_403_host_owns_load() {
        let src = include_str!("../../../images/default/opencode-router.mjs");
        let re_line = src
            .lines()
            .find(|l| l.contains("const HOST_OWNED"))
            .expect("HOST_OWNED");
        assert!(re_line.contains("pull"), "{re_line}");
        assert!(src.contains("res.writeHead(403") && src.contains("type: \"host_owns_load\""));
        // The forge-side refusal is exercised live by test-forge-start-router.lua arm 12.
    }

    #[test]
    fn linux_power_supply_and_nmcli_parsers() {
        let d = tempfile::tempdir().unwrap();
        let mk = |n: &str, kv: &[(&str, &str)]| {
            let p = d.path().join(n);
            fs::create_dir_all(&p).unwrap();
            for (k, v) in kv {
                fs::write(p.join(k), format!("{v}\n")).unwrap();
            }
        };
        assert_eq!(linux_on_battery(d.path()), None, "no supply: unknown");
        mk("BAT0", &[("type", "Battery"), ("status", "Discharging")]);
        mk("AC", &[("type", "Mains"), ("online", "0")]);
        assert_eq!(linux_on_battery(d.path()), Some(true));
        mk("AC", &[("type", "Mains"), ("online", "1")]);
        assert_eq!(linux_on_battery(d.path()), Some(false));
        assert_eq!(
            parse_nmcli_metered("GENERAL.METERED:no\nGENERAL.METERED:yes (guessed)\n"),
            Some(true)
        );
        assert_eq!(
            parse_nmcli_metered("GENERAL.METERED:no (guessed)\n"),
            Some(false)
        );
        assert_eq!(parse_nmcli_metered("GENERAL.METERED:unknown\n"), None);
        assert_eq!(parse_nmcli_metered(""), None);
    }
}
