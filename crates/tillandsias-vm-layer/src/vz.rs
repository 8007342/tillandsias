//! macOS Virtualization.framework backend for the VM runtime.
//!
//! Uses `objc2-virtualization` to construct a `VZVirtualMachineConfiguration`
//! with virtio-fs (for `~/src/` passthrough), virtio-vsock (for the control
//! wire), and a virtio-console for early-boot diagnostics. Boots a Fedora
//! guest from a raw disk image.
//!
//! macOS is the only target where the real VZ shell-out body will land
//! (Phase 5). On other targets this module compiles with a link stub that
//! returns "VzRuntime is macOS-only" so callers still link cleanly.
//!
//! **Phase 5 status**: `provision` now sketches the real first-run flow on
//! macOS — cache discovery, idempotency check, config-builder placeholder.
//! The ext4 conversion step is explicitly stubbed with `unimplemented!`
//! and tracked in `cheatsheets/runtime/vz-framework-provisioning.md` (see
//! "Converting Fedora 44 to a VZ-bootable image"). The actual
//! `VZVirtualMachine` boot lives behind another `unimplemented!` pending
//! a macOS host to validate the bindings.
//!
//! @trace spec:vm-idiomatic-layer, spec:macos-native-tray, spec:vm-provisioning-lifecycle

#![allow(dead_code)]

#[cfg(target_os = "macos")]
use std::io;
#[cfg(target_os = "macos")]
use std::path::Path;
use std::path::PathBuf;
use std::process::ExitStatus;
use std::time::Duration;

use crate::{ProvisionManifest, VmError, VmRuntime};

#[cfg(target_os = "macos")]
const GUEST_TRANSPORT_CONNECT_TIMEOUT: Duration = Duration::from_secs(30);

/// Virtualization.framework-backed VM runtime.
///
/// Holds enough configuration to drive provision/start/stop. Real VZ object
/// state (the `VZVirtualMachine` handle) is owned by an internal cell that
/// is only constructed on `start` so we don't keep ObjC retain/release
/// traffic alive across long idle periods.
pub struct VzRuntime {
    /// Stable vsock CID assigned to the guest. Set at config time and
    /// pinned for the lifetime of the guest (per spec invariant
    /// `vz-cid-allocated-at-config`).
    pub guest_cid: u32,
    /// On-disk root for VM artifacts (`~/Library/Application Support/tillandsias/vm/`).
    pub image_root: PathBuf,
    /// VM handle storage (macOS-only). `Some` between `start()` and `stop()`.
    /// Wrapped in a Mutex so multiple `&self` callers (start/stop/wait_ready)
    /// can coordinate on the same VZVirtualMachine.
    #[cfg(target_os = "macos")]
    vm: std::sync::Mutex<Option<vm_handle::VmHandle>>,
    /// Order 830-xsk2. Host-side vsock listener, registered at start when
    /// TILLANDSIAS_HOST_VSOCK_PORT names a port. Held here so the registration
    /// lives exactly as long as the VM: dropping it deregisters the port.
    #[cfg(target_os = "macos")]
    host_listener: std::sync::Mutex<Option<vm_handle::HostListenerHandle>>,
    /// When true, `start()` routes the guest serial console (early-boot getty +
    /// kernel) to `console.log` instead of the host process stderr. Headless CLI
    /// modes (`--exec-guest`, `--github-login`) set this so the getty's terminal
    /// probe escapes don't spill onto the user's terminal; the tray leaves it
    /// false (serial on stderr for live diagnostics).
    serial_to_log: std::sync::atomic::AtomicBool,
    /// 2450-gkop: console.log's length when `start()` opened it for this
    /// boot, so a dead-guest verdict reads only what THIS boot wrote (the log
    /// is appended across boots). `u64::MAX` before any start.
    console_boot_offset: std::sync::atomic::AtomicU64,
    /// 1642-cc54: this boot's clean-power-off token, minted by `start()` and
    /// handed to the guest through cidata. `stop()` honours the guest's
    /// clean-off line only when it carries this token.
    shutdown_token: std::sync::Mutex<Option<String>>,
    /// 1918-vzsr: when set, the next `start()` restores this saved machine
    /// state instead of cold-booting. Taken (cleared) by that start.
    restore_from: std::sync::Mutex<Option<PathBuf>>,
    /// 1918-vzsr: the identity this runtime's last boot pinned, reused by a
    /// restore so the configuration matches the saved one.
    #[cfg(target_os = "macos")]
    identity: std::sync::Mutex<Option<boot::MachineIdentity>>,
    /// 2066-d7g7: true once THIS runtime's `start()` has taken over the
    /// per-launch boot artifacts (cidata.iso, vm-swap.img). Only the owner
    /// removes them; a bystander runtime on the same root leaves them alone.
    #[cfg(target_os = "macos")]
    owns_boot_artifacts: std::sync::atomic::AtomicBool,
}

#[cfg(target_os = "macos")]
impl Drop for VzRuntime {
    fn drop(&mut self) {
        // 2066-d7g7: a runtime that never started this VM owns none of its files.
        if !self
            .owns_boot_artifacts
            .load(std::sync::atomic::Ordering::SeqCst)
        {
            return;
        }
        let cidata_path = self.image_root.join("cidata.iso");
        if cidata_path.exists() {
            let _ = std::fs::remove_file(&cidata_path);
        }
        // 1377-hcnv: the swap image is per-launch; it never outlives the VM.
        boot::remove_swap_image(&self.image_root.join(boot::SWAP_IMAGE_FILE));
    }
}

/// Send+Sync wrapper around `Retained<VZVirtualMachine>` so `VzRuntime` can
/// satisfy `Send + Sync` (required by the `VmRuntime` trait).
///
/// SAFETY: `Virtualization.framework` documents that a single
/// `VZVirtualMachine` must be operated on a single dispatch queue. `VzRuntime`
/// serialises all VZ method calls through `self.vm` (Mutex), and every
/// invocation must run on a thread that is currently pumping
/// `CFRunLoopRunInMode(kCFRunLoopDefaultMode, ...)` — typically the main
/// thread of the tray binary or the dispatch queue created by
/// `VZVirtualMachine`'s own infrastructure. The `unsafe impl` reflects that
/// VZRuntime's API surface (not the bindings) enforces single-queue access.
#[cfg(target_os = "macos")]
mod vm_handle {
    use objc2::rc::Retained;
    use objc2_foundation::NSError;
    use objc2_virtualization::VZVirtualMachine;

    pub(crate) struct VmHandle(pub Retained<VZVirtualMachine>);

    impl VmHandle {
        pub(crate) fn start_and_report(self, tx: std::sync::mpsc::Sender<Result<(), String>>) {
            let handler = block2::RcBlock::new(move |err: *mut NSError| {
                let result = if err.is_null() {
                    Ok(())
                } else {
                    Err(unsafe { (*err).localizedDescription() }.to_string())
                };
                let _ = tx.send(result);
            });
            unsafe { self.0.startWithCompletionHandler(&handler) };
        }

        /// Bind a host-side vsock listener on this VM (order 830-xsk2).
        ///
        /// A METHOD ON THE HANDLE, not a closure borrowing `self.0`, for the
        /// same reason `start_and_report` is: under edition 2021 a `move`
        /// closure that mentions `handle.0` captures the FIELD — a
        /// `Retained<VZVirtualMachine>`, which is not `Send` — rather than the
        /// wrapper whose `unsafe impl Send` makes the dispatch legal. Taking
        /// `self` by value forces the whole handle across, which is what the
        /// safety argument in this module's docstring actually covers.
        #[cfg(target_os = "macos")]
        pub(crate) fn bind_host_listener(
            self,
            port: u32,
            tx: std::sync::mpsc::Sender<Result<HostListenerHandle, String>>,
        ) {
            let result = crate::transport_macos::HostVsockListener::bind(&self.0, port)
                .map(HostListenerHandle)
                .map_err(|e| e.to_string());
            let _ = tx.send(result);
        }

        /// 1918-vzsr: run one completion-handler state operation (pause,
        /// save, restore, resume) and report its result on `tx`. A method on
        /// the handle for the same Send reason as `start_and_report`.
        pub(crate) fn state_op_and_report(
            self,
            op: StateOp,
            tx: std::sync::mpsc::Sender<Result<(), String>>,
        ) {
            let handler = block2::RcBlock::new(move |err: *mut NSError| {
                let result = if err.is_null() {
                    Ok(())
                } else {
                    Err(unsafe { (*err).localizedDescription() }.to_string())
                };
                let _ = tx.send(result);
            });
            let url = |p: &std::path::Path| {
                let s = objc2_foundation::NSString::from_str(p.to_string_lossy().as_ref());
                unsafe { objc2_foundation::NSURL::fileURLWithPath(&s) }
            };
            match op {
                StateOp::Pause => unsafe { self.0.pauseWithCompletionHandler(&handler) },
                StateOp::Resume => unsafe { self.0.resumeWithCompletionHandler(&handler) },
                StateOp::Save(p) => unsafe {
                    self.0
                        .saveMachineStateToURL_completionHandler(&url(&p), &handler)
                },
                StateOp::Restore(p) => unsafe {
                    self.0
                        .restoreMachineStateFromURL_completionHandler(&url(&p), &handler)
                },
            }
        }
    }

    impl VmHandle {
        /// 1918-vzsr: dispatch `op` on the main queue and pump until it
        /// reports or `limit` passes.
        pub(crate) fn run_state_op(
            self,
            op: StateOp,
            limit: std::time::Duration,
        ) -> Result<(), String> {
            let (tx, rx) = std::sync::mpsc::channel::<Result<(), String>>();
            super::boot::dispatch_to_main_queue(move || self.state_op_and_report(op, tx));
            let deadline = std::time::Instant::now() + limit;
            loop {
                if let Ok(result) = rx.try_recv() {
                    return result;
                }
                if std::time::Instant::now() >= deadline {
                    return Err(format!(
                        "vm state operation timed out after {}s",
                        limit.as_secs()
                    ));
                }
                super::boot::pump_cf_loop_for(std::time::Duration::from_millis(250));
            }
        }
    }

    /// 1918-vzsr: the machine-state operations `state_op_and_report` runs.
    pub(crate) enum StateOp {
        Pause,
        Resume,
        Save(std::path::PathBuf),
        Restore(std::path::PathBuf),
    }

    // SAFETY: see module docstring.
    unsafe impl Send for VmHandle {}
    // SAFETY: see module docstring.
    unsafe impl Sync for VmHandle {}

    /// Order 830-xsk2. Same wrapper, same justification, for the host-side
    /// vsock listener: it holds `Retained<...>` objects that VZ requires be
    /// operated on one queue, and `VzRuntime` serialises every VZ call through
    /// its own mutex. Held for the VM's lifetime so the port stays registered;
    /// dropped with the runtime, which deregisters it.
    #[cfg(target_os = "macos")]
    pub(crate) struct HostListenerHandle(pub crate::transport_macos::HostVsockListener);

    // SAFETY: see module docstring — identical reasoning to VmHandle.
    #[cfg(target_os = "macos")]
    unsafe impl Send for HostListenerHandle {}
    // SAFETY: see module docstring — identical reasoning to VmHandle.
    #[cfg(target_os = "macos")]
    unsafe impl Sync for HostListenerHandle {}
}

/// virtio-fs tag for the provisioning-state share (order 1055-e8ie). The guest
/// mounts it by this name; the host reads the directory directly.
pub const PROVISION_STATE_SHARE_TAG: &str = "provision-state";

/// Where the guest mounts that share.
pub const PROVISION_STATE_GUEST_DIR: &str = "/var/lib/tillandsias/provision";

#[cfg(target_os = "macos")]
/// Who else currently holds the VM's NVRAM open? (order 1253-gina)
///
/// Virtualization.framework reports a start refused because another process
/// still holds the VM's files as `Invalid virtual machine configuration. The
/// boot loader is invalid.` — a sentence describing a MALFORMED EFI CONFIG,
/// which sends the reader at the disk. Measured repeatedly on
/// tlatoanis-macbook-air: the image is healthy and a
/// `com.apple.Virtualization.VirtualMachine` child of a tray that already
/// exited is still holding `nvram.bin` and `rootfs.img`. Killing that one pid
/// makes the identical start succeed with no change to any file.
///
/// THE GAP BETWEEN THOSE READINGS IS THE COST: the obvious response to "the
/// boot loader is invalid" is `--reset-guest`, which DESTROYS the guest disk
/// and the in-VM vault to repair what a stop would have cleared.
///
/// Best-effort by contract — this runs on a path that is ALREADY failing and
/// must never fail or hang it. An empty answer just means the caller reports
/// the framework's message unadorned, exactly as before this order.
fn nvram_holder_pids(nvram: &Path) -> Vec<String> {
    let Ok(out) = std::process::Command::new("/usr/sbin/lsof")
        .arg("-t")
        .arg(nvram)
        .stderr(std::process::Stdio::null())
        .output()
    else {
        return Vec::new();
    };
    String::from_utf8_lossy(&out.stdout)
        .split_whitespace()
        .filter(|p| !p.is_empty())
        .map(str::to_string)
        .collect()
}

#[cfg(target_os = "macos")]
/// Name the cause of a VZ start failure when we can see it (order 1253-gina);
/// return the framework's own text unchanged when we cannot.
fn explain_start_failure(err: &str, nvram: Option<&Path>) -> String {
    let Some(nvram) = nvram else {
        return format!("VM start failed: {err}");
    };
    let holders = nvram_holder_pids(nvram);
    if holders.is_empty() {
        return format!("VM start failed: {err}");
    }
    let who = if holders.len() == 1 {
        format!("pid {}", holders[0])
    } else {
        format!("pids {}", holders.join(", "))
    };
    format!(
        "VM start failed: {err}\n\nBUT THE IMAGE IS PROBABLY FINE. {who} still has {} open \
         — a live VM already running on this image: a \
         Virtualization.framework helper left by an earlier start whose owner went away or \
         never stopped it (order 1253-gina). Virtualization.framework reports a file held by someone else as an invalid \
         boot loader, which describes the disk rather than what happened.\n\nDO NOT --reset-guest \
         for this: it destroys the guest disk and the in-VM vault to fix what a stop clears. Stop \
         the holder instead:\n\n    kill {}\n\nthen start again; if the pid survives, kill -9 it.",
        nvram.display(),
        holders.join(" "),
    )
}

/// ORDER 1420-inak. Stage prefixes on `fetch_fedora_cloud_image` errors, so a
/// caller (the macOS tray's red chip) can name WHICH first-provision stage failed
/// without guessing from free text. Download covers fetch + SHA-256 verify;
/// expand covers the qcow2 -> raw conversion (where a full disk surfaces).
pub const FETCH_STAGE_DOWNLOAD: &str = "download/verify Fedora Cloud image: ";
/// See [`FETCH_STAGE_DOWNLOAD`].
pub const FETCH_STAGE_EXPAND: &str = "expand Fedora Cloud image to rootfs.img: ";
/// See [`FETCH_STAGE_DOWNLOAD`]. The pre-download free-space check (1420-299a).
pub const FETCH_STAGE_SPACE: &str = "check free space for the Fedora Cloud image: ";

/// ORDER 1420-x6rz. Typed first-provision progress: the image fetch reports
/// bytes and percent as `ProgressEvent`s (1420-r2sn's types) instead of
/// folding them into prose ("Downloading … X/Y MB (P%)") that every consumer
/// had to re-parse. `on_phase` keeps only the milestone names.
pub type ProgressSink<'a> = &'a (dyn Fn(tillandsias_control_wire::ProgressEvent) + Send + Sync);
/// Task id of the Fedora Cloud image download (units: bytes).
pub const PROGRESS_TASK_DOWNLOAD: &str = "fedora-image/download";
/// Task id of the qcow2 -> rootfs.img expansion (units: percent steps of 100).
pub const PROGRESS_TASK_EXPAND: &str = "fedora-image/expand";

fn progress_event(
    task: &str,
    label: &str,
    kind: tillandsias_control_wire::ProgressKind,
) -> tillandsias_control_wire::ProgressEvent {
    tillandsias_control_wire::ProgressEvent {
        task: task.to_string(),
        parent: None,
        label: label.to_string(),
        kind,
        ts_unix_ms: std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map(|d| d.as_millis() as u64)
            .unwrap_or(0),
    }
}

/// 1918-vzsr: whether Virtualization.framework would save and restore this
/// VM, asked twice: as configured, and without the virtio-entropy device
/// (the hypothesis: Tart drops that device for VMs it can suspend).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SaveRestoreVerdict {
    pub as_configured: Result<(), String>,
    pub without_entropy: Result<(), String>,
}

impl SaveRestoreVerdict {
    /// The one `--diagnose` line.
    pub fn line(&self) -> String {
        let word = |r: &Result<(), String>| match r {
            Ok(()) => "supported".to_string(),
            Err(e) => format!("unsupported ({e})"),
        };
        format!(
            "save-restore: {}; without virtio-entropy: {}",
            word(&self.as_configured),
            word(&self.without_entropy)
        )
    }
}

/// 1918-vzsr: a saved VM image holds guest memory, and with it an unsealed
/// Vault's keys. A save is refused while Vault runs; the caller stops or
/// seals Vault first.
pub fn save_permitted(vault_running: bool) -> Result<(), &'static str> {
    if vault_running {
        Err(
            "refused:vm-save:vault-running: a saved image would hold the unsealed Vault's keys; stop Vault first",
        )
    } else {
        Ok(())
    }
}

impl VzRuntime {
    /// Construct a runtime handle. Does NOT touch the host yet.
    pub fn new(guest_cid: u32, image_root: PathBuf) -> Self {
        Self {
            guest_cid,
            image_root,
            #[cfg(target_os = "macos")]
            vm: std::sync::Mutex::new(None),
            #[cfg(target_os = "macos")]
            host_listener: std::sync::Mutex::new(None),
            serial_to_log: std::sync::atomic::AtomicBool::new(false),
            console_boot_offset: std::sync::atomic::AtomicU64::new(u64::MAX),
            shutdown_token: std::sync::Mutex::new(None),
            restore_from: std::sync::Mutex::new(None),
            #[cfg(target_os = "macos")]
            identity: std::sync::Mutex::new(None),
            #[cfg(target_os = "macos")]
            owns_boot_artifacts: std::sync::atomic::AtomicBool::new(false),
        }
    }

    /// 1918-vzsr: pause the running VM and write its machine state to
    /// `path`. Refused while the Vault runs ([`save_permitted`]). The VM
    /// stays paused; [`Self::release_saved`] lets it go without a stop.
    #[cfg(target_os = "macos")]
    pub fn save_state_to(&self, path: &Path, vault_running: bool) -> Result<(), String> {
        save_permitted(vault_running).map_err(str::to_string)?;
        let vm = {
            let slot = self
                .vm
                .lock()
                .map_err(|e| format!("vm lock poisoned: {e}"))?;
            slot.as_ref()
                .map(|h| h.0.clone())
                .ok_or_else(|| "save_state_to: VM not running".to_string())?
        };
        vm_handle::VmHandle(vm.clone())
            .run_state_op(vm_handle::StateOp::Pause, Duration::from_secs(30))?;
        vm_handle::VmHandle(vm).run_state_op(
            vm_handle::StateOp::Save(path.to_path_buf()),
            Duration::from_secs(600),
        )
    }

    /// 1918-vzsr: drop a saved (paused) VM without `stop()`, which would
    /// delete the swap image the saved guest has swapped on.
    #[cfg(target_os = "macos")]
    pub fn release_saved(&self) {
        if let Ok(mut l) = self.host_listener.lock() {
            l.take();
        }
        if let Ok(mut slot) = self.vm.lock() {
            slot.take();
        }
    }

    /// 1918-vzsr: make the next `start()` restore `path` instead of booting.
    pub fn restore_next_start_from(&self, path: PathBuf) {
        if let Ok(mut r) = self.restore_from.lock() {
            *r = Some(path);
        }
    }

    /// 1918-vzsr: ask Virtualization.framework whether this VM's device set
    /// supports save and restore. It builds a configuration of the same
    /// device kinds as `start()` (root, identity, CIDATA if present, two
    /// virtio-fs shares, NVRAM) WITHOUT creating anything: no swap image, no
    /// identity disk, temporary shares, and a temporary NVRAM when none
    /// exists. Nothing boots.
    #[cfg(target_os = "macos")]
    pub fn save_restore_verdict(&self) -> SaveRestoreVerdict {
        let tmp = match tempfile::tempdir() {
            Ok(t) => t,
            Err(e) => {
                let err = format!("probe could not make a scratch dir: {e}");
                return SaveRestoreVerdict {
                    as_configured: Err(err.clone()),
                    without_entropy: Err(err),
                };
            }
        };
        let existing = |name: &str| {
            let p = self.image_root.join(name);
            p.exists().then_some(p)
        };
        let share = |sub: &str, tag: &str, read_only: bool| {
            let dir = tmp.path().join(sub);
            let _ = std::fs::create_dir_all(&dir);
            boot::VzShare {
                host_dir: dir,
                tag: tag.to_string(),
                read_only,
            }
        };
        let spec = |entropy: bool| boot::VzBootConfig {
            root_disk: existing("rootfs.img"),
            cidata_iso: existing("cidata.iso"),
            identity_disk: existing(boot::IDENTITY_IMAGE_FILE),
            shares: vec![
                share("rw", "probe-rw", false),
                share("ro", "probe-ro", true),
            ],
            nvram: Some(existing("nvram.bin").unwrap_or_else(|| tmp.path().join("nvram.bin"))),
            entropy,
            balloon: true,
            identity: None,
            ..boot::VzBootConfig::defaults()
        };
        SaveRestoreVerdict {
            as_configured: boot::save_restore_support(&spec(true)),
            without_entropy: boot::save_restore_support(&spec(false)),
        }
    }

    /// Route the guest serial console to `console.log` instead of host stderr on
    /// the next `start()`. Used by headless CLI modes to keep the user's
    /// terminal free of the guest getty's terminal-probe escape sequences.
    pub fn set_serial_to_log(&self, enabled: bool) {
        self.serial_to_log
            .store(enabled, std::sync::atomic::Ordering::Relaxed);
    }

    /// Path of the raw root disk image written during provisioning.
    pub fn rootfs_image_path(&self) -> PathBuf {
        self.image_root.join("rootfs.img")
    }

    /// Path of the extracted kernel image (`vmlinuz`) read by `VZLinuxBootLoader`.
    pub fn kernel_path(&self) -> PathBuf {
        self.image_root.join("vmlinuz")
    }

    /// Path of the extracted initramfs read by `VZLinuxBootLoader`.
    pub fn initrd_path(&self) -> PathBuf {
        self.image_root.join("initramfs.img")
    }

    /// Largest `console.log` we keep before rotating (690-cb62).
    ///
    /// Chosen against the measured growth rate — ~680 bytes per VM start on
    /// this host — so a cap of 4 MiB holds on the order of six thousand boots
    /// of history before anything is displaced. Generous enough that the log
    /// stays useful for debugging a boot problem, bounded enough that it can
    /// never grow without limit on a long-lived install.
    const CONSOLE_LOG_MAX_BYTES: u64 = 4 * 1024 * 1024;

    /// RETENTION POLICY, stated where the file is opened (690-cb62): at most
    /// TWO generations — `console.log` and `console.log.prev` — each bounded by
    /// [`Self::CONSOLE_LOG_MAX_BYTES`], so total on-disk is bounded by twice
    /// that.
    ///
    /// Rotation rather than truncation: a boot problem is usually diagnosed
    /// from the boot BEFORE the one that failed to come up, and truncating in
    /// place would discard exactly that. Rotating keeps a full previous
    /// generation intact.
    ///
    /// Best-effort by construction — this runs on the VM start path, and a
    /// logging-hygiene failure must never prevent a VM from booting. Every
    /// error is swallowed deliberately; the worst case is the pre-690-cb62
    /// behaviour of an unbounded file.
    fn rotate_console_log_if_oversized(path: &std::path::Path) {
        let Ok(md) = std::fs::metadata(path) else {
            return; // absent (first boot) — nothing to rotate
        };
        if md.len() <= Self::CONSOLE_LOG_MAX_BYTES {
            return;
        }
        let prev = path.with_extension("log.prev");
        let _ = std::fs::rename(path, &prev);
    }

    /// How many crashed-boot consoles a rebuild keeps (2029-ku5y).
    pub const CRASHED_CONSOLES_KEPT: usize = 3;

    /// 2029-ku5y: before a rebuild wipes the guest, keep its console instead
    /// of deleting it. After a CLEAN stop it becomes `console.log.prev`
    /// (the existing two-generation policy). After an UNCLEAN stop — the
    /// running marker is still there — it is kept as
    /// `console.crashed-<epoch>.log`, the newest
    /// [`Self::CRASHED_CONSOLES_KEPT`] of which survive, so the boot that
    /// broke is never displaced by the rebuild that follows it.
    ///
    /// MEASURED 2026-11-07 (v56.11.7.1 smoke): a force-stop at 22:15Z, then a
    /// rebuild, left one console.log and no .prev; the only kernel record of
    /// the 22:11 failure (2029-b87w) was gone. Best-effort: a failure here
    /// must never block the rebuild.
    fn keep_console_before_wipe(&self) {
        let log = self.console_log_path();
        if !log.exists() {
            return;
        }
        if previous_stop_was_unclean(&self.image_root) {
            let since = std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .map(|d| d.as_secs())
                .unwrap_or(0);
            let mut dest = self.image_root.join(format!("console.crashed-{since}.log"));
            let mut n = 1;
            while dest.exists() {
                dest = self
                    .image_root
                    .join(format!("console.crashed-{since}-{n}.log"));
                n += 1;
            }
            let _ = std::fs::rename(&log, &dest);
            self.prune_crashed_consoles();
        } else {
            let _ = std::fs::rename(&log, log.with_extension("log.prev"));
        }
    }

    /// The kept crashed-boot consoles, oldest first.
    pub fn crashed_console_paths(&self) -> Vec<PathBuf> {
        let mut v: Vec<(std::time::SystemTime, PathBuf)> = std::fs::read_dir(&self.image_root)
            .into_iter()
            .flatten()
            .flatten()
            .filter(|e| {
                let n = e.file_name().to_string_lossy().into_owned();
                n.starts_with("console.crashed-") && n.ends_with(".log")
            })
            .map(|e| {
                let t = e
                    .metadata()
                    .and_then(|m| m.modified())
                    .unwrap_or(std::time::UNIX_EPOCH);
                (t, e.path())
            })
            .collect();
        v.sort();
        v.into_iter().map(|(_, p)| p).collect()
    }

    fn prune_crashed_consoles(&self) {
        let all = self.crashed_console_paths();
        if all.len() > Self::CRASHED_CONSOLES_KEPT {
            for old in &all[..all.len() - Self::CRASHED_CONSOLES_KEPT] {
                let _ = std::fs::remove_file(old);
            }
        }
    }

    /// Path of the early-boot serial console log.
    pub fn console_log_path(&self) -> PathBuf {
        self.image_root.join("console.log")
    }

    /// True if the rootfs disk image FILE EXISTS. Used by `provision` for the
    /// idempotency short-circuit.
    ///
    /// READ THE NAME NARROWLY (order 1055-e8ie, criterion 4). This is a
    /// `stat()` and nothing more. It does NOT mean the provisioning script ran,
    /// that it completed, or that the guest works — only that a file is on
    /// disk. The packet was filed against cloud-init reporting `done` while
    /// provisioning had aborted; MEASURED while closing it, nothing in this
    /// tree consumes cloud-init's status at all, and THIS is the insufficient
    /// signal actually in use.
    ///
    /// MEASURED on macneo 2026-09-05: a cold provision produced rootfs.img, so
    /// this returned true, on a guest that never reached Ready. The disk file
    /// and a working guest are different facts and this function only sees the
    /// first.
    ///
    /// FOR "DID PROVISIONING FINISH", READ THE PROVISION RECORD INSTEAD —
    /// `provision_state_path()`, written by the guest to a host-visible share
    /// with start/complete/failed phases. That is the signal that can answer
    /// the question this one is often mistaken for.
    ///
    /// The ~20 call sites that BRANCH on this are deliberately unchanged here:
    /// altering what they mean is a behavioural change with its own risk
    /// profile and is filed separately. This documents the fact; it does not
    /// move it.
    pub fn is_provisioned(&self) -> bool {
        self.rootfs_image_path().exists()
    }

    /// Did the guest's provisioning script record its own COMPLETION?
    ///
    /// ORDER 1082-9rub. `is_provisioned()` above is a stat() of rootfs.img and
    /// answers "the image was fetched and converted". Two branch sites read it
    /// as "the guest is provisioned", and the gap between those two facts is a
    /// real, reachable state: a guest that booted, created its rootfs, and then
    /// ABORTED during cloud-init. rootfs.img is present; nothing was provisioned.
    ///
    /// This asks the question those sites meant to ask. The record is written by
    /// the provisioning script itself (1055-e8ie) with `phase complete` as its
    /// LAST statement, so a start with no completion is a positive signal of an
    /// abort rather than an absence of information.
    ///
    /// RETURNS FALSE WHEN THE FILE IS ABSENT OR UNREADABLE, deliberately. The
    /// callers use this to decide whether to trust an existing image, and "I
    /// could not tell" must not read as "yes" — that is the whole defect this
    /// packet is about, one layer down. A guest provisioned before this record
    /// existed will therefore report false and be treated as unverified, which
    /// is the correct conservative answer for a signal that cannot be
    /// reconstructed after the fact.
    pub fn provisioning_completed(&self) -> bool {
        std::fs::read_to_string(self.provision_state_path())
            .map(|t| t.lines().any(|l| l.trim() == "phase complete"))
            .unwrap_or(false)
    }

    /// The provision record as text, empty when absent (order 2449-kxrb reads
    /// it when the guest stops on its own; see `guest_stopped_verdict`).
    pub(crate) fn provision_state_text(&self) -> String {
        std::fs::read_to_string(self.provision_state_path()).unwrap_or_default()
    }

    /// Host-side directory shared into the guest so the provisioning script can
    /// report its own outcome where the host can read it (order 1055-e8ie).
    ///
    /// Lives under the image root beside `heartbeat.state` and
    /// `crashloop.state`, so a destroy that resets the guest also resets the
    /// record — a marker surviving the guest it describes would be the stale
    /// -state defect this packet is about.
    pub fn provision_state_dir(&self) -> PathBuf {
        self.image_root.join("provision")
    }

    /// The file the guest writes and the host reads.
    pub fn provision_state_path(&self) -> PathBuf {
        self.provision_state_dir().join("provision.state")
    }

    /// Intentional EPHEMERAL RESET, macOS wipe half (windows-260717-4):
    /// delete the provisioned boot artifacts — `rootfs.img` (the guest disk,
    /// and with it the in-VM vault), `vmlinuz`, `initramfs.img` — plus the
    /// best-effort byproducts (`rootfs.qcow2` fetch intermediate,
    /// `console.log`, `cidata.iso`), so `is_provisioned()` flips false and
    /// the next boot takes the exact same first-provision path a fresh
    /// install does. Destructive BY DESIGN per the operator's ephemeral
    /// doctrine: state of value lives in the cloud + the operator's auth,
    /// so the only cost is one re-authentication.
    ///
    /// Callers MUST stop any running VM first (`VmRuntime::stop`); this
    /// method only touches the filesystem. Deliberately file-targeted — it
    /// never removes `image_root` itself, so unrelated per-installation
    /// state living beside the artifacts (e.g. `crashloop.state`) survives
    /// for its owner to manage. Missing artifacts are fine (a half-wiped or
    /// never-provisioned root resets to the same clean outcome); only a
    /// real deletion failure on a present required artifact errors.
    ///
    /// @trace plan/issues/guest-crashloop-detection-and-ephemeral-reset-2026-07-17.md
    pub fn wipe_provisioned_artifacts(&self) -> std::io::Result<()> {
        // 2029-ku5y: the console of the boot being wiped is evidence, most of
        // all after an unclean stop. Keep it BEFORE the marker goes.
        self.keep_console_before_wipe();
        for required in [
            self.rootfs_image_path(),
            self.kernel_path(),
            self.initrd_path(),
        ] {
            match std::fs::remove_file(&required) {
                Ok(()) => {}
                Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
                Err(e) => return Err(e),
            }
        }
        for best_effort in [
            self.rootfs_image_path().with_extension("qcow2"),
            self.image_root.join("cidata.iso"),
            // 1377-hcnv: the swap image goes with the VM it served.
            self.image_root.join(SWAP_IMAGE_FILE),
            // 1642-cc54 (5b): a fresh disk has no unclean past.
            self.image_root.join(RUNNING_MARKER_FILE),
        ] {
            let _ = std::fs::remove_file(&best_effort);
        }
        Ok(())
    }

    /// 1642-cc54: does the Vault store outlive a rebuild of this guest? Only
    /// when the identity image exists AND the guest recorded that its store
    /// lives there. A guest provisioned before the identity disk, or one whose
    /// provisioning could not mount it, kept the store on the rootfs, which the
    /// rebuild destroys; the caller must then clear the keychain's share.
    pub fn vault_store_survives_rebuild(&self) -> bool {
        self.image_root.join(IDENTITY_IMAGE_FILE).exists()
            && self
                .provision_state_dir()
                .join(IDENTITY_RECORDED_FILE)
                .exists()
    }

    /// 1642-cc54: destroy the identity disk and its record. Only an explicit
    /// HARD reset calls this; a rebuild keeps both. Missing is fine.
    pub fn wipe_identity(&self) -> std::io::Result<()> {
        for p in [
            self.image_root.join(IDENTITY_IMAGE_FILE),
            self.provision_state_dir().join(IDENTITY_RECORDED_FILE),
        ] {
            match std::fs::remove_file(&p) {
                Ok(()) => {}
                Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
                Err(e) => return Err(e),
            }
        }
        Ok(())
    }

    /// Fetch Fedora's official Cloud qcow2 image and convert it to the
    /// raw disk image Virtualization.framework boots.
    ///
    /// @trace plan/issues/rootfs-removal-fedora-wsl-pivot-2026-06-02.md
    ///        m9/vz-boot-via-fedora-cloud-image
    #[cfg(all(feature = "recipe", feature = "download"))]
    pub async fn fetch_fedora_cloud_image(
        &self,
        manifest: &crate::recipe::Manifest,
        on_phase: &(dyn Fn(&str) + Send + Sync),
        on_event: ProgressSink<'_>,
    ) -> Result<(), String> {
        use crate::fetch::{RemoteArtifact, download_verified};

        // 1420-299a: refuse BEFORE the download when the volume cannot hold a
        // first provision, instead of failing mid-expand after ~500 MB of
        // transfer. Measured at the nearest existing ancestor: on a first
        // install image_root does not exist yet and df on it would fail.
        // macOS-only like `boot`: with the `download` feature this function
        // compiles on Linux too, where there is no `boot` module.
        #[cfg(target_os = "macos")]
        {
            let mut probe_at = self.image_root.as_path();
            while !probe_at.exists() {
                match probe_at.parent() {
                    Some(p) => probe_at = p,
                    None => break,
                }
            }
            if let Some(refusal) =
                boot::first_provision_space_refusal(boot::free_bytes_at(probe_at), probe_at)
            {
                return Err(format!("{FETCH_STAGE_SPACE}{refusal}"));
            }
        }

        let arch = if cfg!(target_arch = "aarch64") {
            "aarch64"
        } else {
            "x86_64"
        };
        let format = "qcow2";
        let key = format!("{arch}.{format}");
        let url = manifest
            .artifact_url(arch, format, "fedora-44")
            .ok_or_else(|| {
                format!("manifest has no [output].artifact_url_template; cannot resolve {key} URL")
            })?;
        let sha256 = manifest
            .expected_sha(&key)
            .ok_or_else(|| {
                format!(
                    "manifest [output.expected_rootfs_sha] missing key {key:?}; \
                     cannot verify Fedora Cloud image"
                )
            })?
            .to_string();

        if let Some(parent) = self.rootfs_image_path().parent() {
            std::fs::create_dir_all(parent)
                .map_err(|e| format!("mkdir {}: {e}", parent.display()))?;
        }

        let qcow2_dest = self.rootfs_image_path().with_extension("qcow2");
        let artifact = RemoteArtifact {
            url,
            sha256,
            bytes: None,
        };
        on_phase("Downloading Fedora Cloud image");
        on_event(progress_event(
            PROGRESS_TASK_DOWNLOAD,
            "Download Fedora Cloud image",
            tillandsias_control_wire::ProgressKind::Indeterminate {
                activity: "connecting".to_string(),
            },
        ));
        // Throttle to integer-percent changes. `download_verified` invokes this
        // callback per chunk (~100x per MB), so emitting unconditionally spammed
        // ~64k identical "N/528 MB (P%)" phase lines for one 528 MB download
        // (see plan: macos-tray/provision-progress-log-spam). Mirror the rootfs
        // path's `last_percent` throttle. The callback bound is `Fn + Send +
        // Sync`, so use an atomic (Cell is not Sync).
        let last_percent = std::sync::atomic::AtomicI32::new(-1);
        download_verified(&artifact, &qcow2_dest, &|downloaded, total| {
            if let Some(total_bytes) = total {
                let percent = ((downloaded * 100) / total_bytes.max(1)) as i32;
                if last_percent.swap(percent, std::sync::atomic::Ordering::Relaxed) != percent {
                    on_event(progress_event(
                        PROGRESS_TASK_DOWNLOAD,
                        "Download Fedora Cloud image",
                        tillandsias_control_wire::ProgressKind::Determinate {
                            done: downloaded,
                            total: Some(total_bytes),
                            unit: tillandsias_control_wire::ProgressUnit::Bytes,
                        },
                    ));
                }
            }
        })
        .await
        .map_err(|e| format!("{FETCH_STAGE_DOWNLOAD}{e}"))?;
        on_event(progress_event(
            PROGRESS_TASK_DOWNLOAD,
            "Download Fedora Cloud image",
            tillandsias_control_wire::ProgressKind::Done,
        ));

        convert_qcow2_to_raw(&qcow2_dest, &self.rootfs_image_path(), on_phase, on_event)
            .map_err(|e| format!("{FETCH_STAGE_EXPAND}{e}"))
    }

    /// Fetch the recipe-published rootfs artifact (per l9 URL contract)
    /// and verify it against the manifest's pinned SHA-256, writing
    /// the verified bytes to `self.rootfs_image_path()`. The macOS
    /// tray calls this on first launch (and on any subsequent launch
    /// where the image is absent) before `start()`.
    ///
    /// Arch is picked from `cfg!(target_arch = ...)` — Apple Silicon
    /// gets `aarch64`, the (currently absent) Intel-Mac path would
    /// get `x86_64`. Format is `"img"` for macOS since VFR boots a
    /// raw EFI+ext4 disk image directly (Windows uses `"tar"` via
    /// `wsl --import`).
    ///
    /// `tag` is the release tag (e.g. `"v0.2.260526.3"`) the caller
    /// resolved from `CARGO_PKG_VERSION` or an explicit
    /// `--release-tag` flag. Substituted into the manifest's
    /// `[output].artifact_url_template`.
    ///
    /// Fails fast (without touching the network) if the manifest has
    /// no `artifact_url_template`, no `expected_rootfs_sha` for the
    /// chosen `<arch>.<format>` key, or the SHA-256 isn't a valid
    /// 64-char hex string (which is how `download_verified` refuses
    /// the placeholder `"pending-ci"` value until real CI publishes
    /// pinned SHAs).
    ///
    /// @trace plan/issues/cross-host-blocker-roundup-2026-05-25.md
    ///        l9 (artifact URL + SHA contract),
    ///        plan/steps/20-macos-tray-v0_0_1.md (m5/vfr-image-via-ci-rootfs)
    #[cfg(all(feature = "recipe", feature = "download"))]
    pub async fn fetch_recipe_artifact(
        &self,
        manifest: &crate::recipe::Manifest,
        tag: &str,
        on_phase: &(dyn Fn(&str) + Send + Sync),
    ) -> Result<(), String> {
        let arch = if cfg!(target_arch = "aarch64") {
            "aarch64"
        } else {
            "x86_64"
        };
        let format = "img";
        let key = format!("{arch}.{format}");

        let base_url = manifest.artifact_url(arch, format, tag).ok_or_else(|| {
            format!("manifest has no [output].artifact_url_template; cannot resolve {key} URL")
        })?;

        let sha256 = manifest
            .expected_sha(&key)
            .ok_or_else(|| {
                format!(
                    "manifest [output.expected_rootfs_sha] missing key {key:?}; \
                 was the recipe-publish CI job run yet?"
                )
            })?
            .to_string();

        // Ensure image_root exists; the helpers below write the dest
        // path directly and won't create parent dirs.
        if let Some(parent) = self.rootfs_image_path().parent() {
            std::fs::create_dir_all(parent)
                .map_err(|e| format!("mkdir {}: {e}", parent.display()))?;
        }

        // Format-specific dispatch. The raw .img is ~8 GB sparse,
        // exceeding GitHub's 2 GiB release-asset limit, so CI publishes
        // it xz-compressed (.img.xz, ~74 MB). The manifest's pinned SHA
        // is the DECOMPRESSED bytes — the bytes VFR actually boots —
        // so we fetch the .xz unverified, decompress, then sha-verify.
        // .tar artifacts (Windows path) are published raw and verified
        // at download time via `download_verified`.
        if format == "img" {
            let xz_url = format!("{base_url}.xz");
            let xz_dest = self.rootfs_image_path().with_extension("img.xz.partial");
            fetch_then_decompress_xz_then_verify(
                &xz_url,
                &xz_dest,
                &self.rootfs_image_path(),
                &sha256,
                on_phase,
            )
            .await
        } else {
            use crate::fetch::{RemoteArtifact, download_verified};
            let artifact = RemoteArtifact {
                url: base_url,
                sha256,
                bytes: None,
            };
            on_phase("Downloading rootfs");
            let result = download_verified(&artifact, &self.rootfs_image_path(), &|_, _| {}).await;
            on_phase("Verifying rootfs SHA-256");
            result
        }
    }

    /// Open a host-side vsock stream to the running VM on `port`. Returns
    /// an error if the VM hasn't been started (no handle in the slot) or
    /// if VZ's connect path fails.
    ///
    /// Async wrapper around the blocking `connect_to_vm_vsock` (which
    /// must pump the CFRunLoop for VZ's completion handler). We spawn it
    /// on a blocking-friendly Tokio worker so the calling task isn't
    /// blocked. The returned `VsockStream` is `AsyncRead + AsyncWrite`
    /// and ready to hand to `pty_vsock_bridge::spawn_pty_bridge` in the
    /// macOS tray.
    ///
    /// @trace spec:vsock-transport, spec:macos-native-tray,
    ///        plan/steps/20-macos-tray-v0_0_1.md (m4 sub-task B slice 4c)
    #[cfg(target_os = "macos")]
    pub async fn open_vsock_stream(
        &self,
        port: u32,
        timeout: std::time::Duration,
    ) -> Result<crate::transport_macos::VsockStream, OpenVsockError> {
        // Take a clone of the existing VmHandle so we can use it from
        // the spawn_blocking thread without holding the mutex. The
        // module-level `vm_handle::VmHandle` already wraps the
        // Retained<VZVirtualMachine> with the unsafe Send+Sync impl
        // and a documented single-queue-access SAFETY rationale.
        let send_handle = {
            let slot = self
                .vm
                .lock()
                .map_err(|e| OpenVsockError::LockPoisoned(e.to_string()))?;
            let handle = slot.as_ref().ok_or(OpenVsockError::VmNotStarted)?;
            vm_handle::VmHandle(handle.0.clone())
        };

        let fd = tokio::task::spawn_blocking(move || {
            // Rust 2021 closures do per-field disjoint capture, which
            // would project send_handle.0 (the bare Retained, NOT Send)
            // instead of moving the whole VmHandle (which IS Send via
            // the unsafe impl). Forcing a borrow of the whole struct
            // disables that projection and captures the wrapper as a
            // unit. See rust-lang/rust#73214.
            let _force_full_capture = &send_handle;
            crate::transport_macos::connect_to_vm_vsock(&send_handle.0, port, timeout)
        })
        .await
        .map_err(|e| OpenVsockError::Join(e.to_string()))?
        .map_err(OpenVsockError::Connect)?;

        crate::transport_macos::VsockStream::from_vsock_fd(fd).map_err(OpenVsockError::Stream)
    }

    /// Like [`Self::open_vsock_stream`] but performs the VZ connect on the
    /// CALLING thread (no `spawn_blocking`). Use ONLY from the process main
    /// thread.
    ///
    /// VZ delivers `connectToPort:` completion on the **main dispatch queue**,
    /// which is serviced only while the main thread pumps the CFRunLoop.
    /// `connect_to_vm_vsock` pumps it internally, so a *main-thread* caller
    /// drives its own completion. `open_vsock_stream` offloads the connect to a
    /// `spawn_blocking` worker — correct for the tray (NSApp pumps the main
    /// runloop) but it hangs for a headless caller that parks the main thread in
    /// `block_on` (e.g. `--exec-guest`): the worker pumps its own runloop, the
    /// main-queue completion never fires, and the connect times out. Established
    /// socket I/O is reactor-driven (kqueue) and needs no further pumping.
    ///
    /// @trace plan/issues/optimization-macos-vz-idiomatic-exec-layer-2026-06-21.md
    #[cfg(target_os = "macos")]
    pub async fn open_vsock_stream_current_thread(
        &self,
        port: u32,
        timeout: std::time::Duration,
    ) -> Result<crate::transport_macos::VsockStream, OpenVsockError> {
        let handle = {
            let slot = self
                .vm
                .lock()
                .map_err(|e| OpenVsockError::LockPoisoned(e.to_string()))?;
            let h = slot.as_ref().ok_or(OpenVsockError::VmNotStarted)?;
            vm_handle::VmHandle(h.0.clone())
        };
        let fd = crate::transport_macos::connect_to_vm_vsock(&handle.0, port, timeout)
            .map_err(OpenVsockError::Connect)?;
        crate::transport_macos::VsockStream::from_vsock_fd(fd).map_err(OpenVsockError::Stream)
    }

    /// Current-thread variant of the normalized GuestTransport stream opener.
    ///
    /// The trait-level `GuestTransport::open_stream` owns the default backend
    /// timeout. Headless macOS CLI flows (`--diagnose`, `--exec-guest`,
    /// `--github-login`) need per-attempt timeouts while pumping the process
    /// main thread, so they use this endpoint-shaped helper instead of reaching
    /// down to raw `VsockStream` construction.
    ///
    /// @trace spec:host-guest-transport
    #[cfg(target_os = "macos")]
    pub async fn open_guest_transport_stream_current_thread(
        &self,
        ep: &tillandsias_control_wire::guest_transport::GuestEndpoint,
        timeout: std::time::Duration,
    ) -> io::Result<Box<dyn tillandsias_control_wire::transport::AsyncReadWrite + Unpin + Send>>
    {
        let port = macvz_port(ep)?;
        let stream = self
            .open_vsock_stream_current_thread(port, timeout)
            .await
            .map_err(macvz_io_error)?;
        Ok(Box::new(stream))
    }

    /// Generate a `cidata.iso` image using `hdiutil makehybrid`.
    #[cfg(target_os = "macos")]
    fn generate_cidata_iso(&self, dest: &Path, shutdown_token: &str) -> Result<(), String> {
        let temp_dir = self.image_root.join("cidata_tmp");
        if temp_dir.exists() {
            let _ = std::fs::remove_dir_all(&temp_dir);
        }
        std::fs::create_dir_all(&temp_dir)
            .map_err(|e| format!("failed to create cidata temp dir: {e}"))?;
        // ORDER 972-umik. This was the THIRD behaviour: case-insensitive on
        // "on" but `_ => "off"` — silent on 1, true and " on" where four other
        // surfaces errored loudly. It is also the one that PROPAGATES: the
        // value lands in the guest's systemd unit below, so a host-side silent
        // default became the guest's default too. One reader now decides, and
        // a bad value is refused here rather than written into the guest.
        let secure_control_wire =
            match tillandsias_control_wire::secure_wire_mode::secure_wire_mode() {
                Ok(mode) if mode.is_secure() => "on",
                Ok(_) => "off",
                Err(err) => return Err(format!("[vz] {err}")),
            };
        let guest_binary_fingerprint = guest_binary_fingerprint().unwrap_or_else(|err| {
            eprintln!("[vz] guest binary fingerprint unavailable: {err}");
            "missing".to_string()
        });

        // 1. Write user-data
        let measure = measurement_overrides(&|k| std::env::var(k).ok(), u64::MAX);
        if measure.skip_kernel_upgrade
            || measure.kernel_args.is_some()
            || measure.containers_fs.is_some()
        {
            eprintln!(
                "[tillandsias-vz] MEASUREMENT OVERRIDE (2521-kpan): guest skip_kernel_upgrade={} \
                 kernel_args={:?} containers_fs={:?}. Not a supported configuration.",
                measure.skip_kernel_upgrade, measure.kernel_args, measure.containers_fs
            );
        }
        let user_data_content =
            apply_guest_measurement(&provision_user_data(secure_control_wire), &measure);

        // 1055-e8ie. THE PROVISIONING SCRIPT IS PART OF THE INSTANCE IDENTITY.
        //
        // cloud-init runs a shebang user-data ONCE PER INSTANCE-ID. The id used
        // to be keyed on the guest BINARY fingerprint alone, so a change to
        // this script did not move it, the per-instance semaphore stayed
        // satisfied, and the new user-data was delivered to the guest and never
        // executed.
        //
        // MEASURED 2026-09-05: after landing a change to fetch-headless.sh, the
        // guest's copy still had mtime 01:03:59 and lacked the new line, while
        // /var/lib/cloud/instances/<id>/user-data.txt.i — written that boot —
        // contained it, cloud-init reported `status: done, errors: []`, and the
        // config_scripts_user semaphore for that id already existed. Rebuilding
        // produced a byte-identical guest binary (sha 2469469454b2… both
        // times), which is exactly why the id did not move: a HOST-side change
        // cannot move a GUEST-binary fingerprint.
        //
        // So every host-side fix to guest provisioning — this script, the
        // systemd units, the fstab lines — was invisible on an existing guest
        // unless the guest binary happened to change in the same release.
        // Hashing the rendered user-data makes the id change BY CONSTRUCTION
        // when the thing it provisions changes.
        //
        // ONE RE-PROVISION IS EXPECTED when this lands: every existing guest
        // sees a new id once and re-runs the per-instance script. That is the
        // fix working, not a regression — and it is how those guests finally
        // receive the artifacts they have been missing.
        let user_data_fingerprint = {
            use sha2::{Digest, Sha256};
            format!("{:x}", Sha256::digest(user_data_content.as_bytes()))
        };

        std::fs::write(temp_dir.join("user-data"), user_data_content)
            .map_err(|e| format!("failed to write user-data: {e}"))?;

        // 2. Write meta-data
        let meta_data_content = format!(
            "instance-id: tillandsias-vm-secure-{secure_control_wire}-{guest_binary_fingerprint}-{}\n\
local-hostname: tillandsias-vm
",
            &user_data_fingerprint[..16]
        );

        std::fs::write(temp_dir.join("meta-data"), meta_data_content)
            .map_err(|e| format!("failed to write meta-data: {e}"))?;

        // 1642-cc54: this boot's clean-power-off token. A file of its own,
        // NOT part of user-data or meta-data, so a per-boot value never moves
        // the instance-id (which would re-run provisioning on every boot).
        std::fs::write(
            temp_dir.join(SHUTDOWN_TOKEN_CIDATA_FILE),
            format!("{shutdown_token}\n"),
        )
        .map_err(|e| format!("failed to write the shutdown token: {e}"))?;

        // 3. run hdiutil makehybrid -o <dest> -joliet -iso -default-volume-name CIDATA <temp_dir>
        if dest.exists() {
            let _ = std::fs::remove_file(dest);
        }

        let output = std::process::Command::new("/usr/bin/hdiutil")
            .arg("makehybrid")
            .arg("-o")
            .arg(dest)
            .arg("-joliet")
            .arg("-iso")
            .arg("-default-volume-name")
            .arg("CIDATA")
            .arg(&temp_dir)
            .output()
            .map_err(|e| format!("failed to run hdiutil: {e}"))?;

        // Clean up temp dir
        let _ = std::fs::remove_dir_all(&temp_dir);

        if !output.status.success() {
            let stderr = String::from_utf8_lossy(&output.stderr);
            return Err(format!("hdiutil failed: {stderr}"));
        }

        Ok(())
    }
}

#[cfg(target_os = "macos")]
fn home_src_dir() -> std::path::PathBuf {
    std::env::var_os("HOME")
        .map(std::path::PathBuf::from)
        .unwrap_or_else(|| std::path::PathBuf::from("/tmp"))
        .join("src")
}

/// Host-side home for the guest's model cache and ollama engine payload.
///
/// DELIBERATELY OUTSIDE `image_root()`. On macOS the install, data and config
/// directories all collapse onto `~/Library/Application Support/tillandsias`,
/// which IS the VM directory (order 804-bpke found `uninstall.sh` deleting
/// 11.83 GiB of it while printing "Cache preserved"). Anything stored there —
/// or inside `rootfs.img`, which lives there — dies with the VM. `~/Library/
/// Caches` is the idiomatic macOS home for large, re-downloadable state and is
/// untouched by `--reset-guest` and by any rootfs rebuild, which are the
/// frequent operations. A deliberate full-wipe e2e still clears it, and that
/// is correct: that flow is asking for a from-scratch install.
///
/// What lives here is ~2.47 GB at the CURRENT model size — a 1.44 GiB ollama
/// arm64 engine, a 379 MiB qwen2.5:0.5b blob, and the `.tools` payload whose
/// absence makes `/api/version` answer while every `/api/generate` returns
/// HTTP 500 (the order-406 root cause).
///
/// @trace order:804-deux, order:804-bpke
/// Order 2521-kpan. MEASUREMENT SEAMS for the macOS guest-fault investigation
/// (memory size, balloon, guest kernel command line, skipping the 1925-gupg
/// upgrade). Like `TILLANDSIAS_VZ_CPU_COUNT_FOR_MEASUREMENT` these are NOT
/// configuration: they are read from the environment only, are unset in every
/// normal launch, and with all of them unset this returns exactly the defaults
/// (pinned by `measurement_settings_unset_leave_every_default`). Memory can only
/// CONSTRAIN the guest (2..=the host-derived GiB), never grow it.
#[cfg(target_os = "macos")]
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct MeasurementOverrides {
    pub memory_bytes: u64,
    pub balloon: bool,
    pub kernel_args: Option<String>,
    pub skip_kernel_upgrade: bool,
    /// 2567-ctfs: `xfs` or `ext4` puts /var/lib/containers on its own disk.
    /// `btrfs-control` attaches the same disk the same way but leaves
    /// /var/lib/containers on the root btrfs (the late-attach control arm).
    pub containers_fs: Option<&'static str>,
}

#[cfg(target_os = "macos")]
pub(crate) const MEASURE_MEMORY_GIB: &str = "TILLANDSIAS_VZ_MEMORY_GIB_FOR_MEASUREMENT";
#[cfg(target_os = "macos")]
pub(crate) const MEASURE_BALLOON: &str = "TILLANDSIAS_VZ_BALLOON_FOR_MEASUREMENT";
#[cfg(target_os = "macos")]
pub(crate) const MEASURE_KERNEL_ARGS: &str = "TILLANDSIAS_VZ_GUEST_KERNEL_ARGS_FOR_MEASUREMENT";
#[cfg(target_os = "macos")]
pub(crate) const MEASURE_SKIP_UPGRADE: &str = "TILLANDSIAS_VZ_SKIP_GUEST_UPGRADE_FOR_MEASUREMENT";
#[cfg(target_os = "macos")]
pub(crate) const MEASURE_CONTAINERS_FS: &str = "TILLANDSIAS_VZ_CONTAINERS_FS_FOR_MEASUREMENT";

#[cfg(target_os = "macos")]
pub(crate) fn measurement_overrides(
    get: &dyn Fn(&str) -> Option<String>,
    derived_memory_bytes: u64,
) -> MeasurementOverrides {
    const GIB: u64 = 1024 * 1024 * 1024;
    let memory_bytes = get(MEASURE_MEMORY_GIB)
        .and_then(|v| v.trim().parse::<u64>().ok())
        .filter(|g| *g >= 2 && g.saturating_mul(GIB) <= derived_memory_bytes)
        .map(|g| g * GIB)
        .unwrap_or(derived_memory_bytes);
    let balloon = get(MEASURE_BALLOON).is_none_or(|v| v.trim() != "0");
    // Only a plain token list reaches a shell line and the kernel command line.
    let kernel_args = get(MEASURE_KERNEL_ARGS)
        .map(|v| v.trim().to_string())
        .filter(|v| {
            !v.is_empty()
                && v.len() <= 200
                && v.chars()
                    .all(|c| c.is_ascii_alphanumeric() || " ._=,-".contains(c))
        });
    let skip_kernel_upgrade = get(MEASURE_SKIP_UPGRADE).is_some_and(|v| v.trim() == "1");
    let containers_fs = match get(MEASURE_CONTAINERS_FS).as_deref().map(str::trim) {
        Some("xfs") => Some("xfs"),
        Some("ext4") => Some("ext4"),
        Some("btrfs-control") => Some("btrfs-control"),
        _ => None,
    };
    MeasurementOverrides {
        memory_bytes,
        balloon,
        kernel_args,
        skip_kernel_upgrade,
        containers_fs,
    }
}

/// Apply the guest-side 2521-kpan seams to the provisioning script. With no
/// guest-side override the script is returned byte-identical.
///
/// Kernel args ride every `grubby ... console=hvc0` line, so they take effect
/// from the 2449-kxrb reboot on. With the upgrade skipped there is no reboot
/// and the whole run stays on the release-day kernel (the 6.19.10 arm).
#[cfg(target_os = "macos")]
pub(crate) fn apply_guest_measurement(script: &str, ov: &MeasurementOverrides) -> String {
    let mut s = script.to_string();
    if ov.skip_kernel_upgrade {
        s = s.replace(
            "if dnf -y upgrade --refresh; then",
            "if echo \"tillandsias-guest-upgrade SKIPPED for measurement (2521-kpan)\" >> /var/log/tillandsias-provision-marker && false; then",
        );
    }
    if let Some(args) = &ov.kernel_args {
        s = s.replace(
            "--args=\"console=hvc0\"",
            &format!("--args=\"console=hvc0 {args}\""),
        );
    }
    if let Some(fs) = ov.containers_fs {
        s = s.replacen(
            CONTAINERS_FS_PREINSTALL_ANCHOR,
            &format!(
                "{}{CONTAINERS_FS_PREINSTALL_ANCHOR}",
                containers_fs_preinstall(fs)
            ),
            1,
        );
        s = s.replacen(
            CONTAINERS_FS_ANCHOR,
            &format!("{}{CONTAINERS_FS_ANCHOR}", containers_fs_block(fs)),
            1,
        );
    }
    s
}

/// 2567-ctfs inserts its block before this line: AFTER the 2449-kxrb reboot
/// block, so only the run that goes on to build reaches it (the resumed run on
/// the upgraded kernel), and before podman is installed or first runs.
///
/// MEASURED 2026-12-05 (v56.12.3.1, n=11 + 2 diagnostics): a blank virtio disk
/// attached on the FIRST boot hangs cloud-init between its init and config
/// stages, so the provisioning script never starts. The host therefore
/// attaches the disk only from the kxrb reboot on (see `start`), and the block
/// must sit where that boot is the one running it.
#[cfg(target_os = "macos")]
const CONTAINERS_FS_ANCHOR: &str =
    "# socat is the readiness probe's only external dependency (order 740-3k4s).";

/// 2567-ctfs: the mkfs tool is installed BEFORE this line, on the first boot,
/// which is the boot cloud-init ran with the network already up.
///
/// MEASURED 2026-12-05 (v56.12.5.1, n=2): with `dnf -y install xfsprogs` inside
/// the block, i.e. on the resumed boot, tillandsias-provision-resume failed
/// about 3 s into that boot with nothing on the console, and the guest never
/// reached Ready. The btrfs-control arm, which installs nothing and mounts
/// nothing, provisioned on the same cut.
#[cfg(target_os = "macos")]
const CONTAINERS_FS_PREINSTALL_ANCHOR: &str =
    "TILLANDSIAS_RESUME_FLAG=/var/lib/tillandsias/provision-resume\n";

/// 2567-ctfs: the first-boot half: install the mkfs tool while the network is
/// known to be up. Nothing for the btrfs control, which formats nothing.
#[cfg(target_os = "macos")]
fn containers_fs_preinstall(fs: &str) -> String {
    let (tool, pkg) = match fs {
        "xfs" => ("mkfs.xfs", "xfsprogs"),
        "ext4" => ("mkfs.ext4", "e2fsprogs"),
        _ => return String::new(),
    };
    format!(
        r#"# 2567-ctfs MEASUREMENT ONLY (2521-kpan): install {pkg} on the first boot.
echo "tillandsias-ctfs: preinstall {pkg}" > /dev/kmsg 2>/dev/null || true
command -v {tool} >/dev/null || dnf -y install {pkg} || {{ echo "tillandsias-ctfs: FAILED to install {pkg}" > /dev/kmsg 2>/dev/null; echo "tillandsias-containers-fs FAILED: could not install {pkg} (2567-ctfs)" >> /var/log/tillandsias-provision-marker; false; }}
"#
    )
}

/// 2567-ctfs: whether this boot gets the measurement containers disk. Never on
/// the first boot (cloud-init hangs on it); from the 2449-kxrb reboot on, and
/// on every later boot of a provisioned guest, it does.
#[cfg(target_os = "macos")]
pub(crate) fn containers_disk_attaches_this_boot(provision_state: &str) -> bool {
    provision_state
        .lines()
        .any(|l| matches!(l.trim(), "phase reboot-requested" | "phase complete"))
}

/// 2567-ctfs, MEASUREMENT ONLY. Puts /var/lib/containers on the host's
/// `tillandsias-ctrs` disk, formatted `fs`, so a 2521-kpan arm can tell btrfs
/// faults from faults below the filesystem. A failure aborts provisioning
/// (through the ERR trap) rather than silently measuring btrfs again.
#[cfg(target_os = "macos")]
fn containers_fs_block(fs: &str) -> String {
    if fs == "btrfs-control" {
        return r#"# 2567-ctfs MEASUREMENT ONLY (2521-kpan): late-attach CONTROL, /var/lib/containers stays on btrfs.
[ -b /dev/disk/by-id/virtio-tillandsias-ctrs ] || { echo "tillandsias-containers-fs FAILED: no late-attached disk (2567-ctfs control)" >> /var/log/tillandsias-provision-marker; false; }
echo "tillandsias-containers-fs btrfs-control $(findmnt -no FSTYPE /var/lib/containers 2>/dev/null || findmnt -no FSTYPE /) (2567-ctfs)" >> /var/log/tillandsias-provision-marker

"#
        .to_string();
    }
    let mkfs = if fs == "xfs" {
        "mkfs.xfs -q -f -L tillandsias-ctrs"
    } else {
        "mkfs.ext4 -q -F -L tillandsias-ctrs"
    };
    let tool = if fs == "xfs" { "mkfs.xfs" } else { "mkfs.ext4" };
    format!(
        r#"# 2567-ctfs MEASUREMENT ONLY (2521-kpan): /var/lib/containers on {fs}.
# Every step goes to /dev/kmsg, so a failure names itself in console.log.
tillandsias_ctfs_log() {{ echo "tillandsias-ctfs: $*" > /dev/kmsg 2>/dev/null || true; }}
tillandsias_measure_containers_fs() {{
  local dev=/dev/disk/by-id/virtio-tillandsias-ctrs mnt=/var/lib/containers rc=0
  tillandsias_ctfs_log "start {fs}"
  udevadm settle --timeout=30 || true
  [ -b "$dev" ] || {{ tillandsias_ctfs_log "no $dev"; return 1; }}
  command -v {tool} >/dev/null || {{ tillandsias_ctfs_log "no {tool} (the first-boot install did not run)"; return 1; }}
  blkid -p "$dev" >/dev/null 2>&1 || rc=$?
  tillandsias_ctfs_log "blkid rc=$rc"
  if [ "$rc" = 2 ]; then
    {mkfs} "$dev" || {{ tillandsias_ctfs_log "{tool} failed"; return 1; }}
    udevadm settle --timeout=30 || true
  elif [ "$rc" != 0 ]; then
    return 1
  fi
  mkdir -p "$mnt" || return 1
  grep -q "^LABEL=tillandsias-ctrs " /etc/fstab \
    || echo "LABEL=tillandsias-ctrs $mnt {fs} nofail 0 0" >> /etc/fstab || return 1
  # By device path: the LABEL link may not exist yet this soon after mkfs.
  mountpoint -q "$mnt" || mount -t {fs} "$dev" "$mnt" || {{ tillandsias_ctfs_log "mount failed"; return 1; }}
  mountpoint -q "$mnt" || return 1
  restorecon -R "$mnt" 2>/dev/null || true
  tillandsias_ctfs_log "mounted $(findmnt -no FSTYPE "$mnt")"
  echo "tillandsias-containers-fs {fs} $(findmnt -no FSTYPE "$mnt") (2567-ctfs)" >> /var/log/tillandsias-provision-marker
}}
tillandsias_measure_containers_fs || {{ tillandsias_ctfs_log "FAILED"; echo "tillandsias-containers-fs FAILED (2567-ctfs)" >> /var/log/tillandsias-provision-marker; false; }}

"#
    )
}

#[cfg(target_os = "macos")]
/// The cloud-init `user-data` provisioning script for the macOS VZ guest.
///
/// Hoisted out of `provision` (order 740-3k4s) so the units it installs can be
/// asserted by a test WITHOUT booting a VM. The readiness work this packet adds
/// is about not trusting signals nobody verified; a systemd unit that only ever
/// gets read by a human is one of those signals.
fn provision_user_data(secure_control_wire: &str) -> String {
    r#"#!/bin/bash
# 1055-e8ie. THIS SCRIPT MUST SAY WHERE IT DIED.
#
# It is `set -euo pipefail`, so any failing command aborts it silently, and
# cloud-init does NOT surface a user-script failure as a cloud-init error —
# `cloud-init status` still reports `done, errors: []`. MEASURED: a guest ran
# a fetch-headless.sh from hours earlier while that boot's user-data carried
# the current one, cloud-init reported success, and modules:final completed in
# 0.01 s. The script starts (marker below) and does not reach its writes.
#
# The trap records the failing LINE where the host can read it after the fact,
# which is the difference between "provisioning is broken somewhere" and a
# line number.
# ORDER 1055-e8ie. The record goes to a HOST-VISIBLE share, not to /var/log.
#
# The first version of this marker wrote inside the guest and its comment said
# "where the host can read it after the fact". Nothing could: order 272 makes
# the control wire the only host<->guest channel and masks every sshd surface,
# so when provisioning fails there is no way in, and macOS cannot mount the
# guest's ext4. MEASURED on macneo 2026-09-05: recovering that marker took
# grepping the raw disk image. A record readable only from inside the guest is
# unreadable in exactly the condition it exists to report.
#
# THREE STATES, NOT TWO. The earlier marker recorded a start and a failure and
# no completion, so "ran to completion", "died without the ERR trap firing"
# (set -e has many such contexts) and "died before the write reached disk" were
# ONE artefact: a start line and nothing else. Absence of failure is not
# evidence of success, which is the packet's own headline one layer down. The
# completion line below is what makes start-without-completion a POSITIVE
# signal of an abort.
#
# The timestamp is INSIDE the file (980-ja2m): mtime is a property of the
# filesystem, not of the event, and a copy or a touch forges it.
mkdir -p __PROVISION_STATE_GUEST_DIR__
mount -t virtiofs __PROVISION_STATE_SHARE_TAG__ __PROVISION_STATE_GUEST_DIR__ 2>/dev/null || true
PROV_STATE=__PROVISION_STATE_GUEST_DIR__/provision.state
{ echo "tillandsias-provision-state v1"; echo "written_at $(date -u +%s)"; echo "written_at_iso $(date -u +%FT%TZ)"; echo "phase start"; } > "$PROV_STATE" 2>/dev/null || true
echo "tillandsias-provision-start $(date -u +%FT%TZ)" > /var/log/tillandsias-provision-marker
trap 'rc=$?; { echo "tillandsias-provision-FAILED line=$LINENO rc=$rc cmd=$BASH_COMMAND $(date -u +%FT%TZ)"; echo "--- systemd state at failure ---"; systemctl --no-pager --failed 2>&1 | head -20; systemctl status tillandsias-headless-fetch.service tillandsias-headless.service --no-pager 2>&1 | head -40; } >> /var/log/tillandsias-provision-marker; { echo "tillandsias-provision-state v1"; echo "written_at $(date -u +%s)"; echo "written_at_iso $(date -u +%FT%TZ)"; echo "phase failed"; echo "line $LINENO"; echo "rc $rc"; echo "cmd $BASH_COMMAND"; } > "$PROV_STATE" 2>/dev/null || true' ERR
set -euo pipefail

# ORDER 1642-cc54 / 2521-kpan. THE FIRST BOOT'S KERNEL MESSAGES REACH hvc0.
# This boot comes from the cloud image's own GRUB entry, whose cmdline has no
# console=hvc0 (that is added by grubby below and takes effect only from the
# next boot), and journald's ForwardToConsole does NOT forward kernel
# messages. MEASURED 2026-12-02: 25 lane consoles, 0 "kernel:" lines, and the
# arm that never rebooted (kernel upgrade skipped) carried no kernel line at
# all, so a guest kernel fault on the provisioning boot was invisible. dmesg
# --follow replays the ring buffer from boot 0 and then follows it, so
# everything before this line reaches console.log too. A transient unit, so it
# outlives this script; skipped when the cmdline already routes the console.
if ! grep -qw 'console=hvc0' /proc/cmdline; then
  systemd-run --quiet --collect --unit=tillandsias-first-boot-kmsg \
    /bin/sh -c 'exec dmesg --follow >/dev/hvc0' || true
fi

# Order 272 (guest-ssh-backdoor-closure): the secure control wire is the
# ONLY host<->guest channel. No SSH keys are injected, and every sshd
# surface is masked — the NAT-reachable daemon AND the AF_VSOCK socket
# systemd-ssh-generator would auto-create (the 'ssh vsock%3' boot-banner
# hint). The Tlatoani's isolation directive, 2026-07-10: host and guest
# never share a trusted network; the guest is fully isolated.
systemctl disable --now sshd.service sshd.socket 2>/dev/null || true
systemctl mask sshd.service sshd.socket 2>/dev/null || true
systemctl mask sshd-vsock.socket sshd-unix-local.socket 2>/dev/null || true
mkdir -p /etc/systemd/system-generators
ln -sf /dev/null /etc/systemd/system-generators/systemd-ssh-generator

# Order 1503-qrgz: let chrony STEP on any large offset, not only in its first
# three updates. The VM does not run while the Mac sleeps, so the clock falls
# behind by the sleep; under Fedora's "makestep 1.0 3" chrony then only slews
# (about 77 ms/s measured, so about 15 h for a 69-min lag). This is the
# FALLBACK: the tray's HostClockSync on wake is primary, because chrony also
# spends about 3.5 min unsynchronised after a pause. Non-fatal by design: a
# guest without chrony still provisions.
if [ -f /etc/chrony.conf ]; then
  # -i.orig, not bare -i: the same line then runs under GNU sed (the guest)
  # and BSD sed (the macOS test that executes this block).
  sed -i.orig 's/^makestep .*/makestep 1.0 -1/' /etc/chrony.conf && rm -f /etc/chrony.conf.orig || true
  grep -q '^makestep ' /etc/chrony.conf || echo 'makestep 1.0 -1' >> /etc/chrony.conf || true
  systemctl try-restart chronyd.service 2>/dev/null || true
fi

# Install podman + dependencies for the enclave
echo "Waiting for network..."
until curl -sI https://mirrors.fedoraproject.org >/dev/null 2>&1; do
  echo "Still waiting for network..."
  sleep 1
done

# Order 1925-gupg. UPGRADE THE GUEST OS FIRST. The base is Fedora's
# release-day Cloud image, pinned by checksum, and nothing upgraded it: every
# Mac VM ran the 6.19.10 kernel Fedora 44 launched with while F44 stable had
# moved to 7.2.x (Bodhi, 2026-10-28). A btrfs extent-map shrinker NULL
# dereference in that kernel wedged a forge build under memory pressure
# (2026-11-01, soft lockup, whole VM stuck). The guest is ephemeral and rebuilt
# from scratch, so it is brought fully up to date here, before anything is
# installed on top. A new kernel takes effect on the NEXT boot; provisioning
# runs once, on the first. NON-FATAL but loud: a mirror hiccup leaves a working
# guest on the release-day packages and says so in the marker.
if dnf -y upgrade --refresh; then
  echo "tillandsias-guest-upgrade ok installed_kernel=$(rpm -q --last kernel-core | head -1 | cut -d' ' -f1) running_kernel=$(uname -r) $(date -u +%FT%TZ)" >> /var/log/tillandsias-provision-marker
else
  echo "tillandsias-guest-upgrade FAILED rc=$? running_kernel=$(uname -r) (continuing on release-day packages) $(date -u +%FT%TZ)" >> /var/log/tillandsias-provision-marker
fi

# Order 2449-kxrb. BOOT THE UPGRADED KERNEL BEFORE ANYTHING IS BUILT ON IT.
# The upgrade above replaces the kernel in place, but the guest keeps running the
# release-day one until it boots again. Everything below (podman, the headless,
# Vault, the five image builds) then ran on the kernel just replaced. Measured on
# the v56.11.28.1 macOS smoke (2026-11-28, n=1): the guest oopsed in the vsock
# transport and then in the 6.19.10 btrfs extent-map shrinker during the image
# builds, and the lane died at the 300 s idle timeout.
#
# So when a newer kernel is installed than the one running, this run stops HERE.
# It records `phase reboot-requested` for the host, enables a one-shot unit that
# re-runs this same script on the next boot, and powers off cleanly. The host
# boots the VM once more (VzRuntime: guest_stopped_verdict), and the re-run finds
# the kernel current and provisions normally. The re-run is safe because this
# script is already re-runnable (1055-e8ie re-provision). No headless unit,
# Vault or CA has started yet, so nothing has to survive the reboot (2444-ckrb).
#
# AT MOST ONE REBOOT. The flag says this run IS the resumed one. If the kernel
# is still not current then (GRUB did not pick the new entry), provisioning goes
# on, on the running kernel, and says so, rather than rebooting forever.
TILLANDSIAS_RESUME_FLAG=/var/lib/tillandsias/provision-resume
_kr_running="$(uname -r 2>/dev/null || true)"
_kr_installed="$(rpm -q --last kernel-core 2>/dev/null | head -1 | cut -d' ' -f1 || true)"
_kr_installed="${_kr_installed#kernel-core-}"
if [ -n "$_kr_running" ] && [ -n "$_kr_installed" ] && [ "$_kr_running" != "$_kr_installed" ]; then
  if [ -e "$TILLANDSIAS_RESUME_FLAG" ]; then
    echo "tillandsias-provision-reboot-skipped kernel_running=$_kr_running kernel_installed=$_kr_installed (already rebooted once; provisioning on the running kernel) $(date -u +%FT%TZ)" >> /var/log/tillandsias-provision-marker
    rm -f "$TILLANDSIAS_RESUME_FLAG"
  else
    mkdir -p /var/lib/tillandsias /usr/local/libexec
    cp -- "$0" /usr/local/libexec/tillandsias-provision.sh
    chmod 0755 /usr/local/libexec/tillandsias-provision.sh
    : > "$TILLANDSIAS_RESUME_FLAG"
    cat > /etc/systemd/system/tillandsias-provision-resume.service << 'RESUME_UNIT'
[Unit]
Description=Tillandsias: finish provisioning on the upgraded kernel (2449-kxrb)
ConditionPathExists=/var/lib/tillandsias/provision-resume
Wants=network-online.target
After=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/libexec/tillandsias-provision.sh

[Install]
WantedBy=multi-user.target
RESUME_UNIT
    systemctl daemon-reload
    systemctl enable tillandsias-provision-resume.service
    # The kernel's own console on hvc0 (1642-cc54, below) takes effect at the
    # next boot. Set it now, so the boot that builds the images reports a
    # kernel oops in console.log (2450-gkop). The 2026-11-28 oops reached no
    # host-readable log because that boot had no kernel console.
    grubby --update-kernel=ALL --args="console=hvc0" || true
    echo "tillandsias-provision-reboot-requested kernel_running=$_kr_running kernel_installed=$_kr_installed $(date -u +%FT%TZ)" >> /var/log/tillandsias-provision-marker
    { echo "tillandsias-provision-state v1"; echo "written_at $(date -u +%s)"; echo "written_at_iso $(date -u +%FT%TZ)"; echo "phase reboot-requested"; echo "kernel_running $_kr_running"; echo "kernel_installed $_kr_installed"; echo "kernel_reboot_pending yes"; } > "$PROV_STATE" 2>/dev/null || true
    sync
    systemctl poweroff --no-block
    exit 0
  fi
elif [ -e "$TILLANDSIAS_RESUME_FLAG" ]; then
  echo "tillandsias-provision-resumed kernel_running=$_kr_running $(date -u +%FT%TZ)" >> /var/log/tillandsias-provision-marker
  rm -f "$TILLANDSIAS_RESUME_FLAG"
fi

# socat is the readiness probe's only external dependency (order 740-3k4s).
#
# MEASURED, and the reason this line exists: the packet recorded "socat ships
# in the Fedora guest image built WITH_VSOCK; no new dependency is needed".
# That is true of the WINDOWS image and NOT of this one -- the VZ guest is
# plain Fedora Cloud, and the first loaded run of the probe here reported
# `socat: No such file or directory`. Inherited claims about a sibling
# platform's image are not evidence about this one.
dnf install -y podman socat
systemctl enable podman.socket
systemctl start podman.socket

# 1377-hcnv. SWAP. The guest booted with none, so a forge spilling past guest
# RAM was OOM-killed where a Linux host would swap. Two tiers, fast first:
#   zram0, 2 GiB, priority 100 (compressed RAM, via zram-generator)
#   the host's sparse vm-swap.img, priority 10, found by its virtio serial
#   (/dev/disk/by-id/virtio-tillandsias-swap) because the cidata ISO also
#   rides the bus and position is an accident of attach order.
# NON-FATAL on purpose: this script is set -e with an ERR trap that marks
# provisioning failed, and a guest without swap is degraded, not broken.
{
  dnf install -y zram-generator \
    && printf '[zram0]\nzram-size = 2048\nswap-priority = 100\n' > /etc/systemd/zram-generator.conf
  cat > /usr/local/sbin/tillandsias-swapon << 'EOF'
#!/bin/bash
dev=/dev/disk/by-id/virtio-tillandsias-swap
[ -b "$dev" ] || { echo "tillandsias-swapon: no $dev — host attached no swap image"; exit 0; }
# The host hands over a FRESH image every launch, so mkswap every boot.
# Only an already-active device is skipped (a unit restart must not mkswap
# live swap).
swapon --show=NAME --noheadings | grep -qx "$(readlink -f "$dev")" && exit 0
mkswap -L tillandsias-swap "$dev"
swapon -p 10 "$dev"
EOF
  chmod 0755 /usr/local/sbin/tillandsias-swapon
  cat > /etc/systemd/system/tillandsias-swap.service << 'EOF'
[Unit]
Description=Tillandsias guest disk swap (order 1377-hcnv)
After=dev-disk-by\x2did-virtio\x2dtillandsias\x2dswap.device
DefaultDependencies=no
Before=swap.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/sbin/tillandsias-swapon

[Install]
WantedBy=swap.target
EOF
  systemctl daemon-reload
  systemctl enable tillandsias-swap.service
  systemctl start systemd-zram-setup@zram0.service tillandsias-swap.service
} || echo "[tillandsias-provision] WARNING: guest swap setup incomplete (1377-hcnv); continuing without it" >&2

# 1642-cc54. IDENTITY DISK. The host's vm-identity.img outlives every fresh
# rootfs.img, so the Vault store kept on it (and the share the host keychain
# kept) survives a rebuild: GitHub stays signed in. Found by its virtio
# serial, like swap. FORMATTED ONLY WHEN BLANK: `blkid -p` exits 2 for "no
# signature" and anything else (a probe error) must never reformat a disk
# that holds the operator's identity. The mount point is RECORDED in
# /etc/tillandsias/identity-disk only once the disk is mounted and marked;
# headless then refuses to keep the Vault anywhere else (vault_store_root).
# NON-FATAL: without the record, the Vault stays on the rootfs as before.
# A FUNCTION WITH EXPLICIT RETURNS, not a `{ …; } || warn` group: set -e is
# suspended on the left of `||`, so a failed check inside such a group would
# NOT stop it and the record would be written over an unmounted disk.
tillandsias_identity_disk() {
  local iddev=/dev/disk/by-id/virtio-tillandsias-id
  local idmnt=/var/lib/tillandsias/identity
  local recorded=__PROVISION_STATE_GUEST_DIR__/identity-disk.recorded
  local rc=0
  # The host keeps the keychain's share across a rebuild only while this
  # record exists, so it is removed FIRST and written LAST: a provisioning
  # that cannot mount the disk leaves no stale "the store survives" claim.
  rm -f "$recorded"
  if [ ! -b "$iddev" ]; then
    echo "[tillandsias-provision] no $iddev — host attached no identity disk; the Vault stays on the rootfs (1642-cc54)" >&2
    return 0
  fi
  blkid -p "$iddev" >/dev/null 2>&1 || rc=$?
  if [ "$rc" = 2 ]; then
    mkfs.btrfs -q -L tillandsias-id "$iddev" || return 1
  elif [ "$rc" != 0 ]; then
    echo "[tillandsias-provision] blkid could not probe $iddev (rc=$rc); NOT formatting it" >&2
    return 1
  fi
  mkdir -p "$idmnt" || return 1
  grep -q "^LABEL=tillandsias-id " /etc/fstab \
    || echo "LABEL=tillandsias-id $idmnt btrfs nofail 0 0" >> /etc/fstab || return 1
  mountpoint -q "$idmnt" || mount "$idmnt" || return 1
  mountpoint -q "$idmnt" || return 1
  [ -e "$idmnt/.tillandsias-identity" ] || : > "$idmnt/.tillandsias-identity" || return 1
  # UPGRADE. A guest provisioned before this kept its store on the rootfs, and
  # a provisioning change re-runs this script on that same rootfs. Recording an
  # EMPTY disk there would start a new Vault against the keychain's existing
  # share (803-49re). Move the store instead, so the share still opens it and
  # no sign-in is lost. The Vault is stopped first (headless may be running from
  # boot; provisioning starts it again below); the copy lands under a temporary
  # name and is renamed, so a half copy is never taken for a store. The rootfs
  # copy is left as it was.
  local old=/root/.cache/tillandsias
  if [ -d "$old/vault-data" ] && [ ! -e "$idmnt/vault-data" ]; then
    systemctl stop tillandsias-headless.service 2>/dev/null || true
    podman stop -t 30 tillandsias-vault >/dev/null 2>&1 || true
    rm -rf "$idmnt/vault-data.moving"
    cp -a "$old/vault-data" "$idmnt/vault-data.moving" || return 1
    mv "$idmnt/vault-data.moving" "$idmnt/vault-data" || return 1
    if [ -d "$old/vault-audit" ] && [ ! -e "$idmnt/vault-audit" ]; then
      cp -a "$old/vault-audit" "$idmnt/vault-audit" || true
    fi
    echo "[tillandsias-provision] moved the Vault store from the rootfs onto the identity disk (1642-cc54)" >&2
  fi
  mkdir -p /etc/tillandsias || return 1
  echo "$idmnt" > /etc/tillandsias/identity-disk || return 1
  : > "$recorded" || return 1
}
tillandsias_identity_disk || echo "[tillandsias-provision] WARNING: identity disk setup incomplete (1642-cc54); the Vault stays on the rootfs and sign-ins will not survive a rebuild" >&2

# Mount host ~/src via virtio-fs when the VZ config provides the home-src tag.
# PERSISTED via /etc/fstab (2026-07-10 attended-smoke finding): cloud-init
# runs first boot only, so a mount issued here evaporates on every
# subsequent boot — the guest then scans an empty /home/forge/src
# (EnumerateLocalProjects returns []) and fetch-headless.sh can't see the
# staged guest binary. nofail keeps boots green when the VZ config omits
# the share.
mkdir -p /home/forge/src
if ! grep -q "^home-src " /etc/fstab; then
  echo "home-src /home/forge/src virtiofs nofail 0 0" >> /etc/fstab
fi
if ! mountpoint -q /home/forge/src; then
  mount -t virtiofs home-src /home/forge/src || true
fi

# Mount the guest-binary staging share (order 1019-ivia). Persisted for the
# same reason as home-src above: cloud-init runs on first boot only, and a
# mount issued here would evaporate on every later boot — after which
# fetch-headless.sh finds nothing staged and falls back to downloading a
# pinned release, which looks like a working boot running the wrong headless.
# READ-ONLY: the guest installs FROM here and never writes back.
mkdir -p /var/lib/tillandsias/guest-bin
if ! grep -q "^guest-bin " /etc/fstab; then
  echo "guest-bin /var/lib/tillandsias/guest-bin virtiofs ro,nofail 0 0" >> /etc/fstab
fi
if ! mountpoint -q /var/lib/tillandsias/guest-bin; then
  mount -t virtiofs -o ro guest-bin /var/lib/tillandsias/guest-bin || true
fi

# Mount the host-backed model cache (order 804-deux). Same fstab reasoning as
# home-src above. This is the path the inference container binds as
# /home/ollama/.ollama/models, and it holds BOTH the model blobs and the
# `.tools` engine payload (llama-server, libggml, libllama) — without which
# /api/version answers while every /api/generate returns HTTP 500, which was
# the order-406 root cause.
#
# Living on a host share rather than inside rootfs.img is the entire point:
# before this, every VM-directory deletion forced a ~2.47 GB re-download, and
# the Metal lane exists to justify models far larger than the 379 MiB one that
# floor assumes. nofail keeps boots green on a tray that predates the share.
mkdir -p /root/.cache/tillandsias/models
if ! grep -q "^model-cache " /etc/fstab; then
  echo "model-cache /root/.cache/tillandsias/models virtiofs nofail 0 0" >> /etc/fstab
fi
if ! mountpoint -q /root/.cache/tillandsias/models; then
  mount -t virtiofs model-cache /root/.cache/tillandsias/models || true
fi

# Create directory
mkdir -p /usr/local/lib/tillandsias

# Write fetch-headless.sh
cat > /usr/local/lib/tillandsias/fetch-headless.sh << 'EOF'
#!/usr/bin/env bash
set -euo pipefail
DEST="/usr/local/bin/tillandsias-headless"
STAGED="/var/lib/tillandsias/guest-bin/tillandsias-headless"
if [[ -x "$STAGED" ]]; then
  install -D -m 0755 "$STAGED" "$DEST"
  # 1049-c6xa. SAY SO. Every other line in this script is on a failure branch,
  # so a boot log with no [tillandsias-fetch] line was equally consistent with
  # "staged and succeeded" and "never ran" — and those call for opposite next
  # steps. That ambiguity blocked a live diagnosis: a guest that booted fine
  # (Fedora 44, network up, login prompt) never reached Ready, and the log
  # could not say whether the host-staged binary had been installed at all.
  #
  # The identity comes from the provenance sidecar the tray writes beside the
  # binary, so the line CHANGES PER BUILD rather than merely proving the unit
  # ran: two consecutive boots staging different binaries are distinguishable,
  # which "installed ok" alone would not be. Missing or unreadable sidecar
  # degrades to `provenance=unavailable` rather than failing the install —
  # the binary is in place either way and refusing the boot over a missing
  # log field would be the worse trade.
  PROV="${STAGED}.provenance.json"
  if [[ -r "$PROV" ]]; then
    prov="$(tr -d ' \n\t' < "$PROV")"
  else
    prov="provenance=unavailable"
  fi
  echo "[tillandsias-fetch] staged_binary=installed src=$STAGED dest=$DEST $prov" >&2
  exit 0
fi
# 701-iu9b TRAP 1. Say WHY the staged binary was not used, and distinguish the
# two causes — they call for opposite responses and used to be indistinguishable
# because this path printed nothing at all.
#
# `findmnt` rather than `mountpoint`: findmnt is verified present in this guest
# (used to read the share during the 2026-08-18 instrumented boot), and under
# `set -euo pipefail` a MISSING mountpoint binary would make `! mountpoint -q`
# succeed and report "not mounted" for a share that is fine.
if ! findmnt -n /var/lib/tillandsias/guest-bin >/dev/null 2>&1; then
  echo "[tillandsias-fetch] staged_binary=unreachable reason=share-not-mounted path=$STAGED" >&2
  echo "[tillandsias-fetch]   /var/lib/tillandsias/guest-bin is not mounted yet, so the host-staged binary is invisible to this unit." >&2
else
  echo "[tillandsias-fetch] staged_binary=absent path=$STAGED" >&2
fi
if [[ -x "$DEST" ]]; then
  echo "[tillandsias-fetch] keeping the EXISTING $DEST — it may be OLDER than what the host staged (701-iu9b)." >&2
  exit 0
fi
ARCH="$(uname -m)"
URL="https://github.com/8007342/tillandsias/releases/latest/download/tillandsias-headless-${ARCH}-unknown-linux-musl"
TMP="$(mktemp)"
trap 'rm -f "$TMP"' EXIT
curl --fail --location --retry 5 --retry-delay 3 --connect-timeout 20 --output "$TMP" "$URL"
install -D -m 0755 "$TMP" "$DEST"
EOF
chmod 0755 /usr/local/lib/tillandsias/fetch-headless.sh

# Write headless-preflight.sh
cat > /usr/local/lib/tillandsias/headless-preflight.sh << 'EOF'
#!/usr/bin/env bash
set -euo pipefail
DEST="/usr/local/bin/tillandsias-headless"
if [[ ! -x "$DEST" ]]; then
  echo "[tillandsias-preflight] headless_binary=missing"
  exit 1
fi
echo "[tillandsias-preflight] headless_binary=ok"
if [[ ! -e /dev/vsock ]]; then
  echo "[tillandsias-preflight] vsock_device=missing"
  exit 1
fi
echo "[tillandsias-preflight] vsock_device=present"
if [[ -S /run/podman/podman.sock ]]; then
  echo "[tillandsias-preflight] podman_socket=present"
else
  echo "[tillandsias-preflight] podman_socket=missing"
fi
if systemctl is-active --quiet podman.socket; then
  echo "[tillandsias-preflight] podman_socket_unit=active"
else
  echo "[tillandsias-preflight] podman_socket_unit=inactive"
fi
EOF
chmod 0755 /usr/local/lib/tillandsias/headless-preflight.sh

# ORDER 1059-yekz. FORWARD THE JOURNAL TO THE DEVICE THE HOST ACTUALLY READS.
#
# Every unit below already sets StandardOutput=journal+console, and NONE of that
# output has ever reached the host's console.log. The units are not at fault and
# neither is the host capture; the two ends name DIFFERENT DEVICES.
#
# MEASURED in a running guest 2026-09-05:
#   /proc/cmdline .... console=tty1 console=ttyAMA0,115200n8
#   /proc/consoles ... tty1 -WU (EC p) 4:1     <- tty1 is the ONLY registration
#   the getty ........ serial-getty@hvc0.service
# ttyAMA0 is named on the cmdline and never registers, because VZ provides a
# VIRTIO console (hvc0), not an ARM PL011 UART. So `console` resolves to tty1,
# while the host captures hvc0 — which no console= argument names.
#
# PROVED WITH A TWO-SIDED WRITE, same guest, same instant, one variable:
#   echo ... > /dev/console  (tty1) -> reached the host's console.log 0 times
#   echo ... > /dev/hvc0            -> reached it 1 time
#
# AND THE OUTPUT EXISTED ALL ALONG — `journalctl -u tillandsias-headless-fetch`
# carries the staged_binary line for every boot. So this was never "the unit
# produced nothing"; it was "the unit produced it and it went somewhere no one
# reads", which are different defects with different fixes.
#
# WHY journald FORWARDING RATHER THAN console=hvc0 ON THE CMDLINE. The host uses
# VZEFIBootLoader, so the kernel command line comes from the image's GRUB and not
# from us; changing it means editing grub in the guest and rebooting. Forwarding
# the journal is one file, needs no reboot, and covers EVERY unit rather than the
# two we happen to own — including systemd's own messages, which is what makes a
# hung boot legible at all.
#
# MEASURED BEFORE AND AFTER on this host: console.log carried 0 systemd unit
# lines across 98 accumulated boots (~690 bytes/boot, only the getty's OSC 3008
# record and the login banner — statistically identical to the 653 bytes macneo
# captured on a guest that never reached Ready). With this drop-in it carries
# systemd[1] unit output.
mkdir -p /etc/systemd/journald.conf.d
cat > /etc/systemd/journald.conf.d/99-tillandsias-console.conf << 'EOF'
[Journal]
ForwardToConsole=yes
TTYPath=/dev/hvc0
MaxLevelConsole=info
EOF
systemctl restart systemd-journald || true

# ORDER 1642-cc54. THE KERNEL'S OWN MESSAGES REACH hvc0 TOO, from the next boot.
# The journal forward above stops when journald stops, so the last phase of a
# shutdown (systemd-shutdown unmounting, swapoff, the kernel's power-off) never
# reached console.log. MEASURED 2026-10-12: a tray Quit whose guest printed
# "Shutting down." 12 s after the request still left VZ short of Stopped for
# ~53 s more, and nothing on the console said where those seconds went.
# console=hvc0 is appended LAST, so /dev/console is hvc0: kernel and
# systemd-shutdown messages are captured. It takes effect at the next boot,
# which is why the journal forward above stays.
grubby --update-kernel=ALL --args="console=hvc0" || true

# ORDER 2029-b87w. KERNEL FAULT REPORTS GO TO hvc0 DIRECTLY, NOT ONLY VIA
# JOURNALD. console=hvc0 above routes the kernel's console, but at the default
# console loglevel (4) the "segfault at ... ip ..." lines are KERN_INFO and are
# dropped from the console; they reached console.log only through journald,
# which is exactly what stops answering when the guest wedges (the 2026-11-07
# folio/btrfs hang). Console loglevel 7 prints INFO and above; fatal signals
# are reported by the kernel itself; a task blocked 60 s prints its stack.
# Effective now (sysctl --system) and on every later boot.
cat > /etc/sysctl.d/90-tillandsias-console.conf << 'EOF'
kernel.printk = 7 4 1 7
kernel.print-fatal-signals = 1
kernel.hung_task_timeout_secs = 60
kernel.hung_task_warnings = 20
EOF
sysctl --system >/dev/null 2>&1 || true

# ORDER 1642-cc54. A CLEAN POWER-OFF THE HOST CAN TRUST.
# MEASURED 2026-10-12 (console=hvc0 + initcall_debug, three tray quits): the
# guest's systemd-shutdown synced, unmounted every filesystem, remounted /
# read-only and printed "Powering off." ~11 s after the request; the kernel
# then shut down every virtio device and stalled, and VZ read Running until
# the 60 s drain force-stopped it. The disk is clean from that point on.
# So the systemd-shutdown hook below (run after the unmount, before the
# power-off) writes this boot's token to hvc0, and the host finishes the stop
# at once. The token comes from the host per boot through cidata, into a
# root-only file on /run, so a guest cannot declare itself clean early or
# with another boot's token: the host honours it only after its own request.
cat > /usr/local/lib/tillandsias/load-shutdown-token.sh << 'EOF'
#!/bin/sh
set -eu
umask 077
mkdir -p /run/tillandsias/cidata
mount -o ro /dev/disk/by-label/CIDATA /run/tillandsias/cidata
cp /run/tillandsias/cidata/tillandsias-shutdown-token /run/tillandsias/shutdown-token || true
umount /run/tillandsias/cidata
rmdir /run/tillandsias/cidata
EOF
chmod 0755 /usr/local/lib/tillandsias/load-shutdown-token.sh
cat > /etc/systemd/system/tillandsias-shutdown-token.service << 'EOF'
[Unit]
Description=Load this boot's clean power-off token (1642-cc54)
After=local-fs.target
[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/lib/tillandsias/load-shutdown-token.sh
StandardOutput=journal+console
StandardError=journal+console
[Install]
WantedBy=multi-user.target
EOF
systemctl enable --now tillandsias-shutdown-token.service || true
mkdir -p /usr/lib/systemd/system-shutdown
cat > /usr/lib/systemd/system-shutdown/tillandsias-clean-off << 'EOF'
#!/bin/sh
# systemd-shutdown runs this after every filesystem is unmounted and / is
# read-only, just before it powers off (1642-cc54). The leading newline keeps
# the line clear of any terminal escape the getty left on hvc0.
t=$(cat /run/tillandsias/shutdown-token 2>/dev/null) || exit 0
[ -n "$t" ] || exit 0
printf '\ntillandsias-clean-off:%s\n' "$t" > /dev/hvc0
EOF
chmod 0755 /usr/lib/systemd/system-shutdown/tillandsias-clean-off

# Write tillandsias-headless-fetch.service
cat > /etc/systemd/system/tillandsias-headless-fetch.service << 'EOF'
[Unit]
Description=Ensure tillandsias-headless is present
After=network-online.target
Wants=network-online.target
After=var-lib-tillandsias-guest\x2dbin.mount
Before=tillandsias-headless.service
[Service]
Type=oneshot
RemainAfterExit=yes
Environment=HOME=/root
ExecStart=/usr/local/lib/tillandsias/fetch-headless.sh
TimeoutStartSec=300s
StandardOutput=journal+console
StandardError=journal+console
[Install]
WantedBy=multi-user.target
EOF

# Write tillandsias-headless.service
cat > /etc/systemd/system/tillandsias-headless.service << 'EOF'
[Unit]
Description=Tillandsias headless (in-VM vsock control wire)
After=network-online.target podman.socket tillandsias-headless-fetch.service
Wants=network-online.target podman.socket
Requires=tillandsias-headless-fetch.service
# Bound the restart loop (735-ewzp): a daemon that can never start should end
# in `failed`, loudly and once, not restart every two seconds forever. These
# two directives belong to the unit section, NOT the service section -- systemd
# silently ignores them in the latter, which is the same
# looks-configured-does-nothing shape 740-3k4s exists to remove. The section
# names are spelled out here rather than bracketed on purpose: a bracketed
# token in a comment is indistinguishable from a real section header to the
# scans that check this file, and the windows unit was bitten by exactly that
# (601-462g).
StartLimitIntervalSec=120
StartLimitBurst=3
[Service]
Type=exec
ExecStartPre=/usr/local/lib/tillandsias/headless-preflight.sh
Environment=HOME=/root
# XDG_RUNTIME_DIR must match the value the tray's control-wire exec preamble
# exports for guest login/satisfier processes (macos-tray diagnose.rs github
# login lane). The order-232 per-resource flocks live under
# $XDG_RUNTIME_DIR/tillandsias-locks; if this unit leaves the variable unset,
# resource_lock::lock_dir() falls back to /tmp/tillandsias-locks-0 while the
# exec'd satisfier locks under /run/user/0/tillandsias-locks — two disjoint
# lock namespaces, and the vault name-in-use race (order 259) reproduces on
# every fresh-VM first login. Verified live 2026-07-09 on macOS.
Environment=XDG_RUNTIME_DIR=/run/user/0
Environment=TILLANDSIAS_VAULT_API_BASE_URL=https://vault:8200
Environment=TILLANDSIAS_SECURE_CONTROL_WIRE=__SECURE_CONTROL_WIRE__
# 1430-rnpd: the guest may power itself off when the tray asks it to stop.
# The headless refuses that action without this opt-in, so no other host or
# guest (WSL included) can be powered off by it.
Environment=TILLANDSIAS_GUEST_POWEROFF=1
ExecStart=/usr/local/bin/tillandsias-headless --listen-vsock 42420
Restart=on-failure
RestartSec=2s
StandardOutput=journal+console
StandardError=journal+console
[Install]
WantedBy=multi-user.target
EOF

# Write headless-ready.sh -- the BOUND-LISTENER assertion (order 740-3k4s).
#
# Everything above this point tests proxies. `headless-preflight.sh` reports
# `vsock_device=present` from /dev/vsock, which vsock_loopback alone provides;
# systemd reports `active (running)` from a process that is alive. 735-ewzp
# found a guest where both were green, `--listen-vsock 42420` was on the
# command line, and NOTHING WAS BOUND -- the host saw a seven-and-a-half minute
# timeout. This connects to the port and sees whether anything accepts.
cat > /usr/local/lib/tillandsias/headless-ready.sh << 'READYEOF'
__READY_SCRIPT__
READYEOF
chmod 0755 /usr/local/lib/tillandsias/headless-ready.sh

# The probe reaches CID 1 (VMADDR_CID_LOCAL), which needs vsock_loopback. Load
# it and SAY which way it went: `modprobe` alone can no-op on a kernel that
# lacks the module and leave a silent gap for the probe to find minutes later.
# An unavailable module does NOT fail provisioning -- the host wire does not use
# loopback, so the honest verdict is the probe's INDETERMINATE, not a dead VM.
__VSOCK_LOOPBACK_SNIPPET__

# Write tillandsias-headless-ready.service -- deliberately its OWN oneshot unit
# and NOT an ExecStartPost on the daemon (order 757-4hdt). As an ExecStartPost
# this same script stopped a healthy daemon on every cold boot: a control
# process that fails there STOPS the service it was measuring, and
# Restart=on-failure then began the same minutes-long work again. A probe that
# can kill the process it measures is not a check. Failing here leaves the
# daemon untouched and still shows up in `systemctl --failed` and the journal.
cat > /etc/systemd/system/tillandsias-headless-ready.service << 'EOF'
__READY_UNIT__EOF

# Reload and enable services
systemctl daemon-reload
systemctl enable tillandsias-headless-fetch.service tillandsias-headless.service tillandsias-headless-ready.service
# 1055-e8ie. A START THAT FAILS AGAINST UNITS THAT ARE ALREADY RUNNING MUST
# NOT KILL PROVISIONING. Under `set -e` this line aborted the whole script and
# everything below it — including the readiness start on the next line — never
# ran, so the guest could not report phase Ready and the host waited 300 s.
# MEASURED: on the failing boot BOTH units had already reached active seconds
# earlier (fetch Starting->Finished, headless Starting->Started with preflight
# all ok) and this start still returned 1.
#
# On a FIRST provision the units are not enabled at boot, so this start is
# what brings them up and a genuine failure here must still be fatal. On a
# RE-provision they were enabled already, systemd started them from
# WantedBy=multi-user.target, and this start races that.
#
# So: try, and on failure ASK WHETHER THEY ARE ACTUALLY RUNNING. Active means
# the start was redundant — say so and continue. Not active means a real
# failure — report it and let `set -e` stop us. This distinguishes the two
# instead of treating them alike, which is what the silent abort did.
if ! systemctl start tillandsias-headless-fetch.service tillandsias-headless.service; then
  if systemctl is-active --quiet tillandsias-headless.service; then
    echo "[tillandsias-provision] systemctl start returned non-zero but the units are ACTIVE — redundant start, continuing (1055-e8ie)" >&2
  else
    echo "[tillandsias-provision] FATAL: units are not active after an explicit start (1055-e8ie)" >&2
    systemctl status tillandsias-headless-fetch.service tillandsias-headless.service --no-pager >&2 || true
    false
  fi
fi
# Started last and NOT waited on: it is an assertion about the daemon, so it
# must not gate the provisioning that produced the daemon.
systemctl start --no-block tillandsias-headless-ready.service

# ORDER 1055-e8ie. THE COMPLETION RECORD — the last statement of the script.
#
# This is what makes start-without-completion mean something. Without it the
# three states below are ONE artefact, a start line and nothing else:
#   the script ran to completion
#   the script died without the ERR trap firing (set -e has many such
#     contexts: conditions, && chains, subshell edges)
#   the script died and the trap fired but the write did not reach disk
# Absence of failure is not evidence of success. MEASURED on macneo
# 2026-09-05: a guest that never reached Ready, whose marker showed a start at
# 19:35:18Z and no failure, and which could not be told apart from a guest
# that provisioned perfectly.
#
# ORDER 1084-x8ya. THE GUEST HASHES ITS OWN BINARY AND TELLS THE HOST.
#
# The question that host could not ask: does the binary the guest is actually
# RUNNING match the one the host staged. Every host-side path to it is closed —
# order 272 masks every sshd surface, `--exec-guest` rides the control wire
# that is down in exactly this failure, and macOS cannot mount the guest's
# ext4. Scanning the raw disk image cannot answer it either: version strings do
# not discriminate (the current binary carries five copies of the OLD version
# string) and 79e3ca876, which flipped the wire to encrypted-by-default, adds
# no string literal that reaches the shipped artefact at all. A change that
# flips a default cannot be dated by scanning for strings.
#
# So the guest reports it, over the one channel that survives a dead wire: the
# provision-state share. A sha256 the host can compare against the staged
# provenance answers version skew in one line, and it costs one hash of a
# ~13 MB file at the very end of provisioning.
#
# ABSENT IS RECORDED AS ABSENT. If the binary is not there, that is the answer
# and it must not be silently omitted — an omitted field reads as "not
# measured" and this one would be the whole finding.
GUEST_BIN_SHA=absent
if [ -r /usr/local/bin/tillandsias-headless ]; then
  GUEST_BIN_SHA="$(sha256sum /usr/local/bin/tillandsias-headless 2>/dev/null | cut -d' ' -f1)"
  [ -n "$GUEST_BIN_SHA" ] || GUEST_BIN_SHA=unreadable
fi

# ORDER 1084-x8ya CRITERION 3. WHETHER THE DAEMON IS RUNNING, RECORDED HERE
# BECAUSE THE HOST CANNOT ASK.
#
# The handshake fails with `noise: input error`, which is snow's SIZE error
# (Error::Input) and not its crypto error (Error::Decrypt / Error::Dh). A
# response too short to hold the ephemeral key is what an ABSENT or CLOSED
# listener produces, so "is anything listening" became the live question and
# the host has no way to ask it: order 272 makes the wire the only channel and
# the wire is the thing that is down.
#
# `is-active` EXITS NON-ZERO FOR A UNIT THAT IS NOT ACTIVE, which is a normal
# answer and not an error. `|| true` keeps it from tripping `set -e` and the
# ERR trap, which would convert this diagnostic into the abort it exists to
# explain.
#
# INACTIVE IS NOT FAILED, AND THIS RECORD MUST NOT CONFLATE THEM. The literal
# systemctl word is written verbatim — active, inactive, activating, failed —
# because collapsing them is exactly the loss that cost this packet eight
# hours. `tillandsias-headless-ready.service` in particular was started
# `--no-block` a few lines above, so `activating` or `inactive` for it AT THIS
# INSTANT is EXPECTED and says nothing is wrong.
HEADLESS_STATE="$(systemctl is-active tillandsias-headless.service 2>/dev/null || true)"
[ -n "$HEADLESS_STATE" ] || HEADLESS_STATE=unknown

# `inactive` IS TWO STATES AND is-active CANNOT TELL THEM APART. A unit that
# NEVER STARTED and one that started, bound 42420 and DIED both print
# `inactive`. Recording only that word reproduces, one level down and inside
# the instrument built to expose it, the exact conflation this packet exists to
# punish.
#
# THE DISTINCTION IS THE POINT, not tidiness. `noise: input error` is snow's
# SIZE error, which is what an absent OR closed listener produces — so "did the
# daemon die" and "did it never run" are different explanations of the same
# handshake failure, and this field exists to say which.
#
# These four survive the exit that `is-active` forgets:
#   ExecMainStartTimestamp  EMPTY means it never started. Non-empty means it
#                           ran, whatever it says now.
#   ExecMainStatus          the exit code it died with.
#   Result                  systemd's own verdict (success, exit-code, signal,
#                           timeout...).
#   NRestarts               whether it flapped rather than simply stopping.
# Recorded VERBATIM and uninterpreted, same rule as the state word. Empty is
# written as `empty` rather than omitted: an omitted field reads as
# "not measured", and here the empty value IS the finding.
_show() {
  v="$(systemctl show -p "$1" --value tillandsias-headless.service 2>/dev/null || true)"
  [ -n "$v" ] || v=empty
  printf '%s' "$v"
}
HEADLESS_START_TS="$(_show ExecMainStartTimestamp)"
HEADLESS_EXIT_STATUS="$(_show ExecMainStatus)"
HEADLESS_RESULT="$(_show Result)"
HEADLESS_NRESTARTS="$(_show NRestarts)"
READY_STATE="$(systemctl is-active tillandsias-headless-ready.service 2>/dev/null || true)"
[ -n "$READY_STATE" ] || READY_STATE=unknown

# A BOUNDED excerpt, prefixed per line so a multi-line value cannot be mistaken
# for further records by anything parsing this file line-wise.
HEADLESS_LOG="$(journalctl -u tillandsias-headless.service -n 20 --no-pager 2>/dev/null | sed 's/^/log /' || true)"

# Order 2352-pvcm. KERNEL REBOOT PENDING IS EXPECTED, AND SAID. The 1925-gupg
# upgrade above installs the newest kernel-core, but the guest keeps running the
# kernel it booted until its next COLD boot (EFI -> GRUB picks the newest entry);
# provisioning runs once, on the first boot. The tray's quit is a cold stop, so the
# next launch boots the new kernel. Recorded here so the host can say so instead of
# leaving an installed/running mismatch for a smoke to find (v56.11.24.1 finding 3).
# Since 2449-kxrb the first run reboots into the new kernel before reaching this
# point, so `yes` here now means that one reboot did not boot the new kernel.
KERNEL_RUNNING="$(uname -r 2>/dev/null || true)"; [ -n "$KERNEL_RUNNING" ] || KERNEL_RUNNING=unknown
KERNEL_INSTALLED="$(rpm -q --last kernel-core 2>/dev/null | head -1 | cut -d' ' -f1 || true)"
KERNEL_INSTALLED="${KERNEL_INSTALLED#kernel-core-}"; [ -n "$KERNEL_INSTALLED" ] || KERNEL_INSTALLED=unknown
KERNEL_REBOOT_PENDING=unknown
if [ "$KERNEL_INSTALLED" != unknown ] && [ "$KERNEL_RUNNING" != unknown ]; then
  if [ "$KERNEL_INSTALLED" = "$KERNEL_RUNNING" ]; then KERNEL_REBOOT_PENDING=no; else KERNEL_REBOOT_PENDING=yes; fi
fi

# Order 2352-pvcm. THE IN-GUEST MARKER GETS ITS COMPLETION LINE. It carried start,
# upgrade and FAILED lines and never a completion, so a guest at Ready read exactly
# like one that stopped after the upgrade (v56.11.24.1 smoke, finding 3). Best-effort
# and BEFORE the state record below, which stays the last statement.
echo "tillandsias-provision-complete kernel_running=$KERNEL_RUNNING kernel_installed=$KERNEL_INSTALLED kernel_reboot_pending=$KERNEL_REBOOT_PENDING $(date -u +%FT%TZ)" >> /var/log/tillandsias-provision-marker 2>/dev/null || true

# Written LAST on purpose. Anything after it could fail while the record says
# complete, which would be a fresh instance of this packet's defect.
{ echo "tillandsias-provision-state v1"; echo "written_at $(date -u +%s)"; echo "written_at_iso $(date -u +%FT%TZ)"; echo "phase complete"; echo "guest_binary_sha256 $GUEST_BIN_SHA"; echo "kernel_running $KERNEL_RUNNING"; echo "kernel_installed $KERNEL_INSTALLED"; echo "kernel_reboot_pending $KERNEL_REBOOT_PENDING"; echo "headless_service_state $HEADLESS_STATE"; echo "headless_exec_main_start_timestamp $HEADLESS_START_TS"; echo "headless_exec_main_status $HEADLESS_EXIT_STATUS"; echo "headless_result $HEADLESS_RESULT"; echo "headless_nrestarts $HEADLESS_NRESTARTS"; echo "ready_service_state $READY_STATE"; echo "ready_service_state_note started --no-block; not-yet-active here is EXPECTED"; [ -n "$HEADLESS_LOG" ] && printf '%s\n' "$HEADLESS_LOG"; } > "$PROV_STATE" 2>/dev/null || true
"#
    .replace("__SECURE_CONTROL_WIRE__", secure_control_wire)
    // ORDER 1055-e8ie. Substituted rather than interpolated: this script is a
    // raw string, so a `{}`-style placeholder would ship literally into the
    // guest. Caught before it shipped by checking how the existing parameter
    // is substituted rather than assuming format!.
    .replace("__PROVISION_STATE_GUEST_DIR__", PROVISION_STATE_GUEST_DIR)
    .replace("__PROVISION_STATE_SHARE_TAG__", PROVISION_STATE_SHARE_TAG)
    .replace("__READY_SCRIPT__", crate::readiness::READY_SCRIPT)
    .replace(
        "__VSOCK_LOOPBACK_SNIPPET__",
        crate::readiness::vsock_loopback_provision_snippet(),
    )
    .replace("__READY_UNIT__", &crate::readiness::ready_unit(42420))
}

// `provision_user_data` is macos-gated, so its test shim must be too — an
// ungated #[cfg(test)] here breaks every Linux/Windows `cargo test` build.
#[cfg(all(test, target_os = "macos"))]
pub(crate) fn provision_user_data_for_test() -> String {
    provision_user_data("off")
}

fn model_cache_dir() -> std::path::PathBuf {
    std::env::var_os("HOME")
        .map(std::path::PathBuf::from)
        .unwrap_or_else(|| std::path::PathBuf::from("/tmp"))
        .join("Library/Caches/tillandsias/models")
}

/// Smallest guest we will BOOT. Not a floor that raises the allocation — the
/// distinction is the whole of 978-juw4. The old `GUEST_FLOOR_MEMORY_BYTES`
/// was applied as the lower bound of a `clamp()`, so on any host below 10 GiB
/// (6 GiB reserve + 4 GiB floor) it silently raised the guest back ABOVE what
/// `HOST_RESERVED_MEMORY_BYTES` had just computed, defeating the reserve on
/// exactly the hosts the reserve exists to protect. Its rationale was that a
/// small host "keeps exactly the behaviour it had" — but no host below 10 GiB
/// had ever run this code (macneo, 8 GiB, was the first), so it preserved
/// continuity for a population of size zero while over-committing a real
/// machine into swap.
///
/// This constant instead makes the reserve authoritative and turns an
/// unaffordable host into a LOUD REFUSAL rather than a quiet over-allocation:
/// below this the forge cannot run, and saying so beats booting a guest that
/// dies under its first container build.
const GUEST_MIN_VIABLE_MEMORY_BYTES: u64 = 2 * 1024 * 1024 * 1024;

/// RAM left to the host: macOS itself, the tray, WindowServer, and whatever the
/// operator is actually doing on the machine they are also running a forge on.
/// A VM that boots by swapping its host is worse than a smaller VM.
///
/// LOWERED 6 GiB -> 4 GiB BY OPERATOR RULING 2026-09-16, and this partially
/// reverses 978-juw4 — say so plainly rather than letting a future reader
/// discover it. That order lowered the 8 GiB host (macneo) from a 4 GiB guest
/// to 2 GiB, on the argument that the reserve must be authoritative and a
/// 4 GiB guest on an 8 GiB Mac over-commits the host into swap. The ruling
/// restores 4 GiB there, citing later findings and testing on other clients.
///
/// WHAT IS PRESERVED, deliberately: 978-juw4's STRUCTURE. The reserve is still
/// authoritative and is still never overridden upward — there is no lower
/// clamp, so a host too small to afford a viable guest still reaches the LOUD
/// REFUSAL in `start()` instead of quietly over-allocating. Only the reserve's
/// VALUE changed. The alternative reading of the ruling — drop the reserve and
/// size purely as `min(host/2, cap)` — yields the same two numbers the operator
/// named but discards that refusal path, so it was not taken.
const HOST_RESERVED_MEMORY_BYTES: u64 = 4 * 1024 * 1024 * 1024;

/// Hard ceiling on the guest, INDEPENDENT OF HOW LARGE THE HOST IS. Operator
/// ruling 2026-09-16: 8 GiB maximum for any host of 16 GiB or more.
///
/// The reasoning is a platform asymmetry, not a forge requirement. macOS cannot
/// be a first-class citizen here the way the other lanes are: Virtualization
/// .framework's memory management is not as transparent as WSL2's, and nowhere
/// near the near-nil overhead of native podman on the Linux kernel. Memory
/// handed to a VZ guest is therefore much more expensive to the host than the
/// same number on the other two platforms, so the ceiling is set by what macOS
/// can afford to lose rather than by what the guest could use.
///
/// This lowers the cap from 32 GiB. Under the old value a 128 GiB host was
/// sized to a 64-GiB-halved, 32-GiB-capped guest; it now gets 8 GiB, as does
/// every host at or above 16 GiB.
const GUEST_MAX_MEMORY_BYTES: u64 = 8 * 1024 * 1024 * 1024;

fn host_logical_cores() -> usize {
    std::thread::available_parallelism()
        .map(|n| n.get())
        .unwrap_or(2)
}

/// Host physical RAM in bytes, via `sysctl hw.memsize`.
///
/// On failure this returns 8 GiB rather than 0: 0 would drive `guest_sizing`
/// to the floor, which is the correct SHAPE of the fallback, and 8 GiB reaches
/// the same floor while keeping the reported number plausible in the log line.
/// Read once per VM start, not per frame, so a subprocess is the right cost for
/// avoiding a `libc`/`sysctlbyname` dependency in this crate.
#[cfg(target_os = "macos")]
fn host_memory_bytes() -> u64 {
    std::process::Command::new("/usr/sbin/sysctl")
        .args(["-n", "hw.memsize"])
        .output()
        .ok()
        .filter(|o| o.status.success())
        .and_then(|o| String::from_utf8(o.stdout).ok())
        .and_then(|s| s.trim().parse::<u64>().ok())
        .filter(|n| *n > 0)
        .unwrap_or(8 * 1024 * 1024 * 1024)
}

/// Host-headroom-aware guest sizing — a PURE function of the host's shape, so a
/// measurement taken on any host is reproducible from the two numbers it names
/// (798-q4m9 / 807-bjjv comparability, preserved without re-pinning the size).
///
/// MEMORY: half the host, less whatever `HOST_RESERVED_MEMORY_BYTES` demands,
/// capped at `GUEST_MAX_MEMORY_BYTES` and rounded down to a whole GiB. The two
/// points the 2026-09-16 operator ruling names both fall out of that policy
/// rather than being special-cased: an 8 GiB host yields 4 GiB (half is 4, the
/// 4 GiB reserve also allows 4), and every host at or above 16 GiB yields
/// 8 GiB (the cap binds). The 16 GiB M5 of 919-jii2 is unchanged at 8 GiB. The RESERVE IS AUTHORITATIVE: it
/// is never overridden upward, which is what 978-juw4 fixed. The result may
/// therefore come out below `GUEST_MIN_VIABLE_MEMORY_BYTES` on a host that is
/// simply too small; `start()` refuses loudly in that case rather than booting.
///
/// CPU: 80% of logical cores, always leaving the host at least one core where
/// there is one to leave. On a 10-core host that is 8, unchanged. The old vCPU
/// floor of 4 had the same defect as the memory floor — on a 4-core host it
/// handed the guest every core the host had.
fn guest_sizing(host_cores: usize, host_memory: u64) -> (usize, u64) {
    let half = host_memory / 2;
    let after_reserve = host_memory.saturating_sub(HOST_RESERVED_MEMORY_BYTES);
    // No lower clamp: the reserve wins (978-juw4). `min` with the cap only.
    let memory = half.min(after_reserve).min(GUEST_MAX_MEMORY_BYTES);
    let memory = memory / (1024 * 1024 * 1024) * (1024 * 1024 * 1024);

    let scaled = host_cores * 8 / 10;
    // Leave the host a core wherever there is one to leave; a 1-core host
    // still gets 1 rather than 0.
    let ceiling = host_cores.saturating_sub(1).max(1);
    let cpus = scaled.max(1).min(ceiling);
    (cpus, memory)
}

#[cfg(target_os = "macos")]
/// SHA-256 of the staged guest binary, recomputed on every VM start.
///
/// MEASURED AND DELIBERATELY LEFT ALONE (order 690-pz68, macOS 2026-08-29).
/// This is the site that packet nominates as its first landable slice, on the
/// grounds that it is "the only one of the four an operator feels on every
/// launch". Measured on this host before changing anything: the staged binary
/// is 13.2 MB and read-plus-hash takes 4.5 ms (best of five, warm cache),
/// against a measured warm boot of ~9.5 s (689-eux9). That is 0.05% of a boot.
/// Even at a pessimistic 200 MB/s cold read the whole file is ~66 ms, still
/// under 1% — that bound is an argument, not a measurement, and is labelled so.
///
/// The packet's third criterion asks for this to be cached against
/// (path, mtime, len) or moved off the boot path. Caching it would trade 4.5 ms
/// for a staleness question with a much worse failure mode: mtime+len is not a
/// content identity, and a cache that answers "unchanged" for a binary that DID
/// change boots the guest with a fingerprint that does not describe the code
/// running in it — on the very path other packets use to tell guest versions
/// apart. Paying 4.5 ms for an always-correct answer is the right trade, so the
/// recommendation is recorded on the packet rather than the code being changed
/// to satisfy a criterion the measurement does not support.
///
/// If this ever does need to move, the honest fix is not a cache: it is to have
/// whatever STAGES the binary write the digest beside it, so the boot path
/// reads 64 bytes instead of 13.2 MB and the value is produced by the step that
/// knows the content actually changed.
fn guest_binary_fingerprint() -> Result<String, String> {
    use sha2::{Digest, Sha256};

    // ORDER 1019-ivia: the staged binary moved off the `home-src` share that
    // 997-e4v2 retires. Declared once in core so this reader and the macOS
    // tray's writer cannot drift.
    let path = tillandsias_core::guest_bin_path::staged_guest_binary();
    let bytes = std::fs::read(&path)
        .map_err(|e| format!("read staged guest binary {}: {e}", path.display()))?;
    let digest = Sha256::digest(&bytes);
    Ok(format!("{:x}", digest))
}

#[cfg(all(feature = "recipe", feature = "download"))]
fn convert_qcow2_to_raw(
    qcow2_path: &std::path::Path,
    raw_dest: &std::path::Path,
    on_phase: &(dyn Fn(&str) + Send + Sync),
    on_event: ProgressSink<'_>,
) -> Result<(), String> {
    on_phase("Converting Fedora Cloud image");
    let raw_part = raw_dest.with_extension("img.partial");

    // PURE RUST, NO `qemu-img` (order 980-xcaf). This used to spawn
    // `qemu-img convert` and then `qemu-img resize`, both as bare PATH
    // lookups. A macOS .app started by LaunchServices gets
    // PATH=/usr/bin:/bin:/usr/sbin:/sbin — measured with `ps eww` on a live
    // tray, not assumed — so neither could ever resolve from a GUI launch, on
    // any Mac, no matter what the operator had installed. First launch died
    // with "missing qemu" and STAYED dead after `brew install qemu`, because
    // Homebrew's prefix was never on the tray's PATH to begin with.
    //
    // The expander also GROWS the disk, which is what the resize did, and for
    // the reason recorded at GUEST_DISK_SIZE_BYTES: the ~5 GB Fedora Cloud
    // default is the hard wall every agent attach hit on 2026-07-11. The raw
    // image stays sparse, so a 250 GiB virtual disk costs nothing until
    // written — measured here at 11 GiB actual on a fresh provision.
    let expanded = crate::qcow2::expand_to_raw(
        qcow2_path,
        &raw_part,
        GUEST_DISK_SIZE_BYTES,
        &|done, total| {
            // checked_div rather than a `total > 0` guard around the division:
            // clippy::manual_checked_ops (new in the 1.96 toolchain) refuses the
            // guarded form, and the two are exactly equivalent here — a zero
            // total yields None and reports no percentage, same as before.
            if let Some(pct) = (done * 100).checked_div(total) {
                on_event(progress_event(
                    PROGRESS_TASK_EXPAND,
                    "Prepare VM disk",
                    tillandsias_control_wire::ProgressKind::Determinate {
                        done: pct,
                        total: Some(100),
                        unit: tillandsias_control_wire::ProgressUnit::Steps,
                    },
                ));
            }
        },
    );
    if let Err(e) = expanded {
        let _ = std::fs::remove_file(&raw_part);
        return Err(format!("expand qcow2 -> raw: {e}"));
    }

    std::fs::rename(&raw_part, raw_dest).map_err(|e| {
        let _ = std::fs::remove_file(&raw_part);
        format!(
            "rename {} -> {}: {e}",
            raw_part.display(),
            raw_dest.display()
        )
    })?;
    on_event(progress_event(
        PROGRESS_TASK_EXPAND,
        "Prepare VM disk",
        tillandsias_control_wire::ProgressKind::Done,
    ));
    on_phase("Fedora Cloud image ready");
    Ok(())
}

/// Virtual size the Fedora Cloud raw disk is grown to before first boot so
/// the forge-base toolchain + podman overlay store + project checkouts fit.
/// The raw image stays SPARSE, so this costs no host disk until actually
/// written — the original ~5 GB disk was the hard wall every agent attach hit
/// (2026-07-11). Generous by operator direction; trim later if needed.
///
/// BYTES, not a `"250G"` string, since 980-xcaf replaced `qemu-img resize`
/// with `File::set_len` and there is no longer a command line to format for.
/// See `convert_qcow2_to_raw`.
// Order 1481-2bth, operator ruling 2026-09-29: "Why is the VM trying to take
// 250gb? ... limit that to MAX 50GB, but start much lower ... and let it grow".
// The 250 GiB disk was sparse (it cost only written bytes: 11.33 GiB measured
// after forge builds, per scripts/uninstall.sh), but it showed as 250 GB, and
// it let the guest fill the host. It now STARTS at GUEST_DISK_SIZE_GIB, which
// fits the measured ~11 GiB with headroom, and GROWS at VM start in
// GUEST_DISK_GROW_STEP_GIB steps (next_guest_disk_size) up to
// GUEST_DISK_MAX_GIB. The guest extends its partition and filesystem on the
// next boot (cloud-init growpart/resizefs: measured on a real boot, 20 -> 30 GiB,
// on branch exploration/raw-xz-rootfs).
const GUEST_DISK_SIZE_GIB: u64 = 20;
const GUEST_DISK_SIZE_BYTES: u64 = GUEST_DISK_SIZE_GIB * 1024 * 1024 * 1024;
const GUEST_DISK_MAX_GIB: u64 = 50;
const GUEST_DISK_GROW_STEP_GIB: u64 = 10;
/// Grow when the disk's ALLOCATED bytes exceed this share of its size. The
/// host can measure this with no guest query: a sparse file's allocated bytes
/// track what the guest has written.
const GUEST_DISK_GROW_AT_PERCENT: u64 = 75;

/// The size the guest disk should have before the next boot, or `None` to
/// leave it. Pure, so the policy is unit-tested. Never shrinks, never exceeds
/// GUEST_DISK_MAX_GIB, and grows one step at a time.
pub fn next_guest_disk_size(allocated: u64, logical: u64) -> Option<u64> {
    const GIB: u64 = 1024 * 1024 * 1024;
    let max = GUEST_DISK_MAX_GIB * GIB;
    if logical >= max || logical == 0 {
        return None;
    }
    if allocated.saturating_mul(100) < logical.saturating_mul(GUEST_DISK_GROW_AT_PERCENT) {
        return None;
    }
    Some((logical + GUEST_DISK_GROW_STEP_GIB * GIB).min(max))
}

/// Apply [`next_guest_disk_size`] to `rootfs` (VM stopped). Growing a sparse
/// file with `set_len` only adds a hole, so this is O(1) and costs no space.
#[cfg(unix)]
fn grow_guest_disk_if_needed(rootfs: &std::path::Path) -> Result<(), String> {
    use std::os::unix::fs::MetadataExt;
    let md = std::fs::metadata(rootfs).map_err(|e| format!("stat {}: {e}", rootfs.display()))?;
    let allocated = md.blocks().saturating_mul(512);
    if let Some(new_len) = next_guest_disk_size(allocated, md.len()) {
        std::fs::OpenOptions::new()
            .write(true)
            .open(rootfs)
            .and_then(|f| f.set_len(new_len))
            .map_err(|e| format!("grow {} to {new_len}: {e}", rootfs.display()))?;
        eprintln!(
            "[tillandsias-vz] guest disk grown {} -> {} GiB ({} GiB allocated; cap {} GiB)",
            md.len() >> 30,
            new_len >> 30,
            allocated >> 30,
            GUEST_DISK_MAX_GIB
        );
    }
    Ok(())
}

/// Fetch the xz-compressed asset at `xz_url` to `xz_temp_dest`,
/// decompress to `final_dest` via `xz -d`, then SHA-256-verify the
/// decompressed bytes against `expected_sha`. On any failure, both
/// the temp file AND the final dest are removed so a retry starts
/// clean.
///
/// Used by [`VzRuntime::fetch_recipe_artifact`] for the `.img.xz`
/// path. Stays a free function (vs method) so future Windows/Linux
/// xz-asset paths can reuse it without touching `VzRuntime`.
///
/// macOS today; would also apply to any other host fetching a large
/// recipe-published `.img.xz`. `xz` must be on `$PATH` — the macOS
/// `.app` install path assumes it (system `/usr/bin/xz` on macOS 14+
/// or homebrew `/opt/homebrew/bin/xz`).
///
/// @trace plan/issues/tray-convergence-coordination.md
///        (linux 2026-05-27T00:20Z .img.xz note)
#[cfg(all(feature = "recipe", feature = "download"))]
async fn fetch_then_decompress_xz_then_verify(
    xz_url: &str,
    xz_temp_dest: &std::path::Path,
    final_dest: &std::path::Path,
    expected_sha: &str,
    on_phase: &(dyn Fn(&str) + Send + Sync),
) -> Result<(), String> {
    use crate::fetch::is_sha256_hex;
    use sha2::{Digest, Sha256};
    use tokio::io::AsyncReadExt;

    if !is_sha256_hex(expected_sha) {
        return Err(format!(
            "{} has no pinned SHA-256 (got {expected_sha:?}); \
             refusing to fetch unverified",
            xz_url
        ));
    }

    // Step 1: stream-download the .xz to xz_temp_dest. We can't use
    // `download_verified` here because it would expect the SHA to
    // match the .xz bytes, but the manifest SHA is for the
    // decompressed bytes.
    //
    // Byte-level progress: emit a refined "Downloading rootfs N/M MB
    // (P%)" line through on_phase, throttled by integer percent so we
    // don't spam main-thread dispatches. Matches the windows-tray
    // format introduced in commit 6645d04b — keeps the cold-launch UX
    // identical across both trays for the macOS-/Windows-specific
    // VM-spinup layer.
    on_phase("Downloading rootfs");
    {
        let mut response = reqwest::get(xz_url)
            .await
            .map_err(|e| format!("GET {xz_url}: {e}"))?;
        if !response.status().is_success() {
            return Err(format!("GET {xz_url}: HTTP {}", response.status()));
        }
        let total: Option<u64> = response.content_length();
        let mut downloaded: u64 = 0;
        let mut last_percent: i32 = -1;
        let out_file = tokio::fs::File::create(xz_temp_dest)
            .await
            .map_err(|e| format!("create {}: {e}", xz_temp_dest.display()))?;
        // Buffered, for the reason fetch.rs already records (order 690-pz68,
        // and the windows-260722 download-throughput finding it cites): an
        // UNBUFFERED tokio::fs::File sends every ~16 KB reqwest chunk through
        // its own spawn_blocking write. For a multi-hundred-MB rootfs that is
        // one blocking round trip per 16 KB — tens of thousands of them — and
        // on the tray the completion wake is only observed on the next
        // message-pump drain tick, which is what turned a 66 MB fetch into
        // minutes there. Buffered at 4 MiB, chunk writes complete in memory
        // and roughly one real write per 4 MiB goes pending.
        //
        // The flush below is NOT optional bookkeeping: BufWriter's Drop
        // discards write errors, so without it a full disk or an I/O fault on
        // the last partial buffer would be reported as a SUCCESSFUL download
        // and the corruption would surface later as an xz or SHA-256 failure
        // pointing at the wrong thing.
        let mut out = tokio::io::BufWriter::with_capacity(4 * 1024 * 1024, out_file);
        use tokio::io::AsyncWriteExt;
        while let Some(chunk) = response
            .chunk()
            .await
            .map_err(|e| format!("read {xz_url}: {e}"))?
        {
            out.write_all(&chunk)
                .await
                .map_err(|e| format!("write {}: {e}", xz_temp_dest.display()))?;
            downloaded += chunk.len() as u64;
            if let Some(total_bytes) = total {
                let percent = ((downloaded * 100) / total_bytes.max(1)) as i32;
                if percent != last_percent {
                    last_percent = percent;
                    on_phase(&format!(
                        "Downloading rootfs {}/{} MB ({}%)",
                        downloaded / 1_000_000,
                        total_bytes / 1_000_000,
                        percent
                    ));
                }
            }
        }
        out.flush()
            .await
            .map_err(|e| format!("flush {}: {e}", xz_temp_dest.display()))?;
    }

    // Step 2: decompress in-process → final_dest.
    //
    // HYGIENE, NOT THE 980-xcaf FIX (this path is not reached by the live
    // macOS provisioning route, which fetches a plain qcow2). Recorded as its
    // own thing so the two are not confused. It was a bare-name subprocess
    // spawn of the xz binary, which DOES NOT EXIST on macOS 26.6 —
    // /usr/bin/xz is absent, and the only xz on the host that found this came
    // from Homebrew as a transitive dependency of qemu, which is how the defect
    // stayed masked. `xz2` was already a dependency of this crate and already
    // used in pure Rust two files away (fetch.rs, materialize/oci.rs), so this
    // was never a dependency — only an inconsistency.
    on_phase("Decompressing rootfs");
    {
        use std::io::{Read, Write};
        let src = std::fs::File::open(xz_temp_dest)
            .map_err(|e| format!("open {}: {e}", xz_temp_dest.display()))?;
        let mut dec = xz2::read::XzDecoder::new(std::io::BufReader::with_capacity(1 << 20, src));
        let final_out = std::fs::File::create(final_dest)
            .map_err(|e| format!("create {}: {e}", final_dest.display()))?;
        let mut out = std::io::BufWriter::with_capacity(1 << 20, final_out);
        let mut buf = vec![0u8; 1 << 20];
        loop {
            let n = match dec.read(&mut buf) {
                Ok(0) => break,
                Ok(n) => n,
                Err(e) => {
                    let _ = std::fs::remove_file(final_dest);
                    let _ = std::fs::remove_file(xz_temp_dest);
                    return Err(format!("xz decompress: {e}"));
                }
            };
            if let Err(e) = out.write_all(&buf[..n]) {
                let _ = std::fs::remove_file(final_dest);
                let _ = std::fs::remove_file(xz_temp_dest);
                return Err(format!("write {}: {e}", final_dest.display()));
            }
        }
        // BufWriter::drop discards write errors, so a full disk on the last
        // partial buffer would otherwise be reported as a SUCCESSFUL
        // decompression and surface later as a SHA mismatch blaming the
        // download — the same trap the fetch step above already names.
        if let Err(e) = out.flush() {
            let _ = std::fs::remove_file(final_dest);
            let _ = std::fs::remove_file(xz_temp_dest);
            return Err(format!("flush {}: {e}", final_dest.display()));
        }
    }
    let _ = std::fs::remove_file(xz_temp_dest);

    // Step 3: SHA-256-verify the decompressed bytes against the pin.
    on_phase("Verifying rootfs SHA-256");
    let mut f = tokio::fs::File::open(final_dest)
        .await
        .map_err(|e| format!("open {}: {e}", final_dest.display()))?;
    let mut hasher = Sha256::new();
    let mut buf = vec![0u8; 1 << 20];
    loop {
        let n = f
            .read(&mut buf)
            .await
            .map_err(|e| format!("read {}: {e}", final_dest.display()))?;
        if n == 0 {
            break;
        }
        hasher.update(&buf[..n]);
    }
    let actual = hasher
        .finalize()
        .iter()
        .fold(String::with_capacity(64), |mut s, b| {
            use std::fmt::Write;
            let _ = write!(s, "{b:02x}");
            s
        });
    let expected_lower = expected_sha.to_ascii_lowercase();
    if actual != expected_lower {
        let _ = std::fs::remove_file(final_dest);
        return Err(format!(
            "SHA-256 mismatch on decompressed {}: expected {expected_lower}, got {actual}",
            final_dest.display()
        ));
    }
    Ok(())
}

/// Errors returned by [`VzRuntime::open_vsock_stream`].
#[cfg(target_os = "macos")]
#[derive(Debug)]
pub enum OpenVsockError {
    /// `start()` hasn't installed a VM handle yet (or `stop()` cleared it).
    VmNotStarted,
    /// Internal Mutex was poisoned by an earlier panic.
    LockPoisoned(String),
    /// `spawn_blocking` task panicked or was cancelled.
    Join(String),
    /// VZ-level connect error (see `transport_macos::ConnectError`).
    Connect(crate::transport_macos::ConnectError),
    /// Wrapping the raw fd into `VsockStream` (fcntl/AsyncFd) failed.
    Stream(std::io::Error),
}

#[cfg(target_os = "macos")]
impl std::fmt::Display for OpenVsockError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            Self::VmNotStarted => f.write_str("VM not started (call start() first)"),
            Self::LockPoisoned(s) => write!(f, "VzRuntime vm lock poisoned: {s}"),
            Self::Join(s) => write!(f, "spawn_blocking failure: {s}"),
            Self::Connect(e) => write!(f, "{e}"),
            Self::Stream(e) => write!(f, "VsockStream wrap: {e}"),
        }
    }
}

#[cfg(target_os = "macos")]
impl std::error::Error for OpenVsockError {}

// ---------------------------------------------------------------------------
// macOS: the live VZ backend. Provisioning is the Fedora Cloud qcow2 path
// (`fetch_fedora_cloud_image` + qemu-img convert/resize); boot/exec/vsock are
// real Virtualization.framework bodies. The legacy tarball-import path and
// its `VzGuestConfig` builder were removed (order 606-r42f) — the boot spec
// is `boot::VzBootConfig`, built inline in `start()`.
// @trace spec:vm-idiomatic-layer, spec:vm-provisioning-lifecycle
// ---------------------------------------------------------------------------

/// Building blocks for VZ-backed Linux VMs. Public so the `vz-spike` example
/// and the eventual `VmRuntime::start` impl share the same config-builder
/// instead of forking parallel implementations.
///
/// macOS-only — the module isn't even defined on Linux/Windows.
///
/// @trace spec:vm-idiomatic-layer, spec:macos-native-tray
/// 1377-hcnv: the per-launch guest swap image, named at module scope because
/// the cleanup in `stop()` compiles on every target while `boot` is
/// macOS-only (the 690-w94k / 804-deux shape: green on osx-next, E0433 on
/// linux-next). See plan/issues/forge-memory-swap-architecture-design-2026-09-26.md §4.3.
pub const SWAP_IMAGE_FILE: &str = "vm-swap.img";

/// 1642-cc54 (criterion 2). The guest's identity disk, beside `rootfs.img`:
/// it holds the Vault store, so it OUTLIVES every fresh rootfs (a VERSION
/// rebuild, the unclean-stop rebuild, a reprovision) and GitHub stays signed
/// in. Only an explicit HARD reset deletes it. Never in
/// `wipe_provisioned_artifacts`. Module scope so the reset code on every
/// target can name it.
pub const IDENTITY_IMAGE_FILE: &str = "vm-identity.img";
/// 2567-ctfs, MEASUREMENT ONLY: removed with the VM directory by every destroy.
pub const CONTAINERS_IMAGE_FILE: &str = "vm-containers-measurement.img";
/// Sparse; the guest image store for a full lane fits with room to spare.
pub const CONTAINERS_IMAGE_BYTES: u64 = 64 * 1024 * 1024 * 1024;

/// Logical size of a new identity image. Sparse, so it costs only what the
/// Vault store writes (kilobytes to a few MiB).
pub const IDENTITY_IMAGE_BYTES: u64 = 2 * 1024 * 1024 * 1024;

/// Written by the guest into the provision-state share once its Vault store
/// lives on the identity disk (and removed first, so a provisioning that could
/// not mount the disk leaves none). It tells the host whether a rebuild keeps
/// the store, which decides whether the keychain's share must be cleared
/// (803-49re: a share kept for a destroyed store breaks every sign-in).
pub const IDENTITY_RECORDED_FILE: &str = "identity-disk.recorded";

/// VZVirtualMachineState by its raw value, for logs.
pub fn vz_state_name(state: isize) -> &'static str {
    match state {
        0 => "Stopped",
        1 => "Running",
        2 => "Paused",
        3 => "Error",
        4 => "Starting",
        5 => "Pausing",
        6 => "Resuming",
        7 => "Stopping",
        8 => "Saving",
        9 => "Restoring",
        _ => "Unknown",
    }
}

/// 1642-cc54 (5b): present from a successful `start()` until a CLEAN stop
/// (VZ Stopped, or a token-verified clean power-off). Found at the next start,
/// it says the previous run ended any other way: a crash, a kill, a power
/// loss, or the drain timeout's force-stop. That disk must not be booted as if
/// it were clean.
pub const RUNNING_MARKER_FILE: &str = "vm-running.marker";

/// 5b: did the previous run under `image_root` end without a clean stop?
pub fn previous_stop_was_unclean(image_root: &std::path::Path) -> bool {
    image_root.join(RUNNING_MARKER_FILE).exists()
}

/// 5b: record that a VM is running under `image_root`.
pub fn mark_vm_running(image_root: &std::path::Path) -> std::io::Result<()> {
    let since = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0);
    std::fs::write(
        image_root.join(RUNNING_MARKER_FILE),
        format!("started_at {since}\n"),
    )
}

/// 5b: record a CLEAN stop. Call only where the stop is proven clean. It also
/// ends any run of automatic rebuilds: the workspace stops cleanly again.
pub fn mark_vm_stopped_cleanly(image_root: &std::path::Path) {
    let _ = std::fs::remove_file(image_root.join(RUNNING_MARKER_FILE));
    let _ = std::fs::remove_file(image_root.join(AUTO_REBUILD_RECORD_FILE));
}

/// 5b loop guard (coordinator, 2026-10-12): one line per automatic rebuild
/// after an unclean stop, kept until a clean stop. It is NOT in the wipe list,
/// so it outlives the rebuild it records.
pub const AUTO_REBUILD_RECORD_FILE: &str = "unclean-rebuilds.log";

/// 5b loop guard: record an automatic rebuild. Returns true when the previous
/// automatic rebuild was ALSO followed by an unclean stop: two in a row means
/// the clean power-off path is likely not being reached at all, so every quit
/// is rebuilding the workspace (and costing the sign-ins).
pub fn note_auto_rebuild(image_root: &std::path::Path) -> std::io::Result<bool> {
    use std::io::Write;
    let path = image_root.join(AUTO_REBUILD_RECORD_FILE);
    let consecutive = path.exists();
    let at = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0);
    std::fs::OpenOptions::new()
        .create(true)
        .append(true)
        .open(&path)?
        .write_all(format!("rebuilt_at {at}\n").as_bytes())?;
    Ok(consecutive)
}

/// 1642-cc54: the cidata file that carries this boot's shutdown token.
pub const SHUTDOWN_TOKEN_CIDATA_FILE: &str = "tillandsias-shutdown-token";

/// 1642-cc54: the prefix of the line the guest's systemd-shutdown hook writes
/// to hvc0 once every filesystem is unmounted and `/` is read-only.
pub const CLEAN_OFF_PREFIX: &str = "tillandsias-clean-off:";

/// A fresh per-boot token: 128 random bits, hex.
///
/// From the OS CSPRNG through `getrandom`, not `/dev/urandom`: this crate also
/// builds and tests on native Windows, which has no such file (yolanda).
pub fn mint_shutdown_token() -> Result<String, String> {
    let mut bytes = [0u8; 16];
    getrandom::fill(&mut bytes).map_err(|e| format!("could not mint the shutdown token: {e}"))?;
    Ok(bytes.iter().map(|b| format!("{b:02x}")).collect())
}

/// 1642-cc54: did the guest report a clean power-off for THIS boot, AFTER the
/// host asked it to stop? `console` is the captured console and `from` its
/// length when the stop was requested. Only lines written after that offset
/// count, and only an exact `tillandsias-clean-off:<token>` line: a guest
/// cannot declare itself clean early, nor with another boot's token.
pub fn clean_off_reported(console: &[u8], from: usize, token: &str) -> bool {
    if token.is_empty() {
        return false;
    }
    let Some(after) = console.get(from..) else {
        return false;
    };
    let want = format!("{CLEAN_OFF_PREFIX}{token}");
    String::from_utf8_lossy(after)
        .lines()
        .any(|line| line.trim_matches(|c: char| c.is_whitespace()) == want)
}

/// The bytes of `path` from `offset` on; `None` when it cannot be read or the
/// offset is past its end.
pub fn read_from(path: &std::path::Path, offset: usize) -> Option<Vec<u8>> {
    use std::io::{Read, Seek, SeekFrom};
    let mut f = std::fs::File::open(path).ok()?;
    if offset as u64 > f.metadata().ok()?.len() {
        return None;
    }
    f.seek(SeekFrom::Start(offset as u64)).ok()?;
    let mut tail = Vec::new();
    f.read_to_end(&mut tail).ok()?;
    Some(tail)
}

/// The drain-timeout refusal, naming the VZ state the drain gave up in
/// (1642-cc54): 0 of 13 tray quits on darwin drained cleanly, and the old
/// message could not say whether the guest or the host was the one waiting.
/// 1642-cc54 criterion 5. One poll of `stop()`'s drain loop, decided without
/// VZ so a test can pin which outcomes count as a CLEAN stop. Order matters
/// and is the loop's: VZ reporting Stopped first, then the guest's
/// token-confirmed clean power-off, then the deadline.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum StopPoll {
    Stopped,
    CleanOffReported,
    TimedOut,
    Wait,
}

impl StopPoll {
    /// Only these two leave a disk that may be booted as clean. A drain that
    /// TIMED OUT is force-stopped mid-shutdown: its `vm-running.marker` must
    /// survive, so the next launch rebuilds instead of booting that disk.
    pub fn disk_is_clean(self) -> bool {
        matches!(self, StopPoll::Stopped | StopPoll::CleanOffReported)
    }
}

pub fn classify_stop_poll(
    vz_state: isize,
    clean_off_reported: bool,
    past_deadline: bool,
) -> StopPoll {
    if vz_state == 0 {
        StopPoll::Stopped
    } else if clean_off_reported {
        StopPoll::CleanOffReported
    } else if past_deadline {
        StopPoll::TimedOut
    } else {
        StopPoll::Wait
    }
}

pub fn drain_timeout_message(drain_timeout: std::time::Duration, state: isize) -> String {
    format!(
        "VzRuntime::stop: drain_timeout ({}s) expired in VZ state {} ({state}); force-stop dispatched",
        drain_timeout.as_secs(),
        vz_state_name(state)
    )
}

#[cfg(target_os = "macos")]
pub mod boot {
    use std::os::raw::c_int;
    use std::path::{Path, PathBuf};
    use std::sync::atomic::{AtomicU64, Ordering};
    use std::time::{Duration, Instant};

    use objc2::ClassType;
    use objc2::rc::Retained;
    use objc2_foundation::{NSArray, NSFileHandle, NSString, NSURL};
    use objc2_virtualization::{
        VZBootLoader, VZDirectoryShare, VZDirectorySharingDeviceConfiguration,
        VZDiskImageStorageDeviceAttachment, VZEFIBootLoader, VZEFIVariableStore,
        VZEFIVariableStoreInitializationOptions, VZEntropyDeviceConfiguration,
        VZFileHandleSerialPortAttachment, VZGenericPlatformConfiguration,
        VZMemoryBalloonDeviceConfiguration, VZNATNetworkDeviceAttachment,
        VZNetworkDeviceConfiguration, VZPlatformConfiguration, VZSerialPortAttachment,
        VZSerialPortConfiguration, VZSharedDirectory, VZSingleDirectoryShare,
        VZSocketDeviceConfiguration, VZStorageDeviceConfiguration,
        VZVirtioBlockDeviceConfiguration, VZVirtioConsoleDeviceSerialPortConfiguration,
        VZVirtioEntropyDeviceConfiguration, VZVirtioFileSystemDeviceConfiguration,
        VZVirtioNetworkDeviceConfiguration, VZVirtioSocketDeviceConfiguration,
        VZVirtioTraditionalMemoryBalloonDeviceConfiguration, VZVirtualMachineConfiguration,
    };

    /// One host directory exposed to the guest over virtio-fs.
    ///
    /// Before order 804-deux this layer could express exactly ONE share: the
    /// spec carried a single `Option<PathBuf>` and a single tag, and the
    /// builder installed an `NSArray` of length one. That is why the guest's
    /// model cache and ollama engine payload live inside `rootfs.img` — not
    /// because anyone chose the undurable path, but because there was no other
    /// path to choose. Every VM-directory deletion therefore costs a ~2.47 GB
    /// re-download, and the Metal lane (397/483/657-s6g8) exists to justify
    /// models much larger than the 379 MiB one that floor assumes.
    ///
    /// @trace order:804-deux, spec:vm-idiomatic-layer
    #[derive(Debug, Clone, PartialEq, Eq)]
    pub struct VzShare {
        /// Host directory to expose. Must exist at boot; VZ rejects a missing
        /// source with a validation error rather than booting without it.
        pub host_dir: PathBuf,
        /// virtio-fs tag the guest mounts by (`mount -t virtiofs <tag> …`).
        /// Must be unique within one configuration.
        pub tag: String,
        /// Expose read-only. The guest's model cache must be writable; a
        /// source share may not be.
        pub read_only: bool,
    }

    /// Inputs to [`build_vm_configuration`]. The builder consumes a borrow
    /// and produces a retained `VZVirtualMachineConfiguration`; it does NOT
    /// validate (callers do, so they can inspect intermediate state for
    /// debugging).
    ///
    /// @trace spec:vm-idiomatic-layer
    pub struct VzBootConfig {
        pub cpu_count: usize,
        pub memory_bytes: u64,
        /// Raw root disk image (`.img`). `None` skips storage entirely —
        /// useful for "does the framework accept the rest of my config"
        /// smoke tests, but won't actually boot anything.
        pub root_disk: Option<PathBuf>,
        /// Optional cloud-init CIDATA ISO path.
        pub cidata_iso: Option<PathBuf>,
        /// Optional dedicated swap image (order 1377-hcnv), attached right
        /// after the root disk under [`SWAP_BLOCK_DEVICE_ID`]. The caller
        /// creates it fresh each launch with [`fresh_sparse_swap_image`].
        pub swap_disk: Option<PathBuf>,
        /// Optional identity disk (1642-cc54), attached after swap under
        /// [`IDENTITY_BLOCK_DEVICE_ID`]. Created once with
        /// [`ensure_identity_image`] and KEPT across rebuilds.
        pub identity_disk: Option<PathBuf>,
        /// 2567-ctfs, MEASUREMENT ONLY: the disk that holds the guest's
        /// /var/lib/containers, attached under [`CONTAINERS_BLOCK_DEVICE_ID`].
        /// `None` unless TILLANDSIAS_VZ_CONTAINERS_FS_FOR_MEASUREMENT is set.
        pub containers_disk: Option<PathBuf>,
        /// Host directories exposed to the guest over virtio-fs, in order.
        /// Empty installs no directory-sharing device at all — which is what
        /// `None` used to mean.
        pub shares: Vec<VzShare>,
        /// Persistent EFI variable store path. `None` skips NVRAM, which
        /// makes the EFI bootloader invalid; callers should always pass
        /// `Some(...)` for a bootable VM (the file is created if missing).
        pub nvram: Option<PathBuf>,
        /// Optional override for the serial writer fd. If `None`, the
        /// builder dups `STDERR_FILENO` so guest serial flows to host
        /// stderr for early-boot diagnostics.
        pub serial_writer_fd: Option<c_int>,
        /// Attach the virtio-entropy device (1918-vzsr). Always `true` for a
        /// boot. The save-restore probe also tries `false`, because Tart drops
        /// this device for VMs it can suspend.
        pub entropy: bool,
        /// 2521-kpan: attach the virtio traditional memory balloon (the
        /// default). `false` only under TILLANDSIAS_VZ_BALLOON_FOR_MEASUREMENT=0.
        pub balloon: bool,
        /// 1918-vzsr: the machine identifier and MAC address to pin. `None`
        /// lets VZ pick fresh ones; a restore must reuse the saved VM's.
        pub identity: Option<MachineIdentity>,
    }

    /// 1918-vzsr: what a restored VM must share with the one that was saved.
    #[derive(Clone, Debug, PartialEq, Eq)]
    pub struct MachineIdentity {
        /// `VZGenericMachineIdentifier.dataRepresentation`.
        pub machine_id: Vec<u8>,
        /// `VZMACAddress.string`, e.g. `0a:1b:2c:3d:4e:5f`.
        pub mac: String,
    }

    impl MachineIdentity {
        /// A fresh identity, as VZ would choose for an unpinned config.
        pub fn fresh() -> Self {
            unsafe {
                let id = objc2_virtualization::VZGenericMachineIdentifier::new();
                let mac = objc2_virtualization::VZMACAddress::randomLocallyAdministeredAddress();
                Self {
                    machine_id: id.dataRepresentation().bytes().to_vec(),
                    mac: mac.string().to_string(),
                }
            }
        }
    }

    impl VzBootConfig {
        /// Modest defaults: 2 vCPU, 2 GiB RAM, no disk, no NVRAM. Useful
        /// as a starting point for tests; production callers MUST set
        /// `root_disk` and `nvram` for a bootable VM.
        pub fn defaults() -> Self {
            Self {
                cpu_count: 2,
                memory_bytes: 2 * 1024 * 1024 * 1024,
                root_disk: None,
                cidata_iso: None,
                swap_disk: None,
                identity_disk: None,
                containers_disk: None,
                shares: Vec::new(),
                nvram: None,
                serial_writer_fd: None,
                entropy: true,
                balloon: true,
                identity: None,
            }
        }
    }

    /// File name of the guest's dedicated swap image, beside `rootfs.img`.
    ///
    /// ORDER 1377-hcnv. The guest booted with NO swap, so an 8 GiB forge
    /// guest OOMed where a Linux host spills. Design:
    /// plan/issues/forge-memory-swap-architecture-design-2026-09-26.md §4.3.
    /// A separate image rather than a swapfile inside `rootfs.img`: blocks a
    /// swapfile touches un-sparsify the 250 GiB root image permanently and
    /// travel with it, while this one can be deleted and recreated freely.
    /// Defined at module scope (all targets) and re-exported here: the
    /// cross-platform `stop()` cleanup names it too (1377-hcnv relay-fix).
    pub use super::SWAP_IMAGE_FILE;
    pub use super::{
        CONTAINERS_IMAGE_BYTES, CONTAINERS_IMAGE_FILE, IDENTITY_IMAGE_BYTES, IDENTITY_IMAGE_FILE,
    };

    /// virtio-blk serial of the identity disk (1642-cc54), seen by the guest
    /// as `/dev/disk/by-id/virtio-tillandsias-id`. Short on purpose: a
    /// virtio-blk serial holds at most 20 bytes.
    pub const IDENTITY_BLOCK_DEVICE_ID: &str = "tillandsias-id";
    /// 2567-ctfs: the guest finds the measurement containers disk as
    /// `/dev/disk/by-id/virtio-tillandsias-ctrs`.
    pub const CONTAINERS_BLOCK_DEVICE_ID: &str = "tillandsias-ctrs";

    /// virtio-blk serial the guest finds its swap disk by, as
    /// `/dev/disk/by-id/virtio-tillandsias-swap`. By identity rather than
    /// by position, because the cidata ISO also rides the bus and position
    /// is an accident of attach order.
    pub const SWAP_BLOCK_DEVICE_ID: &str = "tillandsias-swap";

    /// One disk to attach, in bus order. Pure data, so the order the guest
    /// sees is testable without instantiating Virtualization.framework.
    #[derive(Debug, Clone, PartialEq, Eq)]
    pub struct StorageAttachment {
        pub path: PathBuf,
        pub read_only: bool,
        pub identifier: Option<&'static str>,
    }

    /// The disks [`build_vm_configuration`] attaches, in order: root, swap,
    /// cidata. Root stays first so it remains `/dev/vda` for the kernel
    /// command line; swap is found by [`SWAP_BLOCK_DEVICE_ID`], cidata by its
    /// filesystem label, so neither depends on where it lands.
    pub fn storage_attachment_plan(spec: &VzBootConfig) -> Vec<StorageAttachment> {
        let mut plan = Vec::new();
        if let Some(path) = &spec.root_disk {
            plan.push(StorageAttachment {
                path: path.clone(),
                read_only: false,
                identifier: None,
            });
        }
        if let Some(path) = &spec.swap_disk {
            plan.push(StorageAttachment {
                path: path.clone(),
                read_only: false,
                identifier: Some(SWAP_BLOCK_DEVICE_ID),
            });
        }
        if let Some(path) = &spec.identity_disk {
            plan.push(StorageAttachment {
                path: path.clone(),
                read_only: false,
                identifier: Some(IDENTITY_BLOCK_DEVICE_ID),
            });
        }
        if let Some(path) = &spec.containers_disk {
            plan.push(StorageAttachment {
                path: path.clone(),
                read_only: false,
                identifier: Some(CONTAINERS_BLOCK_DEVICE_ID),
            });
        }
        if let Some(path) = &spec.cidata_iso {
            plan.push(StorageAttachment {
                path: path.clone(),
                read_only: true,
                identifier: None,
            });
        }
        plan
    }

    /// Swap image size from the free space where the image lives (operator
    /// rule, relayed 2026-09-26; design §9 on work/1375-xxzj d7e069a80):
    /// 8 GiB, 16 GiB at >= 100 GiB free, 24 GiB at >= 200 GiB free, and a
    /// tier only if 20 GiB stays free after it. `None` means no tier fits
    /// and the guest boots without disk swap (zram still runs).
    pub fn swap_image_bytes_for_free(free_bytes: u64) -> Option<u64> {
        const GIB: u64 = 1024 * 1024 * 1024;
        const KEEP_FREE: u64 = 20 * GIB;
        [(24 * GIB, 200 * GIB), (16 * GIB, 100 * GIB), (8 * GIB, 0)]
            .into_iter()
            .find(|&(size, at_least)| {
                free_bytes >= at_least && free_bytes.saturating_sub(size) >= KEEP_FREE
            })
            .map(|(size, _)| size)
    }

    /// ORDER 1420-299a. Free space a FIRST provision needs on the image volume:
    /// the ~0.5 GiB qcow2 download plus the expanded rootfs.img's real
    /// footprint (sparse: 250 GiB apparent, 1.78 GiB allocated on a booted
    /// guest, measured 2026-09-27) plus headroom for first boot. Swap is sized
    /// separately and degrades to none on its own, so it is not counted here.
    pub const FIRST_PROVISION_MIN_FREE: u64 = 4 * 1024 * 1024 * 1024;

    /// `Some(refusal)` when `free` is known and below the requirement; `None`
    /// to proceed. An UNREADABLE df (`None`) proceeds: refusing on "cannot
    /// tell" would block every host whose df output this cannot parse.
    pub fn first_provision_space_refusal(free: Option<u64>, volume: &Path) -> Option<String> {
        let free = free?;
        if free >= FIRST_PROVISION_MIN_FREE {
            return None;
        }
        let gb = |b: u64| b as f64 / 1_000_000_000.0;
        Some(format!(
            "not enough free disk space for first provisioning: need {:.1} GB, have {:.1} GB free on the \
             volume holding {}. Free up at least {:.1} GB, then retry.",
            gb(FIRST_PROVISION_MIN_FREE),
            gb(free),
            volume.display(),
            gb(FIRST_PROVISION_MIN_FREE - free)
        ))
    }

    /// Free bytes on the filesystem holding `dir`, from `/bin/df -k` (an
    /// absolute path: a LaunchServices-started tray has the minimal PATH).
    /// `None` when df is unreadable; the caller then boots without swap.
    pub fn free_bytes_at(dir: &Path) -> Option<u64> {
        let out = std::process::Command::new("/bin/df")
            .arg("-k")
            .arg(dir)
            .output()
            .ok()?;
        if !out.status.success() {
            return None;
        }
        parse_df_available_kib(&String::from_utf8_lossy(&out.stdout)).map(|kib| kib * 1024)
    }

    /// The "Available" column (4th) of the last `df -k` line, in KiB.
    pub fn parse_df_available_kib(df_output: &str) -> Option<u64> {
        df_output
            .lines()
            .last()?
            .split_whitespace()
            .nth(3)?
            .parse()
            .ok()
    }

    /// Create a FRESH sparse swap image at `bytes`, replacing any image left
    /// behind, and exclude it from Time Machine. Operator ruling (relayed
    /// 2026-09-26): "a new swapfile every launch, thrown away and deleted on
    /// shutdown" — so nothing survives a boot, and the guest mkswaps every
    /// time. [`remove_swap_image`] is the other half, called from stop.
    ///
    /// `set_len` on a new file extends it without writing blocks, which APFS
    /// stores as a hole: `du` reports kilobytes for a multi-GiB file.
    pub fn fresh_sparse_swap_image(path: &Path, bytes: u64) -> std::io::Result<()> {
        remove_swap_image(path);
        let f = std::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(path)?;
        f.set_len(bytes)?;
        exclude_from_time_machine(path);
        Ok(())
    }

    /// Create the identity image (1642-cc54) ONLY IF IT IS MISSING, sparse at
    /// `bytes`. The opposite of [`fresh_sparse_swap_image`]: an existing image
    /// holds the operator's sign-ins and is never replaced or resized here.
    /// Not excluded from Time Machine: its contents are sealed by the share in
    /// the keychain, which is backed up with it.
    pub fn ensure_identity_image(path: &Path, bytes: u64) -> std::io::Result<()> {
        match std::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(path)
        {
            Ok(f) => f.set_len(bytes),
            Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => Ok(()),
            Err(e) => Err(e),
        }
    }

    /// Delete the swap image. Missing is fine: stop runs after a boot that
    /// had no room for one.
    pub fn remove_swap_image(path: &Path) {
        let _ = std::fs::remove_file(path);
    }

    /// `tmutil addexclusion` writes the sticky
    /// `com.apple.metadata:com_apple_backup_excludeItem` attribute, which
    /// survives moves. Best-effort: a host without tmutil, or one that
    /// refuses, still boots with swap; the cost is only a larger backup.
    fn exclude_from_time_machine(path: &Path) {
        match std::process::Command::new("/usr/bin/tmutil")
            .arg("addexclusion")
            .arg(path)
            .output()
        {
            Ok(out) if out.status.success() => {}
            Ok(out) => eprintln!(
                "[tillandsias-vz] WARNING: tmutil addexclusion {} failed ({}): {} \
                 — the swap image may be included in Time Machine backups (order 1377-hcnv).",
                path.display(),
                out.status,
                String::from_utf8_lossy(&out.stderr).trim()
            ),
            Err(err) => eprintln!(
                "[tillandsias-vz] WARNING: could not run tmutil for {} ({err}) \
                 — the swap image may be included in Time Machine backups (order 1377-hcnv).",
                path.display()
            ),
        }
    }

    /// 1918-vzsr: does Virtualization.framework accept save and restore for
    /// this configuration? `validateSaveRestoreSupportWithError` (macOS 14+)
    /// is the only oracle. The configuration must first be valid at all; an
    /// invalid one is reported as such, never as "unsupported".
    pub fn save_restore_support(spec: &VzBootConfig) -> Result<(), String> {
        let cfg = build_vm_configuration(spec)?;
        unsafe { cfg.validateWithError() }
            .map_err(|e| format!("configuration invalid: {}", e.localizedDescription()))?;
        unsafe { cfg.validateSaveRestoreSupportWithError() }
            .map_err(|e| e.localizedDescription().to_string())
    }

    /// Build a fully-wired `VZVirtualMachineConfiguration` from the spec:
    /// EFI boot, optional virtio-blk root disk, virtio-net NAT,
    /// virtio-console serial → host stderr (or `serial_writer_fd`),
    /// virtio-entropy, virtio-balloon, virtio-vsock.
    ///
    /// The caller's next step is `cfg.validateWithError()`, then
    /// `VZVirtualMachine::initWithConfiguration(alloc, &cfg)`.
    ///
    /// @trace spec:vm-idiomatic-layer, spec:macos-native-tray
    pub fn build_vm_configuration(
        spec: &VzBootConfig,
    ) -> Result<Retained<VZVirtualMachineConfiguration>, String> {
        unsafe {
            let cfg = VZVirtualMachineConfiguration::new();
            cfg.setCPUCount(spec.cpu_count);
            cfg.setMemorySize(spec.memory_bytes);

            // Generic platform — no Mac-host-specific requirements.
            let platform = VZGenericPlatformConfiguration::new();
            if let Some(identity) = &spec.identity {
                let data = objc2_foundation::NSData::with_bytes(&identity.machine_id);
                let id =
                    objc2_virtualization::VZGenericMachineIdentifier::initWithDataRepresentation(
                        objc2_virtualization::VZGenericMachineIdentifier::alloc(),
                        &data,
                    )
                    .ok_or("machine identifier: invalid data representation")?;
                platform.setMachineIdentifier(&id);
            }
            let plat_super: &VZPlatformConfiguration = &platform;
            cfg.setPlatform(plat_super);

            // EFI bootloader with optional persistent NVRAM.
            let efi = VZEFIBootLoader::new();
            if let Some(path) = &spec.nvram {
                let url = ns_url_for_path(path);
                let alloc = VZEFIVariableStore::alloc();
                let store = if path.exists() {
                    VZEFIVariableStore::initWithURL(alloc, &url)
                } else {
                    VZEFIVariableStore::initCreatingVariableStoreAtURL_options_error(
                        alloc,
                        &url,
                        VZEFIVariableStoreInitializationOptions::VZEFIVariableStoreInitializationOptionAllowOverwrite,
                    )
                    .map_err(|e| format!("create nvram: {}", e.localizedDescription()))?
                };
                efi.setVariableStore(Some(&store));
            }
            let efi_super: &VZBootLoader = &efi;
            cfg.setBootLoader(Some(efi_super));

            // Storage devices, in the order storage_attachment_plan fixes:
            // root, optional swap (1377-hcnv), optional cidata ISO.
            let mut storage_devices = Vec::new();
            for disk in storage_attachment_plan(spec) {
                let url = ns_url_for_path(&disk.path);
                let att = VZDiskImageStorageDeviceAttachment::initWithURL_readOnly_error(
                    VZDiskImageStorageDeviceAttachment::alloc(),
                    &url,
                    disk.read_only,
                )
                .map_err(|e| {
                    format!(
                        "disk attach {}: {}",
                        disk.path.display(),
                        e.localizedDescription()
                    )
                })?;
                let blk = VZVirtioBlockDeviceConfiguration::initWithAttachment(
                    VZVirtioBlockDeviceConfiguration::alloc(),
                    &att,
                );
                if let Some(id) = disk.identifier {
                    blk.setBlockDeviceIdentifier(&NSString::from_str(id));
                }
                storage_devices.push(Retained::cast(blk));
            }

            if !storage_devices.is_empty() {
                let arr: Retained<NSArray<VZStorageDeviceConfiguration>> =
                    NSArray::from_id_slice(&storage_devices);
                cfg.setStorageDevices(&arr);
            }

            // virtio-net + NAT.
            let nat = VZNATNetworkDeviceAttachment::new();
            let nat_super: &objc2_virtualization::VZNetworkDeviceAttachment = &nat;
            let nic = VZVirtioNetworkDeviceConfiguration::new();
            nic.setAttachment(Some(nat_super));
            if let Some(identity) = &spec.identity {
                let mac = objc2_virtualization::VZMACAddress::initWithString(
                    objc2_virtualization::VZMACAddress::alloc(),
                    &NSString::from_str(&identity.mac),
                )
                .ok_or("MAC address: invalid string")?;
                nic.setMACAddress(&mac);
            }
            let nic_super: Retained<VZNetworkDeviceConfiguration> = Retained::into_super(nic);
            let arr_n: Retained<NSArray<VZNetworkDeviceConfiguration>> =
                NSArray::from_id_slice(&[nic_super]);
            cfg.setNetworkDevices(&arr_n);

            // virtio-console serial: guest writes → host stderr (or override),
            // host reads /dev/null (no input forwarded).
            let null_fd =
                open_read_only_devnull().ok_or_else(|| "open(/dev/null) failed".to_string())?;
            let writer_fd = match spec.serial_writer_fd {
                Some(fd) => fd,
                None => dup_fd(2).ok_or_else(|| "dup(stderr) failed".to_string())?,
            };
            let read_fh = NSFileHandle::initWithFileDescriptor_closeOnDealloc(
                NSFileHandle::alloc(),
                null_fd,
                true,
            );
            let write_fh = NSFileHandle::initWithFileDescriptor_closeOnDealloc(
                NSFileHandle::alloc(),
                writer_fd,
                true,
            );
            let serial_att =
                VZFileHandleSerialPortAttachment::initWithFileHandleForReading_fileHandleForWriting(
                    VZFileHandleSerialPortAttachment::alloc(),
                    Some(&read_fh),
                    Some(&write_fh),
                );
            let serial = VZVirtioConsoleDeviceSerialPortConfiguration::new();
            let att_super: &VZSerialPortAttachment = &serial_att;
            serial.setAttachment(Some(att_super));
            let arr_s: Retained<NSArray<VZSerialPortConfiguration>> =
                NSArray::from_id_slice(&[Retained::cast(serial)]);
            cfg.setSerialPorts(&arr_s);

            // virtio-entropy + virtio-balloon.
            if spec.entropy {
                let entropy = VZVirtioEntropyDeviceConfiguration::new();
                let arr_e: Retained<NSArray<objc2_virtualization::VZEntropyDeviceConfiguration>> =
                    NSArray::from_id_slice(&[Retained::cast(entropy)]);
                let _: &VZEntropyDeviceConfiguration = &arr_e[0];
                cfg.setEntropyDevices(&arr_e);
            }

            if spec.balloon {
                let balloon = VZVirtioTraditionalMemoryBalloonDeviceConfiguration::new();
                let arr_b: Retained<NSArray<VZMemoryBalloonDeviceConfiguration>> =
                    NSArray::from_id_slice(&[Retained::cast(balloon)]);
                cfg.setMemoryBalloonDevices(&arr_b);
            }

            // virtio-fs shares. `home-src` is mounted by cloud-init at
            // /home/forge/src before the staged headless binary is installed;
            // order 804-deux made this a LIST so the model cache and ollama
            // engine payload can live on a host path instead of inside
            // rootfs.img, where every VM-directory deletion destroys them.
            //
            // One setDirectorySharingDevices call with an N-element array —
            // VZ replaces the whole device list per call, so calling it once
            // per share would silently keep only the last one.
            if !spec.shares.is_empty() {
                let mut devices: Vec<Retained<VZDirectorySharingDeviceConfiguration>> =
                    Vec::with_capacity(spec.shares.len());
                for share_spec in &spec.shares {
                    let url = ns_url_for_path(&share_spec.host_dir);
                    let shared_dir = VZSharedDirectory::initWithURL_readOnly(
                        VZSharedDirectory::alloc(),
                        &url,
                        share_spec.read_only,
                    );
                    let share = VZSingleDirectoryShare::initWithDirectory(
                        VZSingleDirectoryShare::alloc(),
                        &shared_dir,
                    );
                    let fs = VZVirtioFileSystemDeviceConfiguration::initWithTag(
                        VZVirtioFileSystemDeviceConfiguration::alloc(),
                        &NSString::from_str(&share_spec.tag),
                    );
                    let share_super: &VZDirectoryShare = &share;
                    fs.setShare(Some(share_super));
                    devices.push(Retained::into_super(fs));
                }
                let arr_fs: Retained<NSArray<VZDirectorySharingDeviceConfiguration>> =
                    NSArray::from_id_slice(&devices);
                cfg.setDirectorySharingDevices(&arr_fs);
            }

            // virtio-vsock — host connects later via VZVirtioSocketDevice
            // (see crates/tillandsias-vm-layer/src/transport_macos.rs, TBD).
            let sock = VZVirtioSocketDeviceConfiguration::new();
            let arr_sd: Retained<NSArray<VZSocketDeviceConfiguration>> =
                NSArray::from_id_slice(&[Retained::cast(sock)]);
            cfg.setSocketDevices(&arr_sd);

            Ok(cfg)
        }
    }

    /// Pump CoreFoundation's main runloop for `dur`, letting VZ completion
    /// handlers dispatched to the main queue fire. Returns when the
    /// wall-clock deadline elapses (whether or not any sources fired).
    ///
    /// Without this, the main thread sleeping blocks dispatch delivery and
    /// `startWithCompletionHandler` callbacks never run — confirmed
    /// empirically (commit 3716dd40).
    ///
    /// @trace spec:vm-idiomatic-layer
    pub fn pump_cf_loop_for(dur: Duration) {
        #[link(name = "CoreFoundation", kind = "framework")]
        unsafe extern "C" {
            fn CFRunLoopRunInMode(
                mode: *const std::ffi::c_void,
                seconds: f64,
                return_after_source_handled: u8,
            ) -> i32;
            static kCFRunLoopDefaultMode: *const std::ffi::c_void;
        }
        // ORDER 690-w94k, item 1. CFRunLoopRunInMode's RESULT IS LOAD-BEARING and
        // was discarded here (`let _rc = ...`).
        //
        // THE CONTRACT: the call parks the thread only while the mode has at
        // least one source or timer registered. With none, it does NOT wait the
        // requested seconds — it returns kCFRunLoopRunFinished IMMEDIATELY. The
        // loop then recomputes a still-positive `remaining` and calls straight
        // back in, so the intended park becomes a busy spin for the whole
        // duration.
        //
        // MEASURED on this host (macbookair, 2026-09-15) on a bare thread with
        // no sources: a single call returned rc=1 (Finished) in 43.3µs rather
        // than the 250ms requested, and this loop as written ran 3,471,102
        // iterations in 250ms — a saturated core. Nine call sites use this,
        // including the boot waits, so it is not a corner.
        //
        // THE HANDLING: on Finished there is nothing for CoreFoundation to wait
        // on, so we sleep instead of re-entering. The nap is SHORT and bounded
        // rather than the whole remaining time, because a source can appear
        // while we wait (VZ completion handlers arrive via dispatch_async to the
        // main queue, which registers one) and this function's documented job is
        // to let those fire promptly. 5ms keeps delivery latency in the same
        // order as before while taking the iteration count from millions to
        // tens: MEASURED 3,471,102 -> 34 entries for the same 250ms, with the
        // wall-clock contract intact (251.7ms elapsed for a 250ms request).
        const CF_RUN_FINISHED: i32 = 1;
        let deadline = Instant::now() + dur;
        loop {
            let remaining = deadline
                .saturating_duration_since(Instant::now())
                .as_secs_f64();
            if remaining <= 0.0 {
                break;
            }
            PUMP_CF_ITERATIONS.fetch_add(1, Ordering::Relaxed);
            let rc = unsafe { CFRunLoopRunInMode(kCFRunLoopDefaultMode, remaining.min(1.0), 0) };
            if rc == CF_RUN_FINISHED {
                let nap = Duration::from_millis(5).min(Duration::from_secs_f64(remaining));
                std::thread::sleep(nap);
            }
        }
    }

    /// Counts `CFRunLoopRunInMode` entries made by [`pump_cf_loop_for`].
    ///
    /// Always on, not `cfg(test)`-gated, so the regression test exercises the
    /// SHIPPED loop rather than a variant compiled only for tests. A relaxed
    /// increment costs nanoseconds against a loop that now runs tens of times
    /// per second rather than millions (order 690-w94k).
    pub static PUMP_CF_ITERATIONS: AtomicU64 = AtomicU64::new(0);

    /// Schedule `f` onto libdispatch's main queue. VZ start/stop APIs assert
    /// queue affinity, while the tray calls into this runtime from worker
    /// tasks to avoid blocking AppKit.
    pub fn dispatch_to_main_queue<F>(f: F)
    where
        F: FnOnce() + Send + 'static,
    {
        unsafe extern "C" {
            static _dispatch_main_q: std::ffi::c_void;
            fn dispatch_async_f(
                queue: *const std::ffi::c_void,
                context: *mut std::ffi::c_void,
                work: extern "C" fn(*mut std::ffi::c_void),
            );
        }

        extern "C" fn trampoline<F: FnOnce()>(ctx: *mut std::ffi::c_void) {
            // SAFETY: `ctx` is created by Box::into_raw immediately below and
            // is consumed exactly once by libdispatch.
            unsafe {
                let boxed = Box::from_raw(ctx as *mut F);
                (*boxed)();
            }
        }

        let boxed: Box<F> = Box::new(f);
        let ctx = Box::into_raw(boxed) as *mut std::ffi::c_void;
        // SAFETY: `_dispatch_main_q` is libdispatch's process-wide main queue.
        unsafe {
            dispatch_async_f(
                &_dispatch_main_q as *const std::ffi::c_void,
                ctx,
                trampoline::<F>,
            );
        }
    }

    // ─── small helpers ────────────────────────────────────────────────────

    fn ns_url_for_path(p: &Path) -> Retained<NSURL> {
        let s = NSString::from_str(p.to_string_lossy().as_ref());
        unsafe { NSURL::fileURLWithPath(&s) }
    }

    fn open_read_only_devnull() -> Option<c_int> {
        // libc's open(2) is variadic. rustc 1.99 denies a non-variadic
        // declaration of a symbol std itself uses (invalid_runtime_symbol_definitions).
        unsafe extern "C" {
            fn open(path: *const std::os::raw::c_char, oflag: c_int, ...) -> c_int;
        }
        let fd = unsafe {
            open(c"/dev/null".as_ptr(), 0 /* O_RDONLY */)
        };
        if fd < 0 { None } else { Some(fd) }
    }

    fn dup_fd(fd: c_int) -> Option<c_int> {
        unsafe extern "C" {
            fn dup(fd: c_int) -> c_int;
        }
        let new_fd = unsafe { dup(fd) };
        if new_fd < 0 { None } else { Some(new_fd) }
    }
}

/// Is the calling thread the process's main thread? (1429-u2wd)
#[cfg(target_os = "macos")]
fn on_main_thread() -> bool {
    unsafe extern "C" {
        fn pthread_main_np() -> std::ffi::c_int;
    }
    // SAFETY: no arguments, no state; documented to return 1 on the main thread.
    unsafe { pthread_main_np() == 1 }
}

/// How long an off-main caller waits for the main queue to run one VZ call.
/// The tray's main thread services the queue continuously; a caller whose
/// main thread is blocked (never servicing the queue) gets an error naming
/// that, not a hang.
#[cfg(target_os = "macos")]
const VM_QUEUE_WAIT: Duration = Duration::from_secs(10);

/// Run `f` against the VM on the queue VZ requires (1429-u2wd).
///
/// The VM is created and started on the MAIN dispatch queue, and every VZ
/// call asserts that queue. On the main thread `f` runs inline (pumping the
/// run loop, as `stop()` always did). Off it, `f` is dispatched to the main
/// queue and this thread blocks until it has run.
#[cfg(target_os = "macos")]
fn on_vm_queue<R, F>(
    vm: &objc2::rc::Retained<objc2_virtualization::VZVirtualMachine>,
    f: F,
) -> Result<R, VmError>
where
    F: FnOnce(&objc2_virtualization::VZVirtualMachine) -> R + Send + 'static,
    R: Send + 'static,
{
    if on_main_thread() {
        return Ok(f(vm));
    }
    let handle = vm_handle::VmHandle(vm.clone());
    let (tx, rx) = std::sync::mpsc::channel::<R>();
    boot::dispatch_to_main_queue(move || {
        // `let` moves the WHOLE handle into the closure: naming only
        // `handle.0` would capture the non-Send field (see vm_handle).
        let handle = handle;
        let _ = tx.send(f(&handle.0));
    });
    rx.recv_timeout(VM_QUEUE_WAIT).map_err(|_| {
        format!(
            "VzRuntime: the main dispatch queue did not run a VM call within {}s \
             (called off the main thread while the main thread is not servicing its queue)",
            VM_QUEUE_WAIT.as_secs()
        )
    })
}

/// Wait between VZ state reads: pump the run loop on the main thread (VZ
/// delivers there), plain sleep elsewhere (a worker's run loop delivers
/// nothing; the main thread's own loop runs the dispatched calls).
#[cfg(target_os = "macos")]
fn wait_for_vz(d: Duration) {
    if on_main_thread() {
        boot::pump_cf_loop_for(d);
    } else {
        std::thread::sleep(d);
    }
}

#[cfg(target_os = "macos")]
#[async_trait::async_trait]
impl VmRuntime for VzRuntime {
    async fn provision(&self, _manifest: &ProvisionManifest) -> Result<(), VmError> {
        // Idempotency short-circuit per
        // vm-provisioning-lifecycle.provision.idempotency@v1.
        //
        // ORDER 1082-9rub: idempotency means "this already SUCCEEDED", not "a
        // file from a previous attempt is lying around". is_provisioned() is a
        // stat() of rootfs.img, so on its own it returns Ok(()) — reporting
        // provisioning success — for a guest whose image was created and whose
        // cloud-init then aborted. Require the guest's own completion record.
        if self.is_provisioned() && self.provisioning_completed() {
            return Ok(());
        }
        // The legacy tarball import path never existed on macOS: this trait
        // method used to reach two `unimplemented!` placeholders. macOS
        // provisions through `VzRuntime::fetch_fedora_cloud_image` (Fedora
        // Cloud qcow2 download + qemu-img convert/resize), driven by
        // `action_host::run_start` and `diagnose::provision_main`.
        Err("tarball provisioning is not a macOS path — provision via \
             VzRuntime::fetch_fedora_cloud_image (qcow2), as \
             action_host::run_start and diagnose::provision_main do"
            .to_string())
    }

    async fn start(&self) -> Result<(), VmError> {
        use objc2::ClassType;
        use objc2_virtualization::VZVirtualMachine;
        use std::time::Instant;

        // Phase 1 interim: VzRuntime::start expects the rootfs.img path
        // already populated at `<image_root>/rootfs.img`. Phase 4 will
        // materialize via recipe per D6; for now callers point image_root
        // at a manually-built rootfs (qemu-img convert of a Fedora cloud
        // image — same path vz-spike uses).
        let rootfs = self.rootfs_image_path();
        if !rootfs.exists() {
            return Err(format!(
                "VzRuntime::start: rootfs not found at {} \
                 (Phase 4 / D6 amendment will materialize via recipe)",
                rootfs.display()
            ));
        }

        // Refuse double-start.
        {
            let slot = self
                .vm
                .lock()
                .map_err(|e| format!("vm lock poisoned: {e}"))?;
            if slot.is_some() {
                return Err("VzRuntime::start: VM already running".into());
            }
        }

        // ORDER 811-j9fc. Before anything WRITES the image root (the read-only
        // checks above may answer first): an unentitled binary (a plain
        // `cargo build` tray) used to grow the disk, regenerate cidata.iso and
        // create the swap image, then fail inside VZ's validate with a message
        // that never named the signed build.
        let exe = crate::vz_entitlement::current_exe_display();
        crate::vz_entitlement::preflight_with(crate::vz_entitlement::probe_running_process, &exe)?;

        // Order 1481-2bth: grow the disk before it is attached.
        // A failure here is reported, never fatal: the VM boots at its
        // current size.
        // 1918-vzsr: a restore resumes a guest that already knows its disk
        // size, swap device and shutdown token, so none of them may change.
        let restoring = self
            .restore_from
            .lock()
            .map_err(|e| format!("restore lock poisoned: {e}"))?
            .take();
        if restoring.is_none()
            && let Err(e) = grow_guest_disk_if_needed(&rootfs)
        {
            eprintln!("[tillandsias-vz] guest disk growth skipped: {e}");
        }

        // 1918-vzsr: pin the identity so a later restore can match it.
        let identity = {
            let mut slot = self
                .identity
                .lock()
                .map_err(|e| format!("identity lock poisoned: {e}"))?;
            match (&restoring, slot.as_ref()) {
                (Some(_), Some(kept)) => kept.clone(),
                _ => {
                    let fresh = boot::MachineIdentity::fresh();
                    *slot = Some(fresh.clone());
                    fresh
                }
            }
        };

        let cidata_iso_path = self.image_root.join("cidata.iso");
        let kept_token = if restoring.is_some() {
            self.shutdown_token.lock().ok().and_then(|t| t.clone())
        } else {
            None
        };
        let shutdown_token = match kept_token {
            Some(t) => t,
            None => mint_shutdown_token()?,
        };
        self.generate_cidata_iso(&cidata_iso_path, &shutdown_token)?;
        *self
            .shutdown_token
            .lock()
            .map_err(|e| format!("shutdown token lock poisoned: {e}"))? = Some(shutdown_token);

        // Route guest serial to console.log (headless modes) or host stderr
        // (tray, default). Opening console.log and handing its raw fd to the VZ
        // attachment keeps the getty's terminal-probe escapes off the user's
        // terminal. The fd is intentionally leaked — it lives for the VM's
        // lifetime; on open failure we fall back to stderr (None).
        let serial_writer_fd = if self
            .serial_to_log
            .load(std::sync::atomic::Ordering::Relaxed)
        {
            use std::os::fd::IntoRawFd;
            // 690-cb62: bound the log before opening it append. Every VM start
            // appends a boot banner plus the getty's terminal-probe escapes, and
            // nothing pruned it — the only code that removed console.log was the
            // destructive reset. Measured on this host: 43 KB / 62 boots, then
            // 54 KB / 78 boots ~22 hours later, i.e. ~680 bytes per start and
            // strictly monotonic. Not urgent by volume; unbounded by design.
            Self::rotate_console_log_if_oversized(&self.console_log_path());
            self.console_boot_offset.store(
                std::fs::metadata(self.console_log_path())
                    .map(|m| m.len())
                    .unwrap_or(0),
                std::sync::atomic::Ordering::Relaxed,
            );
            std::fs::OpenOptions::new()
                .create(true)
                .append(true)
                .open(self.console_log_path())
                .ok()
                .map(|f| f.into_raw_fd())
        } else {
            None
        };

        // GUEST SIZING: HOST-HEADROOM-AWARE (order 919-jii2, operator decision
        // 2026-08-28), superseding the pinned 4 GiB / 4-vCPU policy of 689-eux9.
        //
        // WHY THE PIN WAS RIGHT AND IS NOW WRONG. 689-eux9 measured, on a
        // Mac17,3 / Apple M5 / 10 cores / 16 GiB, an IDLE guest at 4 GiB with
        // SWAP USED = 0, and concluded there was no pressure to relieve. That
        // measurement was honest and it still stands — for the workload it
        // measured. The workload changed: 919-jii2 records a forge running
        // local inference in which 4 GiB is not a comfort question but a
        // capability wall. Measured in-guest on that same host: qwen2.5:0.5b
        // and 1.5b load but fabricate on 6/6 spec queries, 3b has under 1 GiB
        // of headroom for OS + KV cache, and 7b — the size sibling GPU hosts
        // report as the accuracy sweet spot — cannot load at all. The pin did
        // not make the guest slow; it made a whole class of work impossible.
        //
        // WHAT REPLACES IT, AND WHAT SURVIVES. `guest_sizing` below is a pure
        // function of (host cores, host RAM), so the second pinned-policy
        // rationale — that a host-derived size makes cross-host measurements
        // incomparable (798-q4m9, 807-bjjv) — is answered without reverting:
        // a measurement names the host's cores and RAM and the size is then
        // reproducible from them, and TILLANDSIAS_VZ_CPU_COUNT_FOR_MEASUREMENT
        // still constrains the guest to a fixed vCPU count for any benchmark
        // that needs one. The floor is what keeps a small host working: the
        // policy never hands the guest less than the 4 GiB / 4 vCPU it had.
        //
        // HONEST LIMIT: the 8 GiB figure comes from model arithmetic (a 7B
        // quantized model plus OS plus the forge stack), not from a loaded
        // measurement of this guest at 8 GiB. 919-jii2's closure asks for that
        // measurement; this is the allocation it will be measured at.
        //
        // Baseline record: cheatsheets/runtime/macos-vz-guest-boot-baseline.md
        let (pinned_cpu_count, guest_memory_bytes) =
            guest_sizing(host_logical_cores(), host_memory_bytes());
        // 2521-kpan measurement seams (memory, balloon); unset = these defaults.
        let measure = measurement_overrides(&|k| std::env::var(k).ok(), guest_memory_bytes);
        if measure.memory_bytes != guest_memory_bytes || !measure.balloon {
            eprintln!(
                "[tillandsias-vz] MEASUREMENT OVERRIDE (2521-kpan): memory={} GiB balloon={} \
                 (host-derived default {} GiB, balloon on). Not a supported configuration.",
                measure.memory_bytes / (1024 * 1024 * 1024),
                measure.balloon,
                guest_memory_bytes / (1024 * 1024 * 1024)
            );
        }
        let guest_memory_bytes = measure.memory_bytes;
        eprintln!(
            "[tillandsias-vz] guest sizing: {pinned_cpu_count} vCPU / {} GiB (host: {} cores / {} \
             GiB) — order 919-jii2 host-headroom-aware allocation",
            guest_memory_bytes / (1024 * 1024 * 1024),
            host_logical_cores(),
            host_memory_bytes() / (1024 * 1024 * 1024),
        );

        // 978-juw4: the reserve is authoritative, so a host too small to fund
        // a usable guest now produces a number rather than being silently
        // rounded up to a floor it cannot afford. Refuse LOUDLY here instead of
        // booting a guest that dies under its first container build — the
        // failure this replaces was a wedged forge with no error anywhere.
        if guest_memory_bytes < GUEST_MIN_VIABLE_MEMORY_BYTES {
            return Err(VmError::from(format!(
                "host too small to run a forge: {} GiB of RAM leaves {} GiB for the guest after \
                 the {} GiB host reserve, below the {} GiB minimum. Tillandsias needs about {} GiB \
                 of physical memory on macOS.",
                host_memory_bytes() / (1024 * 1024 * 1024),
                guest_memory_bytes / (1024 * 1024 * 1024),
                HOST_RESERVED_MEMORY_BYTES / (1024 * 1024 * 1024),
                GUEST_MIN_VIABLE_MEMORY_BYTES / (1024 * 1024 * 1024),
                (HOST_RESERVED_MEMORY_BYTES + GUEST_MIN_VIABLE_MEMORY_BYTES) / (1024 * 1024 * 1024),
            )));
        }

        // MEASUREMENT SEAM — NOT a scaling knob (798-q4m9 criterion 3).
        //
        // Deliberately NOT read from a config file or a menu: it is unset in
        // every normal launch, and a value outside 1..=the derived count is
        // ignored rather than honoured, so it can only ever CONSTRAIN the guest
        // for a measurement — never grow it past what the host-headroom policy
        // already allowed.
        let cpu_count = std::env::var("TILLANDSIAS_VZ_CPU_COUNT_FOR_MEASUREMENT")
            .ok()
            .and_then(|v| v.parse::<usize>().ok())
            .filter(|n| (1..=pinned_cpu_count).contains(n))
            .inspect(|n| {
                eprintln!(
                    "[tillandsias-vz] MEASUREMENT OVERRIDE: cpu_count={n} (host-derived default is \
                     {pinned_cpu_count}). This is a 798-q4m9 measurement seam, not a supported \
                     configuration."
                );
            })
            .unwrap_or(pinned_cpu_count);

        // VZ refuses to validate a share whose source directory is missing, so
        // this must exist BEFORE the config is built — on a fresh host nothing
        // has been downloaded yet and the directory would not otherwise be
        // there. Failure is not fatal: a VM that boots without its cache share
        // is degraded (it re-downloads into rootfs.img, the old behaviour), and
        // that is strictly better than refusing to start.
        let model_cache = model_cache_dir();
        let mut shares = vec![boot::VzShare {
            host_dir: home_src_dir(),
            tag: "home-src".to_string(),
            read_only: false,
        }];

        // ORDER 1055-e8ie. THE ONLY GUEST->HOST CHANNEL THAT SURVIVES A DEAD
        // WIRE.
        //
        // The provisioning script records start/complete/failed here. It has to
        // be a SHARE and not a path inside the guest, because the question the
        // record answers — did provisioning finish — is asked precisely when
        // the guest cannot be reached. Order 272 makes the secure control wire
        // the only host<->guest channel and masks every sshd surface, so when
        // provisioning fails there is no way in: `--exec-guest` rides the wire
        // that is down, and macOS cannot mount the guest's ext4. MEASURED on
        // macneo 2026-09-05: a guest that never reached Ready, whose marker was
        // readable only by grepping the raw disk image from the host.
        //
        // The first version of this marker (459df06fe) wrote to /var/log inside
        // the guest and its comment said "where the host can read it after the
        // fact". Nothing could: `grep -rn provision-marker` found no reader
        // anywhere in the tree. A record in the guest is not host-readable on
        // this platform, and writing one there is the packet's own defect
        // repeated one layer along.
        //
        // Same create-before-config discipline and same graceful degrade as the
        // two shares below: VZ refuses to validate a share whose source
        // directory is missing, and a VM that boots without this share is
        // degraded — provisioning still runs, the host just cannot tell whether
        // it finished — which is strictly better than refusing to start.
        let provision_state = self.provision_state_dir();
        match std::fs::create_dir_all(&provision_state) {
            Ok(()) => shares.push(boot::VzShare {
                host_dir: provision_state,
                tag: PROVISION_STATE_SHARE_TAG.to_string(),
                read_only: false,
            }),
            Err(err) => eprintln!(
                "[tillandsias-vz] WARNING: could not create the provisioning-state directory {} \
                 ({err}). Booting WITHOUT the provision-state share — provisioning will run, but \
                 the host will not be able to tell a completed provision from an aborted one \
                 (order 1055-e8ie).",
                self.provision_state_dir().display()
            ),
        }

        // ORDER 1019-ivia: the guest binary is staged HERE, not under ~/src.
        // Same create-before-config discipline as the model cache below — VZ
        // refuses to validate a share whose source directory is missing, and on
        // a fresh host nothing has staged yet. READ-ONLY: the guest installs
        // FROM this directory and never writes to it, so the share cannot be
        // the path by which a guest corrupts the host's staged artifact.
        let guest_bin = tillandsias_core::guest_bin_path::guest_bin_dir();
        match std::fs::create_dir_all(&guest_bin) {
            Ok(()) => shares.push(boot::VzShare {
                host_dir: guest_bin,
                tag: tillandsias_core::guest_bin_path::GUEST_BIN_SHARE_TAG.to_string(),
                read_only: true,
            }),
            Err(err) => eprintln!(
                "[tillandsias-vz] WARNING: could not create the guest-binary staging directory \
                 {} ({err}). Booting WITHOUT the guest-bin share — the guest will fall back to \
                 downloading a pinned release instead of installing the host's staged binary \
                 (order 1019-ivia).",
                tillandsias_core::guest_bin_path::guest_bin_dir().display()
            ),
        }
        match std::fs::create_dir_all(&model_cache) {
            Ok(()) => shares.push(boot::VzShare {
                host_dir: model_cache,
                tag: "model-cache".to_string(),
                read_only: false,
            }),
            Err(err) => eprintln!(
                "[tillandsias-vz] WARNING: could not create the model cache directory {} ({err}). \
                 Booting WITHOUT the model-cache share — models will land inside rootfs.img and \
                 will not survive a VM rebuild (order 804-deux).",
                model_cache.display()
            ),
        }

        // 1377-hcnv: a guest with no swap OOMs a spilling forge. A FRESH image
        // every launch, sized from the free space where it lives, deleted in
        // stop(). Boot without it rather than refuse to boot when it cannot be
        // made or no tier fits.
        let swap_image = self.image_root.join(boot::SWAP_IMAGE_FILE);
        self.owns_boot_artifacts
            .store(true, std::sync::atomic::Ordering::SeqCst);
        let free = boot::free_bytes_at(&self.image_root);
        let swap_disk = if restoring.is_some() && swap_image.exists() {
            // 1918-vzsr: the restored guest has this image swapped on.
            Some(swap_image)
        } else {
            match free.and_then(boot::swap_image_bytes_for_free) {
                None => {
                    boot::remove_swap_image(&swap_image);
                    eprintln!(
                        "[tillandsias-vz] WARNING: no swap tier fits beside {} (free bytes: {}; each \
                     tier must leave 20 GiB free). Booting WITHOUT guest disk swap — zram only \
                     (order 1377-hcnv).",
                        self.image_root.display(),
                        free.map_or_else(|| "unreadable".to_string(), |b| b.to_string())
                    );
                    None
                }
                Some(bytes) => match boot::fresh_sparse_swap_image(&swap_image, bytes) {
                    Ok(()) => Some(swap_image),
                    Err(err) => {
                        eprintln!(
                            "[tillandsias-vz] WARNING: could not create the swap image {} ({err}). \
                         Booting WITHOUT guest disk swap — a forge that spills past guest RAM \
                         will OOM (order 1377-hcnv).",
                            swap_image.display()
                        );
                        None
                    }
                },
            }
        };

        // 1642-cc54: the identity disk is created once and KEPT, so the Vault
        // store on it survives this rootfs. Boot without it rather than refuse
        // to boot; the guest then keeps the Vault on the rootfs, as before.
        let identity_image = self.image_root.join(boot::IDENTITY_IMAGE_FILE);
        let identity_disk =
            match boot::ensure_identity_image(&identity_image, boot::IDENTITY_IMAGE_BYTES) {
                Ok(()) => Some(identity_image),
                Err(err) => {
                    eprintln!(
                        "[tillandsias-vz] WARNING: could not create the identity disk {} ({err}). \
                         Booting WITHOUT it: sign-ins will not survive the next rebuild \
                         (1642-cc54).",
                        identity_image.display()
                    );
                    None
                }
            };

        // 2567-ctfs, MEASUREMENT ONLY: the containers disk exists only while
        // the override is set. Created once (the guest formats it on its first
        // boot and the 2449-kxrb reboot must find it again); a destroy removes
        // it with the VM directory. Refuse to boot rather than silently run
        // the arm on btrfs.
        let containers_disk = match measure.containers_fs {
            None => None,
            // Never on the first boot: cloud-init hangs on a blank disk there.
            Some(_) if !containers_disk_attaches_this_boot(&self.provision_state_text()) => None,
            Some(fs) => {
                let path = self.image_root.join(boot::CONTAINERS_IMAGE_FILE);
                boot::ensure_identity_image(&path, boot::CONTAINERS_IMAGE_BYTES).map_err(|e| {
                    format!(
                        "2567-ctfs: could not create the {fs} containers disk {}: {e}",
                        path.display()
                    )
                })?;
                Some(path)
            }
        };

        let spec = boot::VzBootConfig {
            cpu_count,
            memory_bytes: guest_memory_bytes,
            root_disk: Some(rootfs),
            cidata_iso: Some(cidata_iso_path),
            swap_disk,
            identity_disk,
            containers_disk,
            shares,
            nvram: Some(self.image_root.join("nvram.bin")),
            serial_writer_fd,
            entropy: true,
            balloon: measure.balloon,
            identity: Some(identity),
        };

        let cfg = boot::build_vm_configuration(&spec)?;
        unsafe { cfg.validateWithError() }.map_err(|e| {
            let raw = format!("validate: {}", e.localizedDescription());
            // 811-j9fc backstop, for when the probe above answered Unknown.
            crate::vz_entitlement::name_vz_entitlement_error(&raw, &exe).unwrap_or(raw)
        })?;

        let alloc = VZVirtualMachine::alloc();
        let vm = unsafe { VZVirtualMachine::initWithConfiguration(alloc, &cfg) };

        // Bridge VZ's dispatch-queue completion handler to this thread via a
        // mpsc channel, then pump CFRunLoop until the result arrives or 30s
        // elapses. The pump blocks this thread; the caller must run start()
        // on `tokio::task::spawn_blocking` if invoked from an async runtime.
        let (tx, rx) = std::sync::mpsc::channel::<Result<(), String>>();
        let vm_for_start = vm_handle::VmHandle(vm.clone());
        if let Some(saved) = restoring {
            // 1918-vzsr: restore the saved state, then resume it.
            vm_handle::VmHandle(vm.clone())
                .run_state_op(vm_handle::StateOp::Restore(saved), Duration::from_secs(300))?;
            vm_handle::VmHandle(vm.clone())
                .run_state_op(vm_handle::StateOp::Resume, Duration::from_secs(30))?;
        } else {
            boot::dispatch_to_main_queue(move || vm_for_start.start_and_report(tx));

            let deadline = Instant::now() + Duration::from_secs(30);
            loop {
                if let Ok(result) = rx.try_recv() {
                    result.map_err(|e| explain_start_failure(&e, spec.nvram.as_deref()))?;
                    break;
                }
                if Instant::now() >= deadline {
                    return Err("VzRuntime::start: VM start timed out after 30s".into());
                }
                boot::pump_cf_loop_for(Duration::from_millis(250));
            }
        }

        // ── Host-side vsock listener (order 830-xsk2) ────────────────────
        //
        // OPT-IN, and deliberately so. The eventual Metal inference lane needs
        // the host reachable from inside the guest, but registering a port on
        // every VM start would change startup for every user to serve a path
        // nothing uses yet. TILLANDSIAS_HOST_VSOCK_PORT names the port when a
        // caller wants it; unset, this is a no-op and boot is byte-identical.
        //
        // Registered on the MAIN QUEUE like every other VZ call in this file:
        // Virtualization.framework is not thread-safe, and binding from this
        // thread would be the same category of bug the start path avoids.
        //
        // A failure here does NOT fail the boot. The VM is already running and
        // usable for everything that does not need the reverse channel; killing
        // a working VM over an opt-in diagnostic port would be the worse
        // outcome. It is reported loudly instead.
        #[cfg(target_os = "macos")]
        if let Ok(port_s) = std::env::var("TILLANDSIAS_HOST_VSOCK_PORT") {
            match port_s.trim().parse::<u32>() {
                Ok(port) => {
                    let (ltx, lrx) = std::sync::mpsc::channel();
                    let vm_for_listen = vm_handle::VmHandle(vm.clone());
                    boot::dispatch_to_main_queue(move || {
                        vm_for_listen.bind_host_listener(port, ltx)
                    });
                    let deadline = Instant::now() + Duration::from_secs(5);
                    loop {
                        if let Ok(result) = lrx.try_recv() {
                            match result {
                                Ok(mut h) => {
                                    eprintln!(
                                        "[vz] host vsock: listening on port {port} — a guest \
                                         may now connect to CID 2"
                                    );
                                    // Order 830-xsk2. A listener with no relay
                                    // accepts and serves nothing, which reads
                                    // from the guest exactly like a dead
                                    // service. Opt-in for the same reason the
                                    // port is: naming a forward target is how a
                                    // caller says the host-native engine is
                                    // actually there.
                                    match std::env::var("TILLANDSIAS_HOST_VSOCK_FORWARD_TO") {
                                        Ok(t) => match t.trim().parse::<std::net::SocketAddr>() {
                                            Ok(addr) => match h.0.forward_to(addr) {
                                                Ok(()) => eprintln!(
                                                    "[vz] host vsock: forwarding accepted \
                                                     connections to {addr}"
                                                ),
                                                Err(e) => eprintln!(
                                                    "[vz] host vsock: could not start the relay \
                                                     to {addr}: {e}. Guest connections will be \
                                                     accepted and closed unserved."
                                                ),
                                            },
                                            Err(_) => eprintln!(
                                                "[vz] host vsock: \
                                                 TILLANDSIAS_HOST_VSOCK_FORWARD_TO={t:?} is not \
                                                 a host:port address; not forwarding"
                                            ),
                                        },
                                        Err(_) => eprintln!(
                                            "[vz] host vsock: no \
                                             TILLANDSIAS_HOST_VSOCK_FORWARD_TO set — accepting \
                                             connections but forwarding nowhere"
                                        ),
                                    }
                                    if let Ok(mut g) = self.host_listener.lock() {
                                        *g = Some(h);
                                    }
                                }
                                Err(e) => eprintln!(
                                    "[vz] host vsock: FAILED to listen on port {port}: {e}. The \
                                     VM is running; only the reverse channel is unavailable."
                                ),
                            }
                            break;
                        }
                        if Instant::now() >= deadline {
                            eprintln!(
                                "[vz] host vsock: listener bind did not complete within 5s on \
                                 port {port}; continuing without the reverse channel"
                            );
                            break;
                        }
                        boot::pump_cf_loop_for(Duration::from_millis(50));
                    }
                }
                Err(_) => eprintln!(
                    "[vz] host vsock: TILLANDSIAS_HOST_VSOCK_PORT={port_s:?} is not a port \
                     number; not listening"
                ),
            }
        }

        // Persist the handle so stop()/wait_ready() can address the same VM.
        let mut slot = self
            .vm
            .lock()
            .map_err(|e| format!("vm lock poisoned: {e}"))?;
        *slot = Some(vm_handle::VmHandle(vm));
        // 1642-cc54 (5b): a VM runs on this disk until a clean stop says so.
        if let Err(e) = mark_vm_running(&self.image_root) {
            eprintln!("[tillandsias-vz] could not write {RUNNING_MARKER_FILE}: {e}");
        }
        Ok(())
    }

    async fn stop(&self, drain_timeout: Duration) -> Result<(), VmError> {
        use std::time::Instant;

        // Take the handle for the duration of the stop dance so a concurrent
        // start() can't race (and so we drop it at the end → ref-count → 0 →
        // VZ frees the runtime objects).
        let handle = {
            let mut slot = self
                .vm
                .lock()
                .map_err(|e| format!("vm lock poisoned: {e}"))?;
            slot.take()
                .ok_or_else(|| "VzRuntime::stop: VM not running".to_string())?
        };
        let vm = &handle.0;

        // Phase 1 cut: requestStop is synchronous-ish (returns immediately;
        // the actual stop happens on the VZ dispatch queue). We pump CFRunLoop
        // for up to `drain_timeout` waiting for the VM state to transition to
        // Stopped via a delegate-equivalent poll, then call hard stop() on
        // timeout to guarantee bounded shutdown.
        //
        // We don't yet observe VZVirtualMachineDelegate.guestDidStop — the
        // delegate plumbing is a follow-on iteration. Instead we poll
        // `state` (== `VZVirtualMachineStateStopped` = 4) every 250 ms while
        // pumping the runloop so VZ callbacks can fire.
        //
        // 690-xeda recorded justification (the no-polling doctrine permits a
        // justified transient timer): this loop exists ONLY inside stop(),
        // bounded by `drain_timeout`, and contributes zero steady-state
        // wakeups — the 2026-08-16 idle measurement (3.11 -> 1.92 wakeups/s
        // after the tick-loop retirement) was taken with this code present
        // and idle. The runloop pump is load-bearing while we wait (VZ
        // delivers its state transitions and completion blocks via the
        // pumped loop), so replacing the poll means real delegate plumbing,
        // not a blocking wait — and the shutdown path is exactly where the
        // 690-xeda windows near-miss (a guest that killed itself every 30s,
        // caught only by a measurement guard) says not to rewire casually.
        // If the delegate lands, remove this justification with it.
        //
        // 1429-u2wd: EVERY VZ call below goes through `on_vm_queue`. The VM
        // was created on the main dispatch queue (start() dispatches there),
        // and VZ asserts that queue on each call. Called from a tokio worker
        // (the tray's Stop VM and Reset guest), a direct call trapped in
        // dispatch_assert_queue (EXC_BREAKPOINT, tillandsias-tray-2026-09-26-
        // 211531.ips). On the main thread the call runs inline, exactly as
        // before; off it, the call hops to the main queue and this thread
        // waits for the answer.
        // ORDER 1430-rnpd: the guest now powers itself off once the tray's
        // VmShutdownRequest is acked, so the VM may already be Stopped (state 0)
        // here, or stop between this check and requestStop. Both are a CLEAN
        // stop, not a requestStop failure; the poll below then sees state 0.
        //
        // 1642-cc54: where the console stood when the host asked for the stop.
        // Only a clean-off line written AFTER this offset, carrying this boot's
        // token, is honoured below. A missing console or token honours nothing,
        // which leaves the drain timeout and its force-stop in charge.
        let console_path = self.console_log_path();
        let console_from = std::fs::metadata(&console_path)
            .map(|m| m.len() as usize)
            .unwrap_or(usize::MAX);
        let token = self
            .shutdown_token
            .lock()
            .ok()
            .and_then(|t| t.clone())
            .unwrap_or_default();
        let already_stopped = on_vm_queue(vm, |vm| unsafe { vm.state() }.0)? == 0;
        if !already_stopped {
            let request_result = on_vm_queue(vm, |vm| {
                unsafe { vm.requestStopWithError() }
                    .map_err(|e| e.localizedDescription().to_string())
            })?;
            if let Err(msg) = request_result {
                // The VM may already be stopped or in an invalid state for stop.
                // Returning here would leak the VM in a weird state; better to
                // surface and let the caller decide.
                if on_vm_queue(vm, |vm| unsafe { vm.state() }.0)? != 0 {
                    return Err(format!("VzRuntime::stop: requestStop failed: {msg}"));
                }
            }
        }

        // Hard stop: `stop:completionHandler:` is the force-stop variant; wait
        // briefly for it, then return regardless.
        let force_stop = || -> Result<(), VmError> {
            let (tx, rx) = std::sync::mpsc::channel::<()>();
            on_vm_queue(vm, move |vm| {
                let handler = block2::RcBlock::new(move |_err: *mut objc2_foundation::NSError| {
                    let _ = tx.send(());
                });
                unsafe { vm.stopWithCompletionHandler(&handler) };
            })?;
            let force_deadline = Instant::now() + Duration::from_secs(5);
            while Instant::now() < force_deadline {
                if rx.try_recv().is_ok() {
                    break;
                }
                wait_for_vz(Duration::from_millis(100));
            }
            Ok(())
        };

        let deadline = Instant::now() + drain_timeout;
        let stop_res = loop {
            // VZ state enum: 0=Stopped, 1=Running, 2=Paused, 3=Error, 4=Starting,
            // 5=Pausing, 6=Resuming, 7=Stopping, 8=Saving, 9=Restoring.
            let state = on_vm_queue(vm, |vm| unsafe { vm.state() }.0)?;
            // 1642-cc54: the guest's systemd-shutdown hook reported, with this
            // boot's token and after our request, that every filesystem is
            // unmounted and `/` is read-only. Its kernel then stalls in the
            // power-off for ~53 s (measured: VZ stays Running), so finish the
            // stop now. The disk is clean, so this force-stop is a clean stop.
            let clean_off = state != 0
                && read_from(&console_path, console_from)
                    .is_some_and(|tail| clean_off_reported(&tail, 0, &token));
            let poll = classify_stop_poll(state, clean_off, Instant::now() >= deadline);
            // Criterion 5: the marker is cleared ONLY when the poll says the
            // disk is clean. A timed-out drain leaves it, so the next launch
            // rebuilds that disk rather than booting it as if it were clean.
            if poll.disk_is_clean() {
                if poll == StopPoll::CleanOffReported {
                    force_stop()?;
                    eprintln!(
                        "[tillandsias-vz] stop: guest reported a clean power-off (token matched); \
                         finished the stalled power-off"
                    );
                }
                mark_vm_stopped_cleanly(&self.image_root);
                break Ok(());
            }
            if poll == StopPoll::TimedOut {
                force_stop()?;
                // 1642-cc54: name the state VZ was in when the drain gave up.
                // A guest that already printed "Shutting down." while VZ still
                // reads Running is a guest kernel stuck in its power-off; one
                // VZ reads Stopping is the host waiting on VZ.
                break Err(drain_timeout_message(drain_timeout, state));
            }
            wait_for_vz(Duration::from_millis(250));
        };

        // Explicitly drop handle to release VZ and unlock any files.
        drop(handle);

        // Clean up the cidata ISO.
        let cidata_path = self.image_root.join("cidata.iso");
        if cidata_path.exists() {
            let _ = std::fs::remove_file(&cidata_path);
        }
        // 1377-hcnv: throw the swap image away on shutdown (operator ruling).
        boot::remove_swap_image(&self.image_root.join(boot::SWAP_IMAGE_FILE));

        stop_res
    }

    async fn exec(&self, argv: &[&str]) -> Result<ExitStatus, VmError> {
        // Non-interactive guest exec over the control wire, mirroring
        // WslRuntime::exec (`wsl --exec`) for cross-platform VmRuntime parity.
        // Route through the normalized GuestTransport facade so the macOS
        // one-shot path shares the same ExecOneShot primitive as platform
        // callers that use GuestEndpoint::MacVz directly.
        use std::os::unix::process::ExitStatusExt;
        use tillandsias_control_wire::guest_transport::{
            ExecRequest, GuestEndpoint, GuestTransport,
        };
        use tillandsias_control_wire::transport::CONTROL_WIRE_VSOCK_PORT;

        let out = <Self as GuestTransport>::exec(
            self,
            &GuestEndpoint::MacVz {
                port: CONTROL_WIRE_VSOCK_PORT,
            },
            ExecRequest::new(argv),
        )
        .await
        .map_err(|e| format!("VzRuntime::exec: {e}"))?;

        // Synthesize a Unix ExitStatus from the facade's exit-code result
        // (high byte = WEXITSTATUS).
        let raw = (out.exit_code & 0xff) << 8;
        Ok(ExitStatus::from_raw(raw))
    }

    async fn wait_ready(&self, timeout: Duration) -> Result<(), VmError> {
        use std::time::Instant;

        // Two-stage readiness check (Phase 1 step 1.8 — m1b sub-task C):
        //   1. Structural: poll VZVirtualMachineState until Running. Means
        //      VZ accepted the start and the guest kernel is executing.
        //   2. Functional: connect_to_vm_vsock(CONTROL_WIRE_VSOCK_PORT)
        //      until success. Means the in-VM tillandsias-headless's
        //      vsock_server has actually bound the port and is accepting
        //      connections.
        //
        // The full Hello/HelloAck handshake check is the next layer up —
        // belongs in tillandsias-host-shell::vsock_client, not in
        // VmRuntime::wait_ready. A successful TCP-equivalent connect is
        // enough to say "the listener is alive."
        //
        // Backoff cadence matches host-shell::vsock_client::BACKOFF_SCHEDULE
        // (250 → 500 → 1000 → 2000 → 4000 ms, capped) so the chain
        // start → wait_ready → vsock connect has consistent perceived
        // latency in the tray.

        // Order 2449-kxrb: as in wait_phase_ready, a guest that powers off to
        // boot its upgraded kernel is started again once, with a fresh deadline.
        let mut rebooted = false;
        'boot: loop {
            // ── Stage 1: structural state-poll ────────────────────────────
            let deadline = Instant::now() + timeout;
            let backoff_ms = [250u64, 500, 1000, 2000, 4000];
            let mut step = 0usize;
            loop {
                // Re-acquire the lock briefly each iteration so we don't hold
                // it across the multi-second CFRunLoop pump (would block
                // concurrent stop()).
                let state = {
                    let guard = self
                        .vm
                        .lock()
                        .map_err(|e| format!("vm lock poisoned: {e}"))?;
                    let vm = match guard.as_ref() {
                        Some(h) => &h.0,
                        None => {
                            return Err(
                                "VzRuntime::wait_ready: VM not running (start() first)".into()
                            );
                        }
                    };
                    unsafe { vm.state() }.0
                };
                // 1 = VZVirtualMachineStateRunning → proceed to stage 2.
                if state == 1 {
                    break;
                }
                // 3 = Error; abort immediately.
                if state == 3 {
                    return Err(format!(
                        "VzRuntime::wait_ready: VM state Error (={state}) during stage 1"
                    ));
                }
                if Instant::now() >= deadline {
                    return Err(format!(
                        "VzRuntime::wait_ready: stage 1 timeout after {}s; final state={state}",
                        timeout.as_secs()
                    ));
                }
                let wait_ms = backoff_ms[step.min(backoff_ms.len() - 1)];
                step = step.saturating_add(1);
                boot::pump_cf_loop_for(Duration::from_millis(wait_ms));
            }

            // ── Stage 2: functional vsock-probe ───────────────────────────
            // CONTROL_WIRE_VSOCK_PORT comes from tillandsias-control-wire (the
            // shared canonical constant). The in-VM headless's vsock_server
            // binds (VMADDR_CID_ANY, 42420) on startup; we treat a successful
            // host-side connect as proof the listener is up.
            use tillandsias_control_wire::transport::CONTROL_WIRE_VSOCK_PORT;
            let mut step = 0usize;
            loop {
                let remaining = deadline.saturating_duration_since(Instant::now());
                if remaining.is_zero() {
                    return Err(format!(
                        "VzRuntime::wait_ready: stage 2 timeout after {}s (vsock listener \
                     never came up at port {CONTROL_WIRE_VSOCK_PORT})",
                        timeout.as_secs()
                    ));
                }
                if self
                    .reboot_if_guest_requested(rebooted, "VzRuntime::wait_ready")
                    .await?
                {
                    rebooted = true;
                    continue 'boot;
                }
                // Cap per-probe budget at 1s so we don't burn the whole
                // remaining timeout in a single connect attempt that hits
                // VFR-internal slow paths.
                let probe_timeout = remaining.min(Duration::from_secs(1));
                let connect_result = {
                    let guard = self
                        .vm
                        .lock()
                        .map_err(|e| format!("vm lock poisoned: {e}"))?;
                    let vm = match guard.as_ref() {
                        Some(h) => &h.0,
                        None => {
                            return Err("VzRuntime::wait_ready: VM stopped during stage 2".into());
                        }
                    };
                    crate::transport_macos::connect_to_vm_vsock(
                        vm,
                        CONTROL_WIRE_VSOCK_PORT,
                        probe_timeout,
                    )
                };
                match connect_result {
                    Ok(_vsock_fd) => {
                        // Drop immediately — the probe is success-on-connect.
                        // Hello/HelloAck handshake is the host-shell's job.
                        return Ok(());
                    }
                    Err(crate::transport_macos::ConnectError::NoSocketDevice)
                    | Err(crate::transport_macos::ConnectError::UnexpectedSocketDeviceKind) => {
                        // Structural config error — no point retrying.
                        return Err(
                            "VzRuntime::wait_ready: VM config missing virtio-vsock device"
                                .to_string(),
                        );
                    }
                    Err(_transient) => {
                        // Timeout / VzError / NullConnection — keep retrying.
                        let wait_ms = backoff_ms[step.min(backoff_ms.len() - 1)];
                        step = step.saturating_add(1);
                        boot::pump_cf_loop_for(Duration::from_millis(wait_ms));
                    }
                }
            }
        }
    }
}

/// Order 2449-kxrb. What a ready-wait does when the guest STOPPED on its own.
///
/// The provisioning script powers the guest off once, on purpose, when the OS
/// upgrade installed a newer kernel than the one running, so that nothing is
/// built on the replaced kernel (v56.11.28.1 macOS smoke, n=1: two kernel oopses
/// during the image builds). It records `phase reboot-requested` first. That
/// stop is answered by booting the VM again, once. Any other stop while waiting,
/// or a second request in one wait, is an error that names its case.
#[derive(Debug, PartialEq, Eq)]
#[cfg_attr(not(target_os = "macos"), allow(dead_code))]
pub(crate) enum GuestStopped {
    BootUpgradedKernel,
    Fail(String),
}

#[cfg_attr(not(target_os = "macos"), allow(dead_code))]
pub(crate) fn guest_stopped_verdict(
    provision_state: &str,
    already_rebooted: bool,
    who: &str,
) -> GuestStopped {
    let requested = provision_state
        .lines()
        .any(|l| l.trim() == "phase reboot-requested");
    match (requested, already_rebooted) {
        (true, false) => GuestStopped::BootUpgradedKernel,
        (true, true) => GuestStopped::Fail(format!(
            "{who}: the guest asked for a second kernel reboot in one boot sequence \
             (2449-kxrb allows one); not rebooting again"
        )),
        (false, _) => GuestStopped::Fail(format!(
            "{who}: the guest powered off while the host waited for it, without \
             requesting a kernel reboot"
        )),
    }
}

/// Semantic readiness: wait until the in-VM headless reports `VmPhase::Ready`.
///
/// Separate `impl` block (not part of the `VmRuntime` trait) so macOS-specific
/// callers can use it directly on `VzRuntime` without touching the trait surface.
///
/// @trace plan/issues/osx-next-work-queue-2026-05-25.md#macos-tray/wait-ready-phase-signal
#[cfg(target_os = "macos")]
impl VzRuntime {
    /// The VZ state now, `None` when no VM handle is held. 0 is stopped.
    fn vm_state_now(&self) -> Result<Option<isize>, VmError> {
        let guard = self
            .vm
            .lock()
            .map_err(|e| format!("vm lock poisoned: {e}"))?;
        Ok(guard.as_ref().map(|h| unsafe { h.0.state() }.0))
    }

    /// Order 2641-m7qf: the VZ state, read ON THE VM'S QUEUE, so a tokio worker
    /// (the tray's status poll) may ask it without trapping in
    /// dispatch_assert_queue (1429-u2wd). `None` when no VM handle is held,
    /// which includes a deliberate stop (stop() takes the handle). 0 is
    /// Stopped and 3 is Error (see `vz_state_name`).
    pub fn vz_state(&self) -> Result<Option<isize>, VmError> {
        let vm = {
            let guard = self
                .vm
                .lock()
                .map_err(|e| format!("vm lock poisoned: {e}"))?;
            guard.as_ref().map(|h| h.0.clone())
        };
        match vm {
            None => Ok(None),
            Some(vm) => Ok(Some(on_vm_queue(&vm, |vm| unsafe { vm.state() }.0)?)),
        }
    }

    /// Order 2449-kxrb: when the guest stopped on its own, boot it again if it
    /// asked for that (`Ok(true)`), else return the named error. `Ok(false)`
    /// means it has not stopped.
    async fn reboot_if_guest_requested(
        &self,
        already_rebooted: bool,
        who: &str,
    ) -> Result<bool, VmError> {
        if self.vm_state_now()? != Some(0) {
            return Ok(false);
        }
        match guest_stopped_verdict(&self.provision_state_text(), already_rebooted, who) {
            GuestStopped::BootUpgradedKernel => {
                eprintln!(
                    "[tillandsias-vz] the guest powered off to boot its upgraded kernel \
                     before building anything (2449-kxrb); starting it again"
                );
                VmRuntime::stop(self, Duration::from_secs(10)).await?;
                VmRuntime::start(self).await?;
                Ok(true)
            }
            GuestStopped::Fail(msg) => Err(msg),
        }
    }

    /// Order 2641-m7qf: the same 2449-kxrb answer for a caller that is NOT in a
    /// ready-wait. The tray's status poll watches the VM after "Auto-boot: VM
    /// is running", and an in-place install's first boot re-runs provisioning,
    /// finds the upgraded kernel and powers off on purpose (v56.12.10.1 darwin
    /// smoke, console.log 53.8 s). Before this the poll saw only a dead VM and
    /// marked it failed, so every new Mac user had to quit and reopen.
    ///
    /// Reads the VZ state on the VM's queue (`vz_state`), safe from a tokio
    /// worker (1429-u2wd). `Ok(true)` booted it again; `Ok(false)` means it is
    /// not stopped; `Err` names why a stop is not one to answer.
    pub async fn reboot_if_kernel_reboot_requested(
        &self,
        already_rebooted: bool,
        who: &str,
    ) -> Result<bool, VmError> {
        if self.vz_state()? != Some(0) {
            return Ok(false);
        }
        match guest_stopped_verdict(&self.provision_state_text(), already_rebooted, who) {
            GuestStopped::BootUpgradedKernel => {
                eprintln!(
                    "[tillandsias-vz] {who}: the guest powered off to boot its upgraded kernel \
                     (2449-kxrb); starting it again (2641-m7qf)"
                );
                VmRuntime::stop(self, Duration::from_secs(10)).await?;
                VmRuntime::start(self).await?;
                Ok(true)
            }
            GuestStopped::Fail(msg) => Err(msg),
        }
    }

    /// Wait until the in-VM headless reports `VmPhase::Ready` (podman up,
    /// enclave network live) via a Hello/HelloAck + `VmStatusRequest` round-trip.
    ///
    /// Replaces raw-connect probe in `wait_ready` with an actual protocol check
    /// — no arbitrary wall-clock guessing. Caller stays blocked until:
    ///   - `VmPhase::Ready`  → `Ok(())`
    ///   - `VmPhase::Failed` → `Err` (headless gave up)
    ///   - `timeout` elapsed → `Err` (safety cutoff, not the primary mechanism)
    ///
    /// Requires a current-thread Tokio runtime on the macOS main thread
    /// (same constraint as `open_vsock_stream_current_thread`).
    ///
    /// `probe_once` performs one connect+probe attempt with a per-attempt
    /// timeout and returns the in-VM `VmPhase`. This crate does not depend on
    /// `tillandsias-secure-channel`, so it cannot decide Plain-vs-Secure
    /// itself — the caller supplies `probe_once` using the *same*
    /// secure-or-plain opener (`open_control_wire_stream` /
    /// `secure_control_wire_mode()`) it uses for its own user-action control
    /// wire traffic, so readiness probing never bypasses secure mode.
    /// @trace plan/issues/secure-channel-release-and-probe-hardening-2026-07-05.md
    ///
    /// `probe_once` takes only a per-attempt timeout (not `&Self`): callers
    /// close over their own `&VzRuntime` reference so the closure's returned
    /// future is a single concrete opaque type rather than one generic over
    /// an arbitrary borrow lifetime, which `rustc` cannot unify against an
    /// `FnMut(&Self, ..)` bound (async fn items don't satisfy HRTB `for<'a>
    /// Fn(&'a Self, ..) -> Fut` — the opaque future type captures the
    /// specific input lifetime it was defined with).
    pub async fn wait_phase_ready<F, Fut>(
        &self,
        timeout: Duration,
        mut probe_once: F,
    ) -> Result<(), VmError>
    where
        F: FnMut(Duration) -> Fut,
        Fut: std::future::Future<Output = Result<tillandsias_control_wire::VmPhase, String>>,
    {
        use std::time::Instant;
        use tillandsias_control_wire::VmPhase;

        // Order 2449-kxrb: a guest that powers off to boot its upgraded kernel
        // is started again ONCE, and the wait begins again with a fresh
        // deadline (the first boot spent its window upgrading the OS).
        let mut rebooted = false;
        'boot: loop {
            // Stage 1: wait until VZ kernel is Running (same as wait_ready stage 1).
            let deadline = Instant::now() + timeout;
            let backoff_ms = [250u64, 500, 1000, 2000, 4000];
            let mut step = 0usize;
            loop {
                let state = {
                    let guard = self
                        .vm
                        .lock()
                        .map_err(|e| format!("vm lock poisoned: {e}"))?;
                    let vm = match guard.as_ref() {
                        Some(h) => &h.0,
                        None => {
                            return Err(
                                "VzRuntime::wait_phase_ready: VM not running (start() first)"
                                    .into(),
                            );
                        }
                    };
                    unsafe { vm.state() }.0
                };
                if state == 1 {
                    break;
                }
                if state == 3 {
                    return Err(format!(
                        "VzRuntime::wait_phase_ready: VM state Error (={state})"
                    ));
                }
                if Instant::now() >= deadline {
                    return Err(format!(
                        "VzRuntime::wait_phase_ready: stage 1 timeout after {}s; state={state}",
                        timeout.as_secs()
                    ));
                }
                let wait_ms = backoff_ms[step.min(backoff_ms.len() - 1)];
                step = step.saturating_add(1);
                boot::pump_cf_loop_for(Duration::from_millis(wait_ms));
            }

            // Stage 2: probe VmPhase over the control wire until Ready.
            // Connect → Hello/HelloAck → VmStatusRequest → VmStatusReply.
            // Retry on Starting/Provisioning (headless up but enclave not yet live).
            step = 0;
            loop {
                if Instant::now() >= deadline {
                    return Err(format!(
                        "VzRuntime::wait_phase_ready: timeout after {}s (phase never reached Ready)",
                        timeout.as_secs()
                    ));
                }
                if self
                    .reboot_if_guest_requested(rebooted, "VzRuntime::wait_phase_ready")
                    .await?
                {
                    rebooted = true;
                    continue 'boot;
                }
                match probe_once(Duration::from_secs(2)).await {
                    Ok(VmPhase::Ready) => return Ok(()),
                    Ok(VmPhase::Failed) => {
                        return Err("VzRuntime::wait_phase_ready: VM phase is Failed".to_string());
                    }
                    Ok(phase) => {
                        // Starting / Provisioning / Draining / Stopping — keep waiting.
                        let _ = phase; // phase is Debug but we don't want the dep here
                        let wait_ms = backoff_ms[step.min(backoff_ms.len() - 1)];
                        step = step.saturating_add(1);
                        boot::pump_cf_loop_for(Duration::from_millis(wait_ms));
                    }
                    Err(_probe_err) => {
                        // Wire error (headless just started, framing not ready) — retry.
                        let wait_ms = backoff_ms[step.min(backoff_ms.len() - 1)];
                        step = step.saturating_add(1);
                        boot::pump_cf_loop_for(Duration::from_millis(wait_ms));
                    }
                }
            }
        }
    }
}

/// Order 2450-gkop. Kernel fault lines that mean the guest kernel itself failed.
pub const GUEST_KERNEL_FAULT_MARKERS: &[&str] = &[
    "Kernel panic",
    "Internal error: Oops",
    "Unable to handle kernel",
    "BUG: ",
    "soft lockup",
    "hard LOCKUP",
    "blocked for more than",
];

/// Order 2450-gkop. Name a DEAD guest instead of a stale connection.
///
/// The vsock exec's idle timeout says only that no bytes arrived for the idle
/// period. On the v56.11.28.1 macOS smoke (2026-11-28, n=1) the guest kernel
/// had oopsed seven minutes before that error fired, and the error read
/// `connection stale`, as if the guest were slow or the network had hiccupped.
/// This reads what THIS boot wrote to the serial console and answers, in order:
///
/// - `guest-panic:<line>` / `guest-kernel-oops:<line>`: the console carries a
///   kernel fault (the first one is quoted).
/// - `guest-unresponsive`: no fault line, but the console has been silent at
///   least as long as the vsock exec. A live guest keeps logging (health checks,
///   journald forwarding), so a guest that is silent on both channels is wedged,
///   not slow. That was this run's evidence: the console stopped 11 s after the
///   oops and never printed it, because that boot had no kernel console (2449-kxrb).
///
/// Anything else, or an error that is not the idle timeout, returns `None`, and
/// the caller keeps the original error.
pub fn dead_guest_verdict(
    err: &str,
    boot_console: &str,
    console_silent_for: Option<Duration>,
    idle: Duration,
    console_path: &str,
) -> Option<String> {
    if !err.contains("connection stale") {
        return None;
    }
    // The first fault line, quoted from its marker on (no timestamp prefix).
    if let Some(line) = boot_console.lines().find_map(|l| {
        GUEST_KERNEL_FAULT_MARKERS
            .iter()
            .find_map(|m| l.find(m))
            .map(|at| &l[at..])
    }) {
        let kind = if line.contains("Kernel panic") {
            "guest-panic"
        } else {
            "guest-kernel-oops"
        };
        return Some(format!(
            "{kind}:{} — the guest kernel failed, which is why the exec went silent \
             (console: {console_path}; was: {err})",
            line.trim()
        ));
    }
    match console_silent_for {
        Some(s) if s >= idle => Some(format!(
            "guest-unresponsive: the guest console has also been silent for {}s, so the \
             guest is wedged, not slow (console: {console_path}; was: {err})",
            s.as_secs()
        )),
        _ => None,
    }
}

#[cfg(target_os = "macos")]
impl VzRuntime {
    /// Order 2450-gkop: rewrite an exec error as a dead-guest verdict when this
    /// boot's console shows the guest died (see [`dead_guest_verdict`]); else
    /// return it unchanged. Call it BEFORE `stop()`, which appends its own lines.
    pub fn explain_exec_error(&self, err: String) -> String {
        let path = self.console_log_path();
        let from = self
            .console_boot_offset
            .load(std::sync::atomic::Ordering::Relaxed);
        // No boot of ours wrote console.log (serial went to stderr): its age
        // says nothing about this guest, so make no claim.
        if from == u64::MAX {
            return err;
        }
        let bytes = std::fs::read(&path).unwrap_or_default();
        let from = usize::try_from(from).unwrap_or(usize::MAX).min(bytes.len());
        let boot_console = String::from_utf8_lossy(&bytes[from..]);
        let silent = std::fs::metadata(&path)
            .and_then(|m| m.modified())
            .ok()
            .and_then(|t| t.elapsed().ok());
        let idle = crate::vsock_exec::exec_idle_timeout().unwrap_or(Duration::from_secs(300));
        dead_guest_verdict(
            &err,
            &boot_console,
            silent,
            idle,
            &path.display().to_string(),
        )
        .unwrap_or(err)
    }
}

#[cfg(target_os = "macos")]
#[async_trait::async_trait]
impl tillandsias_control_wire::guest_transport::GuestTransport for VzRuntime {
    async fn open_stream(
        &self,
        ep: &tillandsias_control_wire::guest_transport::GuestEndpoint,
    ) -> io::Result<Box<dyn tillandsias_control_wire::transport::AsyncReadWrite + Unpin + Send>>
    {
        let port = macvz_port(ep)?;
        let stream = self
            .open_vsock_stream(port, GUEST_TRANSPORT_CONNECT_TIMEOUT)
            .await
            .map_err(macvz_io_error)?;
        Ok(Box::new(stream))
    }

    async fn exec(
        &self,
        ep: &tillandsias_control_wire::guest_transport::GuestEndpoint,
        req: tillandsias_control_wire::guest_transport::ExecRequest,
    ) -> io::Result<tillandsias_control_wire::guest_transport::ExecOutput> {
        let port = macvz_port(ep)?;
        let argv_refs: Vec<&str> = req.argv.iter().map(String::as_str).collect();
        let stdin = req.stdin.unwrap_or_default();

        let stream = self
            .open_vsock_stream(port, GUEST_TRANSPORT_CONNECT_TIMEOUT)
            .await
            .map_err(macvz_io_error)?;
        let out = crate::vsock_exec::exec_over_stream_with_input(stream, &argv_refs, &stdin)
            .await
            .map_err(io::Error::other)?;

        Ok(tillandsias_control_wire::guest_transport::ExecOutput {
            stdout: out.stdout,
            stderr: vec![],
            exit_code: guest_transport_exit_code(out.exit),
        })
    }

    async fn exec_streaming(
        &self,
        ep: &tillandsias_control_wire::guest_transport::GuestEndpoint,
        req: tillandsias_control_wire::guest_transport::ExecRequest,
        on_chunk: &mut (dyn FnMut(tillandsias_control_wire::guest_transport::ExecChunk) + Send),
    ) -> io::Result<tillandsias_control_wire::guest_transport::ExecOutput> {
        let port = macvz_port(ep)?;
        let argv_refs: Vec<&str> = req.argv.iter().map(String::as_str).collect();
        let stdin = req.stdin.unwrap_or_default();

        let stream = self
            .open_vsock_stream(port, GUEST_TRANSPORT_CONNECT_TIMEOUT)
            .await
            .map_err(macvz_io_error)?;
        let out = crate::vsock_exec::exec_over_stream_with_input_streaming(
            stream,
            &argv_refs,
            &stdin,
            |bytes: &[u8]| {
                on_chunk(
                    tillandsias_control_wire::guest_transport::ExecChunk::Stdout(bytes.to_vec()),
                )
            },
        )
        .await
        .map_err(io::Error::other)?;

        Ok(tillandsias_control_wire::guest_transport::ExecOutput {
            stdout: out.stdout,
            stderr: vec![],
            exit_code: guest_transport_exit_code(out.exit),
        })
    }
}

#[cfg(target_os = "macos")]
fn guest_transport_exit_code(exit: tillandsias_control_wire::PtyExit) -> i32 {
    match exit.signal {
        Some(signal) => 128 + signal,
        None => exit.code,
    }
}

#[cfg(target_os = "macos")]
fn macvz_port(ep: &tillandsias_control_wire::guest_transport::GuestEndpoint) -> io::Result<u32> {
    match ep {
        tillandsias_control_wire::guest_transport::GuestEndpoint::MacVz { port } => Ok(*port),
        other => Err(io::Error::other(format!(
            "VzRuntime GuestTransport: unsupported endpoint {other:?}"
        ))),
    }
}

#[cfg(target_os = "macos")]
fn macvz_io_error(err: OpenVsockError) -> io::Error {
    io::Error::other(format!("VzRuntime GuestTransport: {err}"))
}

// ---------------------------------------------------------------------------
// Non-macOS: cross-platform link stubs.
// ---------------------------------------------------------------------------

#[cfg(not(target_os = "macos"))]
#[async_trait::async_trait]
impl VmRuntime for VzRuntime {
    async fn provision(&self, _manifest: &ProvisionManifest) -> Result<(), VmError> {
        Err("VzRuntime is macOS-only".into())
    }

    async fn start(&self) -> Result<(), VmError> {
        Err("VzRuntime is macOS-only".into())
    }

    async fn stop(&self, _drain_timeout: Duration) -> Result<(), VmError> {
        Err("VzRuntime is macOS-only".into())
    }

    async fn exec(&self, _argv: &[&str]) -> Result<ExitStatus, VmError> {
        Err("VzRuntime is macOS-only".into())
    }

    async fn wait_ready(&self, _timeout: Duration) -> Result<(), VmError> {
        Err("VzRuntime is macOS-only".into())
    }
}

#[cfg(test)]
mod tests {
    /// 2066-d7g7: a runtime that never started this VM must not delete the
    /// live VM's swap image or cidata when it is dropped. Every short-lived
    /// VzRuntime on the same image_root (exec-guest, diagnose, tests) used to
    /// unlink the running guest's vm-swap.img, hiding its blocks from du.
    #[cfg(target_os = "macos")]
    #[test]
    fn dropping_a_runtime_that_never_started_leaves_the_live_vms_files() {
        let dir = tempfile::tempdir().unwrap();
        let swap = dir.path().join(SWAP_IMAGE_FILE);
        let cidata = dir.path().join("cidata.iso");
        std::fs::write(&swap, b"live").unwrap();
        std::fs::write(&cidata, b"live").unwrap();
        drop(VzRuntime::new(3, dir.path().to_path_buf()));
        assert!(
            swap.exists(),
            "a bystander runtime unlinked the live swap image"
        );
        assert!(
            cidata.exists(),
            "a bystander runtime removed the live cidata"
        );
    }

    use super::*;

    /// VZ calls in `text` that are NOT inside an `on_vm_queue(...)` call
    /// (1429-u2wd): each returned string is the offending line, trimmed.
    fn unmarshalled_vz_calls(text: &str) -> Vec<String> {
        const CALLS: [&str; 3] = [
            "requestStopWithError()",
            "vm.state()",
            "stopWithCompletionHandler(",
        ];
        // Byte spans covered by each `on_vm_queue(` ... matching `)`.
        let mut spans = Vec::new();
        let mut from = 0;
        while let Some(i) = text[from..].find("on_vm_queue(") {
            let open = from + i + "on_vm_queue".len();
            let mut depth = 0i32;
            let mut end = text.len();
            for (j, c) in text[open..].char_indices() {
                match c {
                    '(' => depth += 1,
                    ')' => {
                        depth -= 1;
                        if depth == 0 {
                            end = open + j;
                            break;
                        }
                    }
                    _ => {}
                }
            }
            spans.push((open, end));
            from = open;
        }
        let mut bad = Vec::new();
        for call in CALLS {
            for (at, _) in text.match_indices(call) {
                if !spans.iter().any(|&(s, e)| s < at && at < e) {
                    let line_start = text[..at].rfind('\n').map_or(0, |n| n + 1);
                    let line_end = text[at..].find('\n').map_or(text.len(), |n| at + n);
                    bad.push(text[line_start..line_end].trim().to_string());
                }
            }
        }
        bad
    }

    /// 1429-u2wd: `VzRuntime::stop` makes NO VZ call outside `on_vm_queue`,
    /// so a stop from a tokio worker (the tray's Stop VM and Reset guest)
    /// hops to the VM's queue instead of trapping in dispatch_assert_queue.
    /// An ABSENCE scan: it cannot be satisfied by a literal being present.
    ///
    /// NEGATIVE CONTROL: the pre-fix body (direct `vm.state()` and
    /// `requestStopWithError()`) must be flagged, and a marshalled call must not.
    #[test]
    fn stop_makes_no_vz_call_outside_the_vm_queue() {
        let neg = "let r = unsafe { vm.requestStopWithError() };\n\
                   let state = unsafe { vm.state() }.0;\n\
                   let ok = on_vm_queue(vm, |vm| unsafe { vm.state() }.0)?;\n";
        assert_eq!(
            unmarshalled_vz_calls(neg).len(),
            2,
            "negative control: the two direct calls are flagged, the marshalled one is not"
        );

        let source = include_str!("vz.rs");
        let window = source
            .split("async fn stop(&self, drain_timeout: Duration)")
            .nth(1)
            .and_then(|t| t.split("async fn exec(").next())
            .expect("VzRuntime::stop must exist, followed by exec()");
        assert!(
            window.contains("requestStopWithError"),
            "the stop window holds no requestStop at all — this scan is checking nothing"
        );
        let bad = unmarshalled_vz_calls(window);
        assert!(
            bad.is_empty(),
            "VZ calls in VzRuntime::stop outside on_vm_queue trap when stop runs on a \
             tokio worker (1429-u2wd): {bad:?}"
        );
    }

    /// ORDER 690-w94k item 1 — the pump must PARK, not SPIN, when the run
    /// loop mode has no sources.
    ///
    /// WHY A BARE THREAD. `CFRunLoopRunInMode` waits only while the mode has a
    /// source or timer; with none it returns kCFRunLoopRunFinished immediately.
    /// A freshly spawned thread has registered nothing, which is precisely the
    /// no-sources regime — and the regime several `pump_cf_loop_for` callers
    /// run in.
    ///
    /// WHY AN ITERATION COUNT rather than CPU time: this crate has no `libc`
    /// dependency, and wall-clock is identical either way (the loop honours its
    /// deadline whether it parks or spins) — so elapsed time cannot tell the
    /// two apart. The iteration count can, by four orders of magnitude.
    ///
    /// MEASURED BEFORE THE FIX on this host: 3,471,102 iterations in 250ms.
    /// After: single digits. The bound below is deliberately loose (500) so it
    /// pins the DEFECT rather than the timing of a particular machine — a
    /// spinning loop overshoots it by ~7000x, and no correct implementation
    /// comes near it.
    // 690-w94k landed this on osx-next, where `pub mod boot` is compiled — the
    // THIRD instance of the shape the two tests below already carry a comment
    // about (804-deux). `pub mod boot` is #[cfg(target_os = "macos")] and this
    // `mod tests` is #[cfg(test)] ONLY, so on Linux the test references a module
    // that does not exist and the lib-test target fails with E0433, taking
    // `cargo test --workspace` down with it — measured here on the relay of
    // 2026-09-15, which is the first compiler these arms meet. Gated at the TEST
    // and not at the module: a CFRunLoop park-versus-spin is genuinely macOS-only
    // behaviour, so skipping it off-macOS is honest, whereas widening the cfg on
    // `mod tests` would silently drop the platform-independent tests beside it.
    #[cfg(target_os = "macos")]
    #[test]
    fn pump_cf_loop_parks_instead_of_spinning_with_no_sources() {
        let before = boot::PUMP_CF_ITERATIONS.load(std::sync::atomic::Ordering::Relaxed);
        let handle = std::thread::spawn(|| {
            boot::pump_cf_loop_for(Duration::from_millis(250));
        });
        handle.join().expect("pump thread panicked");
        let iterations =
            boot::PUMP_CF_ITERATIONS.load(std::sync::atomic::Ordering::Relaxed) - before;

        assert!(
            iterations > 0,
            "the counter never moved ({iterations}) — the test measured nothing, \
             which is not the same as the loop behaving"
        );
        assert!(
            iterations < 500,
            "pump_cf_loop_for spun: {iterations} CFRunLoopRunInMode entries in 250ms. \
             With no sources the call returns kCFRunLoopRunFinished immediately, so a \
             loop that does not handle that result burns a core (order 690-w94k)."
        );
    }

    /// Order 804-deux, THE LOAD-BEARING TEST. Two shares reach the VZ
    /// configuration as two devices.
    ///
    /// This is the capability the packet's problem statement says did not
    /// exist: `VzBootConfig` carried a single `Option<PathBuf>` and a single
    /// tag, and the builder installed an `NSArray` of length one, so the model
    /// cache had nowhere to live except inside `rootfs.img`. Asserting the
    /// COUNT is what makes that structural claim falsifiable — it goes red if
    /// anyone collapses the list back to one, and it goes red for the specific
    /// mistake that is easiest to make here: calling
    /// `setDirectorySharingDevices` once per share, which replaces the device
    /// list each time and silently keeps only the last.
    ///
    /// Real VZ objects, on this host — not a source scan.
    // 804-deux landed this on osx-next, where `pub mod boot` is compiled. That
    // module is #[cfg(target_os = "macos")] (vz.rs:1066), but this `mod tests` is
    // #[cfg(test)] ONLY — so on Linux the test below references a module that
    // does not exist, and the lib-test target fails with E0433, taking
    // `cargo test --workspace` down with it. Gated at the TEST rather than at the
    // module because the doc comment is explicit that these need "Real VZ
    // objects, on this host — not a source scan": they are genuinely macOS-only,
    // so skipping them off-macOS is honest, whereas widening the cfg on
    // `mod tests` would silently drop the platform-independent tests beside them.
    #[cfg(target_os = "macos")]
    #[test]
    fn two_shares_become_two_directory_sharing_devices() {
        let a = tempfile::tempdir().unwrap();
        let b = tempfile::tempdir().unwrap();
        let spec = boot::VzBootConfig {
            shares: vec![
                boot::VzShare {
                    host_dir: a.path().to_path_buf(),
                    tag: "home-src".to_string(),
                    read_only: false,
                },
                boot::VzShare {
                    host_dir: b.path().to_path_buf(),
                    tag: "model-cache".to_string(),
                    read_only: false,
                },
            ],
            ..boot::VzBootConfig::defaults()
        };
        let cfg = boot::build_vm_configuration(&spec).expect("build config");
        let devices = unsafe { cfg.directorySharingDevices() };
        assert_eq!(
            devices.len(),
            2,
            "both shares must reach the VZ config; one device means the list \
             collapsed or setDirectorySharingDevices was called per-share"
        );
    }

    /// The empty case still installs no device at all — what `None` used to
    /// mean. Guards the other direction of the same change.
    // 804-deux landed this on osx-next, where `pub mod boot` is compiled. That
    // module is #[cfg(target_os = "macos")] (vz.rs:1066), but this `mod tests` is
    // #[cfg(test)] ONLY — so on Linux the test below references a module that
    // does not exist, and the lib-test target fails with E0433, taking
    // `cargo test --workspace` down with it. Gated at the TEST rather than at the
    // module because the doc comment is explicit that these need "Real VZ
    // objects, on this host — not a source scan": they are genuinely macOS-only,
    // so skipping them off-macOS is honest, whereas widening the cfg on
    // `mod tests` would silently drop the platform-independent tests beside them.
    #[cfg(target_os = "macos")]
    #[test]
    fn no_shares_installs_no_directory_sharing_device() {
        let spec = boot::VzBootConfig {
            shares: Vec::new(),
            ..boot::VzBootConfig::defaults()
        };
        let cfg = boot::build_vm_configuration(&spec).expect("build config");
        let devices = unsafe { cfg.directorySharingDevices() };
        assert_eq!(devices.len(), 0, "no shares must install no device");
    }

    /// The guest half of 804-deux: cloud-init must PERSIST the model-cache
    /// mount to /etc/fstab, for the same reason the home-src mount is
    /// persisted — cloud-init runs on first boot only, so a mount issued
    /// there and not written to fstab evaporates on every later boot, and the
    /// cache silently reverts to living inside rootfs.img.
    #[test]
    fn cloud_init_persists_the_model_cache_mount() {
        let source = include_str!("vz.rs");
        assert!(
            source.contains("model-cache /root/.cache/tillandsias/models virtiofs nofail 0 0"),
            "cloud-init must persist the model-cache virtio-fs mount in /etc/fstab"
        );
        // The mount point must match the path the headless actually derives:
        // the unit sets Environment=HOME=/root and main.rs joins
        // `.cache/tillandsias/models` onto $HOME. A mismatch here mounts the
        // share somewhere nothing reads, and the cache silently stays in the
        // image with no error anywhere.
        assert!(
            source.contains("Environment=HOME=/root"),
            "the model-cache mount point is derived from the unit's HOME; if that \
             changes, /root/.cache/tillandsias/models is the wrong path"
        );
    }

    /// 980-xcaf, THE GENERAL RULE. The qemu-img failure was one instance of a
    /// class, so pin the class rather than the instance.
    ///
    /// A macOS `.app` launched by LaunchServices does not inherit the user's
    /// shell PATH. Measured with `ps eww` on the live tray of a factory-fresh
    /// Mac (macOS 26.6), it receives exactly:
    ///
    /// ```text
    /// PATH=/usr/bin:/bin:/usr/sbin:/sbin
    /// ```
    ///
    /// So a bare-name spawn of anything Homebrew provides can NEVER resolve on
    /// a GUI launch, on any Mac, no matter what the operator installs. That is
    /// why `brew install qemu` did not fix the reported failure and why the
    /// shell-invoked `--provision` worked: two different PATHs, one binary.
    ///
    /// `/usr/bin/xz` does not exist on macOS either, which the same class of
    /// bug hid until this host found it. Needs NO GUI to check: the assertion
    /// is purely about what the provisioning path may name.
    #[test]
    fn provisioning_never_spawns_a_binary_absent_from_the_minimal_path() {
        let source = include_str!("vz.rs");
        // 1420-umka: EMPTY on purpose. A bare name resolves through whatever
        // PATH the process inherited, and `--provision` from a shell inherits
        // Homebrew's; only an absolute stock path means the same binary on
        // every launch. hdiutil, the last bare name, is /usr/bin/hdiutil now.
        const RESOLVES_BARE: &[&str] = &[];
        const MINIMAL_PATH_DIRS: &[&str] = &["/usr/bin/", "/bin/", "/usr/sbin/", "/sbin/"];

        // Concatenated so this scan cannot match its own source.
        let needle = format!("Command::{}(\"", "new");
        let mut offenders = Vec::new();
        for part in source.split(&needle).skip(1) {
            let Some(binary) = part.split('"').next() else {
                continue;
            };
            let ok = RESOLVES_BARE.contains(&binary)
                || MINIMAL_PATH_DIRS.iter().any(|d| binary.starts_with(d));
            if !ok {
                offenders.push(binary.to_string());
            }
        }
        assert!(
            offenders.is_empty(),
            "these spawns name binaries that a LaunchServices-started .app cannot resolve \
             (PATH=/usr/bin:/bin:/usr/sbin:/sbin): {offenders:?}. Use an absolute system path, \
             or do the work in-process. A Homebrew prefix is never on that PATH, so \
             \"tell the operator to install it\" is not a fix."
        );
    }

    /// 1055-e8ie criterion 4. The insufficient signal must SAY it is
    /// insufficient.
    ///
    /// The criterion as filed named cloud-init's `done` as the thing to
    /// correct. Measured while closing the packet: NOTHING in this tree
    /// consumes cloud-init's status — it appears only in this script, one doc
    /// comment, and a test name — so there was no consumer to make honest. The
    /// signal actually in use is `is_provisioned()`, a stat() of rootfs.img,
    /// branched on at ~20 call sites. The criterion was reworded to name it,
    /// with both versions recorded on the packet so the change is visible
    /// rather than absorbed.
    ///
    /// This pins the DOCUMENTED limitation, not the behaviour: the twenty
    /// branches are a separate packet. What must not silently return is a
    /// function whose name implies completion and whose doc does not say it
    /// measures a file.
    /// ORDER 1082-9rub. The predicate must distinguish the three states the
    /// guest can actually be in, and must not treat "I could not tell" as yes.
    ///
    /// These use a temp image root rather than the real one: a test that reads
    /// this host's actual provision record would pass or fail according to what
    /// the machine happens to hold, which is the shape that made three of my
    /// test attempts vacuous earlier today on a different packet.
    #[cfg(target_os = "macos")]
    #[test]
    fn provisioning_completed_distinguishes_complete_from_aborted_and_absent() {
        let tmp =
            std::env::temp_dir().join(format!("tillandsias-1082-9rub-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&tmp);
        let rt = VzRuntime::new(3, tmp.clone());

        // ABSENT: no record at all. Must be false — an unreadable signal is not
        // a completed provision, and reading it as one is this packet's defect.
        assert!(
            !rt.provisioning_completed(),
            "no record must not read as completed"
        );

        std::fs::create_dir_all(rt.provision_state_dir()).unwrap();

        // ABORTED: the script started and never reached its last statement.
        // This is the state a present rootfs.img hides.
        std::fs::write(
            rt.provision_state_path(),
            "tillandsias-provision-state v1\nwritten_at 1\nphase start\n",
        )
        .unwrap();
        assert!(
            !rt.provisioning_completed(),
            "a start with no completion is an ABORT, not a success"
        );

        // FAILED: the ERR trap fired.
        std::fs::write(
            rt.provision_state_path(),
            "tillandsias-provision-state v1\nwritten_at 2\nphase failed\nrc 1\n",
        )
        .unwrap();
        assert!(
            !rt.provisioning_completed(),
            "a failure must not read as completed"
        );

        // COMPLETE: the positive half. Without this the predicate could simply
        // return false always and every arm above would still pass.
        std::fs::write(
            rt.provision_state_path(),
            "tillandsias-provision-state v1\nwritten_at 3\nphase complete\n",
        )
        .unwrap();
        assert!(
            rt.provisioning_completed(),
            "the script's own completion record must be believed"
        );

        // A record that MENTIONS completion in another field must not count —
        // the guard scans the phase line, not the text (the quoted-history
        // lesson: prose about a thing is not the thing).
        std::fs::write(
            rt.provision_state_path(),
            "tillandsias-provision-state v1\nphase start\ncmd echo phase complete\n",
        )
        .unwrap();
        assert!(
            !rt.provisioning_completed(),
            "a completion string inside another field is not a completion record"
        );

        let _ = std::fs::remove_dir_all(&tmp);
    }

    #[test]
    fn is_provisioned_documents_that_it_only_stats_a_file() {
        let source = include_str!("vz.rs");
        let decl = "pub fn is_provisioned(&self) -> bool {";
        let idx = source.find(decl).expect("is_provisioned must exist");
        let doc = &source[idx.saturating_sub(1600)..idx];
        assert!(
            doc.contains("does NOT mean the provisioning script ran"),
            "is_provisioned's doc must state what it does not measure (1055-e8ie)"
        );
        assert!(
            doc.contains("provision_state_path()"),
            "the doc must point at the signal that CAN answer 'did provisioning \
             finish', or a reader is left with only the insufficient one"
        );
        assert!(
            doc.contains("stat()"),
            "the doc must name the measurement it actually performs"
        );
    }

    /// 2026-07-11: the raw disk MUST be grown past the ~5 GB Fedora Cloud
    /// default before first boot, or the forge-base image build runs the
    /// root filesystem out of space and every agent attach dies with a
    /// blank timing-out terminal.
    ///
    /// RE-ANCHORED BY 980-xcaf, and the re-anchoring is the point rather than a
    /// workaround. This guard used to assert the growth by pinning the spawn of
    /// the qemu-img binary and its resize argument, so removing the subprocess
    /// necessarily turns it red. What it was defending is the INVARIANT — the
    /// disk is grown to a roomy size before first boot — not the mechanism, so
    /// it now pins the invariant against whatever performs the growth.
    ///
    /// The no-subprocess needle is built by CONCATENATION so this scan cannot
    /// match its own source, the same guard the placeholder scan above uses. A
    /// self-matching needle here would have made the assertion permanently and
    /// invisibly true.
    #[test]
    fn guest_disk_grows_in_steps_to_the_cap_and_never_shrinks() {
        const GIB: u64 = 1024 * 1024 * 1024;
        // Plenty of room: leave it.
        assert_eq!(next_guest_disk_size(5 * GIB, 20 * GIB), None);
        // 75% used: one step.
        assert_eq!(next_guest_disk_size(15 * GIB, 20 * GIB), Some(30 * GIB));
        // A step past the cap is clamped to the cap.
        assert_eq!(next_guest_disk_size(40 * GIB, 45 * GIB), Some(50 * GIB));
        // At the cap: never grows further.
        assert_eq!(next_guest_disk_size(50 * GIB, 50 * GIB), None);
        // An existing oversized disk (the old 250 GiB default) is never shrunk.
        assert_eq!(next_guest_disk_size(12 * GIB, 250 * GIB), None);
        assert_eq!(next_guest_disk_size(0, 0), None);
    }

    #[test]
    fn convert_grows_raw_disk_before_first_boot() {
        let source = include_str!("vz.rs");
        assert!(
            source.contains("const GUEST_DISK_SIZE_BYTES: u64"),
            "the guest disk-size constant must exist"
        );
        assert!(
            source.contains("GUEST_DISK_SIZE_BYTES,"),
            "convert_qcow2_to_raw must grow the raw disk to GUEST_DISK_SIZE_BYTES before \
             first boot (else the forge-base build fills the ~5 GB default)"
        );
        let spawned_qemu = format!("\"qemu-{}\"", "img");
        assert!(
            !source.contains(&spawned_qemu),
            "provisioning must not shell out to qemu-img: it cannot resolve under the \
             minimal PATH a LaunchServices-started .app receives (980-xcaf)"
        );
        let gib: u64 = source
            .split("const GUEST_DISK_SIZE_GIB: u64 =")
            .nth(1)
            .and_then(|t| t.split(';').next())
            .and_then(|t| t.trim().parse().ok())
            .expect("GUEST_DISK_SIZE_GIB must be a plain integer literal");
        // Order 1481-2bth: the >= 32 GiB floor (forge toolchain +
        // overlay store) is now met by GROWTH up to GUEST_DISK_MAX_GIB rather
        // than by a large initial size. The initial size must still hold the
        // measured ~11 GiB post-forge footprint.
        assert!(
            gib >= 16,
            "initial guest disk must hold the measured ~11 GiB footprint, got {gib}"
        );
        const _: () = assert!(
            GUEST_DISK_MAX_GIB >= 32 && GUEST_DISK_MAX_GIB <= 50,
            "the growth cap must reach the 32 GiB forge floor and stay <= 50 GiB"
        );
    }

    /// Order 606-r42f: the macOS provisioning surface must never regain a
    /// panicking placeholder. The two legacy `vz_real` helpers reached
    /// `unimplemented!` from `VmRuntime::provision`; both were deleted, and
    /// the trait contract (lib.rs `VmRuntime` doc) forbids panicking on
    /// caller-recoverable errors. Whole-file source scan; the needles are
    /// concatenated so this test cannot match its own literals.
    #[test]
    fn no_unimplemented_or_todo_placeholders_in_vz() {
        let source = include_str!("vz.rs");
        let unimpl = format!("unimpl{}!(", "emented");
        let todo = format!("to{}!(", "do");
        assert!(
            !source.contains(&unimpl) && !source.contains(&todo),
            "vz.rs must not contain panicking placeholders — the macOS \
             provisioning path is fetch_fedora_cloud_image (order 606-r42f)"
        );
    }

    /// Order 606-r42f: the live boot spec (built inline in `start()`) must
    /// keep the host-protecting clamps the deleted `VzGuestConfig` used to
    /// pin: CPU capped at 4 and 4 GiB guest memory.
    ///
    /// WINDOW WIDENED 2026-08-18 (order 804-deux), and the reason is worth
    /// keeping. This scan used to start at `let spec = boot::VzBootConfig {`,
    /// which worked only while the cap was written INLINE as
    /// `cpu_count: available_parallelism().map(|n| n.get().min(4))`. Order
    /// 798-q4m9 hoisted that into `pinned_cpu_count` a few lines above so a
    /// measurement seam could constrain it — the cap was unchanged and still
    /// 4, but the LITERAL left the window and this test went red on a refactor
    /// that broke nothing. It is the 828-itr9 failure mode with the better
    /// ending: a scan anchored to a moveable literal, going loudly red instead
    /// of silently vacuous.
    ///
    /// So anchor on the derivation, not on the struct literal, and assert the
    /// anchor EXISTS before scanning — otherwise a future rename turns this
    /// back into a test that passes while checking nothing.
    #[test]
    fn live_boot_spec_derives_sizing_from_the_host_not_a_literal() {
        let source = include_str!("vz.rs");
        let anchor = "let (pinned_cpu_count, guest_memory_bytes) =";
        assert!(
            source.contains(anchor),
            "the sizing derivation moved or was renamed — this scan is \
             checking nothing until it is repointed"
        );
        let window = source
            .split("async fn start(&self)")
            .nth(1)
            .and_then(|t| t.split("let cfg = boot::build_vm_configuration").next())
            .expect("start() must derive the sizing then build the spec");
        assert!(
            window.contains("guest_sizing(host_logical_cores(), host_memory_bytes())"),
            "boot spec must size the guest from the host's shape (919-jii2)"
        );
        assert!(
            window.contains("memory_bytes: guest_memory_bytes"),
            "boot spec must carry the host-derived guest memory, not a literal"
        );
    }

    /// 978-juw4 REPLACES `guest_sizing_never_drops_below_the_pinned_floor`.
    ///
    /// That test asserted `mem >= GUEST_FLOOR_MEMORY_BYTES` across (2c,4GiB),
    /// (4c,8GiB), (8c,8GiB) and (1c,2GiB) — every one of them BELOW the 10 GiB
    /// crossover. So the small-host case was never untested; it was tested and
    /// pinned in the wrong direction, which is why the defect survived. The
    /// floor's premise was that it preserved "the behaviour it had" for a small
    /// host, but no host below 10 GiB had ever run this code.
    ///
    /// Below the crossover the RESERVE now wins. These are the cases the old
    /// policy could not express.
    /// 1377-hcnv verifiable closure. The guest must see root first (it is
    /// /dev/vda on the kernel command line), then the swap image under its
    /// serial, then the cidata ISO read-only.
    #[cfg(target_os = "macos")]
    #[test]
    fn vz_config_attaches_swap_image_after_root_disk() {
        use super::boot::{
            SWAP_BLOCK_DEVICE_ID, StorageAttachment, VzBootConfig, storage_attachment_plan,
        };
        use std::path::PathBuf;
        let mut spec = VzBootConfig::defaults();
        spec.root_disk = Some(PathBuf::from("/vm/rootfs.img"));
        spec.swap_disk = Some(PathBuf::from("/vm/vm-swap.img"));
        let plan = storage_attachment_plan(&spec);
        assert_eq!(
            plan,
            vec![
                StorageAttachment {
                    path: PathBuf::from("/vm/rootfs.img"),
                    read_only: false,
                    identifier: None,
                },
                StorageAttachment {
                    path: PathBuf::from("/vm/vm-swap.img"),
                    read_only: false,
                    identifier: Some(SWAP_BLOCK_DEVICE_ID),
                },
            ]
        );
        spec.cidata_iso = Some(PathBuf::from("/vm/cidata.iso"));
        let plan = storage_attachment_plan(&spec);
        assert_eq!(plan.len(), 3);
        assert_eq!(plan[1].path, PathBuf::from("/vm/vm-swap.img"));
        assert_eq!(plan[2].path, PathBuf::from("/vm/cidata.iso"));
        assert!(plan[2].read_only, "cidata must stay read-only");
        // No swap image configured: nothing gains an identifier or moves.
        spec.swap_disk = None;
        let plan = storage_attachment_plan(&spec);
        assert_eq!(plan.len(), 2);
        assert!(plan.iter().all(|d| d.identifier.is_none()));
    }

    /// 2567-ctfs: the measurement containers disk is attached only when set,
    /// under its own serial, before the read-only cidata ISO.
    #[cfg(target_os = "macos")]
    #[test]
    fn the_measurement_containers_disk_is_attached_only_when_set() {
        use super::boot::{CONTAINERS_BLOCK_DEVICE_ID, VzBootConfig, storage_attachment_plan};
        use std::path::PathBuf;
        let mut spec = VzBootConfig::defaults();
        spec.root_disk = Some(PathBuf::from("/vm/rootfs.img"));
        spec.cidata_iso = Some(PathBuf::from("/vm/cidata.iso"));
        let plan = storage_attachment_plan(&spec);
        assert!(
            plan.iter()
                .all(|d| d.identifier != Some(CONTAINERS_BLOCK_DEVICE_ID)),
            "unset attaches nothing"
        );
        spec.containers_disk = Some(PathBuf::from("/vm/vm-containers-measurement.img"));
        let plan = storage_attachment_plan(&spec);
        assert_eq!(plan.len(), 3);
        assert_eq!(plan[1].identifier, Some(CONTAINERS_BLOCK_DEVICE_ID));
        assert!(!plan[1].read_only);
        assert_eq!(
            plan[2].path,
            PathBuf::from("/vm/cidata.iso"),
            "cidata stays last"
        );
    }

    /// Operator ruling (relayed 2026-09-26): a NEW swapfile every launch,
    /// deleted on shutdown. The image is created sparse at its full logical
    /// size, anything left behind (a crash, the previous boot) is REPLACED
    /// rather than reused, and remove_swap_image deletes it.
    #[cfg(target_os = "macos")]
    #[test]
    fn swap_image_is_fresh_and_sparse_every_launch_and_removed_on_stop() {
        use super::boot::{fresh_sparse_swap_image, remove_swap_image};
        use std::os::unix::fs::MetadataExt;
        let dir = tempfile::tempdir().expect("tempdir");
        let path = dir.path().join("vm-swap.img");
        let bytes: u64 = 1024 * 1024 * 1024;
        fresh_sparse_swap_image(&path, bytes).expect("create");
        let meta = std::fs::metadata(&path).expect("stat");
        assert_eq!(meta.len(), bytes, "logical size is the requested size");
        let allocated = meta.blocks() * 512;
        assert!(
            allocated < 16 * 1024 * 1024,
            "a fresh swap image must be sparse, got {allocated} bytes allocated for {bytes}"
        );
        // A previous boot's contents (stand-in: an mkswap signature) do NOT
        // survive the next launch.
        {
            use std::io::{Seek, SeekFrom, Write};
            let mut f = std::fs::OpenOptions::new().write(true).open(&path).unwrap();
            f.seek(SeekFrom::Start(4086)).unwrap();
            f.write_all(b"SWAPSPACE2").unwrap();
        }
        let inode_before = std::fs::metadata(&path).unwrap().ino();
        fresh_sparse_swap_image(&path, bytes).expect("second launch");
        let data = std::fs::read(&path).expect("read");
        assert_ne!(&data[4086..4096], b"SWAPSPACE2", "the old image was reused");
        assert_ne!(
            std::fs::metadata(&path).unwrap().ino(),
            inode_before,
            "the second launch must create a new file, not rewrite the old one"
        );
        remove_swap_image(&path);
        assert!(!path.exists(), "stop must delete the swap image");
        remove_swap_image(&path); // missing is fine
    }

    /// The one size rule: 8 GiB; 16 at >= 100 GiB free; 24 at >= 200 GiB
    /// free; a tier only if 20 GiB stays free after it.
    #[cfg(target_os = "macos")]
    #[test]
    fn first_provision_refuses_below_the_space_it_needs_and_says_how_much() {
        use super::boot::{FIRST_PROVISION_MIN_FREE, first_provision_space_refusal};
        let vol = std::path::Path::new("/Volumes/Tiny");
        let gib = 1024 * 1024 * 1024u64;
        let r = first_provision_space_refusal(Some(gib), vol).expect("1 GiB free must refuse");
        assert!(
            r.contains("need 4.3 GB") && r.contains("have 1.1 GB") && r.contains("/Volumes/Tiny"),
            "{r}"
        );
        assert!(r.contains("Free up at least 3.2 GB"), "{r}");
        assert!(first_provision_space_refusal(Some(FIRST_PROVISION_MIN_FREE - 1), vol).is_some());
        assert!(first_provision_space_refusal(Some(FIRST_PROVISION_MIN_FREE), vol).is_none());
        assert!(
            first_provision_space_refusal(Some(677 * gib), vol).is_none(),
            "this host"
        );
        assert!(
            first_provision_space_refusal(None, vol).is_none(),
            "an unreadable df must not block provisioning"
        );
    }

    /// 1420-299a criterion: the refusal happens BEFORE any download. Pinned by
    /// source because a real refusal needs a nearly full volume.
    #[test]
    fn the_space_check_runs_before_the_image_download() {
        let src = include_str!("vz.rs");
        let body = src
            .split("pub async fn fetch_fedora_cloud_image(")
            .nth(1)
            .expect("fetch_fedora_cloud_image");
        let check = body
            .find("first_provision_space_refusal(")
            .expect("the fetch must check free space");
        let download = body
            .find("download_verified(&artifact")
            .expect("the fetch downloads");
        assert!(
            check < download,
            "the space check must precede the download"
        );
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn swap_image_size_follows_the_free_space_tiers() {
        use super::boot::swap_image_bytes_for_free;
        let gib = 1024 * 1024 * 1024;
        assert_eq!(swap_image_bytes_for_free(677 * gib), Some(24 * gib)); // this host
        assert_eq!(swap_image_bytes_for_free(200 * gib), Some(24 * gib));
        assert_eq!(swap_image_bytes_for_free(199 * gib), Some(16 * gib));
        assert_eq!(swap_image_bytes_for_free(100 * gib), Some(16 * gib));
        assert_eq!(swap_image_bytes_for_free(99 * gib), Some(8 * gib));
        assert_eq!(swap_image_bytes_for_free(28 * gib), Some(8 * gib));
        assert_eq!(
            swap_image_bytes_for_free(28 * gib - 1),
            None,
            "8 GiB would leave less than 20 GiB free"
        );
        assert_eq!(swap_image_bytes_for_free(0), None);
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn df_available_column_is_read_in_kib() {
        use super::boot::parse_df_available_kib;
        let out = "Filesystem     1024-blocks      Used Available Capacity iused ifree %iused  Mounted on\n\
                   /dev/disk3s1     971350180 224700000 709846428    25%  1234 7.2G    0%   /System/Volumes/Data\n";
        assert_eq!(parse_df_available_kib(out), Some(709846428));
        assert_eq!(parse_df_available_kib(""), None);
        assert_eq!(parse_df_available_kib("Filesystem x\n"), None);
    }

    /// 1503-qrgz: the provisioning script's chrony block, RUN against a scratch
    /// copy of Fedora's chrony.conf, turns "makestep 1.0 3" into "makestep 1.0
    /// -1" and leaves the rest of the file alone. The block is cut from the
    /// BUILT user-data (provision_user_data_for_test), then executed with
    /// /etc/chrony.conf pointed at the scratch file.
    /// NEGATIVE CONTROL: a config with no makestep line gains exactly one.
    /// macos-only like the shim it calls (provision_user_data_for_test is
    /// `cfg(all(test, target_os = "macos"))`); `cfg(unix)` also admitted Linux
    /// and broke every Linux `cargo test` build (land101 relay-fix).
    #[cfg(target_os = "macos")]
    #[test]
    fn provision_user_data_lets_chrony_step_on_any_large_offset() {
        let ud = provision_user_data_for_test();
        let start = ud
            .find("if [ -f /etc/chrony.conf ]; then")
            .expect("the chrony block is in the built user-data");
        let end = start + ud[start..].find("\nfi\n").expect("block closes") + 4;
        let dir = std::env::temp_dir().join(format!("tillandsias-chrony-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let conf = dir.join("chrony.conf");
        let block = ud[start..end]
            .replace("/etc/chrony.conf", conf.to_str().unwrap())
            .replace("systemctl try-restart chronyd.service", "true");
        let run = |initial: &str| -> String {
            std::fs::write(&conf, initial).unwrap();
            let st = std::process::Command::new("/bin/bash")
                .arg("-c")
                .arg(&block)
                .status()
                .expect("bash");
            assert!(st.success(), "the block must never fail provisioning");
            std::fs::read_to_string(&conf).unwrap()
        };
        let fedora = "pool 2.fedora.pool.ntp.org iburst\nmakestep 1.0 3\nrtcsync\n";
        assert_eq!(
            run(fedora),
            "pool 2.fedora.pool.ntp.org iburst\nmakestep 1.0 -1\nrtcsync\n"
        );
        let none = "pool 2.fedora.pool.ntp.org iburst\nrtcsync\n";
        let got = run(none);
        assert_eq!(got.matches("makestep").count(), 1, "{got}");
        assert!(got.ends_with("makestep 1.0 -1\n"), "{got}");
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// The provisioning script sets up both swap tiers, and does so without
    /// being able to fail provisioning.
    #[cfg(target_os = "macos")]
    /// Order 1925-gupg: provisioning upgrades the guest OS after the network
    /// is up and BEFORE installing anything on the release-day image, and a
    /// failed upgrade is recorded but does not fail provisioning. Before this
    /// the guest kept Fedora 44's launch kernel (6.19.10) forever.
    /// Order 1925-gupg: EXECUTE the upgrade block, not just read it. Under the
    /// provisioning script's own `set -euo pipefail` and ERR trap, a failing
    /// `dnf upgrade` (offline mirror) must not trip the trap: provisioning goes
    /// on, and the marker says FAILED. A working `dnf` records ok. The block is
    /// cut from the generated script, so a later edit is what gets run.
    #[cfg(target_os = "macos")]
    #[test]
    fn a_failed_guest_upgrade_is_recorded_and_provisioning_continues() {
        use std::os::unix::fs::PermissionsExt as _;
        let script = provision_user_data("off");
        let start = script
            .find("if dnf -y upgrade --refresh; then")
            .expect("the upgrade block");
        let end = start + script[start..].find("\nfi\n").expect("its fi") + "\nfi\n".len();
        let dir = tempfile::tempdir().expect("tempdir");
        let marker = dir.path().join("marker");
        let block = script[start..end].replace(
            "/var/log/tillandsias-provision-marker",
            marker.to_str().unwrap(),
        );
        let bin = dir.path().join("bin");
        std::fs::create_dir(&bin).unwrap();
        let fake = |name: &str, body: &str| {
            let p = bin.join(name);
            std::fs::write(&p, format!("#!/bin/bash\n{body}\n")).unwrap();
            std::fs::set_permissions(&p, std::fs::Permissions::from_mode(0o755)).unwrap();
        };
        fake("rpm", "echo kernel-core-7.2.13-200.fc44.aarch64 Sun");
        fake("uname", "echo 6.19.10-300.fc44.aarch64");
        let run = |dnf_rc: i32| -> String {
            fake("dnf", &format!("exit {dnf_rc}"));
            let _ = std::fs::remove_file(&marker);
            let out = std::process::Command::new("/bin/bash")
                .arg("-c")
                .arg(format!(
                    "set -euo pipefail\ntrap 'echo TRAPPED; exit 99' ERR\n{block}echo CONTINUED\n"
                ))
                .env("PATH", format!("{}:/usr/bin:/bin", bin.display()))
                .output()
                .expect("bash");
            let stdout = String::from_utf8_lossy(&out.stdout).into_owned();
            assert!(out.status.success(), "dnf rc={dnf_rc}: {stdout}");
            assert!(!stdout.contains("TRAPPED"), "the ERR trap fired: {stdout}");
            assert!(
                stdout.contains("CONTINUED"),
                "provisioning stopped: {stdout}"
            );
            std::fs::read_to_string(&marker).unwrap_or_default()
        };
        let failed = run(1);
        assert!(
            failed.contains("tillandsias-guest-upgrade FAILED rc=1")
                && failed.contains("running_kernel=6.19.10"),
            "{failed}"
        );
        let ok = run(0);
        assert!(
            ok.contains("tillandsias-guest-upgrade ok installed_kernel=kernel-core-7.2.13"),
            "{ok}"
        );
    }

    /// 2352-pvcm (v56.11.24.1 macOS smoke, finding 3): a provision that reaches
    /// its end writes a COMPLETION line into the in-guest marker, and says
    /// whether the upgraded kernel waits for the next boot — in the marker and in
    /// the host-read state, where diagnose reports it. The tail of the generated
    /// script (from the kernel block through the final state write) is RUN, with
    /// rpm and uname faked. Pre-fix: red, the marker had no completion line.
    #[cfg(target_os = "macos")]
    #[test]
    fn a_completed_provision_writes_its_completion_line_and_kernel_state() {
        use std::os::unix::fs::PermissionsExt as _;
        let script = provision_user_data("off");
        let start = script
            .find("KERNEL_RUNNING=\"$(uname -r")
            .expect("pre-fix: no kernel record and no completion line in the provision script");
        let end = start
            + script[start..]
                .find("echo \"phase complete\";")
                .expect("the final state write");
        let end = end + script[end..].find('\n').expect("its newline") + 1;
        let dir = tempfile::tempdir().expect("tempdir");
        let marker = dir.path().join("marker");
        let state = dir.path().join("provision.state");
        let tail = script[start..end].replace(
            "/var/log/tillandsias-provision-marker",
            marker.to_str().unwrap(),
        );
        let bin = dir.path().join("bin");
        std::fs::create_dir(&bin).unwrap();
        let fake = |name: &str, body: &str| {
            let p = bin.join(name);
            std::fs::write(&p, format!("#!/bin/bash\n{body}\n")).unwrap();
            std::fs::set_permissions(&p, std::fs::Permissions::from_mode(0o755)).unwrap();
        };
        fake("uname", "echo 6.19.10-300.fc44.aarch64");
        let run = |installed: &str| -> (String, String) {
            fake(
                "rpm",
                &format!("echo kernel-core-{installed} Tue 25 Nov 2026"),
            );
            let _ = std::fs::remove_file(&marker);
            std::fs::write(
                &marker,
                "tillandsias-provision-start 2026-11-25T00:57:27Z\n",
            )
            .unwrap();
            let out = std::process::Command::new("/bin/bash")
                .arg("-c")
                .arg(format!(
                    "set -euo pipefail\ntrap 'echo TRAPPED; exit 99' ERR\nPROV_STATE='{}'\n\
                     GUEST_BIN_SHA=abc HEADLESS_STATE=active HEADLESS_START_TS=t HEADLESS_EXIT_STATUS=0 \
                     HEADLESS_RESULT=success HEADLESS_NRESTARTS=0 READY_STATE=activating HEADLESS_LOG=\n{tail}",
                    state.display()
                ))
                .env("PATH", format!("{}:/usr/bin:/bin", bin.display()))
                .output()
                .expect("bash");
            let stdout = String::from_utf8_lossy(&out.stdout).into_owned();
            assert!(
                out.status.success() && !stdout.contains("TRAPPED"),
                "{stdout}"
            );
            (
                std::fs::read_to_string(&marker).unwrap_or_default(),
                std::fs::read_to_string(&state).unwrap_or_default(),
            )
        };
        let (m, s) = run("7.3.4-200.fc44.aarch64");
        let done = m
            .lines()
            .last()
            .filter(|l| l.starts_with("tillandsias-provision-complete "));
        assert!(
            done.is_some(),
            "no completion line is the marker's last: {m}"
        );
        assert!(
            m.contains("kernel_running=6.19.10-300.fc44.aarch64 kernel_installed=7.3.4-200.fc44.aarch64 kernel_reboot_pending=yes"),
            "{m}"
        );
        assert!(
            s.contains("phase complete\n") && s.contains("kernel_reboot_pending yes\n"),
            "{s}"
        );
        // CONTROL: the same kernel installed and running is not pending.
        let (m, s) = run("6.19.10-300.fc44.aarch64");
        assert!(
            m.contains("kernel_reboot_pending=no") && s.contains("kernel_reboot_pending no\n"),
            "{m}{s}"
        );
    }

    /// 2449-kxrb (v56.11.28.1 macOS smoke, n=1): with a newer kernel installed
    /// than the one running, the first boot must power off BEFORE anything is
    /// installed or started on the replaced kernel. Pre-fix: red, the built
    /// script has no poweroff at all, so the headless starts and the image
    /// builds run on the old kernel.
    #[cfg(target_os = "macos")]
    #[test]
    fn a_pending_kernel_reboots_before_podman_or_the_headless_start() {
        let script = provision_user_data("off");
        let poweroff = script
            .find("systemctl poweroff --no-block")
            .expect("pre-fix: provisioning never reboots into the upgraded kernel");
        let upgrade = script
            .find("if dnf -y upgrade --refresh; then")
            .expect("the 1925-gupg upgrade");
        let podman = script
            .find("dnf install -y podman socat")
            .expect("the podman install");
        let headless = script
            .find("systemctl start tillandsias-headless-fetch.service tillandsias-headless.service")
            .expect("the headless start");
        assert!(
            upgrade < poweroff && poweroff < podman && poweroff < headless,
            "the reboot must sit between the OS upgrade and the first install or start: \
             upgrade={upgrade} poweroff={poweroff} podman={podman} headless={headless}"
        );
    }

    /// 2449-kxrb, behavioural: the reboot block cut from the BUILT script is
    /// run with rpm, uname and systemctl faked and its paths moved into a
    /// tempdir. Four cases: a pending kernel reboots once; a resumed run whose
    /// kernel is still old goes on (at most one reboot); a resumed run on the
    /// new kernel clears its flag and goes on; a current kernel does nothing.
    #[cfg(target_os = "macos")]
    #[test]
    fn the_kernel_reboot_block_reboots_once_and_resumes() {
        use std::os::unix::fs::PermissionsExt as _;
        let script = provision_user_data("off");
        let start = script
            .find("TILLANDSIAS_RESUME_FLAG=/var/lib/tillandsias/provision-resume")
            .expect("the reboot block");
        let resumed = start
            + script[start..]
                .find("tillandsias-provision-resumed")
                .expect("its resumed arm");
        let end = resumed + script[resumed..].find("\nfi\n").expect("its fi") + "\nfi\n".len();
        let dir = tempfile::tempdir().expect("tempdir");
        let root = dir.path();
        let marker = root.join("marker");
        let state = root.join("provision.state");
        let calls = root.join("systemctl.calls");
        let block = script[start..end]
            .replace(
                "/var/log/tillandsias-provision-marker",
                marker.to_str().unwrap(),
            )
            .replace("/var/lib/tillandsias", root.join("var").to_str().unwrap())
            .replace("/usr/local/libexec", root.join("libexec").to_str().unwrap())
            .replace("/etc/systemd/system", root.join("etc").to_str().unwrap());
        std::fs::create_dir_all(root.join("etc")).unwrap();
        let bin = root.join("bin");
        std::fs::create_dir(&bin).unwrap();
        let fake = |name: &str, body: &str| {
            let p = bin.join(name);
            std::fs::write(&p, format!("#!/bin/bash\n{body}\n")).unwrap();
            std::fs::set_permissions(&p, std::fs::Permissions::from_mode(0o755)).unwrap();
        };
        fake("uname", "echo 6.19.10-300.fc44.aarch64");
        fake(
            "systemctl",
            &format!("echo \"$*\" >> '{}'", calls.display()),
        );
        fake("sync", "true");
        fake(
            "grubby",
            &format!("echo \"grubby $*\" >> '{}'", calls.display()),
        );
        let self_script = root.join("part-001");
        std::fs::write(&self_script, "#!/bin/bash\necho provisioning\n").unwrap();
        let flag = root.join("var").join("provision-resume");
        let run = |installed: &str, flag_present: bool| -> (String, String, String, String) {
            fake(
                "rpm",
                &format!("echo kernel-core-{installed} Fri 28 Nov 2026"),
            );
            for p in [&marker, &state, &calls] {
                let _ = std::fs::remove_file(p);
            }
            let _ = std::fs::remove_file(&flag);
            if flag_present {
                std::fs::create_dir_all(flag.parent().unwrap()).unwrap();
                std::fs::write(&flag, "").unwrap();
            }
            let out = std::process::Command::new("/bin/bash")
                .arg("-c")
                .arg(format!(
                    "set -euo pipefail\ntrap 'echo TRAPPED; exit 99' ERR\nPROV_STATE='{}'\n{block}echo CONTINUED\n",
                    state.display()
                ))
                .arg(&self_script)
                .env("PATH", format!("{}:/usr/bin:/bin", bin.display()))
                .output()
                .expect("bash");
            let stdout = String::from_utf8_lossy(&out.stdout).into_owned();
            assert!(
                out.status.success() && !stdout.contains("TRAPPED"),
                "installed={installed} flag={flag_present}: {stdout}{}",
                String::from_utf8_lossy(&out.stderr)
            );
            let read = |p: &std::path::Path| std::fs::read_to_string(p).unwrap_or_default();
            (stdout, read(&marker), read(&state), read(&calls))
        };

        // 1. Pending, first run: reboot requested, resume unit enabled, stop here.
        let (out, m, s, c) = run("7.3.6-200.fc44.aarch64", false);
        assert!(
            !out.contains("CONTINUED"),
            "provisioning went on past a pending reboot: {out}"
        );
        assert!(
            m.contains("tillandsias-provision-reboot-requested kernel_running=6.19.10-300.fc44.aarch64 kernel_installed=7.3.6-200.fc44.aarch64"),
            "{m}"
        );
        assert!(
            s.contains("phase reboot-requested\n") && s.contains("kernel_reboot_pending yes\n"),
            "{s}"
        );
        assert!(
            c.contains("enable tillandsias-provision-resume.service")
                && c.contains("poweroff --no-block"),
            "{c}"
        );
        let grubby = c.find("grubby ").unwrap_or(usize::MAX);
        let poweroff = c.find("poweroff").unwrap_or(0);
        assert!(
            grubby < poweroff && c.contains("--args=console=hvc0"),
            "the kernel console for the building boot must be set before the poweroff: {c}"
        );
        assert!(flag.exists(), "the resume flag was not written");
        assert!(
            root.join("libexec")
                .join("tillandsias-provision.sh")
                .exists()
                && root
                    .join("etc")
                    .join("tillandsias-provision-resume.service")
                    .exists(),
            "the resume script or unit is missing"
        );

        // 2. Resumed, kernel STILL old: no second reboot, provisioning goes on.
        let (out, m, _, c) = run("7.3.6-200.fc44.aarch64", true);
        assert!(out.contains("CONTINUED"), "{out}");
        assert!(m.contains("tillandsias-provision-reboot-skipped"), "{m}");
        assert!(!c.contains("poweroff"), "rebooted a second time: {c}");
        assert!(!flag.exists(), "the resume flag survived");

        // 3. Resumed on the new kernel: say so, clear the flag, go on.
        let (out, m, _, c) = run("6.19.10-300.fc44.aarch64", true);
        assert!(
            out.contains("CONTINUED") && m.contains("tillandsias-provision-resumed"),
            "{out}{m}"
        );
        assert!(c.is_empty(), "{c}");
        assert!(!flag.exists(), "the resume flag survived");

        // 4. CONTROL: a current kernel on a first run changes nothing.
        let (out, m, s, c) = run("6.19.10-300.fc44.aarch64", false);
        assert!(out.contains("CONTINUED"), "{out}");
        assert!(m.is_empty() && s.is_empty() && c.is_empty(), "{m}{s}{c}");
    }

    /// 2449-kxrb, host side: a guest stop answers by booting again only after
    /// a recorded reboot request, and only once.
    #[test]
    fn a_guest_stop_reboots_only_on_a_recorded_request_and_only_once() {
        use super::{GuestStopped, guest_stopped_verdict};
        let asked =
            "tillandsias-provision-state v1\nphase reboot-requested\nkernel_reboot_pending yes\n";
        assert_eq!(
            guest_stopped_verdict(asked, false, "w"),
            GuestStopped::BootUpgradedKernel
        );
        match guest_stopped_verdict(asked, true, "w") {
            GuestStopped::Fail(m) => assert!(m.contains("second kernel reboot"), "{m}"),
            v => panic!("a second request rebooted again: {v:?}"),
        }
        for not_asked in [
            "",
            "tillandsias-provision-state v1\nphase start\n",
            "phase complete\n",
        ] {
            match guest_stopped_verdict(not_asked, false, "w") {
                GuestStopped::Fail(m) => assert!(m.contains("without requesting"), "{m}"),
                v => panic!("rebooted without a request on {not_asked:?}: {v:?}"),
            }
        }
    }

    /// 2450-gkop (v56.11.28.1 macOS smoke, n=1): an idle-timeout error from a
    /// guest whose kernel failed is reported as that failure, not as a stale
    /// connection. The fault lines are this run's own, from its journal. The
    /// stale error is the exact text that lane printed.
    #[test]
    fn a_dead_guest_is_named_instead_of_a_stale_connection() {
        use super::dead_guest_verdict;
        use std::time::Duration;
        let stale = "vsock_exec: no data from guest for 300s — connection stale \
                     (override with TILLANDSIAS_VSOCK_EXEC_IDLE_TIMEOUT_SECS)";
        let idle = Duration::from_secs(300);
        let oops = "[  257.680759] podman[27000]: health_status\n\
            [  258.101000] Internal error: Oops - Undefined instruction: 0000000002000000 [#1]  SMP\n\
            [  258.101100] pc : virtio_transport_get_local_cid+0x0/0x68 [vmw_vsock_virtio_transport]\n\
            [  265.000000] note: kworker/u32:24[27156] exited with irqs disabled\n";
        let v = dead_guest_verdict(stale, oops, Some(Duration::from_secs(5)), idle, "/c.log")
            .expect("pre-fix: an oopsed guest read as connection stale");
        assert!(
            v.starts_with("guest-kernel-oops:")
                && v.contains("Internal error: Oops - Undefined instruction")
                && v.contains("/c.log")
                && v.contains("connection stale"),
            "{v}"
        );
        let panic = "[ 300.1] Kernel panic - not syncing: Fatal exception\n";
        let v = dead_guest_verdict(stale, panic, None, idle, "/c.log").expect("a panic");
        assert!(v.starts_with("guest-panic:Kernel panic"), "{v}");

        // This run's ACTUAL console: no fault line (no kernel console on that
        // boot), silent from 11 s after the oops until the timeout.
        let quiet = "[  268.203131] podman[27300]: container health_status\n\
                     [  269.388016] aardvark-dns[17036]: dns request got empty response\n";
        let v = dead_guest_verdict(stale, quiet, Some(Duration::from_secs(420)), idle, "/c.log")
            .expect("a guest silent on both channels");
        assert!(
            v.starts_with("guest-unresponsive:") && v.contains("420s"),
            "{v}"
        );

        // NEGATIVE CONTROLS: a console still being written is a live guest, and
        // an error that is not the idle timeout is left alone.
        assert_eq!(
            dead_guest_verdict(stale, quiet, Some(Duration::from_secs(4)), idle, "/c.log"),
            None
        );
        assert_eq!(dead_guest_verdict(stale, quiet, None, idle, "/c.log"), None);
        assert_eq!(
            dead_guest_verdict("vsock connect: refused", oops, Some(idle), idle, "/c.log"),
            None
        );
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn provision_user_data_follows_the_first_boots_kernel_log_to_the_console() {
        // 1642-cc54: the provisioning boot's cmdline has no console=hvc0, and
        // journald never forwards kernel messages, so its faults were invisible.
        let script = provision_user_data("off");
        let follow = ["dmesg --follow", " >/dev/hvc0"].concat();
        let at = script.find(&follow).expect("a dmesg follower onto hvc0");
        let guard = ["grep -qw 'console=hvc0'", " /proc/cmdline"].concat();
        let g = script.find(&guard).expect("guarded on the cmdline");
        assert!(g < at, "the guard precedes the follower");
        assert!(
            script[g..at].contains("systemd-run"),
            "a transient unit, so it outlives the script"
        );
        let wait = script.find("Waiting for network").expect("network wait");
        assert!(at < wait, "started before the network wait and the upgrade");
    }

    /// 2029-b87w: kernel fault reports must reach hvc0 without journald.
    #[cfg(target_os = "macos")]
    #[test]
    fn provision_user_data_sends_kernel_faults_to_the_serial_console() {
        let script = provision_user_data("off");
        let conf = ["/etc/sysctl.d/", "90-tillandsias-console.conf"].concat();
        let at = script.find(&conf).expect("the console sysctl drop-in");
        let body = &script[at..];
        for line in [
            ["kernel.printk", " = 7 4 1 7"].concat(),
            ["kernel.print-fatal-signals", " = 1"].concat(),
            ["kernel.hung_task_timeout_secs", " = 60"].concat(),
        ] {
            assert!(body.contains(&line), "{line} missing");
        }
        assert!(
            body.contains(&["sysctl --system", " >/dev/null"].concat()),
            "applied now, not only next boot"
        );
    }

    /// Order 309 (macOS half, audited by 2055-jiu2): the guest's headless unit
    /// must not carry the hardening that wedged headless-driven podman on
    /// Windows (2026-07-12): a cap-stripped or no-new-privileges uid-0 podman
    /// selects ROOTLESS mode, finds an empty store and fails every vault and
    /// lane ensure. Audited 2026-11-08: the macOS unit carries none of these,
    /// so the hazard is absent; this pins it absent until the
    /// listener/orchestrator split (or podman-socket delegation) lands and
    /// the directives return as joint-presence pins, as on Windows.
    /// Read from the RENDERED provisioning script, and the needles are
    /// assembled, so the test cannot match its own text.
    #[cfg(target_os = "macos")]
    #[test]
    fn the_guest_headless_unit_keeps_full_root_for_podman() {
        let script = provision_user_data("off");
        let open = [
            "cat > /etc/systemd/system/",
            "tillandsias-headless.service << 'EOF'",
        ]
        .concat();
        let start = script.find(&open).expect("the headless unit heredoc");
        let body = &script[start + open.len()..];
        let unit = &body[..body.find("\nEOF\n").expect("the unit's EOF")];
        assert!(
            unit.contains("ExecStart=/usr/local/bin/tillandsias-headless --listen-vsock"),
            "found the right unit"
        );
        for directive in [
            "NoNewPrivileges",
            "CapabilityBoundingSet",
            "AmbientCapabilities",
            "ProtectSystem",
            "ProtectHome",
            "PrivateTmp",
            "PrivateDevices",
            "RestrictNamespaces",
            "SystemCallFilter",
            "User",
            "DynamicUser",
        ] {
            let needle = [directive, "="].concat();
            assert!(
                !unit.lines().any(|l| l.trim_start().starts_with(&needle)),
                "{needle} in the guest headless unit would make uid-0 podman go rootless (order 309)"
            );
        }
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn provision_user_data_upgrades_the_guest_os_before_installing() {
        let script = provision_user_data("off");
        let network = script
            .find("until curl -sI https://mirrors.fedoraproject.org")
            .expect("the network wait");
        let upgrade = script
            .find("if dnf -y upgrade --refresh; then")
            .expect("the guest OS upgrade, non-fatal");
        let install = script
            .find("dnf install -y podman socat")
            .expect("the first install");
        assert!(network < upgrade, "the upgrade needs the network first");
        assert!(
            upgrade < install,
            "upgrade before installing on top of the image"
        );
        assert!(
            script.contains("tillandsias-guest-upgrade ok installed_kernel=")
                && script.contains("tillandsias-guest-upgrade FAILED"),
            "both outcomes are recorded in the provision marker"
        );
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn provision_user_data_sets_up_zram_and_disk_swap_non_fatally() {
        let ud = super::provision_user_data_for_test();
        assert!(ud.contains("/dev/disk/by-id/virtio-tillandsias-swap"));
        assert!(ud.contains("swapon -p 10"));
        assert!(ud.contains("swap-priority = 100"));
        assert!(ud.contains("zram-size = 2048"));
        assert!(ud.contains("guest swap setup incomplete (1377-hcnv); continuing"));
        // Per-launch image: mkswap EVERY boot, never guarded by an existing
        // signature (that guard is what a persistent image needed).
        assert!(ud.contains("mkswap -L tillandsias-swap"));
        assert!(
            !ud.contains("blkid -t TYPE=swap"),
            "the once-only mkswap guard is back"
        );
    }

    #[test]
    fn guest_sizing_lets_the_reserve_win_below_the_crossover() {
        let gib = 1024 * 1024 * 1024;
        // 8 GiB / 6 cores — macneo, the host this order was filed from.
        // REVALUED by the 2026-09-16 operator ruling: the reserve is 4 GiB
        // now, so half (4) and after-reserve (4) agree and macneo gets 4 GiB.
        // Under 978-juw4's 6 GiB reserve this was 2 GiB. The MECHANISM this
        // test exists to pin is unchanged — the reserve still wins, is still
        // never overridden upward — so the test keeps its name and its shape
        // and only its arithmetic moves.
        let (cpus, mem) = guest_sizing(6, 8 * gib);
        assert_eq!(mem, 4 * gib, "8 GiB host: the 4 GiB reserve leaves 4 GiB");
        assert_eq!(cpus, 4, "6-core host: 80% is 4, and the host keeps 2");
        // 9 GiB: half is 4.5, the reserve allows 5 — half wins, floored to 4.
        let (_, mem) = guest_sizing(6, 9 * gib);
        assert_eq!(mem, 4 * gib);
        // 10 GiB: half is 5, the reserve allows 6 — half wins.
        let (_, mem) = guest_sizing(8, 10 * gib);
        assert_eq!(mem, 5 * gib);
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn measurement_settings_unset_leave_every_default() {
        const GIB: u64 = 1024 * 1024 * 1024;
        let none = |_: &str| None;
        let ov = measurement_overrides(&none, 8 * GIB);
        assert_eq!(
            ov,
            MeasurementOverrides {
                memory_bytes: 8 * GIB,
                balloon: true,
                kernel_args: None,
                skip_kernel_upgrade: false,
                containers_fs: None,
            }
        );
        let script = provision_user_data("off");
        assert_eq!(
            apply_guest_measurement(&script, &ov),
            script,
            "unset must not touch the script"
        );
    }

    /// 2567-ctfs: only xfs, ext4 or the btrfs-control arm are accepted. The
    /// block runs once, AFTER the 2449-kxrb reboot block (only the boot that
    /// builds reaches it; the disk is attached from that boot on) and before
    /// podman, and the rendered script still parses.
    #[cfg(target_os = "macos")]
    #[test]
    fn the_containers_fs_override_accepts_only_xfs_or_ext4_and_lands_before_podman() {
        const GIB: u64 = 1024 * 1024 * 1024;
        for v in ["btrfs", "XFS", "", "ext4;rm", "zfs", "control"] {
            let v = v.to_string();
            let get = move |k: &str| (k == MEASURE_CONTAINERS_FS).then(|| v.clone());
            assert_eq!(measurement_overrides(&get, 8 * GIB).containers_fs, None);
        }
        for fs in ["xfs", "ext4", "btrfs-control"] {
            let get = move |k: &str| (k == MEASURE_CONTAINERS_FS).then(|| format!(" {fs} "));
            let ov = measurement_overrides(&get, 8 * GIB);
            assert_eq!(ov.containers_fs, Some(fs));
            let script = apply_guest_measurement(&provision_user_data("off"), &ov);
            let call = if fs == "btrfs-control" {
                "\n[ -b /dev/disk/by-id/virtio-tillandsias-ctrs ] || "
            } else {
                "\ntillandsias_measure_containers_fs || "
            };
            assert_eq!(script.matches(call).count(), 1, "{fs}: runs once");
            let at = script.find(call).unwrap();
            assert!(
                script.find("phase reboot-requested").unwrap() < at,
                "{fs}: after the kxrb reboot block"
            );
            assert!(at < script.find(CONTAINERS_FS_ANCHOR).unwrap());
            assert!(at < script.find("dnf install -y podman").unwrap());
            if fs != "btrfs-control" {
                assert!(script.contains("mnt=/var/lib/containers"));
                assert!(script.contains(&format!("LABEL=tillandsias-ctrs $mnt {fs} nofail")));
                // MEASURED 2026-12-05 (v56.12.5.1, n=2): installing the mkfs tool
                // on the resumed boot failed provisioning about 3 s in. The install
                // runs on the FIRST boot, before the reboot block, and the resumed
                // block installs nothing.
                let pkg = if fs == "xfs" { "xfsprogs" } else { "e2fsprogs" };
                let install = script
                    .find(&format!("dnf -y install {pkg}"))
                    .unwrap_or_else(|| panic!("{fs}: {pkg} is installed somewhere"));
                assert!(
                    install < script.find("echo \"phase reboot-requested\"").unwrap(),
                    "{fs}: {pkg} is installed on the first boot, before the kxrb reboot block"
                );
                assert_eq!(
                    script.matches(&format!("dnf -y install {pkg}")).count(),
                    1,
                    "{fs}: no second install on the resumed boot"
                );
                // Mount by device path after udev settles: the LABEL link may not
                // exist yet right after mkfs.
                let mount = script
                    .find(&format!("mount -t {fs} \"$dev\" \"$mnt\""))
                    .unwrap_or_else(|| panic!("{fs}: mounted by device path"));
                assert!(
                    !script.contains("|| mount \"$mnt\""),
                    "{fs}: no mount by LABEL"
                );
                let mkfs = script
                    .find(if fs == "xfs" {
                        "mkfs.xfs -q"
                    } else {
                        "mkfs.ext4 -q"
                    })
                    .unwrap();
                let settle = script[mkfs..].find("udevadm settle").map(|p| p + mkfs);
                assert!(
                    settle.is_some_and(|p| p < mount),
                    "{fs}: udevadm settle between mkfs and mount"
                );
                // Each step names itself on the console.
                assert!(
                    script.contains("> /dev/kmsg"),
                    "{fs}: steps are echoed to /dev/kmsg"
                );
                assert!(script.contains("tillandsias_ctfs_log \"mount failed\""));
            }
            let path = std::env::temp_dir().join(format!("ctfs-{fs}-{}.sh", std::process::id()));
            std::fs::write(&path, &script).unwrap();
            let ok = std::process::Command::new("/bin/bash")
                .arg("-n")
                .arg(&path)
                .status()
                .unwrap()
                .success();
            let _ = std::fs::remove_file(&path);
            assert!(ok, "{fs}: the rendered script parses");
        }
    }

    /// 2567-ctfs: the host never attaches the containers disk on the first
    /// boot (cloud-init hangs on a blank disk, measured 2026-12-05); it does
    /// from the 2449-kxrb reboot on and on every boot of a provisioned guest.
    #[cfg(target_os = "macos")]
    #[test]
    fn the_containers_disk_attaches_only_after_the_first_boot() {
        assert!(!containers_disk_attaches_this_boot(""));
        assert!(!containers_disk_attaches_this_boot(
            "tillandsias-provision-state v1\nphase start\n"
        ));
        assert!(!containers_disk_attaches_this_boot("phase failed\n"));
        assert!(containers_disk_attaches_this_boot(
            "tillandsias-provision-state v1\nphase reboot-requested\nkernel_reboot_pending yes\n"
        ));
        assert!(containers_disk_attaches_this_boot("phase complete\n"));
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn measurement_settings_apply_only_within_their_bounds() {
        const GIB: u64 = 1024 * 1024 * 1024;
        let env = |pairs: &'static [(&'static str, &'static str)]| {
            move |k: &str| {
                pairs
                    .iter()
                    .find(|(n, _)| *n == k)
                    .map(|(_, v)| v.to_string())
            }
        };
        let set = env(&[
            (MEASURE_MEMORY_GIB, "4"),
            (MEASURE_BALLOON, "0"),
            (MEASURE_KERNEL_ARGS, "arm64.nopauth"),
            (MEASURE_SKIP_UPGRADE, "1"),
        ]);
        let ov = measurement_overrides(&set, 8 * GIB);
        assert_eq!(ov.memory_bytes, 4 * GIB);
        assert!(!ov.balloon);
        assert_eq!(ov.kernel_args.as_deref(), Some("arm64.nopauth"));
        let script = apply_guest_measurement(&provision_user_data("off"), &ov);
        assert!(
            !script.contains("if dnf -y upgrade --refresh; then"),
            "upgrade not skipped"
        );
        assert!(script.contains("SKIPPED for measurement (2521-kpan)"));
        assert!(script.contains("--args=\"console=hvc0 arm64.nopauth\""));
        assert!(
            !script.contains("--args=\"console=hvc0\""),
            "every grubby line carries the args"
        );

        // Memory can only constrain, never grow; junk is ignored, never honoured.
        for bad in ["16", "1", "x", ""] {
            let pairs: &'static [(&'static str, &'static str)] = match bad {
                "16" => &[(MEASURE_MEMORY_GIB, "16")],
                "1" => &[(MEASURE_MEMORY_GIB, "1")],
                "x" => &[(MEASURE_MEMORY_GIB, "x")],
                _ => &[(MEASURE_MEMORY_GIB, "")],
            };
            assert_eq!(
                measurement_overrides(&env(pairs), 8 * GIB).memory_bytes,
                8 * GIB,
                "{bad}"
            );
        }
        // A kernel arg that could break out of the shell line is refused.
        let inj = env(&[(MEASURE_KERNEL_ARGS, "x\" ; rm -rf / #")]);
        assert_eq!(measurement_overrides(&inj, 8 * GIB).kernel_args, None);
        // Balloon stays on for anything but "0".
        assert!(measurement_overrides(&env(&[(MEASURE_BALLOON, "1")]), 8 * GIB).balloon);
    }

    /// The policy must never hand the guest more memory than the host has.
    /// The old floor did exactly that below ~4 GiB: a 2 GiB host was sized to a
    /// 4 GiB guest, and the replaced test asserted that (1c, 2GiB) case was
    /// correct. An unsatisfiable allocation is a different failure from an
    /// unkind one.
    #[test]
    fn guest_sizing_never_exceeds_the_host() {
        let gib = 1024 * 1024 * 1024;
        for n in 1u64..=64 {
            let (cpus, mem) = guest_sizing(4, n * gib);
            assert!(
                mem <= n * gib,
                "{n} GiB host was sized to a {mem}-byte guest — more than it has"
            );
            assert!(cpus >= 1, "{n} GiB host must still get at least one vCPU");
        }
    }

    /// vCPU had the same shape of defect as memory: the old floor of 4 handed a
    /// 4-core host every core it owned. Leave the host one wherever there is
    /// one to leave. The 919-jii2 10-core case is unchanged.
    #[test]
    fn guest_sizing_leaves_the_host_a_core() {
        let gib = 1024 * 1024 * 1024;
        assert_eq!(guest_sizing(10, 16 * gib).0, 8, "919-jii2 host: unchanged");
        assert_eq!(guest_sizing(6, 8 * gib).0, 4, "macneo: 80% of 6");
        assert_eq!(guest_sizing(4, 8 * gib).0, 3, "was 4 — the whole host");
        assert_eq!(guest_sizing(2, 8 * gib).0, 1, "was 2 — the whole host");
        assert_eq!(guest_sizing(1, 8 * gib).0, 1, "a 1-core host still boots");
    }

    /// The host of 919-jii2 — Mac17,3 / M5 / 10 cores / 16 GiB — is the case
    /// the packet was filed about, so it is pinned here by name: 8 GiB / 8 vCPU.
    #[test]
    fn guest_sizing_gives_the_919_jii2_host_8gib_and_8_vcpu() {
        let (cpus, mem) = guest_sizing(10, 16 * 1024 * 1024 * 1024);
        assert_eq!(cpus, 8, "10-core host should yield 8 vCPU (80%)");
        assert_eq!(
            mem,
            8 * 1024 * 1024 * 1024,
            "16 GiB host should yield 8 GiB"
        );
    }

    #[test]
    fn guest_sizing_leaves_the_host_its_reserve_and_caps_large_hosts() {
        // 12 GiB: half is 6, the reserve allows 8 — half wins. Unchanged by
        // the 2026-09-16 ruling, which is worth one case: the revaluation
        // does not move every host, only those the reserve or the cap bound.
        let (_, mem) = guest_sizing(8, 12 * 1024 * 1024 * 1024);
        assert_eq!(mem, 6 * 1024 * 1024 * 1024);
        // 8 GiB: half is 4 and the 4 GiB reserve also allows 4 — they agree.
        // This line has now been written three ways. It pinned the old 4 GiB
        // FLOOR (over-allocation asserted as correct), then 2 GiB when
        // 978-juw4 made the reserve authoritative, and now 4 GiB again by
        // operator ruling. The number matches the first version; the POLICY
        // producing it does not, and that distinction is the reason the
        // reserve was revalued rather than the floor reinstated.
        let (_, mem) = guest_sizing(8, 8 * 1024 * 1024 * 1024);
        assert_eq!(mem, 4 * 1024 * 1024 * 1024);
        // 128 GiB: half is 64, far past what macOS can afford to lose — the
        // cap binds, and it is 8 GiB since the ruling.
        let (_, mem) = guest_sizing(24, 128 * 1024 * 1024 * 1024);
        assert_eq!(mem, GUEST_MAX_MEMORY_BYTES);
        assert_eq!(mem, 8 * 1024 * 1024 * 1024);
    }

    /// OPERATOR RULING 2026-09-16, pinned as STATED rather than as computed.
    ///
    /// The ruling has two data points and one universal clause: 4 GiB of guest
    /// on an 8 GiB host, a MAXIMUM of 8 GiB on hosts of 16 GiB or more, and
    /// that maximum holds "regardless of the host's RAM size". The tests above
    /// check the policy's arithmetic at chosen points; this one checks the
    /// CONTRACT, so that a future re-tuning of the reserve or the fraction
    /// cannot satisfy them individually while drifting off what was ruled.
    ///
    /// The universal clause is swept, not sampled at one large host. A cap is
    /// exactly the kind of property a single spot-check cannot establish: the
    /// 32 GiB value it replaced would also have passed a 16 GiB-only check.
    #[test]
    fn guest_sizing_obeys_the_2026_09_16_memory_ruling() {
        let gib = 1024 * 1024 * 1024;

        // "4GB of RAM for the GUEST VM in hosts with 8GB of RAM"
        let (_, mem) = guest_sizing(6, 8 * gib);
        assert_eq!(mem, 4 * gib, "8 GiB host must yield a 4 GiB guest");

        // "a MAX of 8GB of RAM for hosts with 16GB of RAM or more" —
        // and "regardless of the HOST'S RAM SIZE". Swept to 1 TiB.
        for n in 16u64..=1024 {
            let (_, mem) = guest_sizing(16, n * gib);
            assert!(
                mem <= 8 * gib,
                "{n} GiB host was sized to {mem} bytes — above the 8 GiB cap \
                 the ruling sets regardless of host size"
            );
        }

        // At and above 16 GiB the cap is not merely an upper bound that some
        // other term happens to keep us under — it is REACHED. Without this a
        // policy that quietly under-allocated everywhere would pass the sweep.
        for n in [16u64, 24, 32, 64, 128, 512] {
            let (_, mem) = guest_sizing(16, n * gib);
            assert_eq!(
                mem,
                8 * gib,
                "{n} GiB host should reach the 8 GiB maximum exactly"
            );
        }
    }

    /// @trace spec:vm-provisioning-lifecycle.provision.idempotency@v1
    #[test]
    fn fresh_runtime_is_not_provisioned() {
        let tmp = tempfile::tempdir().unwrap();
        let rt = VzRuntime::new(7, tmp.path().to_path_buf());
        assert!(!rt.is_provisioned());
    }

    /// Order 606-r42f cold-provision lifecycle smoke — the LIVE macOS
    /// provisioning body (`fetch_fedora_cloud_image`: SHA-verify + qemu-img
    /// convert + resize) run end-to-end against a temp image root, proving a
    /// cold root goes !provisioned → provisioned through the qcow2 path.
    ///
    /// Ignored by default: it is slow (qemu-img convert of a ~600 MB image)
    /// and needs a seed. Run it on a macOS host with:
    ///   TILLANDSIAS_SMOKE_QCOW2="$HOME/Library/Application Support/tillandsias/rootfs.qcow2" \
    ///     cargo test -p tillandsias-vm-layer --release --features recipe,download \
    ///     -- --ignored cold_provision
    /// The seed pre-populates `download_verified`'s cache-hit path (the file
    /// is still SHA-verified against the bundled manifest pin); without a
    /// seed the test performs the real 528 MB download.
    #[cfg(all(target_os = "macos", feature = "recipe", feature = "download"))]
    #[tokio::test]
    #[ignore = "slow cold-provision smoke; seed via TILLANDSIAS_SMOKE_QCOW2"]
    async fn cold_provision_via_qcow2_path_flips_is_provisioned() {
        let manifest =
            crate::recipe::Manifest::from_toml(include_str!("../../../images/vm/manifest.toml"))
                .expect("bundled manifest parses");
        let tmp = tempfile::tempdir().unwrap();
        let rt = VzRuntime::new(7, tmp.path().to_path_buf());
        assert!(!rt.is_provisioned(), "temp root must start cold");
        if let Ok(seed) = std::env::var("TILLANDSIAS_SMOKE_QCOW2") {
            let dest = rt.rootfs_image_path().with_extension("qcow2");
            std::fs::create_dir_all(dest.parent().unwrap()).unwrap();
            std::fs::copy(&seed, &dest).expect("seed qcow2 copies into temp root");
        }
        rt.fetch_fedora_cloud_image(&manifest, &|phase| eprintln!("[smoke] {phase}"), &|ev| {
            eprintln!("[smoke] {}", ev.summary_line())
        })
        .await
        .expect("cold provision through the live qcow2 path succeeds");
        assert!(
            rt.is_provisioned(),
            "fetch_fedora_cloud_image must leave the root provisioned"
        );
    }

    /// windows-260717-4 (intentional ephemeral reset): wiping a provisioned
    /// image root removes every boot artifact — `is_provisioned()` flips
    /// false so the next boot takes the first-provision path — while
    /// UNRELATED per-installation state beside the artifacts survives.
    #[test]
    fn wipe_provisioned_artifacts_resets_to_first_provision_state() {
        let tmp = tempfile::tempdir().unwrap();
        let rt = VzRuntime::new(7, tmp.path().to_path_buf());
        for path in [
            rt.rootfs_image_path(),
            rt.kernel_path(),
            rt.initrd_path(),
            rt.rootfs_image_path().with_extension("qcow2"),
            rt.console_log_path(),
            tmp.path().join("cidata.iso"),
        ] {
            std::fs::write(&path, b"x").unwrap();
        }
        // Unrelated sibling state (e.g. the crash-loop detector file) must
        // NOT be touched by the wipe — its owner clears it deliberately.
        let sibling = tmp.path().join("crashloop.state");
        std::fs::write(&sibling, b"state").unwrap();

        assert!(rt.is_provisioned());
        rt.wipe_provisioned_artifacts().unwrap();

        assert!(!rt.is_provisioned(), "wipe must flip is_provisioned false");
        for gone in [
            rt.rootfs_image_path(),
            rt.kernel_path(),
            rt.initrd_path(),
            rt.rootfs_image_path().with_extension("qcow2"),
            rt.console_log_path(),
            tmp.path().join("cidata.iso"),
        ] {
            assert!(!gone.exists(), "{} must be deleted", gone.display());
        }
        // 2029-ku5y: the console is kept, not deleted (clean stop -> .prev).
        assert_eq!(
            std::fs::read(rt.console_log_path().with_extension("log.prev")).unwrap(),
            b"x"
        );
        assert!(sibling.exists(), "unrelated sibling state must survive");
        assert!(tmp.path().exists(), "image_root itself must survive");
    }

    /// 2029-ku5y: start, crash (marker left), rebuild, start, crash, rebuild:
    /// both crashed boots' consoles survive, and only the newest
    /// CRASHED_CONSOLES_KEPT are kept.
    #[test]
    fn rebuild_after_unclean_stop_keeps_the_crashed_console() {
        let tmp = tempfile::tempdir().unwrap();
        let rt = VzRuntime::new(7, tmp.path().to_path_buf());
        for boot in 0..5 {
            std::fs::write(rt.console_log_path(), format!("boot {boot} panic")).unwrap();
            mark_vm_running(tmp.path()).unwrap();
            rt.wipe_provisioned_artifacts().unwrap();
            assert!(!rt.console_log_path().exists());
            assert!(
                !previous_stop_was_unclean(tmp.path()),
                "wipe clears the marker"
            );
            if boot == 1 {
                let kept: Vec<String> = rt
                    .crashed_console_paths()
                    .iter()
                    .map(|p| std::fs::read_to_string(p).unwrap())
                    .collect();
                assert_eq!(kept, ["boot 0 panic", "boot 1 panic"]);
            }
            std::thread::sleep(std::time::Duration::from_millis(15));
        }
        let kept: Vec<String> = rt
            .crashed_console_paths()
            .iter()
            .map(|p| std::fs::read_to_string(p).unwrap())
            .collect();
        assert_eq!(kept, ["boot 2 panic", "boot 3 panic", "boot 4 panic"]);
        assert!(!rt.console_log_path().with_extension("log.prev").exists());
    }

    /// The wipe is idempotent: a never-provisioned (or half-wiped) root
    /// resets to the same clean outcome without erroring.
    #[test]
    fn wipe_provisioned_artifacts_is_idempotent_on_missing_files() {
        let tmp = tempfile::tempdir().unwrap();
        let rt = VzRuntime::new(7, tmp.path().to_path_buf());
        rt.wipe_provisioned_artifacts().unwrap();
        rt.wipe_provisioned_artifacts().unwrap();
        assert!(!rt.is_provisioned());
    }

    /// @trace spec:vm-provisioning-lifecycle.provision.idempotency@v1
    #[test]
    fn provisioned_check_requires_root_disk() {
        let tmp = tempfile::tempdir().unwrap();
        let rt = VzRuntime::new(7, tmp.path().to_path_buf());
        std::fs::write(rt.rootfs_image_path(), b"").unwrap();
        assert!(rt.is_provisioned(), "raw Fedora Cloud disk is enough");
    }

    /// @trace spec:macos-native-tray.lifecycle.vz-guest@v1
    #[test]
    fn vz_artifact_paths_live_under_image_root() {
        let tmp = tempfile::tempdir().unwrap();
        let rt = VzRuntime::new(7, tmp.path().to_path_buf());
        assert!(rt.rootfs_image_path().starts_with(tmp.path()));
        assert!(rt.kernel_path().starts_with(tmp.path()));
        assert!(rt.initrd_path().starts_with(tmp.path()));
        assert!(rt.console_log_path().starts_with(tmp.path()));
    }

    /// 690-cb62. An oversized console.log must be ROTATED, not left to grow —
    /// nothing pruned this file before, and the only code that ever removed it
    /// was the destructive reset. Rotation rather than in-place truncation
    /// because a boot problem is usually diagnosed from the boot BEFORE the one
    /// that failed, which truncation would discard.
    #[test]
    fn oversized_console_log_is_rotated_to_a_previous_generation() {
        let tmp = std::env::temp_dir().join(format!(
            "tillandsias-690cb62-rotate-{}-{}",
            std::process::id(),
            line!()
        ));
        std::fs::create_dir_all(&tmp).expect("temp dir");
        let log = tmp.join("console.log");
        let oversized = vec![b'x'; (VzRuntime::CONSOLE_LOG_MAX_BYTES + 1) as usize];
        std::fs::write(&log, &oversized).expect("write oversized");

        VzRuntime::rotate_console_log_if_oversized(&log);

        assert!(
            !log.exists(),
            "the oversized log must be moved aside so the next open starts fresh"
        );
        assert!(
            log.with_extension("log.prev").exists(),
            "the previous generation must be PRESERVED, not deleted — it holds the \
             boot before the one being debugged"
        );
        let _ = std::fs::remove_dir_all(&tmp);
    }

    /// NEGATIVE CONTROL (bar-raise 634-39ik) for the rotation above. A rotator
    /// that fired unconditionally would satisfy that test while destroying the
    /// log on every single boot — leaving an operator with one boot of history
    /// exactly when they need several. An under-cap log must be untouched.
    #[test]
    fn console_log_under_the_cap_is_left_alone() {
        let tmp = std::env::temp_dir().join(format!(
            "tillandsias-690cb62-keep-{}-{}",
            std::process::id(),
            line!()
        ));
        std::fs::create_dir_all(&tmp).expect("temp dir");
        let log = tmp.join("console.log");
        std::fs::write(&log, b"a few boots worth of serial output").expect("write small");

        VzRuntime::rotate_console_log_if_oversized(&log);

        assert!(
            log.exists(),
            "a log under the cap must NOT be rotated — otherwise every boot discards history"
        );
        assert!(
            !log.with_extension("log.prev").exists(),
            "no previous generation should be created for an under-cap log"
        );
        assert_eq!(
            std::fs::read(&log).expect("readable"),
            b"a few boots worth of serial output",
            "an under-cap log must be byte-identical after the check"
        );
        let _ = std::fs::remove_dir_all(&tmp);
    }

    /// An absent log (first boot ever) must be a no-op, not an error path.
    #[test]
    fn absent_console_log_rotates_without_error() {
        let missing = std::env::temp_dir().join(format!(
            "tillandsias-690cb62-absent-{}-{}/console.log",
            std::process::id(),
            line!()
        ));
        VzRuntime::rotate_console_log_if_oversized(&missing);
        assert!(
            !missing.exists(),
            "nothing should be created for an absent log"
        );
    }

    /// `VzRuntime` must be `Send + Sync` to satisfy the `VmRuntime` trait
    /// bound. This compile-time check ensures the `VmHandle` Send/Sync
    /// `unsafe impl` (vm_handle module) keeps the struct portable across
    /// async runtimes.
    ///
    /// @trace spec:vm-idiomatic-layer
    #[test]
    fn vz_runtime_is_send_and_sync() {
        fn assert_send_sync<T: Send + Sync>() {}
        assert_send_sync::<VzRuntime>();
    }

    /// The macOS VZ runtime is the Darwin backend for the normalized
    /// host<->guest transport facade.
    ///
    /// @trace spec:host-guest-transport
    #[cfg(target_os = "macos")]
    #[test]
    fn vz_runtime_implements_guest_transport() {
        fn assert_guest_transport<T: tillandsias_control_wire::guest_transport::GuestTransport>() {}
        assert_guest_transport::<VzRuntime>();
    }

    /// @trace spec:host-guest-transport
    #[cfg(target_os = "macos")]
    #[test]
    fn macvz_endpoint_accepts_only_macos_vz() {
        use tillandsias_control_wire::guest_transport::GuestEndpoint;

        assert_eq!(
            macvz_port(&GuestEndpoint::MacVz { port: 42420 }).unwrap(),
            42420
        );
        let err = macvz_port(&GuestEndpoint::Wsl { port: 42420 }).unwrap_err();
        assert!(
            err.to_string().contains("unsupported endpoint"),
            "unexpected error: {err}"
        );
    }

    /// The fetch unit must remain an idempotent oneshot. If systemd skips it
    /// with `ConditionPathExists=...`, the dependent headless service can be
    /// skipped on reboot even though the binary is already installed.
    ///
    /// @trace spec:vm-idiomatic-layer
    #[test]
    fn vz_cloud_init_headless_fetch_unit_is_idempotent() {
        let source = include_str!("vz.rs");
        let fetch_unit = source
            .split("# Write tillandsias-headless-fetch.service")
            .nth(1)
            .and_then(|tail| tail.split("# Write tillandsias-headless.service").next())
            .expect("fetch unit window");

        // 701-iu9b widened this from a LITERAL match on
        // `if [[ -x "$DEST" ]]; then exit 0; fi` to the property that line was
        // standing in for. The one-line form had to grow a diagnostic (below),
        // and pinning its exact spelling made a correct change look like a
        // regression — the failure mode `litmus:litmus-expression-pinning-
        // enforcement-shape` exists to discourage. The INTENT is idempotence:
        // an existing binary must still short-circuit to exit 0.
        assert!(
            source.contains("if [[ -x \"$DEST\" ]]; then")
                && source.contains("[tillandsias-fetch] keeping the EXISTING $DEST"),
            "fetch script must still be safe to run when the binary already exists, \
             and must now SAY it kept the existing one"
        );
        assert!(fetch_unit.contains("Type=oneshot"));
        assert!(fetch_unit.contains("RemainAfterExit=yes"));

        // 701-iu9b TRAP 1. The fetch unit must be ordered AFTER the virtiofs
        // share, or it races the mount that carries the very binary it installs.
        // Measured on this host 2026-08-18 from systemd's own resolved view:
        // RequiresMountsFor= was EMPTY and After= omitted the mount. The race
        // did not fire that boot — mount active at monotonic 3.005s, fetch
        // started at 4.461s — but the margin was only 1.456s, small enough that
        // a slower virtiofs mount closes it, and the failure is SILENT: the
        // script kept the old binary and exited 0.
        //
        // 1472-3d29: this pinned `After=home-forge-src.mount`, the share the
        // binary came from when 701-iu9b wrote it. 1019-ivia moved staging to
        // the guest-bin share and the literal stayed, so the unit raced the
        // mount that actually carries the binary while this test stayed green.
        // The expected unit is now DERIVED from GUEST_BIN_MOUNT, so moving the
        // mount again reds this test instead of leaving a stale literal green.
        let guest_bin_unit = systemd_mount_unit(tillandsias_core::guest_bin_path::GUEST_BIN_MOUNT);
        assert!(
            fetch_unit.contains(&format!("After={guest_bin_unit}")),
            "the fetch unit must be ordered after {guest_bin_unit}, the guest-bin share that \
             carries the staged binary (GUEST_BIN_MOUNT)"
        );
        assert!(
            !fetch_unit.contains("After=home-forge-src.mount"),
            "the ~/src share no longer carries the staged binary (1019-ivia); ordering on it \
             leaves the unit racing the guest-bin mount"
        );
        // ...but NOT via RequiresMountsFor, which implies Requires=. The fstab
        // entry is deliberately `nofail` because a VZ config may legitimately
        // omit the share; `tillandsias-headless.service` has
        // Requires=tillandsias-headless-fetch.service, so a hard requirement
        // here would turn a benign no-share boot into a DEAD GUEST. That
        // regression would surface only on a boot, which is exactly the
        // instrument this fix cannot afford to spend.
        assert!(
            !fetch_unit.contains("RequiresMountsFor="),
            "use plain After=, not RequiresMountsFor= — the latter implies Requires= and would \
             make a legitimate no-share boot fail the guest entirely"
        );
        assert!(
            !fetch_unit.contains("ConditionPathExists=!/usr/local/bin/tillandsias-headless"),
            "systemd must run the idempotent oneshot instead of skipping it"
        );
    }

    /// systemd's mount-unit name for an absolute path (systemd-escape --path
    /// --suffix=mount): drop the leading `/`, escape `-` as `\x2d`, and join the
    /// components with `-`. Enough for the plain ASCII paths used here.
    fn systemd_mount_unit(path: &str) -> String {
        let escaped: Vec<String> = path
            .trim_start_matches('/')
            .split('/')
            .map(|c| c.replace('-', "\\x2d"))
            .collect();
        format!("{}.mount", escaped.join("-"))
    }

    #[test]
    fn systemd_mount_unit_escapes_like_systemd() {
        assert_eq!(
            systemd_mount_unit("/var/lib/tillandsias/guest-bin"),
            "var-lib-tillandsias-guest\\x2dbin.mount"
        );
        assert_eq!(
            systemd_mount_unit("/home/forge/src"),
            "home-forge-src.mount"
        );
    }

    /// 1472-3d29, behavioural: the user-data this host actually BUILDS orders
    /// the fetch unit after the guest-bin mount.
    #[cfg(target_os = "macos")]
    #[test]
    fn built_user_data_orders_fetch_after_guest_bin_mount() {
        let ud = super::provision_user_data_for_test();
        let unit = ud
            .split("tillandsias-headless-fetch.service << 'EOF'")
            .nth(1)
            .and_then(|t| t.split("\nEOF").next())
            .expect("built user-data writes the fetch unit");
        let want = format!(
            "After={}",
            systemd_mount_unit(tillandsias_core::guest_bin_path::GUEST_BIN_MOUNT)
        );
        assert!(
            unit.contains(&want),
            "built fetch unit lacks {want}:\n{unit}"
        );
        assert!(!unit.contains("RequiresMountsFor="));
    }

    /// 701-iu9b TRAP 1, the diagnostic half. Ordering makes the race unlikely;
    /// this makes it VISIBLE when it happens anyway — ordering cannot help a
    /// boot where the share is genuinely absent, and that boot must not look
    /// identical to a healthy one.
    ///
    /// The two causes need opposite responses and used to be indistinguishable,
    /// because the fall-through printed nothing at all: an unmounted share means
    /// the staged binary exists and is invisible (retry / check the share); a
    /// genuinely absent staged file means nothing was ever staged (run the .app
    /// bundle — 701-kgvk).
    /// 1055-e8ie. A REDUNDANT START MUST NOT KILL PROVISIONING.
    ///
    /// The script is `set -e`, so `systemctl start` returning non-zero aborted
    /// it and the readiness start on the NEXT line never ran — the guest then
    /// could not report phase Ready and the host waited 300 s. Measured: on the
    /// failing boot both units were already active seconds earlier and the
    /// start still returned 1.
    ///
    /// The fix must keep a GENUINE failure fatal (on a first provision this
    /// start is what brings the units up), so it asks whether they are running
    /// rather than swallowing the status. This asserts both halves: the
    /// is-active check exists, and the not-active branch still fails.
    #[cfg(target_os = "macos")]
    #[test]
    fn vz_redundant_unit_start_does_not_abort_provisioning() {
        let script = provision_user_data("off");

        assert!(
            script.contains("if ! systemctl start tillandsias-headless-fetch.service"),
            "the start must be guarded, not bare — a bare start aborts the \
             script under set -e (1055-e8ie)"
        );
        assert!(
            script.contains("systemctl is-active --quiet tillandsias-headless.service"),
            "the guard must ask whether the units are ACTUALLY running before \
             deciding the start's failure mattered (1055-e8ie)"
        );
        // The not-active branch must still stop provisioning. Without this the
        // fix degrades into `|| true` and a real failure ships silently, which
        // is the defect with a different sign.
        let tail = script
            .split("units are not active after an explicit start")
            .nth(1)
            .expect("the fatal branch must exist");
        assert!(
            tail.contains("false"),
            "a genuine start failure must remain fatal (1055-e8ie)"
        );
    }

    /// 1055-e8ie. THE INSTANCE-ID MUST MOVE WHEN THE PROVISIONING SCRIPT MOVES.
    ///
    /// cloud-init runs a shebang user-data once per instance-id. Keyed on the
    /// guest BINARY alone, a host-side change to this script left the id
    /// unchanged, so the per-instance semaphore stayed satisfied and the new
    /// user-data was delivered and never executed — measured live: the guest
    /// kept a fetch-headless.sh from hours earlier while that boot's
    /// user-data.txt.i carried the new content and cloud-init reported done.
    ///
    /// This asserts the PROPERTY rather than the format: two different rendered
    /// scripts must not produce the same identity component. A test that
    /// pinned the id string would pass while the id was still blind to the
    /// script, which is the defect.
    ///
    /// GATED because it calls `provision_user_data`, which is macos-only. The
    /// rule is stated at that function's test shim — "an ungated #[cfg(test)]
    /// here breaks every Linux/Windows `cargo test` build" — and I wrote this
    /// test ungated anyway. My gate is green on macOS and STRUCTURALLY CANNOT
    /// see this class; the pre-build union litmus cannot either, because it
    /// never compiles. Only the gate on the merged union catches it, which is
    /// where macuahuitl found it (E0425 at vz.rs, tillandsias-vm-layer lib
    /// tests, Linux).
    /// ORDER 1059-yekz. Provisioning must forward the journal to the device the
    /// HOST reads, or unit output goes to a console nobody consumes.
    ///
    /// MEASURED before this landed: console.log carried ZERO systemd unit lines
    /// across 98 accumulated boots on a healthy guest — ~690 bytes/boot of getty
    /// OSC record and login banner, statistically identical to the 653 bytes
    /// macneo captured on a guest that never reached Ready. The units already
    /// said StandardOutput=journal+console; `console` resolves to tty1 while the
    /// host captures hvc0.
    ///
    /// THE NEEDLE IS ASSEMBLED rather than written literally: a test whose
    /// pattern also matches its own assertion proves nothing, which is the
    /// vacuous-pin lesson from 1029-5wvd and one I re-learned today when a grep
    /// matched the comment block above the code it was checking.
    #[cfg(target_os = "macos")]
    #[test]
    fn vz_provisioning_forwards_the_journal_to_the_captured_console() {
        let script = provision_user_data_for_test();
        let forward = concat!("ForwardTo", "Console=yes");
        let device = concat!("TTYPath=/dev/", "hvc0");
        assert!(
            script.contains(forward),
            "provisioning must enable journal console forwarding — without it \
             every unit's journal+console output stops at tty1"
        );
        assert!(
            script.contains(device),
            "the forward must name hvc0: that is the device the host captures. \
             Measured two-sidedly — a write to /dev/console (tty1) reached the \
             host 0 times, a write to /dev/hvc0 reached it 1 time"
        );
        // NEGATIVE HALF: naming the device is useless if the units stopped
        // asking for console output at all, so pin that they still do.
        let std_console = concat!("StandardOutput=journal", "+console");
        assert!(
            script.contains(std_console),
            "the units must still request console output; forwarding alone \
             carries only what something asks to send"
        );
    }

    /// 1642-cc54: a drain that times out says which VZ state it gave up in,
    /// so a log tells a guest stuck in power-off (Running) from the host
    /// waiting on VZ (Stopping).
    #[test]
    fn drain_timeout_names_the_vz_state() {
        let running = drain_timeout_message(Duration::from_secs(60), 1);
        assert!(running.contains("drain_timeout (60s)"), "{running}");
        assert!(running.contains("VZ state Running (1)"), "{running}");
        assert!(running.contains("force-stop dispatched"), "{running}");
        assert!(drain_timeout_message(Duration::from_secs(60), 7).contains("Stopping (7)"));
        assert_eq!(vz_state_name(0), "Stopped");
        assert_eq!(vz_state_name(42), "Unknown");
    }

    /// 1642-cc54: the host honours a clean-off line only with THIS boot's
    /// token and only after its own stop request. An early line, another
    /// boot's token, a line with text around it, or no token at all is refused.
    #[test]
    fn clean_off_needs_this_boots_token_after_the_request() {
        let token = "0123456789abcdef0123456789abcdef";
        let early = format!("boot\n{CLEAN_OFF_PREFIX}{token}\n");
        let from = early.len();
        let after =
            format!("{early}[ 420.85] systemd-shutdown[1]: Syncing\n\n{CLEAN_OFF_PREFIX}{token}\n");
        assert!(
            clean_off_reported(after.as_bytes(), from, token),
            "GREEN: after the request"
        );
        assert!(
            !clean_off_reported(early.as_bytes(), early.len(), token),
            "EARLY: a line written before the request is not a clean stop"
        );
        assert!(
            !clean_off_reported(early.as_bytes(), 0, "ffffffffffffffffffffffffffffffff"),
            "WRONG TOKEN: another boot's token is refused"
        );
        let wrapped = format!("{early}x{CLEAN_OFF_PREFIX}{token}\n");
        assert!(
            !clean_off_reported(wrapped.as_bytes(), from, token),
            "a line with text around it"
        );
        assert!(
            !clean_off_reported(after.as_bytes(), from, ""),
            "no token honours nothing"
        );
        assert!(
            !clean_off_reported(after.as_bytes(), after.len() + 1, token),
            "offset past the end"
        );
    }

    /// 1642-cc54 (5b): the running marker survives every stop except a clean
    /// one, so the next start can tell an unclean past from a clean one.
    #[test]
    fn running_marker_is_cleared_only_by_a_clean_stop() {
        let root = tempfile::tempdir().unwrap();
        assert!(
            !previous_stop_was_unclean(root.path()),
            "a fresh root is clean"
        );
        mark_vm_running(root.path()).unwrap();
        assert!(
            previous_stop_was_unclean(root.path()),
            "a run that never recorded a clean stop (crash, kill, force-stop) is unclean"
        );
        mark_vm_stopped_cleanly(root.path());
        assert!(
            !previous_stop_was_unclean(root.path()),
            "a clean stop clears it"
        );
        mark_vm_stopped_cleanly(root.path());
        assert!(
            !previous_stop_was_unclean(root.path()),
            "clearing twice is harmless"
        );
    }

    /// 1642-cc54 criterion 5: a Quit whose drain TIMES OUT is never treated
    /// as a clean stop. Its poll keeps the marker, so the next launch takes the
    /// unclean-stop rebuild instead of booting that disk; VZ Stopped and the
    /// token-confirmed clean power-off are the only clean outcomes, and each
    /// beats the deadline when both hold on the same poll.
    #[test]
    fn a_timed_out_drain_is_never_a_clean_stop() {
        let timed_out = classify_stop_poll(1, false, true);
        assert_eq!(timed_out, StopPoll::TimedOut);
        assert!(
            !timed_out.disk_is_clean(),
            "a force-stop mid-shutdown keeps the marker"
        );
        assert_eq!(
            classify_stop_poll(7, false, true),
            StopPoll::TimedOut,
            "Stopping at the deadline"
        );
        assert_eq!(
            classify_stop_poll(0, false, true),
            StopPoll::Stopped,
            "VZ Stopped beats the deadline"
        );
        assert_eq!(
            classify_stop_poll(1, true, true),
            StopPoll::CleanOffReported,
            "a clean power-off beats it"
        );
        assert!(StopPoll::Stopped.disk_is_clean() && StopPoll::CleanOffReported.disk_is_clean());
        assert_eq!(classify_stop_poll(1, false, false), StopPoll::Wait);
        assert!(!StopPoll::Wait.disk_is_clean());
        // And the marker semantics the next launch reads: a run whose stop was
        // not clean is reported unclean, which is what triggers the rebuild.
        let root = in_checkout_tempdir();
        mark_vm_running(root.path()).unwrap();
        if timed_out.disk_is_clean() {
            mark_vm_stopped_cleanly(root.path());
        }
        assert!(
            previous_stop_was_unclean(root.path()),
            "the next launch must rebuild"
        );
    }

    /// 5b loop guard: two automatic rebuilds with no clean stop between them
    /// are flagged; a clean stop resets the count; the record survives a wipe.
    #[test]
    fn two_consecutive_unclean_stops_are_flagged() {
        let root = tempfile::tempdir().unwrap();
        assert!(
            !note_auto_rebuild(root.path()).unwrap(),
            "first rebuild: not a loop"
        );
        assert!(
            note_auto_rebuild(root.path()).unwrap(),
            "second rebuild with no clean stop between: the loop is flagged"
        );
        mark_vm_stopped_cleanly(root.path());
        assert!(
            !note_auto_rebuild(root.path()).unwrap(),
            "a clean stop in between resets the guard"
        );
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn the_rebuild_record_outlives_the_wipe() {
        let root = tempfile::tempdir().unwrap();
        let vz = VzRuntime::new(3, root.path().to_path_buf());
        note_auto_rebuild(root.path()).unwrap();
        vz.wipe_provisioned_artifacts().unwrap();
        assert!(root.path().join(AUTO_REBUILD_RECORD_FILE).exists());
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn wiping_the_guest_clears_its_unclean_past() {
        let root = tempfile::tempdir().unwrap();
        let vz = VzRuntime::new(3, root.path().to_path_buf());
        mark_vm_running(root.path()).unwrap();
        vz.wipe_provisioned_artifacts().unwrap();
        assert!(!previous_stop_was_unclean(root.path()));
    }

    /// Scratch root inside the checkout (operator rule: development work
    /// never leaves it; a bare tempdir lands in /var/folders).
    fn in_checkout_tempdir() -> tempfile::TempDir {
        let base = std::path::PathBuf::from(
            std::env::var("CARGO_MANIFEST_DIR").expect("cargo sets CARGO_MANIFEST_DIR"),
        )
        .join("../../target/work/vz-tests");
        std::fs::create_dir_all(&base).unwrap();
        tempfile::tempdir_in(base).unwrap()
    }

    /// 1642-cc54 criterion 2: a fresh rootfs must not take the sign-ins with
    /// it. The wipe every rebuild runs leaves the identity image, byte for
    /// byte, while the rootfs goes.
    #[test]
    fn a_rebuild_wipe_keeps_the_identity_disk() {
        let root = in_checkout_tempdir();
        let vz = VzRuntime::new(3, root.path().to_path_buf());
        let rootfs = root.path().join("rootfs.img");
        let identity = root.path().join(IDENTITY_IMAGE_FILE);
        std::fs::write(&rootfs, b"old guest").unwrap();
        std::fs::write(&identity, b"sealed vault store").unwrap();
        vz.wipe_provisioned_artifacts().unwrap();
        assert!(!rootfs.exists(), "the rootfs must be fresh after a rebuild");
        assert_eq!(std::fs::read(&identity).unwrap(), b"sealed vault store");
    }

    /// The identity image is created once, sparse, and never replaced or
    /// resized after: the opposite of the swap image's fresh-every-launch.
    #[cfg(target_os = "macos")]
    #[test]
    fn the_identity_image_is_created_once_and_never_replaced() {
        use super::boot::ensure_identity_image;
        let root = in_checkout_tempdir();
        let path = root.path().join(IDENTITY_IMAGE_FILE);
        ensure_identity_image(&path, IDENTITY_IMAGE_BYTES).unwrap();
        let meta = std::fs::metadata(&path).unwrap();
        assert_eq!(meta.len(), IDENTITY_IMAGE_BYTES);
        {
            use std::os::unix::fs::MetadataExt;
            assert!(
                meta.blocks() * 512 < 1024 * 1024,
                "a new identity image must be sparse"
            );
        }
        std::fs::write(&path, b"sealed vault store").unwrap();
        ensure_identity_image(&path, IDENTITY_IMAGE_BYTES).unwrap();
        assert_eq!(
            std::fs::read(&path).unwrap(),
            b"sealed vault store",
            "an existing identity image must be kept as it is"
        );
    }

    /// The disk rides the bus after swap and before the read-only cidata ISO,
    /// read-write, under the serial the guest finds it by.
    #[cfg(target_os = "macos")]
    #[test]
    fn vz_config_attaches_the_identity_disk_by_its_serial() {
        use super::boot::{IDENTITY_BLOCK_DEVICE_ID, VzBootConfig, storage_attachment_plan};
        use std::path::PathBuf;
        let mut spec = VzBootConfig::defaults();
        spec.root_disk = Some(PathBuf::from("/vm/rootfs.img"));
        spec.swap_disk = Some(PathBuf::from("/vm/vm-swap.img"));
        spec.identity_disk = Some(PathBuf::from("/vm/vm-identity.img"));
        spec.cidata_iso = Some(PathBuf::from("/vm/cidata.iso"));
        let plan = storage_attachment_plan(&spec);
        assert_eq!(plan.len(), 4);
        assert_eq!(plan[2].path, PathBuf::from("/vm/vm-identity.img"));
        assert_eq!(plan[2].identifier, Some(IDENTITY_BLOCK_DEVICE_ID));
        assert!(!plan[2].read_only, "the Vault writes its store there");
        assert!(plan[3].read_only, "cidata stays last and read-only");
        assert!(
            IDENTITY_BLOCK_DEVICE_ID.len() <= 20,
            "a virtio-blk serial holds at most 20 bytes"
        );
    }

    /// The guest half: format only a BLANK disk (blkid -p exit 2), never one
    /// that merely failed to probe; record the mount point only after the
    /// disk is mounted; and do it in a function with explicit returns, since
    /// set -e is suspended inside a `{ …; } || warn` group.
    #[cfg(target_os = "macos")]
    #[test]
    fn vz_provisioning_formats_only_a_blank_identity_disk_and_records_it_once_mounted() {
        let ud = provision_user_data_for_test();
        let body = ud
            .split("tillandsias_identity_disk() {")
            .nth(1)
            .and_then(|s| s.split("\n}\n").next())
            .expect("the identity disk setup is a function");
        assert!(body.contains("/dev/disk/by-id/virtio-tillandsias-id"));
        let format = body.find("mkfs.btrfs").expect("formats a blank disk");
        let blank = body
            .find("if [ \"$rc\" = 2 ]")
            .expect("only on blkid's no-signature exit");
        assert!(
            blank < format,
            "the format must sit under the blank-disk branch"
        );
        assert!(
            body.contains("NOT formatting it"),
            "a probe error must not format"
        );
        let mounted = body
            .rfind("mountpoint -q \"$idmnt\" || return 1")
            .expect("checks the mount");
        let record = body
            .find("/etc/tillandsias/identity-disk")
            .expect("records the mount point");
        assert!(mounted < record, "record only after the disk is mounted");
        assert!(ud.contains("tillandsias_identity_disk || echo"));
        // The host-visible record: removed before anything can fail, written
        // after everything succeeded, into the share the host reads.
        let removed = body
            .find("rm -f \"$recorded\"")
            .expect("removes the stale record first");
        let written = body.find(": > \"$recorded\"").expect("writes the record");
        assert!(removed < format && removed < body.find("blkid -p").unwrap());
        assert!(written > record, "the host record comes last");
        // Upgrade: an existing rootfs store moves onto the disk BEFORE the disk
        // is recorded (recording an empty disk would orphan the kept share),
        // only when the disk has no store yet, with the Vault stopped first.
        let moved = body
            .find("mv \"$idmnt/vault-data.moving\" \"$idmnt/vault-data\"")
            .expect("moves an existing store");
        let only_if = body
            .find("[ ! -e \"$idmnt/vault-data\" ]")
            .expect("never over a store already on the disk");
        let stopped = body
            .find("podman stop -t 30 tillandsias-vault")
            .expect("stops the Vault before copying");
        let copied = body.find("cp -a \"$old/vault-data\"").unwrap();
        assert!(only_if < stopped && stopped < copied && copied < moved);
        assert!(
            moved < record,
            "the store must be on the disk before the disk is recorded"
        );
        assert!(body.contains(&format!(
            "{PROVISION_STATE_GUEST_DIR}/{IDENTITY_RECORDED_FILE}"
        )));
    }

    /// The host's half of the keep-or-clear rule (803-49re): the store
    /// survives a rebuild only with BOTH the identity image and the guest's
    /// record that the store lives there. Either alone is a rootfs store.
    #[test]
    fn the_store_survives_a_rebuild_only_when_the_guest_recorded_the_identity_disk() {
        let root = in_checkout_tempdir();
        let vz = VzRuntime::new(3, root.path().to_path_buf());
        let image = root.path().join(IDENTITY_IMAGE_FILE);
        let record = vz.provision_state_dir().join(IDENTITY_RECORDED_FILE);
        assert!(!vz.vault_store_survives_rebuild(), "a guest with neither");
        std::fs::write(&image, b"x").unwrap();
        assert!(
            !vz.vault_store_survives_rebuild(),
            "image alone: never recorded"
        );
        std::fs::create_dir_all(record.parent().unwrap()).unwrap();
        std::fs::write(&record, b"").unwrap();
        assert!(vz.vault_store_survives_rebuild());
        vz.wipe_provisioned_artifacts().unwrap();
        assert!(vz.vault_store_survives_rebuild(), "a rebuild keeps both");
        std::fs::remove_file(&image).unwrap();
        assert!(
            !vz.vault_store_survives_rebuild(),
            "record alone: the image is gone"
        );
    }

    /// HARD reset is the one path that destroys identity: the image and its
    /// record go together, and a second call on nothing is still Ok.
    #[test]
    fn a_hard_wipe_removes_the_identity_disk_and_its_record() {
        let root = in_checkout_tempdir();
        let vz = VzRuntime::new(3, root.path().to_path_buf());
        let image = root.path().join(IDENTITY_IMAGE_FILE);
        let record = vz.provision_state_dir().join(IDENTITY_RECORDED_FILE);
        std::fs::create_dir_all(record.parent().unwrap()).unwrap();
        std::fs::write(&image, b"sealed vault store").unwrap();
        std::fs::write(&record, b"").unwrap();
        vz.wipe_identity().unwrap();
        assert!(!image.exists() && !record.exists());
        vz.wipe_identity().unwrap();
    }

    /// 1918-vzsr: a save is refused while Vault runs, and allowed once it is
    /// stopped. A saved image holds guest memory, and with it Vault's keys.
    #[test]
    fn a_vm_save_is_refused_while_vault_runs() {
        let refused = save_permitted(true).unwrap_err();
        assert!(
            refused.starts_with("refused:vm-save:vault-running"),
            "{refused}"
        );
        assert_eq!(save_permitted(false), Ok(()));
    }

    /// 1918-vzsr: the --diagnose line names both answers, with the reason when
    /// a configuration is unsupported.
    #[test]
    fn the_save_restore_line_names_both_answers() {
        let v = SaveRestoreVerdict {
            as_configured: Err("Entropy device is not supported".into()),
            without_entropy: Ok(()),
        };
        assert_eq!(
            v.line(),
            "save-restore: unsupported (Entropy device is not supported); without virtio-entropy: supported"
        );
    }

    /// 1918-vzsr, live on the host: the probe answers for the real device
    /// set without booting or creating anything. macOS only.
    #[cfg(target_os = "macos")]
    #[test]
    fn the_save_restore_probe_answers_without_side_effects() {
        let root = tempfile::tempdir().unwrap();
        let rt = VzRuntime::new(3, root.path().to_path_buf());
        let v = rt.save_restore_verdict();
        let line = v.line();
        assert!(line.starts_with("save-restore: "), "{line}");
        assert!(
            std::fs::read_dir(root.path()).unwrap().next().is_none(),
            "the probe created files in the image root"
        );
        eprintln!("{line}");
    }

    #[test]
    fn shutdown_tokens_are_fresh_128_bit_hex() {
        let a = mint_shutdown_token().unwrap();
        let b = mint_shutdown_token().unwrap();
        assert_eq!(a.len(), 32);
        assert!(a.bytes().all(|c| c.is_ascii_hexdigit()), "{a}");
        assert_ne!(a, b, "each boot gets its own token");
    }

    /// 1642-cc54: the guest half. A systemd-shutdown hook writes the token
    /// read from a root-only /run file to hvc0, and a boot service fills
    /// that file from the cidata seed. The token is never in user-data,
    /// so a per-boot value cannot move the instance-id.
    #[cfg(target_os = "macos")]
    #[test]
    fn vz_provisioning_writes_the_clean_off_token_hook() {
        let script = provision_user_data_for_test();
        assert!(script.contains(concat!(
            "/usr/lib/systemd/",
            "system-shutdown/tillandsias-clean-off"
        )));
        assert!(script.contains(concat!(
            "printf '\\ntillandsias-clean-off:%s\\n' \"$t\" > /dev/",
            "hvc0"
        )));
        assert!(script.contains(concat!("cat /run/tillandsias/", "shutdown-token")));
        assert!(script.contains(concat!(
            "/run/tillandsias/cidata/",
            "tillandsias-shutdown-token"
        )));
        assert!(script.contains(concat!(
            "systemctl enable --now ",
            "tillandsias-shutdown-token.service"
        )));
        assert!(script.contains("umask 077"), "the token file is root-only");
        assert_eq!(SHUTDOWN_TOKEN_CIDATA_FILE, "tillandsias-shutdown-token");
    }

    /// 1642-cc54: the kernel's console is hvc0 too, so the end of a shutdown
    /// (after journald stops) reaches console.log. Without it a guest that
    /// printed "Shutting down." and then left VZ short of Stopped for ~53 s
    /// gave no account of those seconds.
    #[cfg(target_os = "macos")]
    #[test]
    fn vz_provisioning_puts_the_kernel_console_on_hvc0() {
        let script = provision_user_data_for_test();
        let arg = concat!("--args=\"console=", "hvc0\"");
        let line = script
            .lines()
            .find(|l| l.trim_start().starts_with("grubby ") && l.contains(arg))
            .unwrap_or_else(|| panic!("provisioning must run grubby with {arg}"));
        assert!(
            line.contains("--update-kernel=ALL"),
            "every installed kernel, so a kernel update keeps it: {line}"
        );
    }

    #[cfg(target_os = "macos")]
    #[test]
    fn vz_instance_id_changes_when_the_provisioning_script_changes() {
        use sha2::{Digest, Sha256};

        let off = provision_user_data("off");
        let on = provision_user_data("on");
        assert_ne!(
            off, on,
            "the two renderings must differ, or this test proves nothing"
        );

        let fp = |s: &str| format!("{:x}", Sha256::digest(s.as_bytes()))[..16].to_string();
        assert_ne!(
            fp(&off),
            fp(&on),
            "the user-data fingerprint must distinguish two different rendered \
             provisioning scripts; if it does not, a script change cannot move \
             the instance-id and cloud-init will never re-run it (1055-e8ie)"
        );

        // And the id must actually CARRY it. Without this the fingerprint can
        // be computed, be perfectly distinguishing, and never reach meta-data —
        // which is the state this packet found, one layer down.
        //
        // THE NEEDLE IS ASSEMBLED, NOT WRITTEN. A literal here appears in this
        // file too, so `source.contains(<literal>)` matches THE ASSERTION'S OWN
        // TEXT and passes whatever the format string does. The first draft of
        // this test did exactly that: reverting the id to its pre-fix form
        // compiled cleanly and the test stayed green. Same self-match the
        // 980-ja2m class guard was built to avoid, rediscovered here by
        // sabotage rather than by care.
        let source = include_str!("vz.rs");
        let needle = format!(
            "{}-{}-{}",
            "instance-id: tillandsias-vm-secure-{secure_control_wire}",
            "{guest_binary_fingerprint}",
            "{}\\n"
        );
        assert!(
            source.contains(&needle),
            "the rendered user-data fingerprint must be part of the instance-id \
             itself, not merely computed beside it (1055-e8ie)"
        );
    }

    #[test]
    fn vz_cloud_init_fetch_script_names_why_it_skipped_the_staged_binary() {
        let source = include_str!("vz.rs");
        let script = source
            .split("# Write fetch-headless.sh")
            .nth(1)
            .and_then(|tail| tail.split("# Write headless-preflight.sh").next())
            .expect("fetch script window");

        assert!(
            script.contains("staged_binary=unreachable reason=share-not-mounted"),
            "an unmounted share must be named as the reason, not silently skipped"
        );
        assert!(
            script.contains("staged_binary=absent"),
            "a genuinely absent staged binary must be distinguishable from an unreachable one"
        );
        // 1049-c6xa: THE SUCCESS BRANCH MUST SPEAK TOO. The three failure
        // branches above were carefully worded, which is exactly why nobody
        // noticed the success path said nothing — the file READS as
        // well-instrumented. A boot log with no [tillandsias-fetch] line was
        // equally consistent with "staged and succeeded" and "never ran".
        assert!(
            script.contains("staged_binary=installed"),
            "the SUCCESS branch must say so; otherwise an absent log line cannot \
             distinguish a successful stage from a unit that never ran (1049-c6xa)"
        );
        // ...and it must carry something that ROLLS PER BUILD, or it proves
        // only that the unit ran, not WHICH binary landed. The tray writes a
        // provenance sidecar beside the staged file for exactly this.
        assert!(
            script.contains("provenance.json"),
            "the success line must report per-build provenance, so two boots \
             staging different binaries are distinguishable (1049-c6xa)"
        );
        assert!(
            script.contains("provenance=unavailable"),
            "a missing sidecar must degrade the LOG, never the install — the \
             binary is in place either way (1049-c6xa)"
        );

        assert!(
            script.contains("findmnt"),
            "probe the mount with findmnt, which is verified present in this guest — under \
             `set -euo pipefail` a MISSING `mountpoint` binary would make `! mountpoint -q` \
             succeed and report a healthy share as unmounted"
        );
        assert!(
            script.contains(">&2"),
            "diagnostics belong on stderr so the journal captures them"
        );
    }

    /// The fetch script must prefer the staged host-provided binary over the
    /// network fallback (virtio-fs guest-bin share -> staged guest binary).
    ///
    /// WHAT THIS PIN IS FOR, so the next retirement does not read it as stale
    /// (order 1019-ivia). It does NOT pin a path for tidiness: it pins the
    /// DELIVERY CHANNEL by which the host gets its freshly built headless into
    /// the guest. If this assertion goes red during a change that removes a
    /// mount or a share, the correct response is almost never to repoint it —
    /// it is to ask whether the change just deleted binary delivery. That is
    /// exactly what happened on 997-e4v2: the packet retires the `home-src`
    /// share, this path lived on it, and moving the pin would have removed
    /// delivery on macOS silently, because fetch-headless.sh FALLS BACK to a
    /// download rather than failing. Staging moved to the durable state dir
    /// (1019-ivia) so the share can go without taking delivery with it.
    ///
    /// @trace spec:macos-native-tray.lifecycle.vz-guest@v1
    #[test]
    fn vz_fetch_script_prefers_staged_binary_over_network() {
        let source = include_str!("vz.rs");

        assert!(
            source.contains("STAGED=\"/var/lib/tillandsias/guest-bin/tillandsias-headless\"",),
            "fetch script must define the staged binary path under the guest-bin share \
             (1019-ivia moved it off /home/forge/src so 997-e4v2 can retire that mount)"
        );
        assert!(
            source.contains("if [[ -x \"$STAGED\" ]]; then"),
            "fetch script must check staged binary executability before curl"
        );
        assert!(
            source.contains("install -D -m 0755 \"$STAGED\" \"$DEST\""),
            "fetch script must install the staged binary when present and executable"
        );
    }

    /// The network fallback must not curl directly onto the live
    /// `/usr/local/bin/tillandsias-headless` path. Download to a temp file,
    /// then install into place so interrupted writes cannot leave a partial
    /// executable behind.
    ///
    /// @trace plan/issues/race-safeguards-research-2026-07-02.md#r9
    #[test]
    fn vz_fetch_script_installs_download_via_temp_file() {
        let source = include_str!("vz.rs");
        let fetch_script = source
            .split("# Write fetch-headless.sh")
            .nth(1)
            .and_then(|tail| {
                tail.split("chmod 0755 /usr/local/lib/tillandsias/fetch-headless.sh")
                    .next()
            })
            .expect("fetch-headless script window");

        assert!(
            fetch_script.contains("TMP=\"$(mktemp)\""),
            "fetch script must create a temp file before downloading"
        );
        assert!(
            fetch_script.contains("trap 'rm -f \"$TMP\"' EXIT"),
            "fetch script must clean the temp file"
        );
        assert!(
            fetch_script.contains("--output \"$TMP\" \"$URL\""),
            "curl must write to the temp file, not the live binary"
        );
        assert!(
            fetch_script.contains("install -D -m 0755 \"$TMP\" \"$DEST\""),
            "fetch script must install the temp file into the live path"
        );
        assert!(
            !fetch_script.contains("--output \"$DEST\""),
            "fetch script must not curl directly onto the live binary"
        );
    }

    /// The guest service should fail early for missing control-wire primitives
    /// while only recording Podman socket state. Podman readiness is reported
    /// over the control wire; making it a hard ExecStartPre dependency would
    /// remove the diagnostic channel we need when the stack is degraded.
    ///
    /// @trace spec:vm-idiomatic-layer
    #[test]
    fn vz_cloud_init_headless_service_has_control_wire_preflight() {
        let source = include_str!("vz.rs");
        let headless_unit = source
            .split("# Write tillandsias-headless.service")
            .nth(1)
            .and_then(|tail| tail.split("# Reload and enable services").next())
            .expect("headless unit window");

        assert!(source.contains("cat > /usr/local/lib/tillandsias/headless-preflight.sh"));
        assert!(source.contains("vsock_device=missing"));
        assert!(source.contains("podman_socket_unit=inactive"));
        assert!(headless_unit.contains("Wants=network-online.target podman.socket"));
        assert!(
            headless_unit.contains("ExecStartPre=/usr/local/lib/tillandsias/headless-preflight.sh")
        );
        assert!(
            headless_unit.contains("Environment=TILLANDSIAS_VAULT_API_BASE_URL=https://vault:8200")
        );
        // Order 259: the boot-path bootstrap and the exec'd login satisfier
        // must resolve the SAME $XDG_RUNTIME_DIR/tillandsias-locks dir or the
        // order-232 vault flock never contends across the two processes and
        // the name-in-use race returns. /run/user/0 is the value the tray's
        // github-login exec preamble exports (macos-tray diagnose.rs).
        assert!(
            headless_unit.contains("Environment=XDG_RUNTIME_DIR=/run/user/0"),
            "headless unit must pin XDG_RUNTIME_DIR to the satisfier's lock namespace (order 259)"
        );
        // 1430-rnpd: the guest's poweroff-on-shutdown-request is opt-in, and
        // this unit is the only place that opts in.
        assert!(
            headless_unit.contains("Environment=TILLANDSIAS_GUEST_POWEROFF=1"),
            "the VZ guest unit must opt in to guest poweroff (1430-rnpd)"
        );
        assert!(
            !headless_unit.contains("Requires=podman.socket"),
            "podman.socket is a wanted readiness input, not a hard dependency for diagnostics"
        );
        // 2026-07-10 attended smoke: cloud-init runs first boot only, so
        // the home-src virtio-fs mount MUST be persisted to /etc/fstab or
        // every subsequent boot scans an empty /home/forge/src (local
        // projects vanish from the tray, staged headless never picked up).
        assert!(
            source.contains("home-src /home/forge/src virtiofs nofail 0 0"),
            "cloud-init must persist the home-src virtio-fs mount in /etc/fstab \
             (first-boot-only mounts evaporate on reboot)"
        );
        // Order 272 (guest-ssh-backdoor-closure): the control wire is the
        // ONLY host<->guest channel. Scope the scan to the user-data
        // template window (the whole-file source contains these needles in
        // this very test), then fail loud if key injection returns or the
        // sshd surfaces (NAT daemon + systemd-ssh-generator's AF_VSOCK
        // socket) lose their masks.
        // Repointed by 740-3k4s: the template moved out of `provision` into
        // `provision_user_data` so the units it installs could be asserted
        // without booting a VM. The anchor is checked to EXIST before the
        // window is taken, so a future move fails this test loudly instead of
        // silently scanning an empty string.
        assert!(
            source.contains("fn provision_user_data(secure_control_wire: &str) -> String {"),
            "the user-data template moved or was renamed — repoint this scan"
        );
        let user_data = source
            .split("fn provision_user_data(secure_control_wire: &str) -> String {")
            .nth(1)
            .and_then(|tail| tail.split("r#\"").nth(1))
            .and_then(|tail| tail.split("\"#").next())
            .expect("user-data template window");
        assert!(
            !user_data.contains("authorized_keys") && !user_data.contains("ssh-ed25519"),
            "cloud-init must not inject SSH keys — the guest is reachable only \
             via the secure control wire (order 272; The Tlatoani 2026-07-10)"
        );
        assert!(
            user_data.contains("systemctl mask sshd.service sshd.socket")
                && user_data.contains("/etc/systemd/system-generators/systemd-ssh-generator"),
            "cloud-init must mask sshd and the systemd-ssh-generator vsock \
             surface (order 272)"
        );
    }

    /// `VzRuntime::stop` and `wait_ready` must surface a clear error when
    /// called before `start()` populated the handle slot.
    ///
    /// @trace spec:vm-idiomatic-layer
    #[cfg(target_os = "macos")]
    #[tokio::test]
    async fn vz_stop_and_wait_ready_fail_clean_before_start() {
        let tmp = tempfile::tempdir().unwrap();
        let rt = VzRuntime::new(42, tmp.path().to_path_buf());

        let stop_err = rt
            .stop(Duration::from_secs(1))
            .await
            .expect_err("stop without start must fail");
        assert!(
            stop_err.contains("VM not running"),
            "unexpected stop error: {stop_err}"
        );

        let wait_err = rt
            .wait_ready(Duration::from_secs(1))
            .await
            .expect_err("wait_ready without start must fail");
        assert!(
            wait_err.contains("VM not running"),
            "unexpected wait_ready error: {wait_err}"
        );
    }

    /// `VzRuntime::exec` is now implemented over the control wire (see
    /// the GuestTransport facade). Without a started VM it must fail at the
    /// MacVz backend with a clear "VM not started" error — NOT silently succeed
    /// and NOT the old Phase-5 deferral stub. The happy-path protocol is
    /// unit-tested in `vsock_exec::tests` against an in-memory peer (no real VM).
    ///
    /// @trace spec:vm-idiomatic-layer, spec:host-guest-transport
    #[cfg(target_os = "macos")]
    #[tokio::test]
    async fn vz_exec_without_started_vm_fails_at_connect() {
        let tmp = tempfile::tempdir().unwrap();
        let rt = VzRuntime::new(42, tmp.path().to_path_buf());
        let err = rt
            .exec(&["/bin/true"])
            .await
            .expect_err("exec without a started VM must fail");
        assert!(
            err.contains("GuestTransport") && err.contains("not started"),
            "unexpected exec error: {err}"
        );
    }

    /// @trace spec:host-guest-transport
    #[cfg(target_os = "macos")]
    #[test]
    fn vmruntime_exec_routes_through_guest_transport_exec() {
        let source = include_str!("vz.rs");
        let window = source
            .split("async fn exec(&self, argv: &[&str]) -> Result<ExitStatus, VmError> {")
            .nth(1)
            .and_then(|s| s.split("\n    async fn wait_ready").next())
            .expect("VzRuntime::exec source");
        assert!(
            window.contains("<Self as GuestTransport>::exec"),
            "VmRuntime::exec must route through GuestTransport::exec: {window}"
        );
        assert!(
            window.contains("GuestEndpoint::MacVz"),
            "VmRuntime::exec must target the MacVz endpoint: {window}"
        );
    }

    /// @trace spec:host-guest-transport
    #[cfg(target_os = "macos")]
    #[test]
    fn current_thread_guest_transport_opener_uses_endpoint_boundary() {
        let source = include_str!("vz.rs");
        let window = source
            .split("pub async fn open_guest_transport_stream_current_thread(")
            .nth(1)
            .and_then(|s| s.split("\n    /// Generate a `cidata.iso`").next())
            .expect("current-thread guest transport opener source");
        assert!(
            window.contains("macvz_port(ep)"),
            "current-thread opener must validate the GuestEndpoint: {window}"
        );
        assert!(
            window.contains("open_vsock_stream_current_thread(port, timeout)"),
            "current-thread opener must preserve caller-supplied timeout: {window}"
        );
    }

    /// @trace spec:host-guest-transport
    #[cfg(target_os = "macos")]
    #[test]
    fn guest_transport_exit_code_preserves_unix_signal_convention() {
        use tillandsias_control_wire::PtyExit;

        assert_eq!(
            guest_transport_exit_code(PtyExit {
                code: 17,
                signal: None
            }),
            17
        );
        assert_eq!(
            guest_transport_exit_code(PtyExit {
                code: 0,
                signal: Some(15)
            }),
            143
        );
        assert_eq!(
            guest_transport_exit_code(PtyExit {
                code: 143,
                signal: Some(15)
            }),
            143
        );
    }

    /// `VzRuntime::start` must surface a clear error when rootfs.img is
    /// missing — Phase 4 will materialize it via the recipe, but until then
    /// the spike/test path expects the caller to point at a pre-built image.
    ///
    /// @trace spec:vm-idiomatic-layer, spec:vm-provisioning-lifecycle
    #[cfg(target_os = "macos")]
    #[tokio::test]
    async fn vz_start_fails_clean_when_rootfs_missing() {
        let tmp = tempfile::tempdir().unwrap();
        let rt = VzRuntime::new(42, tmp.path().to_path_buf());
        let err = rt
            .start()
            .await
            .expect_err("start without rootfs.img must fail");
        assert!(
            err.contains("rootfs not found"),
            "unexpected error message: {err}"
        );
    }

    /// `fetch_recipe_artifact` must refuse the placeholder `"pending-ci"`
    /// SHA value gracefully — that's the gating state until a real
    /// recipe-publish CI run populates manifest.toml with pinned SHAs.
    /// Verifies the macOS-side fetch path is plumbed end-to-end but
    /// fails closed before touching the network.
    ///
    /// @trace plan/issues/cross-host-blocker-roundup-2026-05-25.md l9
    #[cfg(all(target_os = "macos", feature = "recipe", feature = "download"))]
    #[tokio::test]
    async fn fetch_recipe_artifact_refuses_placeholder_sha() {
        use crate::recipe::Manifest;
        let toml = r#"
recipe_version = 1
[output]
artifact_url_template = "https://example.invalid/{tag}/{arch}.{format}"
[output.expected_rootfs_sha]
"aarch64.img" = "pending-ci"
"x86_64.img"  = "pending-ci"
"#;
        let manifest = Manifest::from_toml(toml).expect("parse test manifest");
        let tmp = tempfile::tempdir().unwrap();
        let rt = VzRuntime::new(3, tmp.path().to_path_buf());
        let err = rt
            .fetch_recipe_artifact(&manifest, "v0.0.0-test", &|_| {})
            .await
            .expect_err("placeholder SHA must be refused");
        assert!(
            err.contains("no pinned SHA-256"),
            "expected SHA-refusal error, got: {err}"
        );
    }

    /// `fetch_recipe_artifact` returns a clear error when the manifest
    /// has no `artifact_url_template` (template absent → caller can't
    /// resolve the URL).
    #[cfg(all(target_os = "macos", feature = "recipe", feature = "download"))]
    #[tokio::test]
    async fn fetch_recipe_artifact_reports_missing_template() {
        use crate::recipe::Manifest;
        let toml = r#"
recipe_version = 1
[output.expected_rootfs_sha]
"aarch64.img" = "0000000000000000000000000000000000000000000000000000000000000000"
"#;
        let manifest = Manifest::from_toml(toml).expect("parse test manifest");
        let tmp = tempfile::tempdir().unwrap();
        let rt = VzRuntime::new(3, tmp.path().to_path_buf());
        let err = rt
            .fetch_recipe_artifact(&manifest, "vX", &|_| {})
            .await
            .expect_err("missing template must error");
        assert!(
            err.contains("artifact_url_template"),
            "expected template-missing error, got: {err}"
        );
    }

    /// `open_vsock_stream` must return `VmNotStarted` when no VM handle
    /// has been installed yet (the common pre-start state). The happy
    /// path requires a booted VM and is exercised by the macOS tray's
    /// manual smoke once m5 lands; here we only verify the gating.
    ///
    /// @trace plan/steps/20-macos-tray-v0_0_1.md (m4 sub-task B slice 4c)
    #[cfg(target_os = "macos")]
    #[tokio::test]
    async fn open_vsock_stream_errors_when_vm_not_started() {
        use std::time::Duration;
        let tmp = tempfile::tempdir().unwrap();
        let rt = VzRuntime::new(3, tmp.path().to_path_buf());
        // VsockStream doesn't impl Debug (it wraps a raw fd + a
        // retained ObjC connection), so we match on the Result
        // directly instead of using `.expect_err`.
        match rt.open_vsock_stream(42420, Duration::from_millis(50)).await {
            Err(OpenVsockError::VmNotStarted) => {}
            Err(other) => panic!("unexpected error variant: {other}"),
            Ok(_) => panic!("expected error, got an open stream"),
        }
    }
}
