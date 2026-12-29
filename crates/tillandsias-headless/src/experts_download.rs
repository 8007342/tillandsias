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
//! Pinned models (slice 2b): the blob already in the host Lemonade's HF hub
//! cache ([`resolve_hf_hub`]) is done; otherwise Lemonade `/api/v1/pull`s it
//! and `snapshots/*/<file>` must resolve to `blobs/<pinned sha>` at the pinned
//! size; a mismatch is reported (`download:unverified:mismatch`) and marked
//! so the role preload skips it, and NOTHING in the cache is deleted (the
//! store is the operator's data; removal is the operator's call). Only when Lemonade does not answer
//! does the direct downloader below fetch it, into that same HF layout.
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
    /// Bytes read and different from the pin: reported and marked, never
    /// deleted from the cache.
    UnverifiedMismatch {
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
    /// Lemonade pulled it but its cache could not be read or is not confirmed
    /// to be Lemonade's: not verified, not deleted, and never loaded.
    UnverifiedCacheUnreadable {
        model: String,
    },
    /// The plan lists it, but under the current budget, after the roles this
    /// plan already admitted, it would not be admitted: never fetched.
    SkippedNotAdmissible {
        model: String,
        need_mib: u64,
        room_mib: u64,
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
            Verdict::UnverifiedMismatch { model } => {
                format!("download:unverified:mismatch:{model}")
            }
            Verdict::WaitingOnBattery { model } => format!("download:waiting:on-battery:{model}"),
            Verdict::WaitingMetered { model } => format!("download:waiting:metered:{model}"),
            Verdict::Failed { model, reason } => format!("download:failed:{model}:{reason}"),
            Verdict::UnverifiedCacheUnreadable { model } => {
                format!("download:unverified:cache-unreadable:{model}")
            }
            Verdict::SkippedNotAdmissible {
                model,
                need_mib,
                room_mib,
            } => format!("download:skipped:not-admissible:{model}:{need_mib}/{room_mib}"),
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

/// The two budgets a run checks. `fit_mib` is the fit ceiling
/// (max(RAM budget, largest GPU)); `room_mib` is the planner's room after the
/// roles this plan already admitted (`ram_budget_mib - ram_new_resident_mib`,
/// the router's `room_mib` once the plan's loads are booked).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct Budgets {
    pub fit_mib: u64,
    pub room_mib: u64,
}

/// Would the planner admit `c` for its role in the room left? Same residency
/// math as [`admit`] (ctx_min, one slot), against the room, not the ceiling.
pub(crate) fn admissible(c: &Candidate, room_mib: u64) -> Result<(), Verdict> {
    let need_mib = c.resident_mib(c.ctx_min, 1);
    if need_mib > room_mib {
        return Err(Verdict::SkippedNotAdmissible {
            model: c.id.clone(),
            need_mib,
            room_mib,
        });
    }
    Ok(())
}

/// The gate order for one candidate: licence and fit refusals first, then a
/// model not already present must be admissible, then power and network.
fn gate(c: &Candidate, b: Budgets, power: PowerState, present: bool) -> Result<(), Verdict> {
    let g = admit(c, b.fit_mib, power);
    if let Err(v) = &g
        && !matches!(
            v,
            Verdict::WaitingOnBattery { .. } | Verdict::WaitingMetered { .. }
        )
    {
        return g;
    }
    if !present {
        admissible(c, b.room_mib)?;
    }
    g
}

/// The pinned blob is already in `hub` and verifies (read only).
fn present_in(hub: Option<&Path>, pin: Option<&Pin>) -> bool {
    match (hub, pin.and_then(|p| p.sha256.as_deref().map(|s| (p, s)))) {
        (Some(h), Some((p, sha))) => blob_present(h, p, sha) || check_hf(h, p, sha) == HfCheck::Ok,
        _ => false,
    }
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
    /// The Hugging Face repo (`org/name`) and the commit the pin was read at:
    /// they name the HF cache entry (`models--org--name`, `snapshots/<rev>`).
    pub repo: String,
    pub revision: String,
}

/// One row of the shipped pin table: static, so it can be a `const`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct PinSpec {
    /// The Lemonade model id (the catalog id in `experts_rungs::default_catalog`).
    pub model: &'static str,
    /// The Hugging Face repo.
    pub repo: &'static str,
    /// The repo commit the digest was read at; the URL resolves at it, so
    /// the bytes cannot move under the pin.
    pub revision: &'static str,
    /// The file Lemonade's checkpoint names (lemonade-sdk server_models.json).
    pub file: &'static str,
    pub bytes: u64,
    /// The LFS sha256 (lower-case hex).
    pub sha256: &'static str,
    /// The repo's licence class at pin time; only a permissive class is pinned.
    pub licence: &'static str,
}

impl PinSpec {
    pub(crate) fn to_pin(self) -> Pin {
        Pin {
            model: self.model.into(),
            url: format!(
                "https://huggingface.co/{}/resolve/{}/{}",
                self.repo, self.revision, self.file
            ),
            file: self.file.into(),
            bytes: self.bytes,
            sha256: Some(self.sha256.into()),
            repo: self.repo.into(),
            revision: self.revision.into(),
        }
    }
}

/// The shipped pin table: the default role models (experts_rungs
/// `default_catalog`), each file the one Lemonade's checkpoint names
/// (https://github.com/lemonade-sdk/lemonade/blob/main/src/cpp/resources/server_models.json,
/// read 2026-12-12). Digests and sizes come from Hugging Face METADATA only
/// (`/api/models/<repo>/tree/main`, unauthenticated); no model file was
/// downloaded to take them. A gated repo is never pinned. A model without a
/// pin is pulled through the host Lemonade's own `/api/v1/pull`
/// ([`LemonadePull`]).
pub(crate) const SHIPPED_PINS: &[PinSpec] = &[
    // 2026-12-12, from https://huggingface.co/api/models/unsloth/Qwen3-14B-GGUF/tree/main
    // (lfs.oid / lfs.size; repo not gated, cardData.license apache-2.0).
    PinSpec {
        model: "Qwen3-14B-GGUF",
        repo: "unsloth/Qwen3-14B-GGUF",
        revision: "a04a82c4739b3ef5fa6da7d10261db2c67dd1985",
        file: "Qwen3-14B-Q4_0.gguf",
        bytes: 8543001984,
        sha256: "009f54ffc8d8082e7921139924229d4deea61c9174a0a357d91384bd299ff78e",
        licence: "open:apache-2.0",
    },
    // 2026-12-12, from https://huggingface.co/api/models/unsloth/Qwen3-4B-Instruct-2507-GGUF/tree/main
    // (lfs.oid / lfs.size; repo not gated, cardData.license apache-2.0).
    PinSpec {
        model: "Qwen3-4B-Instruct-2507-GGUF",
        repo: "unsloth/Qwen3-4B-Instruct-2507-GGUF",
        revision: "a06e946bb6b655725eafa393f4a9745d460374c9",
        file: "Qwen3-4B-Instruct-2507-Q4_K_M.gguf",
        bytes: 2497281120,
        sha256: "3605803b982cb64aead44f6c1b2ae36e3acdb41d8e46c8a94c6533bc4c67e597",
        licence: "open:apache-2.0",
    },
    // 2026-12-12, from https://huggingface.co/api/models/unsloth/Qwen3-1.7B-GGUF/tree/main
    // (lfs.oid / lfs.size; repo not gated, cardData.license apache-2.0).
    PinSpec {
        model: "Qwen3-1.7B-GGUF",
        repo: "unsloth/Qwen3-1.7B-GGUF",
        revision: "d7f544eead698dbd1f15126ef60b45a1e1933222",
        file: "Qwen3-1.7B-Q4_0.gguf",
        bytes: 1056782912,
        sha256: "c876f159707a4e4f70e045106c69db15bfc935a4981706fd4f65c6e7ea1e81c5",
        licence: "open:apache-2.0",
    },
    // 2026-12-12, from https://huggingface.co/api/models/Qwen/Qwen3-Embedding-0.6B-GGUF/tree/main
    // (lfs.oid / lfs.size; repo not gated, cardData.license apache-2.0).
    PinSpec {
        model: "Qwen3-Embedding-0.6B-GGUF",
        repo: "Qwen/Qwen3-Embedding-0.6B-GGUF",
        revision: "370f27d7550e0def9b39c1f16d3fbaa13aa67728",
        file: "Qwen3-Embedding-0.6B-Q8_0.gguf",
        bytes: 639150592,
        sha256: "06507c7b42688469c4e7298b0a1e16deff06caf291cf0a5b278c308249c3e439",
        licence: "open:apache-2.0",
    },
    // 2026-12-12, from https://huggingface.co/api/models/nomic-ai/nomic-embed-text-v1-GGUF/tree/main
    // (lfs.oid / lfs.size; repo not gated, cardData.license apache-2.0).
    PinSpec {
        model: "nomic-embed-text-v1-GGUF",
        repo: "nomic-ai/nomic-embed-text-v1-GGUF",
        revision: "90c80ac5c2a0d13de9a36cf1dec39f34acee54a8",
        file: "nomic-embed-text-v1.Q4_K_S.gguf",
        bytes: 78097792,
        sha256: "9b72dd549a1589e4047ed3cd737ba6ae974ae635a0e327f4352c56536573b9d4",
        licence: "open:apache-2.0",
    },
    // 2026-12-12, from https://huggingface.co/api/models/unsloth/Qwen3.5-2B-GGUF/tree/main
    // (lfs.oid / lfs.size; repo not gated, cardData.license apache-2.0).
    PinSpec {
        model: "Qwen3.5-2B-GGUF",
        repo: "unsloth/Qwen3.5-2B-GGUF",
        revision: "f6d5376be1edb4d416d56da11e5397a961aca8ae",
        file: "Qwen3.5-2B-UD-Q4_K_XL.gguf",
        bytes: 1339752704,
        sha256: "0af96165ea615bea39a04118d63f0b6d35908aea850ee4a51aa6151d851b8b35",
        licence: "open:apache-2.0",
    },
    // 2026-12-12, from https://huggingface.co/api/models/unsloth/Qwen3.5-0.8B-GGUF/tree/main
    // (lfs.oid / lfs.size; repo not gated, cardData.license apache-2.0).
    PinSpec {
        model: "Qwen3.5-0.8B-GGUF",
        repo: "unsloth/Qwen3.5-0.8B-GGUF",
        revision: "6ab461498e2023f6e3c1baea90a8f0fe38ab64d0",
        file: "Qwen3.5-0.8B-UD-Q4_K_XL.gguf",
        bytes: 558772480,
        sha256: "3177ebd67afe4438374da19e690bc1b98756f7e0fea9240e1be404336156a7b5",
        licence: "open:apache-2.0",
    },
];

/// The shipped pins as [`Pin`]s.
pub(crate) fn shipped_pins() -> Vec<Pin> {
    SHIPPED_PINS.iter().map(|p| p.to_pin()).collect()
}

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
        // Not this run's: never deleted (the operator's call).
        return fail("part-oversized".into());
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
                return Verdict::UnverifiedMismatch { model };
            }
            Err(e) => return fail(e),
        }
    }
    match fs::rename(&part, &dest) {
        Ok(()) => Verdict::Done { model },
        Err(e) => fail(e.to_string()),
    }
}

/// The host Lemonade: it owns its model store (the HF hub cache) and
/// resumes its own partial downloads. Host and port are a seam.
pub(crate) struct LemonadePull {
    pub host: String,
    pub port: u16,
}

impl LemonadePull {
    /// `POST /api/v1/pull`. `Err` is "Lemonade did not answer" (the direct
    /// fallback applies); `Ok(code)` is its answer.
    fn pull_raw(&self, model: &str) -> Result<u16, String> {
        let body = serde_json::json!({ "model_name": model }).to_string();
        crate::lemonade_host::http_call(
            &self.host,
            self.port,
            "POST",
            "/api/v1/pull",
            Some(&body),
            Duration::from_secs(3600),
        )
        .map(|(c, _)| c)
    }

    fn pull(&self, model: &str) -> Verdict {
        match self.pull_raw(model) {
            Ok(200) => Verdict::Done {
                model: model.into(),
            },
            Ok(c) => Verdict::Failed {
                model: model.into(),
                reason: format!("http-{c}"),
            },
            Err(e) => Verdict::Failed {
                model: model.into(),
                reason: e.replace(':', "-"),
            },
        }
    }

    /// The model storage path Lemonade reports, if it reports one.
    fn reported_hub(&self) -> Option<PathBuf> {
        crate::lemonade_host::http_call(
            &self.host,
            self.port,
            "GET",
            "/api/v1/system-info",
            None,
            Duration::from_secs(10),
        )
        .ok()
        .filter(|(c, _)| *c == 200)
        .and_then(|(_, b)| parse_model_storage_path(&b))
    }
}

// ------------------------------------------------------------ HF hub cache

/// Where the host Lemonade keeps Hugging Face weights, first match wins:
/// 1. the operator's Lemonade store (`TILLANDSIAS_LEMONADE_STORE`, else the
///    one-line `$XDG_CONFIG_HOME/tillandsias/lemonade-store`): `<store>/hf/hub`
///    (images/inference/lemonade-lane.sh: "hf/hub is the HF cache");
/// 2. `HF_HUB_CACHE`;
/// 3. `HF_HOME/hub`;
/// 4. `XDG_CACHE_HOME/huggingface/hub`;
/// 5. `HOME/.cache/huggingface/hub` (huggingface_hub's default).
pub(crate) fn resolve_hf_hub(
    env: &dyn Fn(&str) -> Option<String>,
    read: &dyn Fn(&Path) -> Option<String>,
) -> Option<PathBuf> {
    let get = |k: &str| env(k).filter(|v| !v.trim().is_empty());
    let config = get("XDG_CONFIG_HOME")
        .map(PathBuf::from)
        .or_else(|| get("HOME").map(|h| PathBuf::from(h).join(".config")));
    let store = get("TILLANDSIAS_LEMONADE_STORE").or_else(|| {
        config
            .as_ref()
            .and_then(|c| read(&c.join("tillandsias").join("lemonade-store")))
    });
    if let Some(st) = store
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
        && Path::new(&st).is_dir()
    {
        return Some(Path::new(&st).join("hf").join("hub"));
    }
    if let Some(h) = get("HF_HUB_CACHE") {
        return Some(PathBuf::from(h));
    }
    if let Some(h) = get("HF_HOME") {
        return Some(PathBuf::from(h).join("hub"));
    }
    if let Some(x) = get("XDG_CACHE_HOME") {
        return Some(PathBuf::from(x).join("huggingface").join("hub"));
    }
    get("HOME").map(|h| {
        PathBuf::from(h)
            .join(".cache")
            .join("huggingface")
            .join("hub")
    })
}

/// `<hub>/models--<org>--<name>`.
pub(crate) fn repo_dir(hub: &Path, repo: &str) -> PathBuf {
    hub.join(format!("models--{}", repo.replace('/', "--")))
}

/// The pinned blob is already in the cache, at the pinned size.
pub(crate) fn blob_present(hub: &Path, pin: &Pin, sha: &str) -> bool {
    fs::metadata(repo_dir(hub, &pin.repo).join("blobs").join(sha))
        .map(|m| m.is_file() && m.len() == pin.bytes)
        .unwrap_or(false)
}

/// Every `snapshots/*/<file>` for the pin.
fn snapshot_links(hub: &Path, pin: &Pin) -> Vec<PathBuf> {
    let snaps = repo_dir(hub, &pin.repo).join("snapshots");
    fs::read_dir(snaps)
        .map(|rd| {
            rd.flatten()
                .map(|e| e.path().join(&pin.file))
                .filter(|p| fs::symlink_metadata(p).is_ok())
                .collect()
        })
        .unwrap_or_default()
}

/// What reading the cache after a pull found.
#[derive(Debug, PartialEq, Eq)]
pub(crate) enum HfCheck {
    /// A snapshot resolves to the pinned blob at the pinned size.
    Ok,
    /// The bytes were READ and differ: these (link, file) pairs.
    Mismatch(Vec<(PathBuf, PathBuf)>),
    /// Missing or unreadable: nothing was read, so nothing is judged.
    Unreadable,
}

/// After a pull: does some `snapshots/*/<file>` resolve to `blobs/<sha>` at
/// the pinned size (or, where links are copies, hash to it)? A missing or
/// unreadable file is [`HfCheck::Unreadable`], NEVER a mismatch: only bytes
/// read and found different are.
pub(crate) fn check_hf(hub: &Path, pin: &Pin, sha: &str) -> HfCheck {
    let mut bad = Vec::new();
    for l in snapshot_links(hub, pin) {
        let Ok(real) = fs::canonicalize(&l) else {
            continue;
        };
        let Ok(md) = fs::metadata(&real) else {
            continue;
        };
        let named = real.file_name().and_then(|n| n.to_str()) == Some(sha)
            && real
                .parent()
                .and_then(|p| p.file_name())
                .and_then(|n| n.to_str())
                == Some("blobs");
        if named && md.len() == pin.bytes {
            return HfCheck::Ok;
        }
        match crate::imagegen_models::sha256_file(&real) {
            Ok(g) if g.eq_ignore_ascii_case(sha) && md.len() == pin.bytes => return HfCheck::Ok,
            Ok(_) => bad.push((l, real)),
            Err(_) => {}
        }
    }
    if bad.is_empty() {
        HfCheck::Unreadable
    } else {
        HfCheck::Mismatch(bad)
    }
}

/// [`check_hf`] is Ok (the "Lemonade-visible" check; tests).
#[cfg(test)]
pub(crate) fn verify_hf(hub: &Path, pin: &Pin, sha: &str) -> bool {
    check_hf(hub, pin, sha) == HfCheck::Ok
}

// ------------------------------------------------- whose cache is it?

/// `GET /api/v1/system-info` -> `model_storage.path`: "Active model storage
/// path: the `models_dir` setting, or the Hugging Face cache directory when
/// it is `auto`" (lemonade-sdk routes/lemonade/system/system_info.cpp).
pub(crate) fn parse_model_storage_path(body: &str) -> Option<PathBuf> {
    let v: serde_json::Value = serde_json::from_str(body).ok()?;
    v.get("model_storage")?
        .get("path")?
        .as_str()
        .filter(|p| !p.trim().is_empty())
        .map(PathBuf::from)
}

/// Linux `/proc/net/tcp{,6}`: the uid owning the LISTEN socket on `port`.
#[cfg_attr(not(target_os = "linux"), allow(dead_code))]
pub(crate) fn parse_listen_uid(body: &str, port: u16) -> Option<u32> {
    let want = format!("{port:04X}");
    body.lines().skip(1).find_map(|l| {
        let f: Vec<&str> = l.split_whitespace().collect();
        let local_port = f.get(1)?.rsplit(':').next()?;
        (local_port.eq_ignore_ascii_case(&want) && f.get(3) == Some(&"0A"))
            .then(|| f.get(7)?.parse().ok())
            .flatten()
    })
}

/// The cache Lemonade actually uses, or `None` when it is not confirmed:
/// 1. the path Lemonade itself reports (system-info `model_storage.path`);
/// 2. else the user's chain ([`resolve_hf_hub`]), ONLY when the process
///    listening on Lemonade's port runs as this user (Linux `/proc/net/tcp`);
/// 3. else unconfirmed (e.g. a root lemond on macOS uses root's cache).
pub(crate) fn lemonade_hub(
    reported: Option<PathBuf>,
    listener_uid: Option<u32>,
    my_uid: Option<u32>,
    user_chain: Option<PathBuf>,
) -> Option<PathBuf> {
    if reported.is_some() {
        return reported;
    }
    match (listener_uid, my_uid) {
        (Some(a), Some(b)) if a == b => user_chain,
        _ => None,
    }
}

// ------------------------------------------------- unverified markers

/// Where the marker for a model the download could not verify lives.
pub(crate) fn unverified_dir() -> PathBuf {
    tillandsias_core::cache_root::cache_root()
        .join("models")
        .join("experts")
        .join("unverified")
}

fn marker(dir: &Path, model: &str) -> PathBuf {
    dir.join(model.replace(['/', '\\'], "_"))
}

/// Mark `model` unverified (in OUR cache dir) so the preload skips it.
fn mark(dir: &Path, model: &str, sha: &str) {
    let _ = fs::create_dir_all(dir).and_then(|_| fs::write(marker(dir, model), sha));
}

pub(crate) fn is_unverified(dir: &Path, model: &str) -> bool {
    marker(dir, model).exists()
}

/// Decision (2825-pfzq): a model Lemonade pulled but we could not verify is
/// NOT used. It stays in Lemonade's store (nothing we could not read is
/// deleted) and the role preload skips it until a later run verifies it.
#[cfg_attr(
    not(all(target_os = "linux", feature = "host-services")),
    allow(dead_code)
)]
pub(crate) fn drop_unverified(lists: [&mut Vec<String>; 3], dir: &Path) {
    for v in lists {
        v.retain(|m| !is_unverified(dir, m));
    }
}

/// The fallback when Lemonade does not answer: fetch into `blobs/<sha>`
/// (resumable, sha-checked), then `snapshots/<rev>/<file>` -> the blob and
/// `refs/main` = rev, the layout Lemonade reads.
pub(crate) fn fetch_into_hf(hub: &Path, pin: &Pin, sha: &str, fetch: &dyn RangeFetch) -> Verdict {
    let rd = repo_dir(hub, &pin.repo);
    let blob_pin = Pin {
        file: sha.to_string(),
        ..pin.clone()
    };
    let v = fetch_pin(&blob_pin, &rd.join("blobs"), fetch);
    if !matches!(v, Verdict::Done { .. }) {
        return v;
    }
    let fail = |e: std::io::Error| Verdict::Failed {
        model: pin.model.clone(),
        reason: e.to_string().replace(':', "-"),
    };
    let snap = rd.join("snapshots").join(&pin.revision);
    if let Err(e) = fs::create_dir_all(&snap).and_then(|_| fs::create_dir_all(rd.join("refs"))) {
        return fail(e);
    }
    let link = snap.join(&pin.file);
    // An existing link is never replaced (nothing in the cache is unlinked);
    // the caller checks what it resolves to.
    if exists(&link) {
        return fs::write(rd.join("refs").join("main"), &pin.revision)
            .map(|_| v)
            .unwrap_or_else(fail);
    }
    #[cfg(unix)]
    let linked = std::os::unix::fs::symlink(Path::new("../../blobs").join(sha), &link);
    #[cfg(not(unix))]
    let linked = fs::hard_link(rd.join("blobs").join(sha), &link)
        .or_else(|_| fs::copy(rd.join("blobs").join(sha), &link).map(|_| ()));
    if let Err(e) = linked.and_then(|_| fs::write(rd.join("refs").join("main"), &pin.revision)) {
        return fail(e);
    }
    v
}

/// A pinned model:
/// - Lemonade's (confirmed) cache already holds the pinned blob: done;
/// - else Lemonade pulls it, then the confirmed cache is checked: Ok is done;
///   bytes read and different are `unverified:mismatch` (marked, NEVER
///   deleted: no unlink, no Lemonade delete);
///   missing, unreadable or unconfirmed is `unverified:cache-unreadable`
///   (no delete, marked so it is never loaded);
/// - Lemonade does not answer: the direct fallback into the user's cache.
pub(crate) fn fetch_pinned(pin: &Pin, sha: &str, ctx: &Ctx) -> Verdict {
    let model = pin.model.clone();
    let done = || {
        let _ = fs::remove_file(marker(ctx.unverified, &pin.model));
        Verdict::Done {
            model: model.clone(),
        }
    };
    if let Some(h) = ctx.hf_hub
        && blob_present(h, pin, sha)
    {
        return done();
    }
    match ctx.lemonade.pull_raw(&pin.model) {
        Ok(200) => match ctx.hf_hub.map(|h| check_hf(h, pin, sha)) {
            Some(HfCheck::Ok) => done(),
            // Never deleted (operator's data): reported and marked.
            Some(HfCheck::Mismatch(_)) => {
                mark(ctx.unverified, &pin.model, sha);
                Verdict::UnverifiedMismatch { model }
            }
            Some(HfCheck::Unreadable) | None => {
                mark(ctx.unverified, &pin.model, sha);
                Verdict::UnverifiedCacheUnreadable { model }
            }
        },
        Ok(c) => Verdict::Failed {
            model,
            reason: format!("http-{c}"),
        },
        Err(_) => match fetch_into_hf(ctx.fallback_hub, pin, sha, ctx.fetch) {
            Verdict::Done { .. } => match check_hf(ctx.fallback_hub, pin, sha) {
                HfCheck::Ok => done(),
                HfCheck::Mismatch(_) => {
                    mark(ctx.unverified, &pin.model, sha);
                    Verdict::UnverifiedMismatch { model }
                }
                HfCheck::Unreadable => {
                    mark(ctx.unverified, &pin.model, sha);
                    Verdict::UnverifiedCacheUnreadable { model }
                }
            },
            v => v,
        },
    }
}

/// Everything the run needs, as seams.
pub(crate) struct Ctx<'a> {
    pub budget_mib: u64,
    /// The planner's room after this plan's admitted roles ([`Budgets`]).
    pub room_mib: u64,
    pub power: &'a dyn PowerProbe,
    pub pins: &'a [Pin],
    pub dir: &'a Path,
    pub fetch: &'a dyn RangeFetch,
    pub lemonade: &'a LemonadePull,
    /// The cache Lemonade is CONFIRMED to use ([`lemonade_hub`]); `None`
    /// when it is not confirmed.
    pub hf_hub: Option<&'a Path>,
    /// Where the no-Lemonade fallback writes (the user's [`resolve_hf_hub`]).
    pub fallback_hub: &'a Path,
    /// Markers for models pulled but not verified ([`unverified_dir`]).
    pub unverified: &'a Path,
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
    let b = Budgets {
        fit_mib: ctx.budget_mib,
        room_mib: ctx.room_mib,
    };
    for c in cands {
        let pin = ctx
            .pins
            .iter()
            .find(|p| p.model.eq_ignore_ascii_case(&c.id));
        if let Err(v) = gate(c, b, power, present_in(ctx.hf_hub, pin)) {
            out.push(v.token());
            continue;
        }
        let bytes = pin.map(|p| p.bytes).unwrap_or(c.download_bytes);
        out.push(
            Verdict::Started {
                model: c.id.clone(),
                bytes,
            }
            .token(),
        );
        let v = match pin.and_then(|p| p.sha256.as_deref().map(|s| (p, s))) {
            Some((p, sha)) => fetch_pinned(p, sha, ctx),
            None => ctx.lemonade.pull(&c.id),
        };
        out.push(v.token());
    }
    out
}

/// The measured plan, reduced to what a download run needs: the budget and
/// the needs-download candidates. `Err` is the exit code (`3`: not host side).
pub(crate) fn plan_now(tier: &str) -> Result<(Budgets, Vec<Candidate>), i32> {
    let (m, health) = crate::experts_measure::read_measurement(tier)?;
    let cache = crate::experts_probe_host::load_cache();
    let versions = crate::experts_probe_host::versions_now(&m, health.as_deref());
    let inventory = crate::experts_inventory::read_host_inventory();
    // 2845-fkc3: the previous plan's main and embedder, beside the probe cache.
    let prev = crate::experts_probe_host::load_plan_memory();
    let now = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0);
    let (b, cands, mem) = plan_from_steady(&m, &cache, &versions, &inventory, &prev, now)?;
    if let Err(e) = crate::experts_probe_host::save_plan_memory(&mem) {
        tracing::warn!(error = %e, "experts plan: could not save the plan memory");
    }
    Ok((b, cands))
}

/// Pure half of [`plan_now`] (the fixture seam, 2844-8bbc), with no memory.
#[cfg(test)]
pub(crate) fn plan_from(
    m: &tillandsias_core::experts_rungs::Measurement,
    cache: &tillandsias_core::experts_probe::ProbeCache,
    versions: &std::collections::BTreeMap<String, tillandsias_core::experts_probe::DeviceVersions>,
    inventory: &crate::experts_inventory::HostInventory,
) -> Result<(Budgets, Vec<Candidate>), i32> {
    let none = tillandsias_core::experts_rungs::PlanMemory::default();
    plan_from_steady(m, cache, versions, inventory, &none, 0).map(|(b, c, _)| (b, c))
}

/// Pure half of [`plan_now`] over the previous plan memory and the time
/// (2845-fkc3). The room a download may take keeps the margin back, so a role
/// that only fits without it is never fetched.
pub(crate) fn plan_from_steady(
    m: &tillandsias_core::experts_rungs::Measurement,
    cache: &tillandsias_core::experts_probe::ProbeCache,
    versions: &std::collections::BTreeMap<String, tillandsias_core::experts_probe::DeviceVersions>,
    inventory: &crate::experts_inventory::HostInventory,
    prev: &tillandsias_core::experts_rungs::PlanMemory,
    now: u64,
) -> Result<
    (
        Budgets,
        Vec<Candidate>,
        tillandsias_core::experts_rungs::PlanMemory,
    ),
    i32,
> {
    use tillandsias_core::experts_probe::MeasuredProbe;
    use tillandsias_core::experts_rungs::{
        ModelInventory, derive_steady, ram_budget_mib, room_margin_mib,
    };
    // 2844-8bbc: present models rank before any download candidate.
    let catalog = inventory.catalog(cache);
    let probe = MeasuredProbe { cache, versions };
    let (plan, mem) = derive_steady(
        m,
        &catalog,
        &probe,
        inventory as &dyn ModelInventory,
        prev,
        now,
    )
    .map_err(|_| 3)?;
    let gpu_mib = m
        .devices
        .iter()
        .filter_map(|d| d.vram_free_mib.or(d.vram_total_mib))
        .max()
        .unwrap_or(0);
    let budget_mib = ram_budget_mib(m).max(gpu_mib);
    let cands: Vec<Candidate> = plan
        .needs_download
        .iter()
        .filter_map(|n| catalog.iter().find(|c| c.id == n.model).cloned())
        .collect();
    let room_mib = ram_budget_mib(m)
        .saturating_sub(plan.budget.ram_new_resident_mib)
        .saturating_sub(room_margin_mib(m));
    Ok((
        Budgets {
            fit_mib: budget_mib,
            room_mib,
        },
        cands,
        mem,
    ))
}

/// The cache the real run would use, how it was found, and where the
/// no-Lemonade fallback writes: `(confirmed, fallback, source)`, `source` one
/// of `lemonade` (system-info reported it), `env` (the user's chain),
/// `fallback` (our own `hf-hub`).
pub(crate) fn resolve_caches(
    reported: Option<PathBuf>,
    listener_uid: Option<u32>,
    my_uid: Option<u32>,
    user_chain: Option<PathBuf>,
    dir: &Path,
) -> (Option<PathBuf>, PathBuf, &'static str) {
    let source = if reported.is_some() {
        "lemonade"
    } else if user_chain.is_some() {
        "env"
    } else {
        "fallback"
    };
    let confirmed = lemonade_hub(reported, listener_uid, my_uid, user_chain.clone());
    let fallback = user_chain.unwrap_or_else(|| dir.join("hf-hub"));
    (confirmed, fallback, source)
}

/// Read-only: the uid listening on `port` and ours (Linux only).
fn listener_and_me(port: u16) -> (Option<u32>, Option<u32>) {
    #[cfg(target_os = "linux")]
    {
        let tcp = ["/proc/net/tcp", "/proc/net/tcp6"]
            .iter()
            .filter_map(|p| fs::read_to_string(p).ok())
            .collect::<Vec<_>>()
            .join("\n");
        (
            parse_listen_uid(&tcp, port),
            Some(unsafe { libc::geteuid() }),
        )
    }
    #[cfg(not(target_os = "linux"))]
    {
        let _ = port;
        (None, None)
    }
}

fn experts_dir() -> PathBuf {
    tillandsias_core::cache_root::cache_root()
        .join("models")
        .join("experts")
}

fn host_lemonade() -> LemonadePull {
    LemonadePull {
        host: crate::lemonade_host::PROBE_HOST.into(),
        port: crate::lemonade_host::PROBE_PORT,
    }
}

fn user_chain() -> Option<PathBuf> {
    resolve_hf_hub(&|k| std::env::var(k).ok(), &|p| fs::read_to_string(p).ok())
}

/// One production run over `cands`: the real probe, the shipped pins, the
/// experts model dir, the host Lemonade.
fn run_real(b: Budgets, cands: &[Candidate]) -> Vec<String> {
    let dir = experts_dir();
    let lemonade = host_lemonade();
    let pins = shipped_pins();
    let (listener, me) = listener_and_me(lemonade.port);
    let (confirmed, fallback, _) =
        resolve_caches(lemonade.reported_hub(), listener, me, user_chain(), &dir);
    let unverified = unverified_dir();
    let ctx = Ctx {
        budget_mib: b.fit_mib,
        room_mib: b.room_mib,
        power: &OsPowerProbe,
        pins: &pins,
        dir: &dir,
        fetch: &ByScheme,
        lemonade: &lemonade,
        hf_hub: confirmed.as_deref(),
        fallback_hub: &fallback,
        unverified: &unverified,
    };
    run(cands, &ctx)
}

// ------------------------------------------------------------ dry run

/// Everything a dry run may touch. Structurally read-only: there is no
/// fetcher, no Lemonade handle (so no pull and no delete), no lock and no
/// marker dir; the only network call a dry run makes is system-info, before
/// this is built ([`dry_with`]).
pub(crate) struct DryCtx<'a> {
    pub budget_mib: u64,
    pub room_mib: u64,
    pub power: &'a dyn PowerProbe,
    pub pins: &'a [Pin],
    /// The cache the real run would read (confirmed, else the fallback).
    pub hub: &'a Path,
    pub source: &'static str,
}

fn exists(p: &Path) -> bool {
    fs::symlink_metadata(p).is_ok()
}

fn readable(p: &Path) -> bool {
    fs::read_dir(p).is_ok()
}

/// Whether this user may create or remove entries in `p` (or, when `p` does
/// not exist yet, in its nearest existing ancestor). Asks; never writes.
pub(crate) fn dir_writable(p: &Path) -> bool {
    let Some(at) = p.ancestors().find(|a| exists(a)) else {
        return false;
    };
    #[cfg(unix)]
    {
        use std::os::unix::ffi::OsStrExt;
        let Ok(c) = std::ffi::CString::new(at.as_os_str().as_bytes()) else {
            return false;
        };
        // SAFETY: a valid NUL-terminated path; access(2) only reads.
        unsafe { libc::access(c.as_ptr(), libc::W_OK) == 0 }
    }
    #[cfg(not(unix))]
    {
        fs::metadata(at)
            .map(|m| !m.permissions().readonly())
            .unwrap_or(false)
    }
}

/// What a pinned model's cache holds, read only.
fn dry_verdict(hub: &Path, pin: &Pin, sha: &str) -> String {
    let model = &pin.model;
    if blob_present(hub, pin, sha) {
        return format!("dry:download:done:{model}");
    }
    match check_hf(hub, pin, sha) {
        HfCheck::Ok => format!("dry:download:done:{model}"),
        HfCheck::Mismatch(_) => format!("dry:download:unverified:mismatch:{model}"),
        HfCheck::Unreadable => {
            let rd = repo_dir(hub, &pin.repo);
            let snaps = rd.join("snapshots");
            let blocked = [hub, rd.as_path(), snaps.as_path()]
                .iter()
                .any(|p| exists(p) && !readable(p))
                || !snapshot_links(hub, pin).is_empty();
            if blocked {
                format!("dry:download:unverified:cache-unreadable:{model}")
            } else {
                format!("dry:download:would-start:{model}:{}", pin.bytes)
            }
        }
    }
}

/// The tokens a real run WOULD produce, each prefixed `dry:`. Reads only.
pub(crate) fn run_dry(cands: &[Candidate], ctx: &DryCtx) -> Vec<String> {
    let mut out = vec![format!(
        "dry:cache:{}:{}:{}:{}",
        ctx.hub.display(),
        ctx.source,
        if readable(ctx.hub) {
            "readable"
        } else {
            "unreadable"
        },
        if dir_writable(ctx.hub) {
            "writable"
        } else {
            "read-only"
        },
    )];
    let power = ctx.power.read();
    out.extend(unknown_notes(power).into_iter().map(|n| format!("dry:{n}")));
    let b = Budgets {
        fit_mib: ctx.budget_mib,
        room_mib: ctx.room_mib,
    };
    for c in cands {
        let pin = ctx
            .pins
            .iter()
            .find(|p| p.model.eq_ignore_ascii_case(&c.id));
        if let Err(v) = gate(c, b, power, present_in(Some(ctx.hub), pin)) {
            out.push(format!("dry:{}", v.token()));
            continue;
        }
        out.push(
            match pin.and_then(|p| p.sha256.as_deref().map(|s| (p, s))) {
                Some((p, sha)) => dry_verdict(ctx.hub, p, sha),
                None => format!(
                    "dry:download:would-start:{}:{}",
                    c.id,
                    pin.map(|p| p.bytes).unwrap_or(c.download_bytes)
                ),
            },
        );
    }
    out
}

#[allow(clippy::too_many_arguments)]
/// A dry run against `lemonade`: ONE `GET /api/v1/system-info`, then
/// [`run_dry`]. The handle is not passed on, so nothing else can be asked.
pub(crate) fn dry_with(
    lemonade: &LemonadePull,
    ids: (Option<u32>, Option<u32>),
    user: Option<PathBuf>,
    dir: &Path,
    b: Budgets,
    power: &dyn PowerProbe,
    pins: &[Pin],
    cands: &[Candidate],
) -> Vec<String> {
    let (confirmed, fallback, source) =
        resolve_caches(lemonade.reported_hub(), ids.0, ids.1, user, dir);
    let hub = confirmed.unwrap_or(fallback);
    run_dry(
        cands,
        &DryCtx {
            budget_mib: b.fit_mib,
            room_mib: b.room_mib,
            power,
            pins,
            hub: &hub,
            source,
        },
    )
}

/// `--experts-download`: measure, plan, and fetch what the plan reports
/// needs-download (`dry`: report what it would do, touching nothing).
/// Host-side only (the plan refuses a VM or forge vantage).
/// `TILLANDSIAS_EXPERTS_DOWNLOAD=0` turns it off (`download:disabled`, 0).
pub(crate) fn run_cli(tier: &str, dry: bool) -> i32 {
    if std::env::var(LAUNCH_FLAG).ok().as_deref() == Some("0") {
        println!("download:disabled");
        return 0;
    }
    let (b, cands) = match plan_now(tier) {
        Ok(x) => x,
        Err(3) => {
            println!(
                "{}download:refused:not-host-side",
                if dry { "dry:" } else { "" }
            );
            return 3;
        }
        Err(code) => return code,
    };
    let tokens = if dry {
        let lemonade = host_lemonade();
        dry_with(
            &lemonade,
            listener_and_me(lemonade.port),
            user_chain(),
            &experts_dir(),
            b,
            &OsPowerProbe,
            &shipped_pins(),
            &cands,
        )
    } else {
        run_real(b, &cands)
    };
    for t in tokens {
        println!("{t}");
    }
    0
}

// ------------------------------------------------------------ launch trigger

/// How long a waiting run (on battery, metered) sleeps before it measures,
/// plans and tries again. The next launch also re-checks.
pub(crate) const RECHECK: Duration = Duration::from_secs(6 * 60 * 60);

/// `TILLANDSIAS_EXPERTS_DOWNLOAD=0` turns the launch trigger off AND gates
/// the `--experts-download` CLI (it prints `download:disabled`, exits 0).
pub(crate) const LAUNCH_FLAG: &str = "TILLANDSIAS_EXPERTS_DOWNLOAD";

/// Whether a round left a model waiting (battery or metered).
pub(crate) fn any_waiting(tokens: &[String]) -> bool {
    tokens.iter().any(|t| t.starts_with("download:waiting:"))
}

/// The launch loop, with every effect a seam: plan, run one round (which
/// takes the one-download-at-a-time lock), log each token, sleep. A round
/// that leaves a model waiting sleeps [`RECHECK`] and plans again; any other
/// outcome (nothing to fetch, done, refused, failed, not host side) ends the
/// loop until the next launch. `max_rounds` bounds it (tests); `None` is
/// unbounded.
pub(crate) fn launch_loop(
    plan: &dyn Fn() -> Result<(Budgets, Vec<Candidate>), i32>,
    round: &dyn Fn(Budgets, &[Candidate]) -> Vec<String>,
    log: &dyn Fn(&str),
    sleep: &dyn Fn(Duration),
    max_rounds: Option<usize>,
) {
    let mut n = 0usize;
    loop {
        n += 1;
        let (budget, cands) = match plan() {
            Ok(x) => x,
            Err(3) => return log("download:refused:not-host-side"),
            Err(_) => return,
        };
        if cands.is_empty() {
            return;
        }
        let tokens = round(budget, &cands);
        for t in &tokens {
            log(t);
        }
        if !any_waiting(&tokens) || max_rounds.is_some_and(|m| n >= m) {
            return;
        }
        sleep(RECHECK);
    }
}

/// Spawn `body` on its own named thread and return at once: the launch never
/// waits on a measurement, a plan or a download, and nothing here loads or
/// unloads a model, so the main model's load is untouched.
pub(crate) fn spawn_background<F>(body: F) -> Option<std::thread::JoinHandle<()>>
where
    F: FnOnce() + Send + 'static,
{
    std::thread::Builder::new()
        .name("experts-download".into())
        .spawn(body)
        .ok()
}

/// The tray/headless launch hook (host only). Off with
/// `TILLANDSIAS_EXPERTS_DOWNLOAD=0`. Tokens go to the experts trace channel.
#[cfg_attr(
    not(all(
        target_os = "linux",
        feature = "host-services",
        not(feature = "listen-vsock")
    )),
    allow(dead_code)
)]
pub(crate) fn spawn_at_launch() -> Option<std::thread::JoinHandle<()>> {
    if std::env::var(LAUNCH_FLAG).ok().as_deref() == Some("0") {
        tracing::debug!("experts download: launch trigger off");
        return None;
    }
    spawn_background(|| {
        let tier = crate::effective_inference_tier();
        launch_loop(
            &|| plan_now(tier),
            &run_real,
            &|t| tracing::info!(token = %t, "experts download"),
            &std::thread::sleep,
            None,
        )
    })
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

    fn bud(n: u64) -> Budgets {
        Budgets {
            fit_mib: n,
            room_mib: n,
        }
    }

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
            repo: format!("fake/{model}"),
            revision: REV.into(),
        }
    }

    const REV: &str = "0123456789abcdef0123456789abcdef01234567";

    /// `<d>/hub/models--fake--<model>`.
    fn rdir(d: &Path, model: &str) -> PathBuf {
        repo_dir(&d.join("hub"), &format!("fake/{model}"))
    }

    /// The snapshot path Lemonade reads.
    fn snap(d: &Path, model: &str) -> PathBuf {
        rdir(d, model)
            .join("snapshots")
            .join(REV)
            .join(format!("{model}.gguf"))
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
                room_mib: 4096,
                power: &probe,
                pins,
                dir,
                fetch: &HttpRange,
                lemonade: &lem,
                hf_hub: Some(&dir.join("hub")),
                fallback_hub: &dir.join("hub"),
                unverified: &dir.join("unverified"),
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
        // Lemonade did not answer: the fallback wrote the HF layout.
        assert_eq!(fs::read(snap(d.path(), "Fake-Embed-GGUF")).unwrap(), body);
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
        let p = pin("Fake-Embed-GGUF", port, &body, Some(sha(&body)));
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
        let blobs = rdir(d.path(), "Fake-Embed-GGUF").join("blobs");
        fs::create_dir_all(&blobs).unwrap();
        fs::write(blobs.join(format!("{}.part", sha(&body))), &body[..1234]).unwrap();
        let p = pin("Fake-Embed-GGUF", port, &body, Some(sha(&body)));
        let out = go(
            &[cand("Fake-Embed-GGUF", "open:apache-2.0", 100)],
            &[p],
            AC_UNMETERED,
            d.path(),
        );
        assert_eq!(out.last().unwrap(), "download:done:Fake-Embed-GGUF");
        assert_eq!(*seen.lock().unwrap(), vec!["1234".to_string()]);
        assert_eq!(fs::read(snap(d.path(), "Fake-Embed-GGUF")).unwrap(), body);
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
            "download:unverified:mismatch:Fake-Embed-GGUF"
        );
        let blobs = rdir(d.path(), "Fake-Embed-GGUF").join("blobs");
        // Only this run's own `.part` was dropped; nothing reached the cache.
        assert_eq!(fs::read_dir(&blobs).unwrap().count(), 0, "nothing kept");
        assert!(fs::symlink_metadata(snap(d.path(), "Fake-Embed-GGUF")).is_err());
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

    // ------------------------------------------------- slice 2: pins, trigger

    #[test]
    fn arm10_shipped_pins_parse_and_are_permissive_and_ungated() {
        use tillandsias_core::experts_rungs::default_catalog;
        let catalog = default_catalog();
        assert!(!SHIPPED_PINS.is_empty());
        for spec in SHIPPED_PINS {
            let p = spec.to_pin();
            assert!(
                p.url.starts_with("https://huggingface.co/")
                    && p.url
                        .ends_with(&format!("/resolve/{}/{}", spec.revision, spec.file)),
                "{}",
                p.url
            );
            assert_eq!(spec.revision.len(), 40, "{}: commit sha", spec.model);
            let sha = p.sha256.as_deref().expect("every pin has a sha");
            assert!(
                sha.len() == 64
                    && sha
                        .chars()
                        .all(|c| c.is_ascii_hexdigit() && !c.is_ascii_uppercase()),
                "{}: sha {sha}",
                spec.model
            );
            assert!(p.bytes > 0, "{}: size", spec.model);
            assert!(spec.file.ends_with(".gguf"), "{}", spec.file);
            assert!(
                licence_admits(spec.licence),
                "{}: {}",
                spec.model,
                spec.licence
            );
            assert!(!spec.licence.starts_with("gated:"), "{}", spec.model);
            let c = catalog
                .iter()
                .find(|c| c.id == spec.model)
                .unwrap_or_else(|| panic!("{} is not a catalog model", spec.model));
            assert!(
                licence_admits(&c.licence),
                "{}: catalog {}",
                c.id,
                c.licence
            );
            // A pin is the one file Lemonade's checkpoint names: one per model.
            assert_eq!(
                SHIPPED_PINS
                    .iter()
                    .filter(|q| q.model == spec.model)
                    .count(),
                1
            );
        }
        // Every default role model is pinned.
        for c in &catalog {
            assert!(
                SHIPPED_PINS.iter().any(|p| p.model == c.id),
                "{} has no pin",
                c.id
            );
        }
    }

    /// The launch loop with a fake planner: counts plan calls and sleeps.
    fn launch_with(
        plans: Vec<Result<(Budgets, Vec<Candidate>), i32>>,
        rounds: Vec<Vec<String>>,
        max: Option<usize>,
    ) -> (Vec<String>, usize, usize) {
        let plans = Mutex::new(plans.into_iter());
        let rounds = Mutex::new(rounds.into_iter());
        let planned = Mutex::new(0usize);
        let slept = Mutex::new(0usize);
        let log = Mutex::new(Vec::new());
        launch_loop(
            &|| {
                *planned.lock().unwrap() += 1;
                plans.lock().unwrap().next().unwrap_or(Ok((bud(0), vec![])))
            },
            &|_, _| rounds.lock().unwrap().next().unwrap_or_default(),
            &|t| log.lock().unwrap().push(t.to_string()),
            &|d| {
                assert_eq!(d, RECHECK);
                *slept.lock().unwrap() += 1;
            },
            max,
        );
        let n = *planned.lock().unwrap();
        let s = *slept.lock().unwrap();
        (log.into_inner().unwrap(), n, s)
    }

    #[test]
    fn arm11_launch_loop_plans_rechecks_when_waiting_and_stops_otherwise() {
        let c = || vec![cand("Fake-Embed-GGUF", "open:apache-2.0", 100)];
        // Waiting (battery), then metered, then done: two RECHECK sleeps.
        let (log, planned, slept) = launch_with(
            vec![
                Ok((bud(4096), c())),
                Ok((bud(4096), c())),
                Ok((bud(4096), c())),
            ],
            vec![
                vec!["download:waiting:on-battery:Fake-Embed-GGUF".into()],
                vec!["download:waiting:metered:Fake-Embed-GGUF".into()],
                vec!["download:done:Fake-Embed-GGUF".into()],
            ],
            None,
        );
        assert_eq!((planned, slept), (3, 2));
        assert_eq!(log.last().unwrap(), "download:done:Fake-Embed-GGUF");
        // Nothing needs a download: one plan, no round, no sleep, no token.
        assert_eq!(
            launch_with(vec![Ok((bud(4096), vec![]))], vec![], None),
            (vec![], 1, 0)
        );
        // Not host side: one token, then stop.
        assert_eq!(
            launch_with(vec![Err(3)], vec![], None),
            (vec!["download:refused:not-host-side".to_string()], 1, 0)
        );
        // A refusal is final until the next launch.
        let (_, planned, slept) = launch_with(
            vec![Ok((bud(4096), c()))],
            vec![vec!["download:refused:gated:X".into()]],
            None,
        );
        assert_eq!((planned, slept), (1, 0));
    }

    #[test]
    fn arm12_launch_runs_in_background_and_waits_on_the_lock() {
        let body = b"background-weights".repeat(32);
        let (port, seen) = registry(body.clone());
        let d = tempfile::tempdir().unwrap();
        let dir = d.path().to_path_buf();
        // Another download holds the lock.
        let held = crate::imagegen_models::FileLock::acquire(&dir.join(".download.lock")).unwrap();
        let (gate_tx, gate_rx) = std::sync::mpsc::channel::<()>();
        let (log_tx, log_rx) = std::sync::mpsc::channel::<String>();
        let p = pin("Fake-Embed-GGUF", port, &body, Some(sha(&body)));
        let dir2 = dir.clone();
        let t0 = std::time::Instant::now();
        let h = spawn_background(move || {
            // The planner blocks until the test lets it go.
            let gate = Mutex::new(Some(gate_rx));
            launch_loop(
                &|| {
                    if let Some(rx) = gate.lock().unwrap().take() {
                        rx.recv().unwrap();
                    }
                    Ok((
                        bud(4096),
                        vec![cand("Fake-Embed-GGUF", "open:apache-2.0", 100)],
                    ))
                },
                &|budget, cands| {
                    let lem = no_lemonade();
                    let probe = Fixed(AC_UNMETERED);
                    run(
                        cands,
                        &Ctx {
                            budget_mib: budget.fit_mib,
                            room_mib: budget.room_mib,
                            power: &probe,
                            pins: std::slice::from_ref(&p),
                            dir: &dir2,
                            fetch: &HttpRange,
                            lemonade: &lem,
                            hf_hub: Some(&dir2.join("hub")),
                            fallback_hub: &dir2.join("hub"),
                            unverified: &dir2.join("unverified"),
                        },
                    )
                },
                &|t| log_tx.send(t.to_string()).unwrap(),
                &|_| panic!("no wait expected"),
                Some(1),
            )
        })
        .expect("spawned");
        // The spawn returned at once although the planner has not run.
        assert!(t0.elapsed() < Duration::from_secs(2));
        assert_eq!(h.thread().name(), Some("experts-download"));
        gate_tx.send(()).unwrap();
        std::thread::sleep(Duration::from_millis(300));
        assert!(
            seen.lock().unwrap().is_empty(),
            "fetched while the lock was held"
        );
        assert!(log_rx.try_recv().is_err());
        drop(held);
        h.join().unwrap();
        let log: Vec<String> = log_rx.try_iter().collect();
        assert_eq!(log.last().unwrap(), "download:done:Fake-Embed-GGUF");
        assert_eq!(fs::read(snap(&dir, "Fake-Embed-GGUF")).unwrap(), body);
    }

    // ------------------------------- slice 2b: pull through Lemonade, verify

    /// A fake host Lemonade on `localhost`: `/api/v1/pull` writes `content`
    /// into the HF layout the way huggingface_hub does (blob named by the
    /// content's sha, snapshot symlink) and answers 200; `/api/v1/system-info`
    /// reports `hub` as `model_storage.path`; anything else answers 200.
    /// Records `METHOD path` per request.
    fn fake_lemonade(
        hub: PathBuf,
        model: &str,
        content: Vec<u8>,
    ) -> (LemonadePull, Arc<Mutex<Vec<String>>>) {
        let l = TcpListener::bind("localhost:0").expect("bind localhost");
        let port = l.local_addr().unwrap().port();
        let seen = Arc::new(Mutex::new(Vec::new()));
        let seen2 = seen.clone();
        let model = model.to_string();
        std::thread::spawn(move || {
            for s in l.incoming().flatten() {
                let mut s = s;
                let mut head = Vec::new();
                let mut b = [0u8; 1];
                while !head.ends_with(b"\r\n\r\n") && s.read(&mut b).unwrap_or(0) == 1 {
                    head.push(b[0]);
                }
                let head = String::from_utf8_lossy(&head).to_string();
                let len: usize = head
                    .lines()
                    .find_map(|l| {
                        l.to_ascii_lowercase()
                            .strip_prefix("content-length:")
                            .map(|v| v.trim().parse().unwrap_or(0))
                    })
                    .unwrap_or(0);
                let mut body = vec![0u8; len];
                let _ = s.read_exact(&mut body);
                let line: Vec<&str> = head.lines().next().unwrap_or("").split(' ').collect();
                let path = line.get(1).copied().unwrap_or("");
                seen2.lock().unwrap().push(format!("{} {path}", line[0]));
                if path == "/api/v1/pull" {
                    let rd = repo_dir(&hub, &format!("fake/{model}"));
                    let h = sha(&content);
                    fs::create_dir_all(rd.join("blobs")).unwrap();
                    fs::create_dir_all(rd.join("snapshots").join(REV)).unwrap();
                    fs::write(rd.join("blobs").join(&h), &content).unwrap();
                    let link = rd.join("snapshots").join(REV).join(format!("{model}.gguf"));
                    let _ = fs::remove_file(&link);
                    // A real hub links the snapshot to the blob; off unix the
                    // verifier also accepts a copy (it hashes the file).
                    #[cfg(unix)]
                    std::os::unix::fs::symlink(Path::new("../../blobs").join(&h), &link).unwrap();
                    #[cfg(not(unix))]
                    fs::write(&link, &content).unwrap();
                }
                if path == "/api/v1/system-info" {
                    let b = serde_json::json!({"model_storage": {"path": hub}}).to_string();
                    let _ = write!(
                        s,
                        "HTTP/1.1 200 OK\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{b}",
                        b.len()
                    );
                    continue;
                }
                let _ = write!(
                    s,
                    "HTTP/1.1 200 OK\r\nContent-Length: 20\r\nConnection: close\r\n\r\n{{\"status\":\"success\"}}"
                );
            }
        });
        (
            LemonadePull {
                host: "localhost".into(),
                port,
            },
            seen,
        )
    }

    fn go_with(lem: &LemonadePull, c: &[Candidate], pins: &[Pin], dir: &Path) -> Vec<String> {
        let probe = Fixed(AC_UNMETERED);
        run(
            c,
            &Ctx {
                budget_mib: 4096,
                room_mib: 4096,
                power: &probe,
                pins,
                dir,
                fetch: &HttpRange,
                lemonade: lem,
                hf_hub: Some(&dir.join("hub")),
                fallback_hub: &dir.join("hub"),
                unverified: &dir.join("unverified"),
            },
        )
    }

    /// A pin whose URL nothing serves: a test that reaches it fails.
    fn dead_pin(model: &str, body: &[u8]) -> Pin {
        pin(model, 1, body, Some(sha(body)))
    }

    #[test]
    fn arm13_pull_through_lemonade_then_verify_ok() {
        let body = b"lemonade-pulled-weights".repeat(16);
        let d = tempfile::tempdir().unwrap();
        let (lem, seen) = fake_lemonade(d.path().join("hub"), "Fake-Embed-GGUF", body.clone());
        let out = go_with(
            &lem,
            &[cand("Fake-Embed-GGUF", "open:apache-2.0", 100)],
            &[dead_pin("Fake-Embed-GGUF", &body)],
            d.path(),
        );
        assert_eq!(out.last().unwrap(), "download:done:Fake-Embed-GGUF");
        assert_eq!(*seen.lock().unwrap(), vec!["POST /api/v1/pull"]);
        assert_eq!(fs::read(snap(d.path(), "Fake-Embed-GGUF")).unwrap(), body);
    }

    #[test]
    fn arm14_pull_then_sha_mismatch_is_reported_marked_and_never_deleted() {
        let body = b"the-pinned-weights".to_vec();
        let d = tempfile::tempdir().unwrap();
        let (lem, seen) = fake_lemonade(
            d.path().join("hub"),
            "Fake-Embed-GGUF",
            b"tampered-weights!!".to_vec(),
        );
        let out = go_with(
            &lem,
            &[cand("Fake-Embed-GGUF", "open:apache-2.0", 100)],
            &[dead_pin("Fake-Embed-GGUF", &body)],
            d.path(),
        );
        assert_eq!(
            out.last().unwrap(),
            "download:unverified:mismatch:Fake-Embed-GGUF"
        );
        // No delete request; nothing unlinked; marked.
        assert_eq!(*seen.lock().unwrap(), vec!["POST /api/v1/pull"]);
        assert!(fs::symlink_metadata(snap(d.path(), "Fake-Embed-GGUF")).is_ok());
        let blobs = rdir(d.path(), "Fake-Embed-GGUF").join("blobs");
        assert_eq!(fs::read_dir(&blobs).unwrap().count(), 1, "blob kept");
        assert!(is_unverified(
            &d.path().join("unverified"),
            "Fake-Embed-GGUF"
        ));
    }

    #[test]
    fn arm15_blob_already_present_is_done_without_a_pull() {
        let body = b"already-here".to_vec();
        let d = tempfile::tempdir().unwrap();
        let blobs = rdir(d.path(), "Fake-Embed-GGUF").join("blobs");
        fs::create_dir_all(&blobs).unwrap();
        fs::write(blobs.join(sha(&body)), &body).unwrap();
        let (lem, seen) = fake_lemonade(d.path().join("hub"), "Fake-Embed-GGUF", body.clone());
        let out = go_with(
            &lem,
            &[cand("Fake-Embed-GGUF", "open:apache-2.0", 100)],
            &[dead_pin("Fake-Embed-GGUF", &body)],
            d.path(),
        );
        assert_eq!(out.last().unwrap(), "download:done:Fake-Embed-GGUF");
        assert!(seen.lock().unwrap().is_empty(), "Lemonade was asked");
    }

    #[test]
    fn arm16_fallback_writes_the_hf_layout_lemonade_reads() {
        let body = b"fallback-weights".repeat(40);
        let (port, seen) = registry(body.clone());
        let d = tempfile::tempdir().unwrap();
        let p = pin("Fake-Embed-GGUF", port, &body, Some(sha(&body)));
        // no_lemonade(): Lemonade does not answer.
        let out = go(
            &[cand("Fake-Embed-GGUF", "open:apache-2.0", 100)],
            std::slice::from_ref(&p),
            AC_UNMETERED,
            d.path(),
        );
        assert_eq!(out.last().unwrap(), "download:done:Fake-Embed-GGUF");
        assert_eq!(seen.lock().unwrap().len(), 1);
        let rd = rdir(d.path(), "Fake-Embed-GGUF");
        assert_eq!(
            fs::read_to_string(rd.join("refs").join("main")).unwrap(),
            REV
        );
        let link = snap(d.path(), "Fake-Embed-GGUF");
        assert!(
            fs::symlink_metadata(&link)
                .unwrap()
                .file_type()
                .is_symlink()
        );
        assert_eq!(
            fs::canonicalize(&link).unwrap(),
            fs::canonicalize(rd.join("blobs").join(sha(&body))).unwrap()
        );
        // The "Lemonade-visible" check: the snapshot resolves to the pinned blob.
        assert!(verify_hf(&d.path().join("hub"), &p, &sha(&body)));
    }

    #[test]
    fn arm17_hf_hub_resolution_order() {
        let d = tempfile::tempdir().unwrap();
        let store = d.path().join("store");
        fs::create_dir_all(&store).unwrap();
        let st = store.to_string_lossy().to_string();
        let env = |pairs: Vec<(&'static str, String)>| {
            move |k: &str| pairs.iter().find(|(n, _)| *n == k).map(|(_, v)| v.clone())
        };
        let none = |_: &Path| None;
        let all = env(vec![
            ("TILLANDSIAS_LEMONADE_STORE", st.clone()),
            ("HF_HUB_CACHE", "/c".into()),
            ("HF_HOME", "/h".into()),
            ("HOME", "/home/u".into()),
        ]);
        assert_eq!(
            resolve_hf_hub(&all, &none),
            Some(store.join("hf").join("hub"))
        );
        // The store from the config file when the env is unset.
        let cfg = env(vec![("HOME", "/home/u".into())]);
        let st2 = st.clone();
        let read = move |p: &Path| {
            (p == Path::new("/home/u/.config/tillandsias/lemonade-store"))
                .then(|| format!("{st2}\n"))
        };
        assert_eq!(
            resolve_hf_hub(&cfg, &read),
            Some(store.join("hf").join("hub"))
        );
        let e = env(vec![
            ("HF_HUB_CACHE", "/c".into()),
            ("HF_HOME", "/h".into()),
        ]);
        assert_eq!(resolve_hf_hub(&e, &none), Some(PathBuf::from("/c")));
        let e = env(vec![("HF_HOME", "/h".into()), ("HOME", "/home/u".into())]);
        assert_eq!(resolve_hf_hub(&e, &none), Some(PathBuf::from("/h/hub")));
        let e = env(vec![("HOME", "/home/u".into())]);
        assert_eq!(
            resolve_hf_hub(&e, &none),
            Some(PathBuf::from("/home/u/.cache/huggingface/hub"))
        );
        // A store that is not a directory is ignored.
        let e = env(vec![
            ("TILLANDSIAS_LEMONADE_STORE", "/nonexistent-store".into()),
            ("HOME", "/home/u".into()),
        ]);
        assert_eq!(
            resolve_hf_hub(&e, &none),
            Some(PathBuf::from("/home/u/.cache/huggingface/hub"))
        );
    }

    // ------------------------------- slice 2c: whose cache, unverified

    #[test]
    fn arm18_unreadable_or_unconfirmed_cache_is_unverified_never_mismatch_never_deleted() {
        let body = b"pinned-but-unreadable".to_vec();
        let d = tempfile::tempdir().unwrap();
        // Lemonade (say, a root lemond) pulls into a cache we are not reading.
        let root_hub = d.path().join("root-hub");
        let (lem, seen) = fake_lemonade(root_hub.clone(), "Fake-Embed-GGUF", body.clone());
        let probe = Fixed(AC_UNMETERED);
        let pins = [dead_pin("Fake-Embed-GGUF", &body)];
        let unv = d.path().join("unverified");
        let user_hub = d.path().join("user-hub");
        for confirmed in [Some(user_hub.as_path()), None] {
            let out = run(
                &[cand("Fake-Embed-GGUF", "open:apache-2.0", 100)],
                &Ctx {
                    budget_mib: 4096,
                    room_mib: 4096,
                    power: &probe,
                    pins: &pins,
                    dir: d.path(),
                    fetch: &HttpRange,
                    lemonade: &lem,
                    hf_hub: confirmed,
                    fallback_hub: &user_hub,
                    unverified: &unv,
                },
            );
            assert_eq!(
                out.last().unwrap(),
                "download:unverified:cache-unreadable:Fake-Embed-GGUF"
            );
            assert!(!out.iter().any(|t| t.contains("sha-mismatch")));
        }
        // Never a delete; Lemonade's copy is untouched.
        assert!(
            seen.lock()
                .unwrap()
                .iter()
                .all(|r| r == "POST /api/v1/pull")
        );
        let rb = repo_dir(&root_hub, "fake/Fake-Embed-GGUF")
            .join("blobs")
            .join(sha(&body));
        assert_eq!(fs::read(rb).unwrap(), body);
        // Marked, so the role preload never loads it.
        assert!(is_unverified(&unv, "Fake-Embed-GGUF"));
        let mut models = vec!["Fake-Embed-GGUF".to_string(), "Other".to_string()];
        let mut chat = vec![];
        let mut pin_list = vec!["Fake-Embed-GGUF".to_string()];
        drop_unverified([&mut models, &mut chat, &mut pin_list], &unv);
        assert_eq!(models, vec!["Other".to_string()]);
        assert!(pin_list.is_empty());
    }

    #[test]
    fn arm19_lemonade_reported_cache_wins_and_the_user_chain_needs_the_same_uid() {
        let r = PathBuf::from("/var/root/.cache/huggingface/hub");
        let u = PathBuf::from("/home/u/.cache/huggingface/hub");
        // Reported by Lemonade beats the env chain, whoever runs it.
        assert_eq!(
            lemonade_hub(Some(r.clone()), Some(0), Some(1000), Some(u.clone())),
            Some(r.clone())
        );
        // Nothing reported: the user chain only when the listener is this uid.
        assert_eq!(
            lemonade_hub(None, Some(1000), Some(1000), Some(u.clone())),
            Some(u.clone())
        );
        assert_eq!(
            lemonade_hub(None, Some(0), Some(1000), Some(u.clone())),
            None
        );
        assert_eq!(lemonade_hub(None, None, Some(1000), Some(u)), None);
        assert_eq!(
            parse_model_storage_path(
                r#"{"model_storage":{"path":"/var/root/.cache/huggingface/hub","used_bytes":1}}"#
            ),
            Some(r)
        );
        assert_eq!(
            parse_model_storage_path(r#"{"model_storage":{"path":""}}"#),
            None
        );
        assert_eq!(parse_model_storage_path("{}"), None);
        let tcp = "  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode\n   0: 00000000:3401 00000000:0000 0A 00000000:00000000 00:00000000 00000000  1000        0 1 1\n   1: 0100007F:3401 0100007F:9999 01 00000000:00000000 00:00000000 00000000     0        0 2 1\n";
        assert_eq!(parse_listen_uid(tcp, 13313), Some(1000));
        assert_eq!(parse_listen_uid(tcp, 13305), None);
    }

    // ------------------------------- read-only cache, dry run, never delete

    /// Every path under `root` with its size and mtime: equal before and
    /// after means nothing was created, removed or written.
    fn tree(root: &Path) -> Vec<(PathBuf, u64, Option<std::time::SystemTime>)> {
        let mut v = Vec::new();
        let mut stack = vec![root.to_path_buf()];
        while let Some(p) = stack.pop() {
            let Ok(md) = fs::symlink_metadata(&p) else {
                continue;
            };
            v.push((p.clone(), md.len(), md.modified().ok()));
            if md.is_dir()
                && let Ok(rd) = fs::read_dir(&p)
            {
                stack.extend(rd.flatten().map(|e| e.path()));
            }
        }
        v.sort();
        v
    }

    /// A cache holding `content` as the snapshot of `model` (blob named by
    /// its own sha, as huggingface_hub writes it).
    fn seed(hub: &Path, model: &str, content: &[u8]) {
        let rd = repo_dir(hub, &format!("fake/{model}"));
        let h = sha(content);
        fs::create_dir_all(rd.join("blobs")).unwrap();
        fs::create_dir_all(rd.join("snapshots").join(REV)).unwrap();
        fs::write(rd.join("blobs").join(&h), content).unwrap();
        let link = rd.join("snapshots").join(REV).join(format!("{model}.gguf"));
        #[cfg(unix)]
        std::os::unix::fs::symlink(Path::new("../../blobs").join(&h), &link).unwrap();
        #[cfg(not(unix))]
        fs::write(&link, content).unwrap();
    }

    /// Make every directory under `root` read-only (unix; the darwin
    /// root:wheel drwxr-xr-x case). Returns a guard that restores it.
    fn read_only(root: &Path) -> impl Drop + use<> {
        struct Restore(Vec<PathBuf>);
        impl Drop for Restore {
            fn drop(&mut self) {
                for p in &self.0 {
                    #[cfg(unix)]
                    {
                        use std::os::unix::fs::PermissionsExt;
                        let _ = fs::set_permissions(p, fs::Permissions::from_mode(0o755));
                    }
                    #[cfg(not(unix))]
                    let _ = p;
                }
            }
        }
        let dirs: Vec<PathBuf> = tree(root)
            .into_iter()
            .map(|(p, _, _)| p)
            .filter(|p| fs::symlink_metadata(p).map(|m| m.is_dir()).unwrap_or(false))
            .collect();
        #[cfg(unix)]
        for p in &dirs {
            use std::os::unix::fs::PermissionsExt;
            fs::set_permissions(p, fs::Permissions::from_mode(0o555)).unwrap();
        }
        Restore(dirs)
    }

    fn ctx_ro<'a>(
        lem: &'a LemonadePull,
        probe: &'a Fixed,
        pins: &'a [Pin],
        d: &'a Path,
        hub: &'a Path,
        unv: &'a Path,
    ) -> Ctx<'a> {
        Ctx {
            budget_mib: 4096,
            room_mib: 4096,
            power: probe,
            pins,
            dir: d,
            fetch: &HttpRange,
            lemonade: lem,
            hf_hub: Some(hub),
            fallback_hub: hub,
            unverified: unv,
        }
    }

    #[test]
    fn arm20_read_only_cache_with_the_pinned_blob_is_done_and_nothing_written() {
        let body = b"root-owned-weights".to_vec();
        let d = tempfile::tempdir().unwrap();
        let hub = d.path().join("ro").join("hub");
        seed(&hub, "Fake-Embed-GGUF", &body);
        let (lem, seen) =
            fake_lemonade(d.path().join("elsewhere"), "Fake-Embed-GGUF", body.clone());
        let _g = read_only(&d.path().join("ro"));
        if cfg!(unix) {
            assert!(!dir_writable(&hub), "the fixture is read-only");
        }
        let before = tree(&hub);
        let probe = Fixed(AC_UNMETERED);
        let pins = [dead_pin("Fake-Embed-GGUF", &body)];
        let unv = d.path().join("unverified");
        let work = d.path().join("work");
        let out = run(
            &[cand("Fake-Embed-GGUF", "open:apache-2.0", 100)],
            &ctx_ro(&lem, &probe, &pins, &work, &hub, &unv),
        );
        assert_eq!(out.last().unwrap(), "download:done:Fake-Embed-GGUF");
        assert!(seen.lock().unwrap().is_empty(), "Lemonade was asked");
        assert_eq!(tree(&hub), before, "the cache changed");
    }

    #[test]
    fn arm21_read_only_cache_with_a_mismatched_blob_is_marked_never_deleted() {
        let body = b"the-pinned-weights".to_vec();
        let d = tempfile::tempdir().unwrap();
        let hub = d.path().join("ro").join("hub");
        seed(&hub, "Fake-Embed-GGUF", b"tampered-weights!!");
        // Lemonade's pull lands elsewhere; the confirmed cache still mismatches.
        let (lem, seen) =
            fake_lemonade(d.path().join("elsewhere"), "Fake-Embed-GGUF", body.clone());
        let _g = read_only(&d.path().join("ro"));
        let before = tree(&hub);
        let probe = Fixed(AC_UNMETERED);
        let pins = [dead_pin("Fake-Embed-GGUF", &body)];
        let unv = d.path().join("unverified");
        let work = d.path().join("work");
        let out = run(
            &[cand("Fake-Embed-GGUF", "open:apache-2.0", 100)],
            &ctx_ro(&lem, &probe, &pins, &work, &hub, &unv),
        );
        assert_eq!(
            out.last().unwrap(),
            "download:unverified:mismatch:Fake-Embed-GGUF"
        );
        assert_eq!(*seen.lock().unwrap(), vec!["POST /api/v1/pull"]);
        assert_eq!(tree(&hub), before, "something was unlinked or written");
        assert!(is_unverified(&unv, "Fake-Embed-GGUF"));
    }

    fn dry_fixture(d: &Path) -> (PathBuf, Vec<Pin>, Vec<Candidate>) {
        let hub = d.join("ro").join("hub");
        let ok = b"verified-weights".to_vec();
        let pinned_bad = b"the-pinned-weights".to_vec();
        let absent = b"not-yet-here".to_vec();
        seed(&hub, "Fake-Ok", &ok);
        seed(&hub, "Fake-Bad", b"tampered-weights!!");
        let pins = vec![
            dead_pin("Fake-Ok", &ok),
            dead_pin("Fake-Bad", &pinned_bad),
            dead_pin("Fake-New", &absent),
        ];
        let cands = vec![
            cand("Fake-Ok", "open:apache-2.0", 100),
            cand("Fake-Bad", "open:apache-2.0", 100),
            cand("Fake-New", "open:apache-2.0", 100),
            cand("Fake-Gated", "gated:llama", 100),
        ];
        (hub, pins, cands)
    }

    #[test]
    fn arm22_dry_run_reports_would_be_tokens_and_asks_only_system_info() {
        let d = tempfile::tempdir().unwrap();
        let (hub, pins, cands) = dry_fixture(d.path());
        let (lem, seen) = fake_lemonade(hub.clone(), "Fake-New", b"x".to_vec());
        let _g = read_only(&d.path().join("ro"));
        let before = tree(d.path());
        let out = dry_with(
            &lem,
            (None, None),
            None,
            &d.path().join("work"),
            bud(4096),
            &Fixed(AC_UNMETERED),
            &pins,
            &cands,
        );
        let ro = if cfg!(unix) { "read-only" } else { "writable" };
        assert_eq!(
            out,
            vec![
                format!("dry:cache:{}:lemonade:readable:{ro}", hub.display()),
                "dry:download:done:Fake-Ok".to_string(),
                "dry:download:unverified:mismatch:Fake-Bad".to_string(),
                format!(
                    "dry:download:would-start:Fake-New:{}",
                    b"not-yet-here".len()
                ),
                "dry:download:refused:gated:Fake-Gated".to_string(),
            ]
        );
        assert!(out.iter().all(|t| t.starts_with("dry:")));
        // The only network call: system-info. No pull, no fetch, no delete.
        assert_eq!(*seen.lock().unwrap(), vec!["GET /api/v1/system-info"]);
        // No filesystem write anywhere: no lock, no marker, no cache change.
        assert_eq!(tree(d.path()), before, "a dry run wrote");
    }

    #[test]
    fn arm23_dry_run_waits_and_reports_an_unreadable_cache_without_writing() {
        let d = tempfile::tempdir().unwrap();
        let (hub, pins, cands) = dry_fixture(d.path());
        let (lem, seen) = fake_lemonade(hub.clone(), "Fake-New", b"x".to_vec());
        let before = tree(d.path());
        let battery = Fixed(PowerState {
            on_battery: Some(true),
            metered: None,
        });
        let out = dry_with(
            &lem,
            (None, None),
            None,
            &d.path().join("work"),
            bud(4096),
            &battery,
            &pins,
            &cands[..1],
        );
        assert_eq!(out[1], "dry:metered:unknown");
        assert_eq!(out[2], "dry:download:waiting:on-battery:Fake-Ok");
        // An unreadable repo dir is never judged a mismatch.
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let rd = repo_dir(&hub, "fake/Fake-Bad");
            fs::set_permissions(&rd, fs::Permissions::from_mode(0o000)).unwrap();
            let out = run_dry(
                &cands[1..2],
                &DryCtx {
                    budget_mib: 4096,
                    room_mib: 4096,
                    power: &Fixed(AC_UNMETERED),
                    pins: &pins,
                    hub: &hub,
                    source: "env",
                },
            );
            fs::set_permissions(&rd, fs::Permissions::from_mode(0o755)).unwrap();
            assert_eq!(
                out.last().unwrap(),
                "dry:download:unverified:cache-unreadable:Fake-Bad"
            );
            assert!(out[0].ends_with(":env:readable:writable"), "{}", out[0]);
        }
        assert_eq!(*seen.lock().unwrap(), vec!["GET /api/v1/system-info"]);
        assert_eq!(tree(d.path()), before, "a dry run wrote");
    }

    #[test]
    fn arm24_nothing_ever_deletes_from_the_cache() {
        // Structural: the production code has no delete call to Lemonade and
        // unlinks nothing but the unverified marker (its own) on success.
        let src = include_str!("experts_download.rs");
        let prod = &src[..src.find("#[cfg(test)]\nmod tests").unwrap()];
        assert!(!prod.contains(&["/api/v1/", "delete"].concat()));
        assert!(!prod.contains(&["remove_", "dir"].concat()));
        let unlinks: Vec<&str> = prod
            .lines()
            .filter(|l| l.contains(&["remove_", "file("].concat()))
            .map(str::trim)
            .collect();
        assert_eq!(
            unlinks,
            vec![
                "let _ = fs::remove_file(&part);",
                "let _ = fs::remove_file(marker(ctx.unverified, &pin.model));",
            ],
            "only this run's own .part and our own marker may be removed"
        );
        // And behaviourally: every Lemonade-facing flow in one sequence
        // (verified, mismatched, unreadable, dry) never sends a delete.
        let d = tempfile::tempdir().unwrap();
        let body = b"the-pinned-weights".to_vec();
        let (lem, seen) = fake_lemonade(
            d.path().join("hub"),
            "Fake-Embed-GGUF",
            b"tampered".to_vec(),
        );
        let c = [cand("Fake-Embed-GGUF", "open:apache-2.0", 100)];
        let p = [dead_pin("Fake-Embed-GGUF", &body)];
        go_with(&lem, &c, &p, d.path());
        let probe = Fixed(AC_UNMETERED);
        let unv = d.path().join("u");
        run(
            &c,
            &Ctx {
                budget_mib: 4096,
                room_mib: 4096,
                power: &probe,
                pins: &p,
                dir: d.path(),
                fetch: &HttpRange,
                lemonade: &lem,
                hf_hub: None,
                fallback_hub: d.path(),
                unverified: &unv,
            },
        );
        dry_with(
            &lem,
            (None, None),
            None,
            d.path(),
            bud(4096),
            &probe,
            &p,
            &c,
        );
        let seen = seen.lock().unwrap();
        assert!(!seen.is_empty());
        assert!(seen.iter().all(|r| !r.contains("delete")), "{seen:?}");
    }

    // ------------------------------- never fetch what cannot be admitted

    /// macbookair, darwin: 6522 MiB available, main (3893) and embedder
    /// (934) admitted, room 57 MiB; the plan still lists the explainers.
    const DARWIN: Budgets = Budgets {
        fit_mib: 6522,
        room_mib: 57,
    };

    fn explainers() -> Vec<Candidate> {
        vec![
            cand("Qwen3.5-2B", "open:apache-2.0", 1278),
            cand("Qwen3.5-0.8B", "open:apache-2.0", 734),
        ]
    }

    fn need(c: &Candidate) -> u64 {
        c.resident_mib(c.ctx_min, 1)
    }

    #[test]
    fn arm25_darwin_explainers_are_not_admissible_and_never_fetched() {
        let body = b"explainer-weights".to_vec();
        let (port, reg) = registry(body.clone());
        let d = tempfile::tempdir().unwrap();
        let (lem, seen) = fake_lemonade(d.path().join("hub"), "Qwen3.5-2B", body.clone());
        let cs = explainers();
        let pins = [
            pin("Qwen3.5-2B", port, &body, Some(sha(&body))),
            pin("Qwen3.5-0.8B", port, &body, Some(sha(&body))),
        ];
        let probe = Fixed(AC_UNMETERED);
        let out = run(
            &cs,
            &Ctx {
                budget_mib: DARWIN.fit_mib,
                room_mib: DARWIN.room_mib,
                power: &probe,
                pins: &pins,
                dir: d.path(),
                fetch: &HttpRange,
                lemonade: &lem,
                hf_hub: Some(&d.path().join("hub")),
                fallback_hub: &d.path().join("hub"),
                unverified: &d.path().join("unverified"),
            },
        );
        let want: Vec<String> = cs
            .iter()
            .map(|c| format!("download:skipped:not-admissible:{}:{}/57", c.id, need(c)))
            .collect();
        assert!(cs.iter().all(|c| need(c) > 57 && need(c) <= 6522));
        assert_eq!(out, want);
        let dry = dry_with(
            &lem,
            (None, None),
            None,
            d.path(),
            DARWIN,
            &probe,
            &pins,
            &cs,
        );
        assert_eq!(
            dry[1..],
            want.iter().map(|t| format!("dry:{t}")).collect::<Vec<_>>()[..]
        );
        // Neither Lemonade (beyond the dry run's system-info) nor the registry.
        assert_eq!(*seen.lock().unwrap(), vec!["GET /api/v1/system-info"]);
        assert!(reg.lock().unwrap().is_empty(), "the registry was asked");
    }

    #[test]
    fn arm26_with_room_the_same_explainer_would_start() {
        let d = tempfile::tempdir().unwrap();
        let (lem, _) = fake_lemonade(d.path().join("hub"), "Qwen3.5-2B", b"x".to_vec());
        let cs = &explainers()[..1];
        let body = b"explainer-weights".to_vec();
        let pins = [dead_pin("Qwen3.5-2B", &body)];
        let roomy = Budgets {
            fit_mib: 6522,
            room_mib: 6522 - 3893 - 934,
        };
        let out = dry_with(
            &lem,
            (None, None),
            None,
            d.path(),
            roomy,
            &Fixed(AC_UNMETERED),
            &pins,
            cs,
        );
        assert_eq!(
            out.last().unwrap(),
            &format!("dry:download:would-start:Qwen3.5-2B:{}", body.len())
        );
    }

    #[test]
    fn arm27_a_role_already_present_is_done_not_skipped() {
        let body = b"explainer-already-here".to_vec();
        let d = tempfile::tempdir().unwrap();
        seed(&d.path().join("hub"), "Qwen3.5-2B", &body);
        let (lem, seen) = fake_lemonade(d.path().join("hub"), "Qwen3.5-2B", body.clone());
        let cs = &explainers()[..1];
        let pins = [dead_pin("Qwen3.5-2B", &body)];
        let probe = Fixed(AC_UNMETERED);
        let out = run(
            cs,
            &Ctx {
                budget_mib: DARWIN.fit_mib,
                room_mib: DARWIN.room_mib,
                power: &probe,
                pins: &pins,
                dir: d.path(),
                fetch: &HttpRange,
                lemonade: &lem,
                hf_hub: Some(&d.path().join("hub")),
                fallback_hub: &d.path().join("hub"),
                unverified: &d.path().join("unverified"),
            },
        );
        assert_eq!(out.last().unwrap(), "download:done:Qwen3.5-2B");
        assert!(!out.iter().any(|t| t.contains("not-admissible")));
        assert!(seen.lock().unwrap().is_empty());
        let dry = dry_with(
            &lem,
            (None, None),
            None,
            d.path(),
            DARWIN,
            &probe,
            &pins,
            cs,
        );
        assert_eq!(dry.last().unwrap(), "dry:download:done:Qwen3.5-2B");
    }
}
