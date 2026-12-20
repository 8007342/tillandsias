//! Win32 NotifyIcon plumbing + CLI diagnostic surface for the Windows tray.
//!
//! Owns the message pump, the menu builder, the bridge between
//! `tillandsias-host-shell` events and Win32 `Shell_NotifyIcon` updates,
//! AND every non-GUI CLI mode the tray binary exposes
//! (`--diagnose [--json]`, `--status-once [--json]`, `--provision-once`,
//! `--logs [--tail N] [--bak]`, `--version`, `--help`).
//!
//! ## Architecture (GUI mode)
//!
//! 1. We register a hidden message-only window via `RegisterClassExW` +
//!    `CreateWindowExW`. All tray events route to this window's wndproc.
//! 2. The wndproc subscribes to:
//!    - `WM_TRAYICON` (our private callback message) for left/right click
//!      on the tray icon
//!    - `WM_TASKBARCREATED` (the broadcast message explorer sends when it
//!      restarts) to re-`Shell_NotifyIconW(NIM_ADD, …)` the icon
//!    - `WM_COMMAND` for menu item clicks
//! 3. Menu items are built from `tillandsias-host-shell::menu_state::build`
//!    using a per-paint ID table; click handlers dispatch by ID.
//! 4. Background tasks, the `WslLifecycle` one included, run on their own
//!    tokio runtime (`bg_runtime`); the window thread only pumps messages.
//!    Progress callbacks flip the global menu state via a `Mutex`
//!    behind the window handle.
//! 5. Tray balloon popups are suppressed (per UX decision 2026-06-30).
//!    Status changes are reflected only in the menu's STATUS chip text.
//!    `WIRE_DEGRADED_NOTIFIED` is kept for the edge-trigger pattern so
//!    `mark_wire_recovered` can detect a prior degradation without a balloon.
//!
//! ## File structure (roughly top-to-bottom)
//!
//! - **Constants + globals**: `TRAY_ICON_ID`, `WM_TRAYICON`,
//!   `WIRE_UNREACHABLE_CHIP_TEXT`, `RECIPE_RELEASE_TAG`
//!   (cross-tray-pinned), `TRAY_LOG_MAX_BYTES`, `MENU_STATE`,
//!   `PROVISIONING_ACTIVE`, `WIRE_DEGRADED_NOTIFIED`.
//! - **GUI infrastructure**: `run`, `add_tray_icon`, `wndproc`, menu
//!   building, tooltip + balloon helpers, status-text update.
//! - **CLI mode entry points** (each takes its `DiagnoseFormat` if
//!   applicable and returns the process exit code):
//!   - `provision_once` — synchronous recipe-provision flow.
//!   - `status_once(format)` — live control-wire VmStatus probe;
//!     emits `StatusReport` (7 keys) in JSON mode.
//!   - `diagnose(format)` — bundled 16-key `DiagnoseReport`.
//!   - `logs(tail, bak)` — dump live `tray.log` or rotation backup.
//!   - `version_line` / `help_text` — string-returning helpers
//!     called by `main.rs` for `--version` / `--help`.
//! - **Diagnostic sniffers** (each `Option<String>`-returning,
//!   `None` on missing command / failure): `sniff_wsl_version`,
//!   `sniff_windows_version`, `distro_running` (`bool`).
//! - **Pure helpers**: `first_line`, `select_log_tail`,
//!   `should_rotate_log`, `compose_chip_text`, `compose_tooltip`,
//!   `status_exit_code`, `exit_code_from`, `vm_phase_status_text`,
//!   `describe_wire_error`. All Win32-IO-free and pin-tested.
//! - **Log lifecycle**: `log_dir`, `log_file_path`, `init_tracing`,
//!   `maybe_rotate_log` (size-threshold rotation at 5 MiB).
//! - **Inline `tests` module**: 41 pin tests covering schema, exit
//!   codes, pure helpers, and the diagnostic surface against
//!   `baseline_diagnose_report()`. End-to-end coverage against the
//!   real binary lives in `tests/cli_integration.rs`.
//!
//! @trace spec:windows-native-tray

#![allow(unsafe_op_in_unsafe_fn)]

use std::cell::RefCell;
use std::collections::HashMap;
use std::ffi::OsString;
use std::os::windows::ffi::OsStrExt;
use std::os::windows::process::CommandExt;
use std::sync::Mutex;

use tillandsias_host_shell::menu_action::{self, MenuAction};
use tillandsias_host_shell::menu_state::{
    self, CloudflareLoginState, GithubLoginState, MenuItem, MenuState, MenuStructure, ProjectEntry,
    SelectedAgent,
};
use tillandsias_host_shell::provisioning::{ProvisionPhase, ProvisionProgress};
use tillandsias_host_shell::pty::{PtyIntent, intent_for_action, launch_spec};

use windows::Win32::Foundation::{HINSTANCE, HWND, LPARAM, LRESULT, POINT, WPARAM};
use windows::Win32::Graphics::Gdi::HBRUSH;
use windows::Win32::System::LibraryLoader::GetModuleHandleW;
use windows::Win32::UI::Shell::{
    NIF_ICON, NIF_INFO, NIF_MESSAGE, NIF_TIP, NIIF_ERROR, NIIF_INFO, NIIF_WARNING, NIM_ADD,
    NIM_DELETE, NIM_MODIFY, NOTIFYICONDATAW, Shell_NotifyIconW,
};
use windows::Win32::UI::WindowsAndMessaging::{
    AppendMenuW, CreatePopupMenu, CreateWindowExW, DefWindowProcW, DestroyMenu, DispatchMessageW,
    GetCursorPos, GetMessageW, HMENU, IDI_APPLICATION, KillTimer, LoadIconW, MF_CHECKED,
    MF_DISABLED, MF_GRAYED, MF_POPUP, MF_SEPARATOR, MF_STRING, MSG, PostMessageW, PostQuitMessage,
    RegisterClassExW, RegisterWindowMessageW, SetForegroundWindow, SetTimer, TPM_BOTTOMALIGN,
    TPM_LEFTALIGN, TPM_RIGHTBUTTON, TrackPopupMenu, TranslateMessage, WM_APP, WM_COMMAND,
    WM_DESTROY, WM_ENDSESSION, WM_LBUTTONUP, WM_RBUTTONUP, WM_TIMER, WNDCLASSEXW, WS_EX_TOOLWINDOW,
};
use windows::core::{PCWSTR, w};

use crate::tray_lifecycle::{ExitReason, format_age, format_unix_utc};

use crate::wsl_lifecycle::WslLifecycle;

/// Our private window message; click on the tray icon routes here.
/// `WM_APP + 1` is the conventional range for app-defined messages.
pub const WM_TRAYICON: u32 = WM_APP + 1;

/// Posted from another thread to make the message loop turn once, so that it
/// looks at its request flags. The window procedure does nothing with it.
const WM_WAKE: u32 = WM_APP + 2;

/// Win32 timer that writes the lifecycle heartbeat, once per
/// `HEARTBEAT_INTERVAL_SECS`. It is the loop's only timer (1919-wpmp).
const HEARTBEAT_TIMER_ID: usize = 1;

/// Unique ID assigned to the NotifyIcon — kept stable across the process
/// lifetime so `NIM_MODIFY`/`NIM_DELETE` consistently address it.
const TRAY_ICON_ID: u32 = 1;

/// Menu command-ID range bases.
const MENU_ID_BASE: u16 = 0x1000;
const MENU_ID_QUIT: u16 = 0xEFFF;

// Thread-local correlation table mapping Win32 menu command IDs to the
// portable `MenuItem.id` string. Built every right-click before
// `TrackPopupMenu`; consumed inside the `WM_COMMAND` handler.
thread_local! {
    static MENU_ID_TABLE: RefCell<HashMap<u16, String>> = RefCell::new(HashMap::new());
    static CURRENT_MENU: RefCell<MenuStructure> = RefCell::new(MenuStructure::initial_provisioning());
}

/// Shared state accessible from any thread.
static MENU_STATE: Mutex<Option<MenuState>> = Mutex::new(None);

/// Persistent control-wire client — one shared connection reused by all
/// periodic refresh functions. Initialised lazily on first successful connect;
/// cleared on request failure (triggers reconnect on the next call).
///
/// Using `tokio::sync::Mutex` (not std) because `Client` can only be used from
/// within an async context; all callers already hold a tokio executor.
/// `Client: Send` (all fields implement Send), so `Mutex<Option<Client>>: Sync`.
///
/// @trace plan/issues/vsock-postmortem-host-guest-design-audit-2026-06-29.md (H8, Phase 2b)
static LIVE_CLIENT: std::sync::OnceLock<
    tokio::sync::Mutex<Option<tillandsias_host_shell::vsock_client::Client>>,
> = std::sync::OnceLock::new();

fn live_client_mutex()
-> &'static tokio::sync::Mutex<Option<tillandsias_host_shell::vsock_client::Client>> {
    LIVE_CLIENT.get_or_init(|| tokio::sync::Mutex::new(None))
}

/// Progress sink the WSL provisioning pipeline writes to. Each report
/// updates the cached `MenuState.status_text` and pokes the window so the
/// next paint reflects it.
pub struct TrayProgress {
    hwnd: HwndHandle,
    /// 1443-bgbs: repaint the icon strip and the menu row once per percent.
    gate: std::sync::Mutex<crate::tray_phase_icon::PercentGate>,
}

#[derive(Clone, Copy)]
struct HwndHandle(HWND);

unsafe impl Send for HwndHandle {}
unsafe impl Sync for HwndHandle {}

/// Send-safe facade over the sync Win32-touching helpers (windows-260722
/// runtime split): tasks on the background runtime hold only `HwndHandle`
/// and never materialize a raw `HWND` — rustc's conservative Send analysis
/// rejects async blocks that so much as construct one. The raw handle
/// exists only inside these sync frames.
impl HwndHandle {
    fn status(self, text: &str) {
        update_status_text(text, self.0);
    }
    fn balloon(self, title: &str, message: &str, severity: BalloonSeverity) {
        show_balloon(self.0, title, message, severity);
    }
    fn wire_unreachable(self) {
        mark_wire_unreachable(self.0);
    }
    fn wire_recovered(self) {
        mark_wire_recovered(self.0);
    }
    fn spawn_provisioning(self) {
        spawn_provisioning(self.0);
    }
    fn apply_vm_status(
        self,
        phase: tillandsias_control_wire::VmPhase,
        podman_ready: bool,
        last_event: Option<&str>,
    ) {
        apply_vm_status(phase, podman_ready, last_event, self.0);
    }
    fn note_crashloop(self, phase: tillandsias_control_wire::VmPhase, last_event: Option<&str>) {
        note_crashloop_observation(phase, last_event, self.0);
    }
}

impl TrayProgress {
    pub fn new(hwnd: HWND) -> Self {
        Self {
            hwnd: HwndHandle(hwnd),
            gate: std::sync::Mutex::new(crate::tray_phase_icon::PercentGate::default()),
        }
    }
}

impl ProvisionProgress for TrayProgress {
    fn report_phase(&self, phase: ProvisionPhase) {
        // Mirror every UX phase transition into tracing: the INFO relays to
        // tray.log AND the Windows Event Log, so a power user can reconstruct
        // how far provisioning got even when the tray UI is gone.
        // @trace spec:windows-event-logging
        tracing::info!(phase = phase.status_text(), "provisioning phase");
        // 1443-bgbs: a new phase ends the previous step's progress strip.
        self.clear_progress();
        update_status_text(phase.status_text(), self.hwnd.0);
    }
    fn report_message(&self, message: &str) {
        // High-frequency progress refinements (download % ticks) stay at
        // DEBUG: file-visible under RUST_LOG=debug, never Event Log spam.
        tracing::debug!(message, "provisioning progress");
        // Sub-messages refine the current phase chip in-place — e.g. the
        // recipe path streams "Downloading rootfs N / M MB (P%)" through here
        // during materialization, mirroring the macOS fetch-progress chip
        // (slice 7, `f5443276`). Each subsequent `report_phase` call replaces
        // the chip with the next phase, so transitions are clean.
        update_status_text(message, self.hwnd.0);
    }
    /// ORDER 1443-bgbs (Windows half of 1420-v3zt): a typed step draws a
    /// palette strip on the tray icon and turns the status chip into the menu
    /// progress row ("<label> <bar> <n>%"), both once per whole percent, and
    /// clears them when the step ends. A step with no known fraction keeps the
    /// plain one-line summary the default adapter would have shown.
    fn report_event(&self, event: &tillandsias_control_wire::ProgressEvent) {
        use tillandsias_control_wire::ProgressKind;
        tracing::debug!(summary = %event.summary_line(), "provisioning progress event");
        if event.kind.is_terminal() {
            if let ProgressKind::Failed { reason } = &event.kind {
                tracing::warn!(task = %event.task, %reason, "provisioning step failed");
            }
            self.clear_progress();
            return;
        }
        match event.kind.fraction() {
            Some(f) => {
                let repaint = self
                    .gate
                    .lock()
                    .map(|mut g| g.changed(&event.task, f))
                    .unwrap_or(true);
                if repaint {
                    crate::tray_phase_icon::apply_progress_icon(Some(f), self.hwnd.0);
                    update_status_text(
                        &crate::tray_phase_icon::menu_row_text(&event.label, f),
                        self.hwnd.0,
                    );
                }
            }
            None => update_status_text(&event.summary_line(), self.hwnd.0),
        }
    }
}

impl TrayProgress {
    /// 1443-bgbs: drop the icon strip and forget the last percent.
    fn clear_progress(&self) {
        if let Ok(mut g) = self.gate.lock() {
            g.reset();
        }
        crate::tray_phase_icon::apply_progress_icon(None, self.hwnd.0);
    }
}

fn update_status_text(text: &str, hwnd: HWND) {
    // Sanitize before storing: take the first non-empty line and hard-cap at
    // 45 chars (menu items are one line; raw errors must not spill multi-line
    // stack traces onto a curated UX surface).
    let first = text.lines().find(|l| !l.trim().is_empty()).unwrap_or(text);
    let sanitized: String = if first.chars().count() > 45 {
        let mut s: String = first.chars().take(44).collect();
        s.push('\u{2026}'); // …
        s
    } else {
        first.to_string()
    };
    if let Ok(mut guard) = MENU_STATE.lock() {
        if let Some(state) = guard.as_mut() {
            state.status_text = sanitized;
        } else {
            let mut state = MenuState::initial();
            state.status_text = sanitized;
            *guard = Some(state);
        }
    }
    // Update the tooltip on the live icon so users can mouseover for a
    // quick read. Includes the workspace VERSION via compose_tooltip so a
    // mouseover answers "what version am I running + what state is it in?"
    // in one glance.
    let mut nid: NOTIFYICONDATAW = unsafe { std::mem::zeroed() };
    nid.cbSize = std::mem::size_of::<NOTIFYICONDATAW>() as u32;
    nid.hWnd = hwnd;
    nid.uID = TRAY_ICON_ID;
    nid.uFlags = NIF_TIP;
    write_utf16_into(
        &mut nid.szTip,
        &compose_tooltip(env!("WORKSPACE_VERSION"), text),
    );
    unsafe {
        let _ = Shell_NotifyIconW(NIM_MODIFY, &nid);
    }
}

/// Apply [`crate::tray_registry::classify_entry`] across
/// `HKCU\Control Panel\NotifyIconSettings` at startup (order 663-64xi).
///
/// Windows keys this hive by executable path, so the tray accumulates one
/// permanent entry per location it has ever run from, and the installer's prune
/// only runs at install — never in the portable flow. The surviving entry's
/// `InitialTooltip` was also written once and never refreshed, so the one entry
/// guaranteed to survive was the one guaranteed to go stale (measured on
/// yolanda: `Tillandsias 0.4.260728.1` against an `0.4.260826.1` binary).
///
/// BEST-EFFORT AND SILENT ON FAILURE, deliberately. This tidies a cosmetic
/// Settings list; a permissions problem or a hive that does not exist must not
/// stop a tray from starting. Every outcome is logged so the reconciliation is
/// observable in `tray.log` without being load-bearing.
///
/// @trace order:663-64xi
fn reconcile_notify_icon_settings() {
    use crate::tray_registry::{EntryAction, classify_entry, settings_tooltip};
    use windows::Win32::System::Registry::{
        HKEY, HKEY_CURRENT_USER, KEY_ALL_ACCESS, REG_SZ, RegCloseKey, RegDeleteTreeW,
        RegEnumKeyExW, RegOpenKeyExW, RegSetValueExW,
    };
    use windows::core::PCWSTR;

    let current_exe = match std::env::current_exe() {
        Ok(p) => p.to_string_lossy().to_string(),
        Err(err) => {
            tracing::debug!(%err, "notify-icon reconcile: current_exe unavailable; skipping");
            return;
        }
    };
    let tooltip = settings_tooltip(env!("WORKSPACE_VERSION"));

    let root_w = to_utf16(r"Control Panel\NotifyIconSettings");
    let mut root: HKEY = HKEY::default();
    let opened = unsafe {
        RegOpenKeyExW(
            HKEY_CURRENT_USER,
            PCWSTR(root_w.as_ptr()),
            0,
            KEY_ALL_ACCESS,
            &mut root,
        )
    };
    if opened.is_err() {
        tracing::debug!("notify-icon reconcile: hive absent or unreadable; skipping");
        return;
    }

    // Collect subkey names first: deleting while enumerating renumbers the
    // indices underneath the walk and silently skips entries.
    let mut names: Vec<String> = Vec::new();
    let mut idx: u32 = 0;
    loop {
        let mut buf = [0u16; 256];
        let mut len = buf.len() as u32;
        let rc = unsafe {
            RegEnumKeyExW(
                root,
                idx,
                windows::core::PWSTR(buf.as_mut_ptr()),
                &mut len,
                None,
                windows::core::PWSTR::null(),
                None,
                None,
            )
        };
        if rc.is_err() {
            break;
        }
        names.push(String::from_utf16_lossy(&buf[..len as usize]));
        idx += 1;
    }

    let (mut refreshed, mut pruned, mut left) = (0u32, 0u32, 0u32);
    for name in &names {
        let sub_w = to_utf16(name);
        let mut sub: HKEY = HKEY::default();
        if unsafe { RegOpenKeyExW(root, PCWSTR(sub_w.as_ptr()), 0, KEY_ALL_ACCESS, &mut sub) }
            .is_err()
        {
            continue;
        }
        let entry_path = read_reg_string(sub, "ExecutablePath").unwrap_or_default();
        let target_exists = !entry_path.is_empty() && std::path::Path::new(&entry_path).exists();

        match classify_entry(&entry_path, &current_exe, target_exists) {
            EntryAction::RefreshTooltip => {
                let tip_w = to_utf16(&tooltip);
                let bytes = unsafe {
                    std::slice::from_raw_parts(
                        tip_w.as_ptr() as *const u8,
                        tip_w.len() * std::mem::size_of::<u16>(),
                    )
                };
                let name_w = to_utf16("InitialTooltip");
                let _ =
                    unsafe { RegSetValueExW(sub, PCWSTR(name_w.as_ptr()), 0, REG_SZ, Some(bytes)) };
                refreshed += 1;
            }
            EntryAction::Prune => {
                // 1450-23if: an approval must outlive the entry it lived in.
                if read_reg_dword(sub, "IsPromoted") == Some(1) {
                    set_promotion_marker();
                }
                let _ = unsafe { RegCloseKey(sub) };
                let name_w = to_utf16(name);
                let _ = unsafe { RegDeleteTreeW(root, PCWSTR(name_w.as_ptr())) };
                tracing::info!(path = %entry_path, "notify-icon reconcile: pruned dead entry");
                pruned += 1;
                continue;
            }
            EntryAction::Leave => left += 1,
        }
        let _ = unsafe { RegCloseKey(sub) };
    }
    let _ = unsafe { RegCloseKey(root) };
    tracing::info!(
        refreshed,
        pruned,
        left,
        scanned = names.len(),
        tooltip = %tooltip,
        "notify-icon reconcile complete"
    );
}

/// ORDER 1450-23if: where a pruned approval is remembered until a tray carries
/// it: `HKCU\Software\Tillandsias`, value `TrayIconPromoted` (DWORD 1). The
/// installer writes the same value when its install-time prune removes a
/// promoted entry, because it prunes before the new tray has ever run.
const PROMOTION_MARKER_KEY: &str = r"Software\Tillandsias";
const PROMOTION_MARKER_VALUE: &str = "TrayIconPromoted";
/// Set inside an entry this tray has promoted, so it is carried at most once.
const PROMOTION_CARRIED_VALUE: &str = "TillandsiasPromotionCarried";

/// Read a `REG_DWORD` value; `None` when absent, of another type, or unreadable.
#[cfg(target_os = "windows")]
fn read_reg_dword(key: windows::Win32::System::Registry::HKEY, value: &str) -> Option<u32> {
    use windows::Win32::System::Registry::{REG_DWORD, RegQueryValueExW};
    use windows::core::PCWSTR;

    let name_w = to_utf16(value);
    let mut kind = windows::Win32::System::Registry::REG_VALUE_TYPE::default();
    let mut data = [0u8; 4];
    let mut size: u32 = 4;
    let rc = unsafe {
        RegQueryValueExW(
            key,
            PCWSTR(name_w.as_ptr()),
            None,
            Some(&mut kind),
            Some(data.as_mut_ptr()),
            Some(&mut size),
        )
    };
    if rc.is_err() || kind != REG_DWORD || size != 4 {
        return None;
    }
    Some(u32::from_le_bytes(data))
}

/// Write a `REG_DWORD` value. Best-effort, like every write in this hive.
#[cfg(target_os = "windows")]
fn write_reg_dword(key: windows::Win32::System::Registry::HKEY, value: &str, data: u32) -> bool {
    use windows::Win32::System::Registry::{REG_DWORD, RegSetValueExW};
    use windows::core::PCWSTR;

    let name_w = to_utf16(value);
    let bytes = data.to_le_bytes();
    unsafe { RegSetValueExW(key, PCWSTR(name_w.as_ptr()), 0, REG_DWORD, Some(&bytes)) }.is_ok()
}

/// Remember that a promoted Tillandsias entry was pruned (1450-23if).
#[cfg(target_os = "windows")]
fn set_promotion_marker() {
    use windows::Win32::System::Registry::{
        HKEY, HKEY_CURRENT_USER, KEY_ALL_ACCESS, REG_OPTION_NON_VOLATILE, RegCloseKey,
        RegCreateKeyExW,
    };
    use windows::core::PCWSTR;

    let key_w = to_utf16(PROMOTION_MARKER_KEY);
    let mut key = HKEY::default();
    let created = unsafe {
        RegCreateKeyExW(
            HKEY_CURRENT_USER,
            PCWSTR(key_w.as_ptr()),
            0,
            PCWSTR::null(),
            REG_OPTION_NON_VOLATILE,
            KEY_ALL_ACCESS,
            None,
            &mut key,
            None,
        )
    };
    if created.is_ok() {
        write_reg_dword(key, PROMOTION_MARKER_VALUE, 1);
        let _ = unsafe { RegCloseKey(key) };
    }
}

/// Read and clear the pruned-approval marker (1450-23if).
#[cfg(target_os = "windows")]
fn take_promotion_marker() -> bool {
    use windows::Win32::System::Registry::{
        HKEY, HKEY_CURRENT_USER, KEY_ALL_ACCESS, RegCloseKey, RegDeleteValueW, RegOpenKeyExW,
    };
    use windows::core::PCWSTR;

    let key_w = to_utf16(PROMOTION_MARKER_KEY);
    let mut key = HKEY::default();
    if unsafe {
        RegOpenKeyExW(
            HKEY_CURRENT_USER,
            PCWSTR(key_w.as_ptr()),
            0,
            KEY_ALL_ACCESS,
            &mut key,
        )
    }
    .is_err()
    {
        return false;
    }
    let set = read_reg_dword(key, PROMOTION_MARKER_VALUE) == Some(1);
    if set {
        let name_w = to_utf16(PROMOTION_MARKER_VALUE);
        let _ = unsafe { RegDeleteValueW(key, PCWSTR(name_w.as_ptr())) };
    }
    let _ = unsafe { RegCloseKey(key) };
    set
}

/// ORDER 1450-23if: carry the operator's "show on the taskbar" approval into
/// this tray's own `NotifyIconSettings` entry.
///
/// Windows creates the entry when the icon is first registered, keyed on the
/// executable PATH, so a tray at a new path starts hidden in the overflow even
/// though the operator approved Tillandsias before. Measured on yolanda: setting
/// `IsPromoted = 1` on the live entry moves the icon onto the taskbar within
/// seconds, so this runs AFTER `add_tray_icon`, on a background thread, and
/// waits briefly for the entry to appear. The decision is
/// `tray_registry::should_carry_promotion` (carry at most once per entry, never
/// over an operator's later choice). Best-effort and silent on failure.
#[cfg(target_os = "windows")]
fn carry_notify_icon_promotion() {
    use crate::tray_registry::{OwnPromotion, is_tillandsias_tray, should_carry_promotion};
    use windows::Win32::System::Registry::{
        HKEY, HKEY_CURRENT_USER, KEY_ALL_ACCESS, RegCloseKey, RegEnumKeyExW, RegOpenKeyExW,
    };
    use windows::core::PCWSTR;

    let Ok(exe) = std::env::current_exe() else {
        return;
    };
    let current_exe = exe
        .to_string_lossy()
        .to_ascii_lowercase()
        .replace('/', "\\");
    let root_w = to_utf16(r"Control Panel\NotifyIconSettings");

    for _attempt in 0..20 {
        let mut root = HKEY::default();
        if unsafe {
            RegOpenKeyExW(
                HKEY_CURRENT_USER,
                PCWSTR(root_w.as_ptr()),
                0,
                KEY_ALL_ACCESS,
                &mut root,
            )
        }
        .is_err()
        {
            std::thread::sleep(std::time::Duration::from_millis(500));
            continue;
        }
        let mut own: Option<(String, OwnPromotion)> = None;
        let mut another_promoted = false;
        let mut idx: u32 = 0;
        loop {
            let mut buf = [0u16; 256];
            let mut len = buf.len() as u32;
            if unsafe {
                RegEnumKeyExW(
                    root,
                    idx,
                    windows::core::PWSTR(buf.as_mut_ptr()),
                    &mut len,
                    None,
                    windows::core::PWSTR::null(),
                    None,
                    None,
                )
            }
            .is_err()
            {
                break;
            }
            idx += 1;
            let name = String::from_utf16_lossy(&buf[..len as usize]);
            let sub_w = to_utf16(&name);
            let mut sub = HKEY::default();
            if unsafe { RegOpenKeyExW(root, PCWSTR(sub_w.as_ptr()), 0, KEY_ALL_ACCESS, &mut sub) }
                .is_err()
            {
                continue;
            }
            let path = read_reg_string(sub, "ExecutablePath").unwrap_or_default();
            let promoted = read_reg_dword(sub, "IsPromoted") == Some(1);
            if path.to_ascii_lowercase().replace('/', "\\") == current_exe {
                let carried = read_reg_dword(sub, PROMOTION_CARRIED_VALUE) == Some(1);
                own = Some((
                    name,
                    OwnPromotion {
                        is_promoted: promoted,
                        carried,
                    },
                ));
            } else if promoted && is_tillandsias_tray(&path) {
                another_promoted = true;
            }
            let _ = unsafe { RegCloseKey(sub) };
        }
        if let Some((name, state)) = own {
            let marker = take_promotion_marker();
            if should_carry_promotion(state, another_promoted, marker) {
                let sub_w = to_utf16(&name);
                let mut sub = HKEY::default();
                if unsafe {
                    RegOpenKeyExW(root, PCWSTR(sub_w.as_ptr()), 0, KEY_ALL_ACCESS, &mut sub)
                }
                .is_ok()
                {
                    let ok = write_reg_dword(sub, "IsPromoted", 1)
                        && write_reg_dword(sub, PROMOTION_CARRIED_VALUE, 1);
                    let _ = unsafe { RegCloseKey(sub) };
                    tracing::info!(
                        ok,
                        from_sibling = another_promoted,
                        from_marker = marker,
                        "notify-icon: carried the taskbar approval into this tray's entry"
                    );
                }
            } else {
                tracing::debug!(
                    ?state,
                    another_promoted,
                    marker,
                    "notify-icon: no approval to carry"
                );
            }
            let _ = unsafe { RegCloseKey(root) };
            return;
        }
        let _ = unsafe { RegCloseKey(root) };
        std::thread::sleep(std::time::Duration::from_millis(500));
    }
    tracing::debug!("notify-icon: own entry never appeared; nothing carried");
}

/// Read a `REG_SZ` value as a Rust string. Returns `None` for any other type,
/// an absent value, or an unreadable key — every caller treats absence as
/// "not ours", which is the safe direction.
#[cfg(target_os = "windows")]
fn read_reg_string(key: windows::Win32::System::Registry::HKEY, value: &str) -> Option<String> {
    use windows::Win32::System::Registry::{REG_SZ, RegQueryValueExW};
    use windows::core::PCWSTR;

    let name_w = to_utf16(value);
    let mut kind = windows::Win32::System::Registry::REG_VALUE_TYPE::default();
    let mut size: u32 = 0;
    let rc = unsafe {
        RegQueryValueExW(
            key,
            PCWSTR(name_w.as_ptr()),
            None,
            Some(&mut kind),
            None,
            Some(&mut size),
        )
    };
    if rc.is_err() || kind != REG_SZ || size == 0 {
        return None;
    }
    let mut buf = vec![0u8; size as usize];
    let rc = unsafe {
        RegQueryValueExW(
            key,
            PCWSTR(name_w.as_ptr()),
            None,
            None,
            Some(buf.as_mut_ptr()),
            Some(&mut size),
        )
    };
    if rc.is_err() {
        return None;
    }
    let wide: Vec<u16> = buf
        .as_chunks::<2>()
        .0
        .iter()
        .map(|c| u16::from_le_bytes(*c))
        .take_while(|&c| c != 0)
        .collect();
    Some(String::from_utf16_lossy(&wide))
}

/// Severity of a tray balloon notification — maps to the Win11 toast icon.
#[derive(Clone, Copy, PartialEq, Eq)]
enum BalloonSeverity {
    Info,
    Warning,
    Error,
}

/// Pop a tray balloon notification (modern Win11 surfaces this as a toast in
/// the Action Center). Uses `NIM_MODIFY` with `NIF_INFO`, reusing the icon's
/// existing identity. Best-effort — silently no-op on `Shell_NotifyIconW`
/// failure (the chip + log still carry the same info).
fn show_balloon(hwnd: HWND, title: &str, message: &str, severity: BalloonSeverity) {
    let mut nid: NOTIFYICONDATAW = unsafe { std::mem::zeroed() };
    nid.cbSize = std::mem::size_of::<NOTIFYICONDATAW>() as u32;
    nid.hWnd = hwnd;
    nid.uID = TRAY_ICON_ID;
    nid.uFlags = NIF_INFO;
    write_utf16_into(&mut nid.szInfo, message);
    write_utf16_into(&mut nid.szInfoTitle, title);
    nid.dwInfoFlags = match severity {
        BalloonSeverity::Info => NIIF_INFO,
        BalloonSeverity::Warning => NIIF_WARNING,
        BalloonSeverity::Error => NIIF_ERROR,
    };
    unsafe {
        let _ = Shell_NotifyIconW(NIM_MODIFY, &nid);
    }
}

/// Compose the tray-icon tooltip from a workspace version string + the live
/// status chip. Format: `"Tillandsias <version>\n<status>"`. Operators
/// hovering the tray icon get version + state in one mouseover — no need
/// to right-click the menu just to read the version footer or pop a
/// `--diagnose` to confirm "is this the new build?". `write_utf16_into`
/// truncates safely at 127 chars (szTip is u16; 128 with null terminator)
/// if the composed string ever exceeds that.
///
/// Pure helper so a unit test can pin the format without touching Win32.
/// Pinned by `compose_tooltip_includes_version_and_status`.
// parity-surface: tooltip.version-status
fn compose_tooltip(version: &str, status: &str) -> String {
    if status.is_empty() {
        format!("Tillandsias {version}")
    } else {
        format!("Tillandsias {version}\n{status}")
    }
}

/// Compose the live chip text from a base phase line + an optional headless
/// `last_event`. When the event is `Some` and non-empty, appends `" \u{00B7} <evt>"`
/// (Unicode MIDDLE DOT) so the user can see what the in-VM headless is doing
/// (e.g. `"\u{1F7E2} Ready \u{00B7} forge-foo created"`). Pure + testable.
fn compose_chip_text(base: &str, last_event: Option<&str>) -> String {
    match last_event.map(str::trim).filter(|s| !s.is_empty()) {
        Some(evt) => {
            // Keep the combined chip under the UX character budget. Prefer
            // truncating the event suffix rather than the base status word.
            let evt_budget = 45usize.saturating_sub(base.chars().count() + 3); // +3 for " · "
            if evt.chars().count() > evt_budget && evt_budget > 1 {
                let short: String = evt.chars().take(evt_budget - 1).collect();
                format!("{base} \u{00B7} {short}\u{2026}")
            } else {
                format!("{base} \u{00B7} {evt}")
            }
        }
        None => base.to_string(),
    }
}

fn write_utf16_into<const N: usize>(buf: &mut [u16; N], text: &str) {
    let encoded: Vec<u16> = OsString::from(text).encode_wide().take(N - 1).collect();
    for (slot, value) in buf
        .iter_mut()
        .zip(encoded.iter().chain(std::iter::once(&0)))
    {
        *slot = *value;
    }
}

/// Entry point invoked from `main`. Blocks until the user picks "Quit" on
/// the tray; returns `!` because the OS message loop owns the thread.
/// Dedicated multi-thread tokio runtime for the provisioning / VM-lifecycle
/// task tree (windows-260722 download-throughput root cause). Heavy I/O has NO
/// business on a GUI thread: it runs here, on a standard runtime with native
/// wake handling (mature tokio I/O, operator directive 2026-07-22). EVERY
/// background task belongs here: the window thread waits in `GetMessageW` and
/// polls no task while it waits (1919-wpmp removed the 100 ms timer that used
/// to do that). Win32 tooltip/balloon updates from these tasks go through the
/// thread-safe `Shell_NotifyIconW` modify path (`HwndHandle` carries the
/// window across threads).
fn bg_runtime() -> &'static tokio::runtime::Runtime {
    static BG_RUNTIME: std::sync::OnceLock<tokio::runtime::Runtime> = std::sync::OnceLock::new();
    BG_RUNTIME.get_or_init(|| {
        tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .thread_name("tillandsias-bg")
            .enable_all()
            .build()
            .expect("build background runtime")
    })
}

pub fn run() -> ! {
    // Route tracing to a file before anything logs — a GUI tray has no console.
    init_tracing();
    tracing::info!(log = %log_file_path().display(), "tillandsias tray starting");
    // 783-eeii: report how the previous instance ended, then start ours.
    tray_lifecycle_begin();

    // 663-64xi: reconcile this build's NotifyIconSettings entry BEFORE the icon
    // is registered, so the Settings list reflects the running version rather
    // than the first build ever to register from this path — and so entries
    // whose executable is gone stop accumulating in the portable flow, which
    // never runs the installer's prune.
    //
    // Best-effort by construction: a tray that cannot tidy a cosmetic registry
    // hive must still start. Every failure is logged and swallowed.
    reconcile_notify_icon_settings();

    let runtime = tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
        .expect("build current-thread runtime");

    let exit_code = runtime.block_on(async {
        let hwnd = match unsafe { create_message_window() } {
            Ok(hwnd) => hwnd,
            Err(err) => {
                eprintln!("failed to create tray window: {err:?}");
                tracing::error!(?err, "failed to create tray window");
                tray_lifecycle_exit(ExitReason::StartupFailure);
                return 1;
            }
        };
        if let Err(err) = unsafe { add_tray_icon(hwnd) } {
            eprintln!("failed to register notify icon: {err:?}");
            tracing::error!(?err, "failed to register notify icon");
            tray_lifecycle_exit(ExitReason::StartupFailure);
            return 1;
        }
        // 1450-23if: Windows has just created (or found) this tray's entry;
        // carry an existing taskbar approval into it, off the UI thread.
        std::thread::spawn(carry_notify_icon_promotion);

        // Initialise menu state; the WSL lifecycle task will mutate it.
        {
            let mut guard = MENU_STATE.lock().unwrap();
            *guard = Some(MenuState::initial());
        }

        // HOST-SIDE ~/src DISCOVERY IS GONE (order 997-e4v2). The tray used to
        // `create_dir_all(%USERPROFILE%\src)` here and watch it, feeding the
        // Local menu from host disk with no VM involved.
        //
        // Creating that directory was itself the thing the migration exists to
        // remove: the tray MADE the host checkout root on every start, so a
        // machine that never had one got one anyway. Cloud is the only project
        // path now, on the ephemeral GitHub -> GitMirror -> Forge chain, and
        // nothing on this path touches host disk.
        //
        // Forward-only, by operator ruling 2026-09-03: an existing ~/src is
        // IGNORED and left to rot — no migration, no detection, no warning, no
        // cleanup pass, because there are no users in the wild.
        // @trace order:997-e4v2

        // Spawn the WSL provisioning + lifecycle task, UNLESS dev mode asked us
        // to skip it. `--no-provision` (or TILLANDSIAS_NO_PROVISION=1) brings the
        // tray up in a clean, interactive state — no rootfs download, no
        // `wsl --import` — so the menu can be exercised locally before the VM /
        // recipe path lands. Progress is reported via the TrayProgress sink
        // which updates the tooltip and menu.
        if provisioning_enabled() {
            spawn_provisioning(hwnd);
        } else {
            tracing::info!(
                "provisioning skipped (--no-provision / TILLANDSIAS_NO_PROVISION); \
                 tray running in menu-only dev mode"
            );
            update_status_text("\u{26AA} Dev mode \u{2014} VM provisioning skipped", hwnd);
        }

        // Nothing runs on this thread but the window, so it sleeps until a
        // message arrives. Two things make it turn while the user is idle: the
        // heartbeat timer, and WM_WAKE from a background task that set a
        // request flag. WM_TIMER is dispatched by this loop, so a heartbeat
        // that stops while the singleton is held IS a wedged loop (783-eeii).
        let heartbeat_ms = crate::tray_lifecycle::HEARTBEAT_INTERVAL_SECS as u32 * 1000;
        if unsafe { SetTimer(hwnd, HEARTBEAT_TIMER_ID, heartbeat_ms, None) } == 0 {
            tracing::error!(
                err = ?windows::core::Error::from_win32(),
                "SetTimer failed; the tray will write no heartbeat"
            );
        }

        // Pump messages until WM_QUIT.
        let mut msg = MSG::default();
        loop {
            let r = unsafe { GetMessageW(&mut msg, HWND::default(), 0, 0) };
            if r.0 == -1 {
                tracing::error!(
                    err = ?windows::core::Error::from_win32(),
                    "GetMessageW failed; the tray message loop cannot continue"
                );
                tray_lifecycle_exit(ExitReason::MessageLoopError);
                break;
            }
            if r.0 == 0 {
                break;
            }
            unsafe {
                let _ = TranslateMessage(&msg);
                DispatchMessageW(&msg);
            }
            // A `Retry` click (handled synchronously in the wndproc above) only
            // sets a flag; spawn the new provisioning task here, right after
            // dispatching the click that requested it.
            if RETRY_REQUESTED.swap(false, std::sync::atomic::Ordering::SeqCst) {
                spawn_provisioning(hwnd);
            }
            // Same shape for the guest reset (windows-260717-4): the bounded
            // auto-reset policy sets the flag; the wipe + reprovision task
            // spawns here. (The `Reset Guest…` menu leaf was removed by operator order 2026-07-22 — the manual
            // affordance is the `--reset-guest` CLI verb.)
            if RESET_GUEST_REQUESTED.swap(false, std::sync::atomic::Ordering::SeqCst) {
                spawn_guest_reset(hwnd);
            }
        }

        // No-op when Quit / WM_ENDSESSION / the loop error already recorded a
        // more specific route (first wins).
        tray_lifecycle_exit(ExitReason::MessageLoopEnded);

        unsafe {
            let _ = KillTimer(hwnd, HEARTBEAT_TIMER_ID);
        }

        // Clean up the tray icon first so Quit gives instant visual feedback.
        unsafe {
            let mut nid: NOTIFYICONDATAW = std::mem::zeroed();
            nid.cbSize = std::mem::size_of::<NOTIFYICONDATAW>() as u32;
            nid.hWnd = hwnd;
            nid.uID = TRAY_ICON_ID;
            let _ = Shell_NotifyIconW(NIM_DELETE, &nid);
        }

        // Quit → graceful drain. The provision task (on `bg_runtime`) held the
        // keepalive `wsl` session; on Windows a parent exit does NOT reap that child, so without an explicit `wsl --terminate` the
        // utility VM (and the orphaned keepalive) would linger until WSL's own
        // idle timeout. Issue a bounded stop so the VM is torn down deterministically
        // — matches the macOS/Linux trays' Quit → drain contract.
        // @trace plan/steps/windows-next-thin-tray.md (Quit → graceful drain)
        if provisioning_enabled() {
            // Step 1: optimistic wire-level graceful drain (convergence packet
            // Q2 — `a10dc0f6`). Headless gets a chance to stop podman
            // containers cleanly before we yank the VM. Bounded so a hung
            // wire doesn't delay Quit; we fall through to the hard terminate
            // regardless of the outcome.
            let _ = tokio::time::timeout(
                std::time::Duration::from_secs(3),
                request_vm_shutdown(10_000),
            )
            .await;

            // Step 2: hard backstop — `wsl --terminate`. On Windows a parent
            // exit does NOT reap the keepalive `wsl --exec` child, so without
            // this the utility VM (and the orphaned keepalive) would linger
            // until WSL's own idle timeout.
            let lifecycle = WslLifecycle::new();
            let drain = lifecycle.graceful_shutdown();
            match tokio::time::timeout(std::time::Duration::from_secs(15), drain).await {
                Ok(Ok(())) => tracing::info!("VM drained on Quit (wsl --terminate)"),
                Ok(Err(err)) => tracing::warn!(%err, "VM drain on Quit failed"),
                Err(_) => tracing::warn!("VM drain on Quit timed out after 15s"),
            }
        }
        msg.wParam.0 as i32
    });
    std::process::exit(exit_code);
}

/// Directory the tray writes its log file to (`%LOCALAPPDATA%\tillandsias\logs`,
/// falling back to the temp dir if `LOCALAPPDATA` is somehow unset).
fn log_dir() -> std::path::PathBuf {
    std::env::var_os("LOCALAPPDATA")
        .map(std::path::PathBuf::from)
        .unwrap_or_else(std::env::temp_dir)
        .join("tillandsias")
        .join("logs")
}

/// The tray's log file — a fixed path so "Open Log" always knows where to look.
fn log_file_path() -> std::path::PathBuf {
    log_dir().join("tray.log")
}

/// Rotation threshold for `tray.log`. When the existing file exceeds this
/// size at tray-startup time, it gets renamed to `tray.log.bak` (overwriting
/// any prior bak) and a fresh `tray.log` starts. 5 MiB at default `info`
/// level fits ~50k lines — months of normal use; `RUST_LOG=debug` will
/// rotate faster. Disk-usage upper bound after rotation: 10 MiB total per
/// log directory (one live file + one historical backup). Pinned by
/// `should_rotate_log_at_threshold_boundary`.
const TRAY_LOG_MAX_BYTES: u64 = 5 * 1024 * 1024;

/// Pure size-vs-threshold predicate for [`maybe_rotate_log`]. Strict `>`
/// so the threshold itself doesn't trigger rotation (deterministic for
/// the boundary case).
fn should_rotate_log(current_size: u64, max_bytes: u64) -> bool {
    current_size > max_bytes
}

/// Rotate `<dir>/tray.log` to `<dir>/tray.log.bak` if oversized. Best-effort:
/// each filesystem op is `let _ =`'d so a rotation failure (file locked,
/// permission denied, etc.) doesn't fail tray startup — we'd rather keep
/// running with an oversized log than refuse to start. Called from
/// [`init_tracing`] BEFORE the file appender is opened so the appender
/// creates a fresh `tray.log` for this session.
fn maybe_rotate_log(dir: &std::path::Path) {
    let current = dir.join("tray.log");
    let backup = dir.join("tray.log.bak");
    let Ok(meta) = std::fs::metadata(&current) else {
        return;
    };
    if !should_rotate_log(meta.len(), TRAY_LOG_MAX_BYTES) {
        return;
    }
    // On Windows std::fs::rename fails if the destination already exists; remove
    // the old backup first. Unix's rename atomically replaces; the redundant
    // remove is harmless there.
    let _ = std::fs::remove_file(&backup);
    let _ = std::fs::rename(&current, &backup);
}

/// Initialize file-based tracing. A release tray is a GUI-subsystem binary with
/// no console, so `tracing::{info,warn,error}!` events are lost unless routed to
/// a file. Writes (synchronously — tray log volume is tiny, and this avoids a
/// `WorkerGuard` that `process::exit` would skip flushing) to
/// `%LOCALAPPDATA%\tillandsias\logs\tray.log`, honoring `RUST_LOG` (default
/// `info`). Idempotent: a second call is a no-op (`try_init`).
///
/// Before opening the appender, [`maybe_rotate_log`] rotates the existing
/// `tray.log` to `tray.log.bak` if it exceeds [`TRAY_LOG_MAX_BYTES`] so the
/// log directory's disk footprint stays bounded at ~10 MiB.
///
/// Alongside the file layer, [`crate::eventlog::try_layer`] relays
/// INFO/WARN/ERROR to the Windows Application Event Log (source
/// "Tillandsias") so failures are discoverable in Event Viewer even when
/// the file log is unreachable — e.g. mid crash loop on an end-user
/// machine. @trace spec:windows-event-logging
pub(crate) fn init_tracing() {
    use tracing_subscriber::layer::SubscriberExt;
    use tracing_subscriber::util::SubscriberInitExt;
    let dir = log_dir();
    let _ = std::fs::create_dir_all(&dir);
    maybe_rotate_log(&dir);
    let appender = tracing_appender::rolling::never(&dir, "tray.log");
    let filter = tracing_subscriber::EnvFilter::try_from_default_env()
        .unwrap_or_else(|_| tracing_subscriber::EnvFilter::new("info"));
    let fmt_layer = tracing_subscriber::fmt::layer()
        .with_writer(appender)
        .with_ansi(false)
        .with_target(false);
    let _ = tracing_subscriber::registry()
        .with(filter)
        .with(fmt_layer)
        .with(crate::eventlog::try_layer())
        .try_init();
}

/// Order 420 (windows-vm-launch-failure-diagnostics-capture): on a TERMINAL
/// VM-launch failure the tray auto-writes one diagnostic bundle a
/// non-technical user can share — the "no Claude there to troubleshoot" gap.
/// Fixed path (latest failure wins, no unbounded growth):
/// `%LOCALAPPDATA%\tillandsias\logs\launch-failure-diagnostics.json`.
/// Contents: the failure reason, the full `--diagnose` report (WSL version,
/// distro registration, wire probe, manifest pin, …), and a redacted tail of
/// tray.log. Secrets are redacted (`redact_secret_tokens`); the bundle path
/// is logged at ERROR so it also lands in the Windows Event Log.
/// @trace spec:windows-event-logging
fn write_failure_diagnostics_bundle(reason: &str) -> Option<std::path::PathBuf> {
    write_failure_diagnostics_bundle_in(&log_dir(), reason)
}

/// The writer, with the log directory passed in (order 1417-t29c) so its test
/// uses a temp dir instead of redirecting LOCALAPPDATA for the whole process.
fn write_failure_diagnostics_bundle_in(
    dir: &std::path::Path,
    reason: &str,
) -> Option<std::path::PathBuf> {
    let _ = std::fs::create_dir_all(dir);
    let path = dir.join("launch-failure-diagnostics.json");
    let report = collect_report();
    let log_tail: Vec<String> = std::fs::read_to_string(dir.join("tray.log"))
        .map(|c| {
            let lines: Vec<&str> = c.lines().collect();
            lines
                .iter()
                .rev()
                .take(200)
                .rev()
                .map(|l| redact_secret_tokens(l))
                .collect()
        })
        .unwrap_or_default();
    let bundle = serde_json::json!({
        "schema": "tillandsias-launch-failure-bundle/v1",
        "reason": redact_secret_tokens(reason),
        "diagnose": report,
        "tray_log_tail": log_tail,
    });
    let bytes = serde_json::to_vec_pretty(&bundle).ok()?;
    std::fs::write(&path, bytes).ok()?;
    tracing::error!(bundle = %path.display(), "launch-failure diagnostics bundle written");
    Some(path)
}

/// Mask credential-shaped words so the shareable bundle can never leak a
/// token: GitHub token prefixes (ghp_/gho_/ghu_/ghs_/ghr_/github_pat_) and
/// Vault token prefixes (hvs./hvb./s.). Whitespace-delimited, conservative —
/// masks the whole word on a prefix hit. Pure for unit pinning.
fn redact_secret_tokens(line: &str) -> String {
    const PREFIXES: [&str; 9] = [
        "ghp_",
        "gho_",
        "ghu_",
        "ghs_",
        "ghr_",
        "github_pat_",
        "hvs.",
        "hvb.",
        "s.",
    ];
    line.split_whitespace()
        .map(|word| {
            // Match the prefix ANYWHERE in the word (`token=ghp_…`,
            // `Authorization:ghp_…`) and require a plausible secret length
            // after it so short prose ("2.5 s.") survives. Over-masking is
            // the correct bias for a shareable bundle.
            let leaked = PREFIXES.iter().any(|p| {
                word.find(p)
                    .is_some_and(|idx| word.len() - idx > p.len() + 8)
            });
            if leaked {
                "[REDACTED]".to_string()
            } else {
                word.to_string()
            }
        })
        .collect::<Vec<_>>()
        .join(" ")
}

/// Reveal the tray log file in Explorer (`/select,` highlights it in its
/// folder), so the user doesn't depend on a `.log` default-app association.
fn open_log_file() {
    let path = log_file_path();
    // Explorer needs the path as a single argument; `/select,<path>` opens the
    // containing folder with the file highlighted.
    let _ = std::process::Command::new("explorer.exe")
        .arg(format!("/select,{}", path.display()))
        .spawn();
}

/// Headless diagnostic entry point (`tillandsias-tray --provision-once`): run the
/// recipe provisioning flow to completion, printing each phase to stdout, and
/// Pure tail-selection helper for [`logs`]. With `tail = Some(n)`, returns
/// the last `n` lines; with `None`, returns all lines. `saturating_sub`
/// handles `n > len` (return all lines) and `n = 0` (return none) without
/// underflow. Pinned by `select_log_tail_handles_all_cases`.
fn select_log_tail(content: &str, tail: Option<usize>) -> Vec<&str> {
    let lines: Vec<&str> = content.lines().collect();
    let start = match tail {
        Some(n) => lines.len().saturating_sub(n),
        None => 0,
    };
    lines[start..].to_vec()
}

/// `--logs` / `--logs --tail <N>` / `--logs --bak [--tail N]`: dump the
/// tray log file to stdout for operators who want to inspect more than
/// the 20 lines `--diagnose` surfaces in `recent_log_tail`. Honors the
/// GUI-subsystem stdio quirk: support scripts should redirect to a file
/// (`tray.exe --logs > out.txt 2>nul`) rather than rely on PowerShell
/// pipe capture. Exit: 0 if the log file was read (even if empty), 1 if
/// it's missing or unreadable. Does NOT touch WSL.
///
/// `bak = true` reads `tray.log.bak` (the rotation backup) instead of
/// the live `tray.log`. Pairs with [`maybe_rotate_log`] / [`TRAY_LOG_MAX_BYTES`]:
/// when the live file rotates, the prior session's history sits in the
/// .bak file invisibly until an operator asks for it explicitly. Missing
/// .bak (i.e. no rotation has fired yet) exits 1 with a descriptive
/// eprintln pointing the operator at the live file.
pub fn logs(tail: Option<usize>, bak: bool) -> i32 {
    let path = if bak {
        log_dir().join("tray.log.bak")
    } else {
        log_file_path()
    };
    let content = match std::fs::read_to_string(&path) {
        Ok(c) => c,
        Err(err) => {
            if bak {
                eprintln!(
                    "[logs] no rotation backup at {} ({err}); the live log hasn't \
                     exceeded TRAY_LOG_MAX_BYTES yet — drop --bak to read the live file.",
                    path.display()
                );
            } else {
                eprintln!("[logs] cannot read log file {}: {err}", path.display());
            }
            return 1;
        }
    };
    for line in select_log_tail(&content, tail) {
        println!("{line}");
    }
    0
}

/// Single-line `--version` / `-V` output. Format: `tillandsias-tray <version>
/// (<short-commit>)`. Reuses the same `WORKSPACE_VERSION` + `BUILD_COMMIT_SHA`
/// env vars `build.rs` bakes for the diagnose surface — so the three places a
/// user can ask "what version am I running?" (`--version`, `--diagnose --json
/// version` field, tray menu footer) all return the same string built from
/// the same source. Pinned by `version_line_uses_workspace_version_and_commit`.
pub fn version_line() -> String {
    format!(
        "tillandsias-tray {} ({})",
        env!("WORKSPACE_VERSION"),
        env!("BUILD_COMMIT_SHA")
    )
}

/// Multi-line `--help` / `-h` text. Documents every CLI mode, its exit-code
/// contract, the GUI-subsystem stdio quirk (so support scripts know to
/// redirect instead of pipe), and points the reader at the canonical
/// diagnostic flow. Pinned by `help_text_documents_all_cli_modes` — a
/// future mode that gets added without its `--help` entry surfaces here
/// pre-build instead of as a documentation-stale incident in the field.
///
/// Trailing newline so `print!(help_text())` matches stdio convention.
pub fn help_text() -> String {
    format!(
        "tillandsias-tray {version} ({commit})\n\
         A native Win32 NotifyIcon tray for Tillandsias on Windows.\n\
         \n\
         USAGE:\n    \
            tillandsias-tray.exe [MODE] [OPTIONS]\n\
         \n\
         MODES:\n    \
            (no flags)              Launch the interactive tray (GUI subsystem).\n    \
            --provision-once        Provision the WSL utility VM to Ready, print\n                            \
            progress, exit. Exit: 0 = Ready, 1 = failed.\n    \
            --reset-state           SOFT RESET (canonical name, all platforms): keep the\n                            \
            distro, the Vault store, Credential Manager and the downloads; wipe\n                            \
            derived state inside the guest, inject this tray's headless binary\n                            \
            and reprovision, exiting with the provision's status. No prompt.\n                            \
            Honors TILLANDSIAS_DESTRUCTIVE_RESET_OK=0, which skips the wipe and\n                            \
            provisions the existing state. Exit: 0 = Ready, 1 = failed.\n    \
            --reset-guest           HARD RESET: unregister the distro, which destroys its\n                            \
            Vault store and every sign-in, clear the store's Credential Manager\n                            \
            share and token, and reprovision. Keeps tillandsias-vm-uuid and the\n                            \
            downloads. Runs only with --approve-hard-reset (or\n                            \
            TILLANDSIAS_HARD_RESET_APPROVED=1) on that invocation; otherwise\n                            \
            it refuses before touching anything. It never prompts.\n                            \
            Exit: 0 = Ready, 1 = failed or refused.\n    \
            --forge <project>       Open a forge PTY for <project> without a tray click.\n                            \
            Add --shell (default), --claude, --codex or --opencode to pick\n                            \
            the intent. Runs the SAME launch path as the tray menu item.\n                            \
            Exit: 0 = spawned, 2 = usage, 1 = refused or failed.\n    \
            --status-once [--json]  Connect to the live control wire, print VmStatus.\n                            \
            Exit: 0 = Ready, 2 = reachable-not-Ready, 1 = unreachable.\n    \
            --diagnose [--json]     Bundled health report (10+ keys). Exit: 0 healthy,\n                            \
            2 degraded, 1 hard fail.\n    \
            --logs [--tail N] [--bak]  Dump the tray log file to stdout (last N\n                            \
            lines with --tail; the rotation backup tray.log.bak with --bak —\n                            \
            see cheatsheet's Log file rotation). Exit: 0 = readable, 1 = missing.\n    \
            --help, -h              Print this help and exit 0.\n    \
            --version, -V           Print version + build commit and exit 0.\n\
         \n\
         OPTIONS (modify GUI mode):\n    \
            --no-provision          Skip the WSL bootstrap so the menu comes up clean\n                            \
            for local dev / testing. The install-windows.ps1 script passes this by\n                            \
            default to the Start Menu shortcut (drop -Provision to use it).\n\
         \n\
         ENVIRONMENT:\n    \
            RUST_LOG                Log filter for the tray's file logger. Default 'info'.\n                            \
            Example: RUST_LOG=debug,tillandsias_windows_tray=trace\n    \
            TILLANDSIAS_NO_PROVISION  Equivalent to --no-provision when set to any value.\n                            \
            Useful when launching the tray via a method that can't pass flags.\n    \
            TILLANDSIAS_DESTRUCTIVE_RESET_OK  Set to 0 to forbid the destructive half\n                            \
            of --reset-state: nothing is wiped and the existing state is provisioned.\n                            \
            Any other value, or unset, allows the reset. Opt-OUT, not opt-in.\n    \
            BUILD_COMMIT_SHA_OVERRIDE  Overrides build.rs's git rev-parse during builds\n                            \
            (CI / reproducible-source scenarios). Bakes at compile time, not runtime.\n\
         \n\
         OUTPUT NOTE:\n    \
            The tray is a GUI-subsystem binary, so PowerShell does NOT wait for it.\n    \
            A bare redirect returns before the child writes anything and records no\n    \
            exit status at all: `$exe --diagnose --json > out.json` yields an EMPTY\n    \
            $LASTEXITCODE and a 0-byte file. That reads as success-in-zero-seconds.\n    \
            Support scripts MUST force a wait, either way works:\n    \
              cmd.exe /c \"tillandsias-tray.exe --diagnose --json > out.json 2>nul\"\n    \
              Start-Process tillandsias-tray.exe -ArgumentList '--diagnose','--json' \\\n        \
                -Wait -PassThru -RedirectStandardOutput out.json\n    \
            A pipeline (`| Out-String`) also works, because PowerShell reads to EOF\n    \
            and that incidentally waits. Branch on the exit code only after one of\n    \
            these — an exit code you did not wait for is not an exit code.\n\
         \n\
         See cheatsheets/runtime/windows-tray-diagnostics.md for the full\n\
         diagnose JSON schema + the canonical PowerShell consumer pattern.\n",
        version = env!("WORKSPACE_VERSION"),
        commit = env!("BUILD_COMMIT_SHA"),
    )
}

/// return a process exit code (0 = VM reached Ready over the control wire, 1 =
/// failed). A release tray is a GUI-subsystem binary with no console, so this
/// gives an observable, scriptable end-to-end provision run for CI smoke and the
/// live-provision dress rehearsal. Does NOT hold a keepalive — it provisions to
/// Ready, reports, and exits (the VM idles down normally afterward).
pub fn provision_once() -> i32 {
    use crate::provision_console::{PhaseConsole, process_tier, render_line};

    init_tracing();
    // ORDER 1420-ev7i: phases drive the tillandsia renderer, coloured bars on a
    // console and plain ASCII lines when piped (the installer's capture).
    let tier = process_tier();
    let runtime = match tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
    {
        Ok(rt) => rt,
        Err(err) => {
            eprintln!("[provision] failed to build tokio runtime: {err}");
            return 1;
        }
    };
    println!(
        "{}",
        render_line(
            tier,
            "provision",
            "starting recipe provisioning (live dress rehearsal)\u{2026}"
        )
    );
    let code = runtime.block_on(async {
        let lifecycle = WslLifecycle::new();
        let console = std::sync::Arc::new(PhaseConsole::for_process("provision"));
        match lifecycle.provision_via_recipe(console.clone()).await {
            Ok(()) => {
                console.finish_ok();
                println!(
                    "{}",
                    console.line("RESULT: VM Ready \u{2014} control wire up \u{2713}")
                );
                tracing::info!("provision-once: VM Ready");
                // ORDER 1004-5f7p. Record that this installation reached Ready,
                // because in about a minute it will stop being true and nothing
                // would otherwise remember that it ever was.
                //
                // `--provision-once` provisions and exits by design, so nothing
                // holds the utility VM open and WSL2 idles the distro down.
                // Measured on esmeraldinha: exit 0 and "VM Ready" at t+0,
                // reachable=false by t+48s. That is CORRECT behaviour — but
                // afterwards `--diagnose` could not tell it from a guest that
                // never came up, since both are distro_running:false with exit
                // 2. This record is what separates them.
                if let Ok(Some(uuid)) = crate::installation_uuid::read_installation_uuid() {
                    crate::wsl_lifecycle::write_guest_ready_record(&uuid.to_string());
                }
                // Order 1965-zrjq: the handshake above answers at phase
                // Starting, before a fresh guest has initialised Vault. Exiting
                // here let the guest stop mid-handover, and the next boot wiped
                // the store it could not open (v56.11.1.1 cold smoke). Hold the
                // VM open and collect the first handover on the Ready event
                // before exiting: one deadline, no poll. A timeout is loud but
                // does not fail a provision that succeeded.
                let _keepalive = lifecycle.spawn_keepalive(false);
                let collected = tokio::time::timeout(
                    std::time::Duration::from_secs(180),
                    collect_first_vault_handover(),
                )
                .await
                .unwrap_or_else(|_| Err("no Ready event within 180 s".to_string()));
                match collected {
                    Ok(()) => {
                        tracing::info!("provision-once: vault handover collected");
                        println!("{}", console.line("vault handover collected \u{2713}"));
                    }
                    Err(err) => {
                        tracing::warn!(%err, "provision-once: vault handover not collected");
                        eprintln!(
                            "{}",
                            console.line(&format!("WARNING: vault handover not collected: {err}"))
                        );
                    }
                }
                0
            }
            Err(err) => {
                console.finish_err(&err);
                eprintln!(
                    "{}",
                    console.line(&format!("RESULT: FAILED \u{2014} {err}"))
                );
                tracing::error!(%err, "provision-once failed");
                1
            }
        }
    });
    // 795-tb4a: a connect still parked must not hold the process past its result.
    runtime.shutdown_background();
    code
}

/// Order 1965-zrjq: wait for the guest to report Ready, event-driven. Subscribe
/// to VmStatus FIRST, then ask for the current phase once: pushes come from a
/// broadcast with no replay, so a guest already Ready would never push it, and
/// subscribing before the query means a later transition cannot slip between
/// the two. No cadence; the caller bounds the whole wait with one timeout.
///
/// The query goes out with `send_envelope`, not `request`: a push can arrive
/// before the reply, and `request` would take it as the reply.
async fn wait_for_vm_ready(
    client: &mut tillandsias_host_shell::vsock_client::Client,
) -> Result<(), String> {
    use tillandsias_control_wire::{
        ControlEnvelope, ControlMessage, SubscriptionTopic, VmPhase, WIRE_VERSION,
    };

    let seq = client.allocate_seq();
    let ack = client
        .request(&ControlEnvelope {
            wire_version: WIRE_VERSION,
            seq,
            body: ControlMessage::Subscribe {
                topics: vec![SubscriptionTopic::VmStatus],
            },
        })
        .await
        .map_err(|e| format!("subscribe: {e}"))?;
    if !matches!(ack.body, ControlMessage::SubscribeAck) {
        return Err(format!("expected SubscribeAck, got {}", ack.body.kind()));
    }
    let seq = client.allocate_seq();
    client
        .send_envelope(&ControlEnvelope {
            wire_version: WIRE_VERSION,
            seq,
            body: ControlMessage::VmStatusRequest { seq },
        })
        .await
        .map_err(|e| format!("VmStatusRequest: {e}"))?;
    loop {
        let env = client
            .next_envelope()
            .await
            .map_err(|e| format!("status stream: {e}"))?;
        match env.body {
            ControlMessage::VmStatusReply {
                phase: VmPhase::Ready,
                ..
            }
            | ControlMessage::VmStatusPush {
                phase: VmPhase::Ready,
                ..
            } => return Ok(()),
            ControlMessage::Error { message, .. } => {
                return Err(format!("guest error while waiting for Ready: {message}"));
            }
            _ => {}
        }
    }
}

/// Order 1965-zrjq: wait for Ready over one connection, then collect the Vault
/// handover over a fresh one, so the reply cannot interleave with a push.
async fn collect_first_vault_handover() -> Result<(), String> {
    use tillandsias_control_wire::transport::{CONTROL_WIRE_VSOCK_PORT, Transport};
    use tillandsias_host_shell::vsock_client::Client;

    async fn connect() -> Result<Client, String> {
        let stream = crate::hvsocket::open_and_wrap_hvsocket_stream(CONTROL_WIRE_VSOCK_PORT)
            .await
            .map_err(|e| format!("connect: {e}"))?;
        let mut client = Client::from_stream(
            stream,
            Transport::Vsock {
                cid: 0,
                port: CONTROL_WIRE_VSOCK_PORT,
            },
        );
        client
            .handshake()
            .await
            .map_err(|e| format!("handshake: {e}"))?;
        Ok(client)
    }

    let mut watch = connect().await?;
    wait_for_vm_ready(&mut watch).await?;
    drop(watch);
    let mut client = connect().await?;
    crate::installation_uuid::capture_vault_handover(&mut client).await
}

/// What a Windows SOFT reset announces about the Vault store, from what
/// Credential Manager answered (order 1437-3iux; the three tokens are
/// host-state-lifecycle's, an interface, shared with the Linux SOFT reset).
/// "Verified" here means Credential Manager answered and holds a non-empty
/// share; whether that share opens the store is the guest's to judge at
/// delivery (890-y72v, `DeliverCredentialsOutcome::Rejected`).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum SoftResetDisposition {
    VerifiedKeep,
    UnverifiedKeep,
    AbsentReinitAtInit,
}

impl SoftResetDisposition {
    pub(crate) fn from_share_read(read: &Result<Option<String>, String>) -> Self {
        match read {
            Ok(Some(share)) if !share.trim().is_empty() => Self::VerifiedKeep,
            Ok(_) => Self::AbsentReinitAtInit,
            Err(_) => Self::UnverifiedKeep,
        }
    }

    pub(crate) fn token(self) -> &'static str {
        match self {
            Self::VerifiedKeep => "Verified:KEEP",
            Self::UnverifiedKeep => "Unverified:KEEP",
            Self::AbsentReinitAtInit => "Absent:REINIT-AT-INIT",
        }
    }
}

/// The two announced sets of a Windows SOFT reset (order 1437-3iux). Pure, so
/// the split is tested directly: the store, every Credential Manager target,
/// the distro and the downloads are on the PRESERVED side under every
/// disposition, because a SOFT reset deletes no store.
pub(crate) fn soft_reset_plan(disposition: SoftResetDisposition) -> (Vec<String>, Vec<String>) {
    use crate::installation_uuid::{TARGET_NAME, VAULT_ROOT_TOKEN_TARGET, VAULT_SHARE_TARGET};
    let destroyed = vec![
        "inside the distro: every podman container, image, volume, secret and network (podman system reset --force)".to_string(),
        "inside the distro: the build markers init-build-state.json and cache_version".to_string(),
    ];
    let store_next = match disposition {
        SoftResetDisposition::VerifiedKeep => "your sign-ins survive the reset",
        SoftResetDisposition::UnverifiedKeep => {
            "kept; Credential Manager could not be asked, so it unseals at the next init if the share is there"
        }
        SoftResetDisposition::AbsentReinitAtInit => {
            "kept by this reset, but no share is in Credential Manager, so the next init re-initialises it"
        }
    };
    let preserved = vec![
        format!(
            "the {DISTRO} distro and its disk (no wsl --unregister)",
            DISTRO = crate::wsl_lifecycle::DISTRO_NAME
        ),
        format!(
            "the Vault store inside the distro \u{2014} {}, {store_next}",
            disposition.token()
        ),
        format!(
            "Credential Manager {VAULT_SHARE_TARGET} and {VAULT_ROOT_TOKEN_TARGET} \u{2014} never cleared by a SOFT reset"
        ),
        format!("Credential Manager {TARGET_NAME} \u{2014} the installation anchor"),
        "the download cache".to_string(),
    ];
    (destroyed, preserved)
}

/// The pre-flight both reset bodies share (1286-4437): refuse before
/// destroying anything when this executable, the reprovisioner, is gone.
fn reprovision_path_present() -> bool {
    match std::env::current_exe() {
        Ok(exe) if exe.is_file() => true,
        Ok(exe) => {
            eprintln!(
                "{} {}",
                tillandsias_core::reset_state::RESET_NO_REPROVISION_PATH,
                exe.display()
            );
            false
        }
        Err(err) => {
            eprintln!(
                "{} could not resolve this executable: {err}",
                tillandsias_core::reset_state::RESET_NO_REPROVISION_PATH
            );
            false
        }
    }
}

/// `--reset-state` is the SOFT reset on Windows (order 1437-3iux S1;
/// host-state-lifecycle "Windows SOFT reset keeps the distro, the store and
/// the downloads"; operator ruling 2026-09-27). The distro is KEPT; inside it,
/// only derived state is wiped (`WslLifecycle::soft_wipe_guest`); the Vault
/// store, every Credential Manager target and the download cache are kept;
/// then the same recipe path re-provisions, which reconciles the guest binary
/// to this tray's version, restarts the daemon and delivers the share before
/// the vault bootstraps. No prompt, ever: SOFT is pre-authorised (1443-bs9z).
///
/// @trace spec:host-state-lifecycle, order:1437-3iux
pub fn reset_state_once() -> i32 {
    use crate::provision_console::{PhaseConsole, process_tier, render_line};

    init_tracing();
    let tier = process_tier();
    let runtime = match tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
    {
        Ok(rt) => rt,
        Err(err) => {
            eprintln!("[reset-state] failed to build tokio runtime: {err}");
            return 1;
        }
    };
    if !reprovision_path_present() {
        return 1;
    }

    let wipe = tillandsias_core::reset_state::destructive_reset_allowed();
    if wipe {
        let disposition = SoftResetDisposition::from_share_read(
            &crate::installation_uuid::read_credential_string(
                crate::installation_uuid::VAULT_SHARE_TARGET,
            ),
        );
        eprintln!("[tillandsias] reset: SOFT");
        let (destroyed, preserved) = soft_reset_plan(disposition);
        let destroyed: Vec<&str> = destroyed.iter().map(String::as_str).collect();
        let preserved: Vec<&str> = preserved.iter().map(String::as_str).collect();
        tillandsias_core::reset_state::announce_reset_plan(&destroyed, &preserved);
        eprintln!("[tillandsias] reset disposition={}", disposition.token());
    } else {
        eprintln!("{}", tillandsias_core::reset_state::RESET_SKIPPED_LINE);
    }

    let code = runtime.block_on(async {
        let lifecycle = WslLifecycle::new();
        if wipe {
            if let Err(err) = lifecycle.soft_wipe_guest().await {
                eprintln!(
                    "{}",
                    render_line(tier, "reset-state", &format!("RESULT: FAILED \u{2014} soft wipe: {err}"))
                );
                tracing::error!(%err, "reset-state soft wipe failed");
                return 1;
            }
            reset_crashloop_state();
            println!(
                "{}",
                render_line(
                    tier,
                    "reset-state",
                    "derived state wiped (SOFT) \u{2014} store and sign-ins kept; reprovisioning\u{2026}"
                )
            );
        }
        let console = std::sync::Arc::new(PhaseConsole::for_process("reset-state"));
        match lifecycle.provision_via_recipe(console.clone()).await {
            Ok(()) => {
                console.finish_ok();
                println!(
                    "{}",
                    console.line("RESULT: VM Ready \u{2014} control wire up \u{2713}")
                );
                tracing::info!("reset-state (SOFT): VM Ready");
                0
            }
            Err(err) => {
                console.finish_err(&err);
                eprintln!(
                    "{}",
                    console.line(&format!("RESULT: FAILED \u{2014} provision: {err}"))
                );
                tracing::error!(%err, "reset-state (SOFT) provision failed");
                1
            }
        }
    });
    // 795-tb4a: a connect still parked must not hold the process past its result.
    runtime.shutdown_background();
    code
}

/// `--reset-guest` CLI verb (windows-260717-4): intentional EPHEMERAL RESET —
/// wipe the guest (bounded stop + `wsl --unregister`, deleting the VHDX and
/// the in-VM vault) and reprovision from scratch through the exact same
/// recipe path `--provision-once` exercises, then exit. Exit codes mirror
/// `--provision-once`: 0 = VM reached Ready over the control wire, 1 = failed.
/// Destructive by design: everything lives in the cloud; the only cost is one
/// re-authentication.
///
/// @trace plan/issues/guest-crashloop-detection-and-ephemeral-reset-2026-07-17.md
/// ORDER 1286-4437. `--reset-state` is the CANONICAL name for this across all
/// three platforms: wipe every piece of local Tillandsias state, then
/// reprovision through the platform initialisation and exit with its status.
/// `--reset-guest` remains as an alias below, because operators and scripts
/// already use that name and redefining a name people rely on is how a
/// contract breaks quietly.
///
/// THE WINDOWS BODY ALREADY WAS THE FULL SEMANTICS, and that is a real
/// platform difference rather than an oversight. On Linux `--reset-guest`
/// preserves images and never touches the host keychain, which is why that
/// platform needs a superset. Here the wipe has cleared the host vault
/// credentials since 803-49re, because leaving them permanently broke GitHub
/// login against a fresh guest. So this gains a NAME, a GUARD, an
/// ANNOUNCEMENT and a CACHE PURGE -- it does not gain new destruction.
///
/// THE ENV GUARD IS NEW AND WAS MISSING ENTIRELY. Measured 2026-09-20:
/// TILLANDSIAS_DESTRUCTIVE_RESET_OK appeared ZERO times in this crate, so on
/// Windows the reset destroyed unconditionally -- on the one platform whose
/// smoke runbook already tells an operator that variable is the supported
/// opt-out. When it says no we still provision, because an installer that
/// declines to destroy must still leave a working install.
///
/// ORDER 1437-3iux S1: THIS IS NOW THE HARD BODY, reached only by
/// `--reset-guest`. `--reset-state` became SOFT (`reset_state_once` above),
/// per the operator's SOFT/HARD ruling of 2026-09-27 (host-state-lifecycle).
/// The per-run approval and the `reset: HARD` announcement are S2.
///
/// @trace plan/issues/guest-crashloop-detection-and-ephemeral-reset-2026-07-17.md
/// @trace spec:host-state-lifecycle, order:1559-9uvb
pub fn reset_guest_once(approve_arg: bool) -> i32 {
    use crate::provision_console::{PhaseConsole, process_tier, render_line};

    init_tracing();
    // ORDER 1420-ev7i: see provision_once. The console itself is created only
    // when provisioning starts, after the wipe's own lines.
    let tier = process_tier();
    let runtime = match tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
    {
        Ok(rt) => rt,
        Err(err) => {
            eprintln!("[reset-state] failed to build tokio runtime: {err}");
            return 1;
        }
    };

    // ORDER 1286-4437 -- THE CONTRACT IS IMPORTED, NOT RE-TYPED. The guard, the
    // skipped-line wording and the announcement's shape all come from
    // tillandsias_core::reset_state so the three platforms cannot drift. They
    // already had: macneo measured this file's own line against core's constant
    // on the day core landed -- the pinned middle phrase matched, so every grep
    // and core's own pinning test read clean, while the prefix and the TAIL
    // differed, and the tails differed in MEANING. That is precisely the
    // divergence the constant exists to prevent, so the local strings are gone
    // rather than corrected.
    //
    // THE PRE-FLIGHT GUARD IS PART OF THAT CONTRACT and is not vacuous here
    // either. On Windows the reprovision is IN-PROCESS -- this binary is the
    // reprovisioner -- so the path to check is our own image: an install
    // interrupted between the swap and the reset can leave the process running
    // from a file that no longer exists. macneo measured the macOS shape of it
    // (the .app gone while 1.2 GiB of VM state survived). A repair tool that
    // assumes the thing it repairs with is present is not a repair tool.
    if !reprovision_path_present() {
        return 1;
    }

    let wipe = tillandsias_core::reset_state::destructive_reset_allowed();

    if wipe {
        // ORDER 1437-3iux S2 / 1559-9uvb (host-state-lifecycle; operator
        // rulings 1443-bs9z and 2026-10-08). All three gates run BEFORE
        // anything is destroyed, and each refusal exits 1 having touched
        // nothing. NOTHING ASKS: operator, 2026-10-08, "No prompts like those
        // ... A power user wanting to do a hard reset should be capable of
        // figuring out where to place a flag and which flag".
        use tillandsias_core::reset_state as rs;
        // 1. Per-run, NON-INTERACTIVE approval: the argument or the variable
        //    on THIS invocation. Never a prompt, a file or a prior run.
        let approval = rs::hard_reset_approval(
            approve_arg,
            std::env::var(rs::HARD_APPROVAL_ENV).ok().as_deref(),
        );
        let Some(approval) = approval else {
            eprintln!("{}", rs::HARD_REFUSED_NO_APPROVAL);
            return 1;
        };
        // 2. HARD destroys the store, so the share for it must be clearable
        //    afterwards; a share for a dead store delivered into the new guest
        //    is the 803-49re incident. With Credential Manager unreachable that
        //    cannot be promised. The refusal is the spec's OPEN QUESTION, kept
        //    behind one named constant so the operator can flip it in one place.
        if crate::installation_uuid::read_credential_string(
            crate::installation_uuid::VAULT_SHARE_TARGET,
        )
        .is_err()
        {
            eprintln!("{}", rs::HARD_REFUSED_KEYRING_UNREACHABLE);
            return 1;
        }
        // 3. Say what goes, naming the store loss, before it goes.
        eprintln!("[tillandsias] reset: HARD (approved by {approval:?})");
        rs::announce_reset_plan(
            &[
                "the WSL2 distro and its disk (wsl --unregister)",
                "the Vault store inside the distro, and every sign-in it holds",
                crate::installation_uuid::VAULT_SHARE_TARGET,
                crate::installation_uuid::VAULT_ROOT_TOKEN_TARGET,
            ],
            &[
                crate::installation_uuid::TARGET_NAME,
                "the download cache (the rebuilt guest reuses it)",
            ],
        );
    } else {
        eprintln!("{}", tillandsias_core::reset_state::RESET_SKIPPED_LINE);
    }

    let code = runtime.block_on(async {
        let lifecycle = WslLifecycle::new();
        if wipe {
            if let Err(err) = lifecycle.wipe_guest().await {
                eprintln!(
                    "{}",
                    render_line(tier, "reset-state", &format!("RESULT: FAILED \u{2014} wipe: {err}"))
                );
                tracing::error!(%err, "reset-state wipe failed");
                return 1;
            }
            reset_crashloop_state();
            // The wipe just invalidated the host's copy of THIS guest's vault
            // identity. Clearing it is what makes the reset actually reset:
            // left in place, the tray delivers the stale share into the fresh
            // guest unconditionally and GitHub login is permanently broken
            // (803-49re). Non-fatal -- a reprovisioned guest is still better
            // than an aborted reset, and the operator can clear it by hand.
            match crate::installation_uuid::clear_guest_vault_credentials() {
                Ok(cleared) if cleared.is_empty() => {
                    println!("[reset-state] no host-side vault credentials to clear");
                }
                Ok(cleared) => {
                    println!(
                        "[reset-state] cleared host-side vault credentials: {} ({} preserved)",
                        cleared.join(", "),
                        crate::installation_uuid::TARGET_NAME
                    );
                    tracing::info!(?cleared, "reset-state cleared host vault credentials");
                }
                Err(err) => {
                    eprintln!(
                        "[reset-state] WARNING: could not clear host-side vault credentials: {err}"
                    );
                    eprintln!(
                        "[reset-state] GitHub login may fail against the fresh guest. Clear {} and {} by hand (keep {}) and relaunch the tray.",
                        crate::installation_uuid::VAULT_SHARE_TARGET,
                        crate::installation_uuid::VAULT_ROOT_TOKEN_TARGET,
                        crate::installation_uuid::TARGET_NAME
                    );
                    tracing::warn!(%err, "reset-state could not clear host vault credentials");
                }
            }
            // The download cache (%LOCALAPPDATA%\tillandsias\cache) is KEPT:
            // host-state-lifecycle preserves host downloads under HARD too,
            // because the rebuilt guest reuses them (1437-3iux S2). This body
            // used to remove it.
            println!(
                "{}",
                render_line(
                    tier,
                    "reset-state",
                    "state wiped \u{2014} reprovisioning from scratch\u{2026}"
                )
            );
        }
        let console = std::sync::Arc::new(PhaseConsole::for_process("reset-state"));
        match lifecycle.provision_via_recipe(console.clone()).await {
            Ok(()) => {
                console.finish_ok();
                println!(
                    "{}",
                    console.line("RESULT: VM Ready \u{2014} control wire up \u{2713}")
                );
                tracing::info!("reset-state: VM Ready");
                0
            }
            Err(err) => {
                console.finish_err(&err);
                eprintln!(
                    "{}",
                    console.line(&format!("RESULT: FAILED \u{2014} provision: {err}"))
                );
                tracing::error!(%err, "reset-state provision failed");
                1
            }
        }
    });
    // 795-tb4a: a connect still parked must not hold the process past its result.
    runtime.shutdown_background();
    code
}

/// Structured `--status-once` report. Mirrors the JSON shape of the `wire`
/// sub-object inside `--diagnose --json` (same field names + types), plus an
/// `exit_code` so a JSON consumer doesn't have to mirror the wire-state →
/// exit-code derivation. Pinned by `status_once_json_keys_pinned`.
#[derive(serde::Serialize)]
struct StatusReport {
    /// `true` once handshake succeeds. Mirrors `WireReport.reachable`.
    reachable: bool,
    /// Negotiated wire_version (`u16`) if handshake succeeded. Matches the
    /// `WIRE_VERSION` const type in `tillandsias-control-wire`.
    wire_version: Option<u16>,
    /// Debug-formatted `VmPhase` if `VmStatusReply` arrived.
    phase: Option<String>,
    /// In-VM headless reports `true` once podman responds to a no-op exec.
    podman_ready: Option<bool>,
    /// Free-form headless event string (None if not surfaced).
    last_event: Option<String>,
    /// Set on any failure path (open / handshake / request / unexpected reply).
    error: Option<String>,
    /// Final exit code so JSON consumers don't need to re-derive
    /// 0/2/1 from phase/reachable. See `--status-once` exit-code contract
    /// (`status-once-exit-codes` pin).
    exit_code: i32,
}

/// Compute the `--status-once` exit code from a freshly-collected status report.
/// 0 = Ready, 2 = reachable but not Ready, 1 = control wire unreachable / hard
/// error. Pure so a unit test can pin the matrix.
fn status_exit_code(report: &StatusReport) -> i32 {
    if !report.reachable {
        return 1;
    }
    match report.phase.as_deref() {
        Some("Ready") => 0,
        Some(_) => 2,
        None => 1,
    }
}

/// Headless diagnostic entry point (`tillandsias-tray --status-once`): connect to
/// an already-provisioned VM's HvSocket control wire, request `VmStatus`, and
/// print the phase / podman_ready / last_event. Exit code: 0 = Ready, 2 =
/// reachable but not Ready, 1 = control wire unreachable. Pairs with
/// `--provision-once` for scriptable installed-tray health checks (the GUI tray
/// has no console). Reuses the same handshake + `VmStatusRequest` path the
/// provisioning Connecting loop uses.
///
/// `format` mirrors the `--diagnose` format selector: `Human` prints the
/// pre-existing `[status] …` lines for human eyeballs, `Json` emits a single
/// `StatusReport` JSON object on stdout for support-tooling consumers.
pub fn status_once(format: DiagnoseFormat) -> i32 {
    init_tracing();
    let report = collect_status_report();
    match format {
        DiagnoseFormat::Human => print_status_human(&report),
        DiagnoseFormat::Json => print_status_json(&report),
    }
    report.exit_code
}

/// Build a `StatusReport` by opening the control wire, performing the
/// handshake, and issuing a `VmStatusRequest`. Captures every failure mode
/// as an `error` string so the structured output is the same shape on the
/// success and failure paths.
fn collect_status_report() -> StatusReport {
    let port = tillandsias_control_wire::transport::CONTROL_WIRE_VSOCK_PORT;
    let runtime = match tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
    {
        Ok(rt) => rt,
        Err(err) => {
            return StatusReport {
                reachable: false,
                wire_version: None,
                phase: None,
                podman_ready: None,
                last_event: None,
                error: Some(format!("tokio runtime build failed: {err}")),
                exit_code: 1,
            };
        }
    };
    let mut report = runtime.block_on(async {
        use tillandsias_control_wire::transport::Transport;
        use tillandsias_control_wire::{ControlEnvelope, ControlMessage, WIRE_VERSION};
        use tillandsias_host_shell::vsock_client::Client;

        let stream = match crate::hvsocket::open_and_wrap_hvsocket_stream(port).await {
            Ok(stream) => stream,
            Err(err) => {
                return StatusReport {
                    reachable: false,
                    wire_version: None,
                    phase: None,
                    podman_ready: None,
                    last_event: None,
                    error: Some(format!(
                        "control wire unreachable on vsock {port}: {err} (is the VM \
                         provisioned + running? try --provision-once)"
                    )),
                    exit_code: 0,
                };
            }
        };
        let mut client = Client::from_stream(stream, Transport::Vsock { cid: 0, port });
        let (wire_version, _) = match client.handshake().await {
            Ok(v) => v,
            Err(err) => {
                return StatusReport {
                    reachable: false,
                    wire_version: None,
                    phase: None,
                    podman_ready: None,
                    last_event: None,
                    error: Some(format!("handshake failed: {err}")),
                    exit_code: 0,
                };
            }
        };
        if let Err(err) =
            crate::installation_uuid::deliver_credentials_and_check_handover(&mut client).await
        {
            tracing::warn!(%err, "credentials delivery failed during status_once");
        }
        let seq = client.allocate_seq();
        let envelope = ControlEnvelope {
            wire_version: WIRE_VERSION,
            seq,
            body: ControlMessage::VmStatusRequest { seq },
        };
        let reply = match client.request(&envelope).await {
            Ok(reply) => reply,
            Err(err) => {
                return StatusReport {
                    reachable: true,
                    wire_version: Some(wire_version),
                    phase: None,
                    podman_ready: None,
                    last_event: None,
                    error: Some(format!("VmStatusRequest failed: {err}")),
                    exit_code: 0,
                };
            }
        };
        match reply.body {
            ControlMessage::VmStatusReply {
                phase,
                podman_ready,
                last_event,
                ..
            } => StatusReport {
                reachable: true,
                wire_version: Some(wire_version),
                phase: Some(format!("{phase:?}")),
                podman_ready: Some(podman_ready),
                last_event,
                error: None,
                exit_code: 0,
            },
            other => StatusReport {
                reachable: true,
                wire_version: Some(wire_version),
                phase: None,
                podman_ready: None,
                last_event: None,
                error: Some(format!("unexpected reply to VmStatusRequest: {other:?}")),
                exit_code: 0,
            },
        }
    });
    report.exit_code = status_exit_code(&report);
    report
}

fn print_status_human(r: &StatusReport) {
    if let Some(v) = r.wire_version {
        println!("[status] control wire up (wire_version {v})");
    }
    if let Some(err) = &r.error {
        eprintln!("[status] {err}");
    } else {
        if let Some(phase) = &r.phase {
            println!("[status] phase:        {phase}");
        }
        if let Some(pr) = r.podman_ready {
            println!("[status] podman_ready: {pr}");
        }
        println!(
            "[status] last_event:   {}",
            r.last_event.as_deref().unwrap_or("(none)")
        );
    }
    // Self-summarizing footer (parallels print_human's Status: row).
    // Always emits regardless of which path above ran, so the operator
    // gets a verdict line on both healthy and error paths.
    println!();
    println!("{}", status_summary_line(r));
}

/// Pure summary line for [`print_status_human`]. Mirrors [`summary_line`]
/// in shape but for the `--status-once` exit-code matrix (0 = Ready,
/// 2 = reachable-not-Ready, 1 = unreachable). Pinned by
/// `status_summary_line_classifies_exit_code` so a future refactor that
/// flips the verdict-to-code mapping out of sync with [`status_exit_code`]
/// is caught pre-build.
fn status_summary_line(r: &StatusReport) -> String {
    match status_exit_code(r) {
        0 => "Status: READY (exit 0)".to_string(),
        2 => "Status: REACHABLE-NOT-READY (exit 2) -- wire is up but VM phase isn't Ready"
            .to_string(),
        1 => "Status: UNREACHABLE (exit 1) -- control wire not connectable; is the VM running?"
            .to_string(),
        other => format!("Status: UNKNOWN (exit {other})"),
    }
}

fn print_status_json(r: &StatusReport) {
    match serde_json::to_string_pretty(r) {
        Ok(json) => println!("{json}"),
        Err(err) => eprintln!("[status] failed to serialize JSON: {err}"),
    }
}

/// Pinned chip text for control-wire degradation. Naming + byte sequence MUST
/// match macOS's identical const (slice 23, `cbeedb4a`) so a future refactor
/// on either side can't silently break the cross-tray UX-parity invariant —
/// operators see the same text for the same failure class. Pinned by
/// `wire_unreachable_chip_text_pinned`.
pub const WIRE_UNREACHABLE_CHIP_TEXT: &str = "\u{1F7E0} Reconnecting to your workspace\u{2026}";

/// Edge-trigger flag for the wire-degraded → wire-recovered toast pair.
/// `mark_wire_unreachable` sets it on the first transition into a degraded
/// state and fires one balloon; subsequent polls while still degraded see
/// the flag already set and stay silent. When a poll finally succeeds and
/// the wire is back up, the success path clears the flag and fires a
/// "wire recovered" balloon. Result: at most one degraded-toast + one
/// recovered-toast per degradation episode, instead of one toast every 30 s
/// while the wire is down.
static WIRE_DEGRADED_NOTIFIED: std::sync::atomic::AtomicBool =
    std::sync::atomic::AtomicBool::new(false);

/// Mark the live status chip as wire-unreachable. Called from the poll loop
/// when `refresh_vm_status` can't reach the in-VM headless — without this, a
/// mid-session wire failure (headless crash, VM terminated externally, etc.)
/// would leave the chip showing the last-known "Ready" state forever. Also
/// clears `MenuState.podman_ready` so per-project actions are correctly
/// re-gated. The next successful poll restores the phase + podman chip
/// naturally + clears [`WIRE_DEGRADED_NOTIFIED`].
///
/// Edge-triggered toast: on the first transition into degraded, fires a
/// single warning balloon so the user notices the change. Subsequent polls
/// while still degraded stay silent (the chip text already shows the state).
fn mark_wire_unreachable(hwnd: HWND) {
    if let Ok(mut guard) = MENU_STATE.lock() {
        let state = guard.get_or_insert_with(MenuState::initial);
        state.podman_ready = false;
        state.login_runtime_ready = false;
    }
    update_status_text(WIRE_UNREACHABLE_CHIP_TEXT, hwnd);
    // Edge-track the first transition for mark_wire_recovered's companion check.
    // Balloon suppressed — status chip in the menu carries the same information.
    if !WIRE_DEGRADED_NOTIFIED.swap(true, std::sync::atomic::Ordering::SeqCst) {
        // First transition into degraded: make it durable. Without this the
        // wire loss was rendered on the chip only — tray.log and the Windows
        // Event Log stayed silent, so a stale-menu episode was undiagnosable
        // post-hoc (operator report 2026-07-19, fresh v0.3.260719.1 install).
        // Change-gated: one WARN per degradation episode, not one per poll.
        tracing::warn!(
            "control wire unreachable — in-VM headless not answering; \
             menu state may be stale until the wire recovers"
        );
    }
}

/// Companion to [`mark_wire_unreachable`]: called from the poll-success path
/// when a VmStatusReply arrives after a degraded interval. Resets the
/// edge-trigger flag so the next degradation can fire another edge. Status chip
/// in the menu already reflects the recovered state via update_status_text.
fn mark_wire_recovered(_hwnd: HWND) {
    if WIRE_DEGRADED_NOTIFIED.swap(false, std::sync::atomic::Ordering::SeqCst) {
        // Close the episode in the same durable channels the WARN opened it.
        tracing::info!("control wire recovered");
    }
}

/// Compose a one-line description of an `Error` reply the in-VM headless's
/// dispatcher returns when a request is unsupported / mis-routed / failed.
/// Used by `refresh_vm_status` / `refresh_cloud_projects` / `diagnose` so
/// operators see the dispatcher's "descriptive surface" (per the convergence
/// packet's Q1/Q2/Q4 matrix routing) instead of a silent fall-through.
fn describe_wire_error(code: tillandsias_control_wire::ErrorCode, message: &str) -> String {
    if message.is_empty() {
        format!("dispatcher error {code:?}")
    } else {
        format!("dispatcher error {code:?}: {message}")
    }
}

/// Condensed status-line text for a live VM phase + podman readiness. Drives the
/// shared `ids::STATUS` chip (and the tray tooltip) so the menu reflects real VM
/// health — converges with the macOS tray's status-chip-to-VM-phase wiring.
fn vm_phase_status_text(phase: tillandsias_control_wire::VmPhase, podman_ready: bool) -> String {
    use tillandsias_control_wire::VmPhase;
    match phase {
        VmPhase::Ready if podman_ready => "\u{1F7E2} Ready".to_string(),
        VmPhase::Ready => "\u{1F7E1} Ready (podman starting\u{2026})".to_string(),
        VmPhase::Provisioning => "\u{1F535} Provisioning\u{2026}".to_string(),
        VmPhase::Starting => "\u{1F535} Starting\u{2026}".to_string(),
        VmPhase::Draining => "\u{1F7E0} Draining\u{2026}".to_string(),
        VmPhase::Stopping => "\u{1F534} Stopping\u{2026}".to_string(),
        VmPhase::Failed => "\u{1F534} VM failed".to_string(),
    }
}

/// Send a single control-wire request, reusing the persistent `LIVE_CLIENT` when
/// healthy or opening a fresh connection (with handshake + credentials) when the
/// live client is absent or stale. Returns `None` if the VM is unreachable.
///
/// `make_body(seq)` produces the request body using the sequence number allocated
/// by the client — pass a closure like `|seq| ControlMessage::VmStatusRequest { seq }`.
/// The closure must be `Clone` so it can be called twice on reconnect.
///
/// @trace plan/issues/vsock-postmortem-host-guest-design-audit-2026-06-29.md (H8, Phase 2b)
async fn live_client_request(
    ctx: &str,
    make_body: impl Fn(u64) -> tillandsias_control_wire::ControlMessage + Clone,
    hwnd: HwndHandle,
) -> Option<tillandsias_control_wire::ControlEnvelope> {
    use tillandsias_control_wire::transport::{CONTROL_WIRE_VSOCK_PORT, Transport};
    use tillandsias_control_wire::{ControlEnvelope, WIRE_VERSION};
    use tillandsias_host_shell::vsock_client::Client;

    // Fast path: reuse existing live client.
    {
        let mut guard = live_client_mutex().lock().await;
        if let Some(client) = guard.as_mut() {
            let seq = client.allocate_seq();
            let body = make_body(seq);
            let env = ControlEnvelope {
                wire_version: WIRE_VERSION,
                seq,
                body,
            };
            match client.request(&env).await {
                Ok(reply) => return Some(reply),
                Err(err) => {
                    tracing::debug!(%err, ctx, "live client failed; will reconnect");
                    *guard = None;
                    // Do NOT call mark_wire_unreachable here — the slow-path
                    // reconnect below might succeed (no balloon needed).
                }
            }
        }
    } // lock released before reconnect — avoids holding it during spawn_blocking

    // Slow path: open a new HvSocket connection.
    let stream = match crate::hvsocket::open_and_wrap_hvsocket_stream(CONTROL_WIRE_VSOCK_PORT).await
    {
        Ok(s) => s,
        Err(err) => {
            tracing::debug!(%err, ctx, "control wire unreachable");
            hwnd.wire_unreachable();
            return None;
        }
    };
    let mut client = Client::from_stream(
        stream,
        Transport::Vsock {
            cid: 0,
            port: CONTROL_WIRE_VSOCK_PORT,
        },
    );
    match client.handshake().await {
        Ok((_, Some(guest_version))) => {
            // Compare WORKSPACE versions, normalized to the first three
            // components (maj.min.yymmdd): CARGO_PKG_VERSION is the static
            // crate version (0.1.0) and the guest may omit the build
            // component — the original comparison WARN'd a false skew on
            // EVERY handshake (and relayed the noise to the Event Log).
            let normalize = |v: &str| v.split('.').take(3).collect::<Vec<_>>().join(".");
            if normalize(&guest_version) != normalize(env!("WORKSPACE_VERSION")) {
                tracing::warn!(
                    ctx,
                    "build version skew: tray={} guest={}",
                    env!("WORKSPACE_VERSION"),
                    guest_version
                );
            }
        }
        Ok(_) => {}
        Err(err) => {
            tracing::debug!(%err, ctx, "handshake failed");
            hwnd.wire_unreachable();
            return None;
        }
    }
    if let Err(err) =
        crate::installation_uuid::deliver_credentials_and_check_handover(&mut client).await
    {
        tracing::warn!(%err, ctx, "credentials delivery/handover failed");
    }
    let seq = client.allocate_seq();
    let env = ControlEnvelope {
        wire_version: WIRE_VERSION,
        seq,
        body: make_body(seq),
    };
    let reply = match client.request(&env).await {
        Ok(r) => r,
        Err(err) => {
            tracing::debug!(%err, ctx, "request failed on new connection");
            hwnd.wire_unreachable();
            return None;
        }
    };
    // Store the working client — subsequent polls reuse it without reconnecting.
    *live_client_mutex().lock().await = Some(client);
    hwnd.wire_recovered();
    Some(reply)
}

/// Guest crash-loop DETECTION state file. The long-lived tray process updates
/// it on every VM-status observation so a SEPARATE `--diagnose` process (which
/// holds no live wire handle) can read the current verdict. Lives beside the
/// WSL install root so it is per-installation and survives a tray restart.
///
/// @trace plan/issues/guest-crashloop-detection-and-ephemeral-reset-2026-07-17.md
/// The `Guest health:` block for `--diagnose`.
///
/// ORDER 1032-utne. This printed `Guest health: <verdict>` and nothing else.
/// The verdict is a PURE DISK READ of crashloop.state — no live probe is made
/// and the file can be arbitrarily old — so a bare verdict reads as a statement
/// about the guest RIGHT NOW when it is a statement about whenever that file
/// was last written.
///
/// MEASURED on yolanda against the shipped v56.9.2.1 binary with a
/// crashloop.state aged five days: `Guest health: healthy`. No source, no age,
/// no hint that nothing had been contacted. macneo found the same defect on
/// macOS under 980-ja2m, where `healthy` printed with no VM running for 70s,
/// five days after the file was written.
///
/// The LABEL is kept because two parity surface tests pin the literal
/// (macos-tray and windows-tray main.rs:402); what changes is the sentence
/// after it. `crash-loop:<subsystem>` is preserved VERBATIM inside the framing
/// so `verdict_matches_grammar` still describes the verdict token.
///
/// An absent or unreadable file yields age UNKNOWN and never a fresh-looking
/// verdict: `load` returns a DEFAULT detector on any read error, so without
/// this the absence of state prints `starting` as confidently as an
/// observation would.
///
/// @trace order:1032-utne, order:980-ja2m
fn guest_health_lines(state_path: &std::path::Path, now_unix: u64) -> String {
    let mut det = tillandsias_control_wire::crashloop::CrashLoopDetector::load(state_path);
    let verdict = det.verdict(now_unix).verdict();
    let written = std::fs::metadata(state_path)
        .and_then(|m| m.modified())
        .ok()
        .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
        .map(|d| d.as_secs());
    let provenance = match written {
        Some(w) => format!(
            "(crashloop.state, written {}, {} ago)",
            format_unix_utc(w),
            format_age(now_unix.saturating_sub(w))
        ),
        None => "(crashloop.state, age UNKNOWN - file absent or unreadable)".to_string(),
    };
    format!(
        "Guest health: RECORDED, not observed - last recorded verdict \"{verdict}\" {provenance}\nNo live probe was made; this report cannot contact the guest."
    )
}

fn crashloop_state_path() -> std::path::PathBuf {
    WslLifecycle::install_root().join("crashloop.state")
}

// ---------------------------------------------------------------------------
// ORDER 783-eeii: the host tray's lifecycle record. The decisions (parse,
// render, verdict) are portable and tested in tray_lifecycle.rs; this is the
// IO and the call sites.
// ---------------------------------------------------------------------------

/// The record THIS process owns. Only the GUI tray begins one, so `--diagnose`,
/// `--forge` and every other CLI mode read the file and never write it.
static TRAY_LIFECYCLE: Mutex<Option<crate::tray_lifecycle::Record>> = Mutex::new(None);

/// A failing write is warned about ONCE: the heartbeat runs every minute and
/// the Event Log relays every WARN.
static TRAY_LIFECYCLE_WRITE_WARNED: std::sync::atomic::AtomicBool =
    std::sync::atomic::AtomicBool::new(false);

fn write_tray_lifecycle(rec: &crate::tray_lifecycle::Record) {
    let path = WslLifecycle::tray_lifecycle_record_path();
    // Write-then-rename, so a reader (or the next start) never sees half a
    // record; std's rename replaces the target on Windows.
    let result = (|| -> std::io::Result<()> {
        if let Some(dir) = path.parent() {
            std::fs::create_dir_all(dir)?;
        }
        let tmp = path.with_extension("state.tmp");
        std::fs::write(&tmp, rec.render())?;
        std::fs::rename(&tmp, &path)
    })();
    if let Err(err) = result
        && !TRAY_LIFECYCLE_WRITE_WARNED.swap(true, std::sync::atomic::Ordering::SeqCst)
    {
        tracing::warn!(path = %path.display(), %err, "tray lifecycle record could not be written");
    }
}

fn read_tray_lifecycle() -> Result<Option<crate::tray_lifecycle::Record>, String> {
    let path = WslLifecycle::tray_lifecycle_record_path();
    match std::fs::read_to_string(&path) {
        Ok(text) => crate::tray_lifecycle::Record::parse(&text).map(Some),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(None),
        Err(e) => Err(format!("{}: {e}", path.display())),
    }
}

/// Called once by the GUI tray, AFTER it holds the singleton — so whatever
/// the file says about the previous instance, that instance is gone. An
/// instance that never wrote an exit line is reported here, at WARN, which
/// reaches the Event Log: the successor is the only process that can observe
/// a death no exit route saw.
fn tray_lifecycle_begin() {
    match read_tray_lifecycle() {
        Ok(Some(prev)) => match crate::tray_lifecycle::previous_instance_finding(&prev) {
            Some(finding) => tracing::warn!(previous_pid = prev.pid, "{finding}"),
            None => {
                if let Some((reason, at)) = prev.exit {
                    tracing::info!(
                        previous_pid = prev.pid,
                        exit = reason.slug(),
                        at = %format_unix_utc(at),
                        "previous tray instance exited on a recorded route"
                    );
                }
            }
        },
        Ok(None) => tracing::info!("no previous tray lifecycle record"),
        Err(err) => tracing::warn!(%err, "previous tray lifecycle record unreadable"),
    }
    let rec = crate::tray_lifecycle::Record::started(
        std::process::id(),
        env!("WORKSPACE_VERSION"),
        unix_now_secs(),
    );
    write_tray_lifecycle(&rec);
    if let Ok(mut guard) = TRAY_LIFECYCLE.lock() {
        *guard = Some(rec);
    }
}

fn tray_lifecycle_heartbeat() {
    if let Ok(mut guard) = TRAY_LIFECYCLE.lock()
        && let Some(rec) = guard.as_mut()
        && rec.exit.is_none()
    {
        rec.heartbeat_unix = unix_now_secs();
        write_tray_lifecycle(rec);
    }
}

/// Record the exit route. FIRST WINS: WM_ENDSESSION followed by the loop
/// ending stays `session-end`, and Quit followed by WM_QUIT stays `quit-menu`.
/// `try_lock`, not `lock`: this runs on the panic path, where the holder may be
/// this very thread mid-heartbeat — skipping the record beats deadlocking the
/// exit. A poisoned lock still yields its data.
pub(crate) fn tray_lifecycle_exit(reason: crate::tray_lifecycle::ExitReason) {
    use crate::tray_lifecycle::ExitReason;
    let mut guard = match TRAY_LIFECYCLE.try_lock() {
        Ok(g) => g,
        Err(std::sync::TryLockError::Poisoned(p)) => p.into_inner(),
        Err(std::sync::TryLockError::WouldBlock) => return,
    };
    let Some(rec) = guard.as_mut() else { return };
    if rec.exit.is_some() {
        return;
    }
    let now = unix_now_secs();
    rec.exit = Some((reason, now));
    rec.heartbeat_unix = now;
    write_tray_lifecycle(rec);
    match reason {
        ExitReason::QuitMenu | ExitReason::MessageLoopEnded | ExitReason::SessionEnd => {
            tracing::info!(
                exit = reason.slug(),
                pid = rec.pid,
                "tray exiting: {}",
                reason.meaning()
            )
        }
        ExitReason::MessageLoopError | ExitReason::Panic | ExitReason::StartupFailure => {
            tracing::error!(
                exit = reason.slug(),
                pid = rec.pid,
                "tray exiting: {}",
                reason.meaning()
            )
        }
    }
}

/// The `Tray process:` verdict for a process that is NOT the tray. The
/// singleton decides running-or-not, whatever version holds it; the record
/// explains how the last one ended. `try_acquire` takes the lock only when it
/// is free and this process drops it at once; a tray starting in that instant
/// waits up to 5s for it (SingletonGuard::acquire), so the probe cannot refuse
/// a real start.
pub(crate) fn tray_process_verdict() -> crate::tray_lifecycle::TrayVerdict {
    use crate::tray_lifecycle::Holder;
    let holder = if std::env::var_os("TILLANDSIAS_NO_SINGLETON").is_some() {
        Holder::Unknown("TILLANDSIAS_NO_SINGLETON is set, so the singleton proves nothing".into())
    } else {
        match tillandsias_core::singleton::SingletonGuard::try_acquire("tray-windows") {
            Ok(Some(guard)) => {
                drop(guard);
                Holder::Free
            }
            Ok(None) => Holder::Held,
            Err(e) => Holder::Unknown(e),
        }
    };
    crate::tray_lifecycle::verdict(&holder, &read_tray_lifecycle(), unix_now_secs())
}

/// Process-global live crash-loop detector, seeded once from the persisted
/// state file so a loop that tripped before the tray last restarted is still in
/// view. std `Mutex` — observations are infrequent (per-phase-change, not
/// per-frame).
static CRASH_LOOP_DETECTOR: std::sync::LazyLock<
    Mutex<tillandsias_control_wire::crashloop::CrashLoopDetector>,
> = std::sync::LazyLock::new(|| {
    Mutex::new(
        tillandsias_control_wire::crashloop::CrashLoopDetector::load(&crashloop_state_path()),
    )
});

/// Edge-trigger guard so the crash-loop balloon (the single most-important tray
/// notification) fires once per trip, not on every subsequent push while the
/// loop persists. Re-armed when the verdict clears.
static CRASH_LOOP_NOTIFIED: std::sync::atomic::AtomicBool =
    std::sync::atomic::AtomicBool::new(false);

/// Bounded auto-reset policy (windows-260717-4 exit criterion 3): consulted on
/// every crash-loop-tripped observation when `TILLANDSIAS_AUTO_RESET_GUEST=1`.
/// The cap/backoff state machine lives in control-wire (cross-platform by
/// design — macOS consumes the identical policy); this static is just the
/// per-process instance. In-memory only: the policy guards against the GUEST
/// looping while the tray lives, and a tray restart granting a fresh budget is
/// acceptable (each budget is itself bounded).
static AUTO_RESET_POLICY: std::sync::LazyLock<
    Mutex<tillandsias_control_wire::crashloop::AutoResetPolicy>,
> = std::sync::LazyLock::new(|| {
    Mutex::new(tillandsias_control_wire::crashloop::AutoResetPolicy::with_defaults())
});

/// Opt-in gate for the automatic ephemeral reset. Default OFF: the manual
/// affordance (the `--reset-guest` CLI verb) is always available, and an
/// automatic destructive action must be an explicit operator choice until
/// the live e2e smoke pass validates the full loop on a real host.
fn auto_reset_enabled() -> bool {
    std::env::var("TILLANDSIAS_AUTO_RESET_GUEST").is_ok_and(|v| v == "1")
}

fn unix_now_secs() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_secs())
        .unwrap_or(0)
}

/// Feed one live VM-status observation into the crash-loop detector, persist the
/// updated state for `--diagnose`, and — on a NEW trip — surface the crash-loop
/// as the tray's single most-important notification: an Error balloon that
/// dominates the ordinary phase chip (order 250 ultra-minimal tray UX — the one
/// message that matters is "the guest is crash-looping, reset it"). The chip is
/// overwritten with the crash-loop line too so the steady-state surface agrees
/// with the toast, and the terminal verdict clears the edge trigger so a later
/// recurrence toasts again.
///
/// @trace plan/issues/guest-crashloop-detection-and-ephemeral-reset-2026-07-17.md
fn note_crashloop_observation(
    phase: tillandsias_control_wire::VmPhase,
    last_event: Option<&str>,
    hwnd: HWND,
) {
    use std::sync::atomic::Ordering::SeqCst;
    let verdict = {
        let Ok(mut det) = CRASH_LOOP_DETECTOR.lock() else {
            return;
        };
        let v = det.observe_phase(phase, last_event, unix_now_secs());
        if let Err(e) = det.save(&crashloop_state_path()) {
            tracing::debug!(error = %e, "could not persist crash-loop state");
        }
        v
    };
    if verdict.is_crash_loop() {
        // A crash-loop is THE single most-important state: overwrite the chip.
        update_status_text(&format!("\u{1F534} {}", verdict.verdict()), hwnd);
        if !CRASH_LOOP_NOTIFIED.swap(true, SeqCst) {
            // ERROR relays to tray.log + Windows Event Log so the terminal
            // state is discoverable post-hoc.
            tracing::error!(verdict = %verdict, "guest crash-loop detected");
            show_balloon(
                hwnd,
                "Tillandsias: guest crash-loop",
                &format!(
                    "The guest is crash-looping ({}) — it is not converging. \
                     Reset the guest to recover; everything lives in the cloud, \
                     you'll re-authenticate once.",
                    verdict.verdict()
                ),
                BalloonSeverity::Error,
            );
        }
    } else {
        CRASH_LOOP_NOTIFIED.store(false, SeqCst);
    }
    // Bounded AUTO-RESET (windows-260717-4, opt-in): consult the shared
    // cap/backoff policy on every observation — Healthy clears the budget,
    // a tripped verdict may grant an attempt. A granted attempt sets the
    // request flag the message loop drains into `spawn_guest_reset`, the
    // same wipe + reprovision path `--reset-guest` exercises; after the cap
    // the policy defers forever (the Error balloon above already points at
    // the manual reset).
    if auto_reset_enabled()
        && let Ok(mut policy) = AUTO_RESET_POLICY.lock()
    {
        use tillandsias_control_wire::crashloop::AutoResetDecision;
        match policy.consult(verdict, unix_now_secs()) {
            AutoResetDecision::Reset { attempt } => {
                tracing::warn!(
                    attempt,
                    verdict = %verdict,
                    "auto-reset: crash-loop tripped — requesting ephemeral guest reset"
                );
                request_guest_reset(hwnd);
            }
            AutoResetDecision::Defer => {
                tracing::warn!(
                    verdict = %verdict,
                    "auto-reset: attempt cap exhausted — deferring to the manual reset affordance"
                );
            }
            AutoResetDecision::Wait | AutoResetDecision::NotTripped => {}
        }
    }
}

/// Apply a live `VmStatus` observation — from a poll reply or an unrequested
/// `VmStatusPush` frame — to the shared `MenuState` and status chip: sets
/// `podman_ready` (which gates per-project actions like "Attach Here" in
/// `menu_state::build`) and refreshes the status line + tooltip from the live
/// phase. Shared by `refresh_vm_status` (fallback poll) and
/// `run_vm_status_push_listener` (order 154 push path) so both surfaces stay
/// byte-identical.
fn apply_vm_status(
    phase: tillandsias_control_wire::VmPhase,
    podman_ready: bool,
    last_event: Option<&str>,
    hwnd: HWND,
) {
    if let Ok(mut guard) = MENU_STATE.lock() {
        let state = guard.get_or_insert_with(MenuState::initial);
        state.podman_ready = podman_ready;
        // Gate GitHub Login behind phase=Ready + podman up. This is the
        // signal that vault+egress containers have had a chance to start
        // (the headless only flips to Ready after podman is reachable).
        state.login_runtime_ready =
            matches!(phase, tillandsias_control_wire::VmPhase::Ready) && podman_ready;
    }
    // status_text + tooltip (own MENU_STATE lock inside). Appends the
    // headless's `last_event` when present so the chip reflects in-VM
    // activity (e.g. "Ready · forge-foo created"), not just the phase.
    let base = vm_phase_status_text(phase, podman_ready);
    update_status_text(&compose_chip_text(&base, last_event), hwnd);
    // Clear the wire-degraded edge-trigger and surface a "wire
    // recovered" balloon if we had previously toasted a degradation.
    // No-op on the steady-state-Ready case (first poll after
    // provisioning succeeds — that ground-truth confirmation lives
    // in the spawn_provisioning Ok path's balloon).
    mark_wire_recovered(hwnd);
    // Feed the same observation into the crash-loop detector LAST: on a trip it
    // overwrites the chip set above with the crash-loop verdict (the single
    // most-important surface) and persists state for `--diagnose`.
    note_crashloop_observation(phase, last_event, hwnd);
    // ORDER 1335-jz8c: and finally the glyph itself. Self-gated on an
    // unchanged mapped state, so the steady-state push stream costs nothing.
    crate::tray_phase_icon::apply_phase_icon(phase, hwnd);
}

/// True while the dedicated push subscription (order 154 slices 1-3) is
/// connected and delivering frames. Gates the steady-state fallback polls:
/// while the push stream is healthy, `VmStatusRequest` is never sent (SC-07)
/// and the 10-tick login/cloud/local-projects polls are suppressed too;
/// when the stream drops, the tick loop resumes polling until the listener
/// resubscribes.
///
/// Slice 4 (SC-16): the signal is the shared watch-backed
/// [`tillandsias_host_shell::subscription_health::SubscriptionHealth`] —
/// not an `AtomicBool` the tick loop re-reads after each sleep. The tick
/// loop selects on the health transition
/// (`wait_tick_or_subscription_drop`), so a subscription drop triggers an
/// immediate full fallback round instead of surfacing up to 300s later on
/// the 10-tick slow cadence. Mirrors macOS order 155 slice 3; the wait
/// helpers live in host-shell so the two tick loops cannot drift.
static VM_STATUS_PUSH_HEALTH: std::sync::LazyLock<
    tillandsias_host_shell::subscription_health::SubscriptionHealth,
> = std::sync::LazyLock::new(tillandsias_host_shell::subscription_health::SubscriptionHealth::new);

/// SC-07 gate: the steady-state `VmStatusRequest` poll is fallback-only —
/// suppressed whenever the push subscription is delivering.
fn should_poll_vm_status(push_stream_healthy: bool) -> bool {
    !push_stream_healthy
}

/// The exact topic set the push listener subscribes to. Pinned by
/// `subscribe_topics_cover_all_push_topics`.
///
/// ORDER 997-e4v2: `legacy_subscribe_topics` is GONE, and so is the
/// version-skew fallback that used it. It existed because
/// `SubscriptionTopic::LocalProjects` was a trailing postcard variant an
/// older guest could not decode, so a full-list subscribe had to be able to
/// downgrade. The topic no longer exists on the wire, so there is nothing to
/// downgrade FROM: the two lists had already become identical, and a retry
/// against an identical list is not a fallback, it is a second attempt
/// wearing the name of one. It was kept until this commit deliberately — the
/// pin and the fallback die WITH the variant, not before it, or the wire
/// loses its guard while a consumer still exists.
///
/// ORDER 1439-p853: this is the BASE list. The listener subscribes to it plus
/// `Progress` only when the guest advertises progress.push@v1, via
/// `provision_console::push_subscribe_topics`; the list itself lives there.
fn vm_status_subscribe_topics() -> Vec<tillandsias_control_wire::SubscriptionTopic> {
    crate::provision_console::base_push_topics()
}

/// SC-07 extension (order 154 slice 2): the slow-cadence
/// `GithubLoginStatusRequest` / `CloudRefreshRequest` polls are fallback-only —
/// suppressed while the push subscription delivers `LoginStatePush` /
/// `CloudProjectsPush`. A user-action fast-poll burst still forces a request
/// round: pushes are change-gated, so after an action whose effect may already
/// be the current state (e.g. re-login as the same user) only a poll confirms
/// promptly. The headless also fans a `LoginStatePush` out to other subscribed
/// clients on every `GithubLoginStatusRequest` (order 230 piggyback), so a
/// burst refreshes every tray, not just this one.
fn should_poll_login_and_cloud(push_stream_healthy: bool, fast_poll_burst: bool) -> bool {
    fast_poll_burst || !push_stream_healthy
}

/// Apply a live GitHub login observation — from a `GithubLoginStatusReply`
/// poll or an unrequested `LoginStatePush` frame (order 154 slice 2) — to the
/// shared `MenuState.login`, so both surfaces stay byte-identical (mirrors
/// `apply_vm_status`).
fn apply_github_login(logged_in: bool, handle: Option<String>) {
    let state = github_login_state_from_reply(logged_in, handle);
    let mut transition: Option<(&'static str, &'static str)> = None;
    if let Ok(mut guard) = MENU_STATE.lock() {
        // A confirmed probe reply ALWAYS overwrites the local transitional
        // `LoggingIn` state (windows-260719-2): success flips to LoggedIn
        // (rendering the project body), an invalid/missing token falls back
        // to LoggedOut's actionable "GitHub Login" leaf — never a stale
        // in-progress or logged-in rendering.
        let menu = guard.get_or_insert_with(MenuState::initial);
        if menu.login != state {
            transition = Some((login_state_label(&menu.login), login_state_label(&state)));
        }
        apply_login_state(menu, state);
    }
    // Sign-in state gates the ENTIRE project body, and until now every
    // observation of it landed at DEBUG — so a release tray's log could not
    // answer "when did sign-in resolve?". A field log showing Ready at
    // T+0 and the first project click at T+113s could not distinguish a slow
    // probe from a probe that never ran (2026-08-09 field report). Transitions
    // only: steady-state re-observations stay at DEBUG so this cannot become
    // per-push spam. Diagnostic surface, not end-user UX (spec:tray-ux allows
    // engineering discipline on logs).
    if let Some((from, to)) = transition {
        tracing::info!(from, to, "github sign-in state resolved");
    }
    // ORDER 2505-lrep: a sign-in owes a cloud answer; make sure one is asked.
    cloud_retry_trigger();
}

/// Stable one-word label for a [`GithubLoginState`], for lifecycle logging.
/// Diagnostic surface only — these strings are never rendered in the menu,
/// so they are free of the UX-curation governance that binds menu labels.
fn login_state_label(state: &GithubLoginState) -> &'static str {
    match state {
        // Distinct from signed-out on purpose (order 626-r7kq): a field log
        // that cannot tell "never asked" from "asked, answer was no" cannot
        // measure how long the tray spent in the unresolved window.
        GithubLoginState::Unknown => "unknown",
        GithubLoginState::LoggedOut => "signed-out",
        GithubLoginState::LoggingIn => "signing-in",
        GithubLoginState::LoggedIn { .. } => "signed-in",
    }
}

/// Record a confirmed cloud-projects answer on `menu`, returning whether this
/// was the FIRST confirmed answer (the moment the submenu stops showing
/// "(loading repos…)"). Factored out of the global `MENU_STATE` so the
/// latch it sets can be exercised alongside [`apply_login_state`].
fn apply_cloud_projects_state(
    menu: &mut MenuState,
    mapped: Vec<ProjectEntry>,
    confirmed: bool,
) -> bool {
    // 731-eupn: AN UNCONFIRMED REPLY IS NOT AN ANSWER, and until this change
    // the Windows lane had no way to know the difference.
    //
    // The wire grew a discriminator, the guest sets it, and the macOS and Linux
    // handlers were updated — but this function kept latching
    // `cloud_projects_loaded = true` for every reply that arrived, because its
    // caller destructured `CloudRefreshReply { projects, .. }` and threw the
    // outcome away. A user whose gh/vault/proxy path broke mid-session got a
    // confident "(no repos)" on Windows: a confirmation nobody made, which is
    // the precise defect this packet exists to end.
    //
    // WORTH RECORDING because it is how the gap survived review: the macOS
    // applier's comment says it "mirrors the Windows wiring in
    // notify_icon::apply_cloud_projects" — asserting a parity with a lane that
    // did not have it. A comment claiming symmetry is not symmetry.
    //
    // A failure is DISCARDED: keep whatever was there and leave the flag alone.
    // Doing nothing is the truthful response to being told nothing, and it is
    // the defensive position Linux already took by stamping last_fetched only
    // on success.
    if !confirmed {
        return false;
    }
    // Before this observation the submenu was still showing
    // "(loading repos…)"; this is the moment the list becomes real.
    let first_answer = !menu.cloud_projects_loaded;
    menu.cloud_projects = mapped;
    // A confirmed answer (even an empty one) flips the cloud submenu
    // from "(loading repos…)" to real entries / "(no repos)".
    menu.cloud_projects_loaded = true;
    first_answer
}

/// Apply a confirmed GitHub login state to `menu`, resetting the cloud-projects
/// verdict when the state actually changed. Factored out of the global
/// `MENU_STATE` so the ordering rule is unit-testable.
///
/// A login TRANSITION invalidates the previous session's cloud verdict, in BOTH
/// directions.
///
/// Logout is the obvious half: the next login must re-fetch cloud projects, so
/// its submenu shows "(loading repos…)" rather than a stale "(no repos)" / repo
/// list from the previous session.
///
/// LOGIN IS THE HALF THAT WAS MISSING (731-qth3, sibling of the macOS
/// 731-m58f). A cloud reply that lands while logged out — the push listener
/// primes a `CloudRefreshRequest` before any login answer exists — latches
/// `cloud_projects_loaded` on an empty list. Resetting only on `LoggedOut` left
/// that latch in place across sign-in, so the first post-login render claimed
/// "(no repos)" to a user who has repositories: exactly the falsehood the flag
/// exists to prevent.
///
/// @trace order:731-qth3
fn apply_login_state(menu: &mut MenuState, state: GithubLoginState) {
    if menu.login != state
        && matches!(
            state,
            GithubLoginState::LoggedOut | GithubLoginState::LoggedIn { .. }
        )
    {
        menu.cloud_projects_loaded = false;
        menu.cloud_projects = Vec::new();
    }
    menu.login = state;
}

/// ORDER 2505-lrep: the cloud answer is OWED while the user is signed in and
/// no confirmed reply has latched the submenu out of "(loading repos…)".
fn cloud_answer_owed(menu: &MenuState) -> bool {
    matches!(menu.login, GithubLoginState::LoggedIn { .. }) && !menu.cloud_projects_loaded
}

/// Backoff between re-asks of an owed cloud answer. Bounded on purpose: once
/// it is spent, only the next event (login change, guest push frame) re-arms
/// it — no standing timer poll.
const CLOUD_RETRY_BACKOFF: [std::time::Duration; 5] = [
    std::time::Duration::from_secs(2),
    std::time::Duration::from_secs(5),
    std::time::Duration::from_secs(15),
    std::time::Duration::from_secs(30),
    std::time::Duration::from_secs(60),
];

/// Upper bound on one cloud refresh round trip. `gh repo list` behind a guest
/// whose services are still starting could otherwise hold the request (and
/// the shared live client) indefinitely.
const CLOUD_REFRESH_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(45);

/// ORDER 2505-lrep: WHY THE MENU STUCK ON "(loading repos…)".
///
/// With a healthy push subscription the tray asks for cloud projects exactly
/// once, right after subscribing; afterwards it waits for change-gated
/// `CloudProjectsPush` frames. After a restart / re-sign-in that one ask lands
/// while the guest's gh/vault path is still coming up: the reply is
/// unconfirmed (or a wire error, or never returns) and is dropped with a log
/// line, and a later sign-in transition resets the latch. The guest's list
/// never changes, so no push comes, and nothing re-asks until the tray
/// restarts.
///
/// This schedule is the re-ask: pure, with the clock passed in, so the rule
/// is unit-testable without a VM.
#[derive(Debug, Clone, Default)]
struct CloudRefreshRetry {
    /// Index into [`CLOUD_RETRY_BACKOFF`] for the next failure.
    attempt: usize,
    /// When the next ask is due; `None` = nothing scheduled (idle, or the
    /// budget is spent and we wait for the next event).
    next_at: Option<std::time::Instant>,
}

impl CloudRefreshRetry {
    const fn new() -> Self {
        Self {
            attempt: 0,
            next_at: None,
        }
    }

    /// An event happened (sign-in change, guest push frame, (re)subscribe).
    /// If an answer is owed and nothing is scheduled, ask now with a fresh
    /// backoff budget. An already-scheduled retry is left alone.
    fn on_trigger(&mut self, owed: bool, now: std::time::Instant) {
        if !owed {
            *self = Self::new();
        } else if self.next_at.is_none() {
            self.attempt = 0;
            self.next_at = Some(now);
        }
    }

    /// A fetch finished. Still owed: schedule the next backoff step, or
    /// nothing once the budget is spent.
    fn on_result(&mut self, owed: bool, now: std::time::Instant) {
        if !owed {
            *self = Self::new();
            return;
        }
        self.next_at = CLOUD_RETRY_BACKOFF.get(self.attempt).map(|d| now + *d);
        self.attempt = self.attempt.saturating_add(1);
    }

    fn next_deadline(&self) -> Option<std::time::Instant> {
        self.next_at
    }

    fn due(&self, now: std::time::Instant) -> bool {
        self.next_at.is_some_and(|t| now >= t)
    }
}

/// One step of the retry driver with an injected fetcher: if a re-ask is due
/// at `now`, run `fetch` (which applies its reply to `menu`) and reschedule.
/// Returns whether a fetch ran.
#[cfg_attr(not(test), allow(dead_code))]
fn cloud_retry_step(
    retry: &mut CloudRefreshRetry,
    menu: &mut MenuState,
    now: std::time::Instant,
    fetch: impl FnOnce(&mut MenuState) -> bool,
) -> bool {
    if !retry.due(now) {
        return false;
    }
    let _ = fetch(menu);
    retry.on_result(cloud_answer_owed(menu), now);
    true
}

static CLOUD_RETRY: std::sync::Mutex<CloudRefreshRetry> =
    std::sync::Mutex::new(CloudRefreshRetry::new());
static CLOUD_RETRY_WAKE: tokio::sync::Notify = tokio::sync::Notify::const_new();

fn cloud_owed_now() -> bool {
    MENU_STATE
        .lock()
        .ok()
        .and_then(|g| g.as_ref().map(cloud_answer_owed))
        .unwrap_or(false)
}

/// Event hook: re-arm the cloud re-ask if an answer is owed.
fn cloud_retry_trigger() {
    let owed = cloud_owed_now();
    if let Ok(mut r) = CLOUD_RETRY.lock() {
        r.on_trigger(owed, std::time::Instant::now());
    }
    CLOUD_RETRY_WAKE.notify_one();
}

/// Long-lived driver for [`CloudRefreshRetry`]: sleeps until the next
/// deadline or an event, and never polls when nothing is owed.
async fn run_cloud_refresh_retry(hwnd: HwndHandle) {
    loop {
        let deadline = CLOUD_RETRY.lock().ok().and_then(|r| r.next_deadline());
        match deadline {
            Some(at) if std::time::Instant::now() >= at => {
                tracing::info!("cloud-projects: answer still owed; re-asking (2505-lrep)");
                refresh_cloud_projects(hwnd).await;
                let owed = cloud_owed_now();
                if let Ok(mut r) = CLOUD_RETRY.lock() {
                    r.on_result(owed, std::time::Instant::now());
                }
            }
            Some(at) => {
                tokio::select! {
                    _ = tokio::time::sleep_until(tokio::time::Instant::from_std(at)) => {}
                    _ = CLOUD_RETRY_WAKE.notified() => {}
                }
            }
            None => CLOUD_RETRY_WAKE.notified().await,
        }
    }
}

/// Apply a live cloud-projects observation — from a `CloudRefreshReply` poll
/// or an unrequested `CloudProjectsPush` frame (order 154 slice 2; full
/// replacement list per the wire doc) — to the shared
/// `MenuState.cloud_projects`. Returns the entry count for logging.
fn apply_cloud_projects(
    projects: &[tillandsias_control_wire::CloudProjectEntry],
    confirmed: bool,
) -> usize {
    let mapped: Vec<ProjectEntry> = projects.iter().map(cloud_entry_to_menu).collect();
    let n = mapped.len();
    let mut first_answer = false;
    if !confirmed {
        // Named, not silent. The whole packet is about a state the user was
        // never told; a lane that discards a failed fetch without saying so in
        // the log reproduces that on the operator's side of the glass.
        tracing::warn!(
            "cloud-projects: fetch unconfirmed; keeping previous list (not rendering '(no repos)')"
        );
    }
    if let Ok(mut guard) = MENU_STATE.lock() {
        let state = guard.get_or_insert_with(MenuState::initial);
        first_answer = apply_cloud_projects_state(state, mapped, confirmed);
    }
    // Companion to the sign-in transition above: the pair of INFO lines is
    // what lets a field log time the startup handoff end to end. First
    // confirmed answer only — subsequent pushes stay at DEBUG.
    if first_answer {
        tracing::info!(count = n, "cloud projects resolved");
    }
    n
}

/// Dedicated push listener (order 154 slices 1+2): a persistent reader task
/// on its own control-wire connection. Connect → handshake →
/// `Subscribe{[VmStatus, LoginState, CloudProjects]}` → `SubscribeAck` → loop
/// `next_envelope`, applying each `VmStatusPush` / `LoginStatePush` /
/// `CloudProjectsPush` to the menu within milliseconds of the headless's
/// change (SC-09 handoff, <500ms end-to-end).
///
/// A separate connection (not `LIVE_CLIENT`) is deliberate: `LIVE_CLIENT`
/// interleaves request/reply pairs, and an unsolicited push frame arriving
/// between a request and its reply would be mis-consumed as the reply. The
/// headless broadcasts pushes to every subscribed client, so a second
/// connection gets the same stream without racing the request path.
///
/// Reconnects forever with the shared `BACKOFF_SCHEDULE` (250ms→4s), then
/// 30s steady-state between attempts — while down, `VM_STATUS_PUSH_HEALTH`
/// is false and the tick loop's fallback poll covers status freshness.
async fn run_vm_status_push_listener(hwnd: HwndHandle) {
    use tillandsias_control_wire::transport::{CONTROL_WIRE_VSOCK_PORT, Transport};
    use tillandsias_control_wire::{ControlEnvelope, ControlMessage, WIRE_VERSION};
    use tillandsias_host_shell::vsock_client::{BACKOFF_SCHEDULE, Client};

    let mut backoff_idx: usize = 0;
    loop {
        // Change-gated: redundant set(false) on every reconnect attempt does
        // not wake the tick loop's transition waiter.
        VM_STATUS_PUSH_HEALTH.set(false);
        // One connect+handshake+subscribe attempt for a given topic list.
        // A FRESH connection per attempt is deliberate: a guest that cannot
        // decode the topic list (postcard unknown-discriminant) may tear the
        // connection down rather than reply, so the fallback list must not
        // reuse the first stream.
        let try_subscribe = || async {
            let stream = crate::hvsocket::open_and_wrap_hvsocket_stream(CONTROL_WIRE_VSOCK_PORT)
                .await
                .map_err(|e| format!("connect: {e}"))?;
            let mut client = Client::from_stream(
                stream,
                Transport::Vsock {
                    cid: 0,
                    port: CONTROL_WIRE_VSOCK_PORT,
                },
            );
            client
                .handshake()
                .await
                .map_err(|e| format!("handshake: {e}"))?;
            // Order 1965-2fk8 (macOS 1925-tdlv): deliver on EVERY (re)connect,
            // before Subscribe. SC-07 suppresses the polls whose fresh
            // connections used to deliver, and a reconnect can mean the guest
            // restarted and lost the share. Best-effort: the subscription must
            // not be lost to a failed delivery, and the failure is loud.
            if let Err(err) =
                crate::installation_uuid::deliver_credentials_and_check_handover(&mut client).await
            {
                tracing::warn!(%err, "vault credential delivery on push connect failed");
            }
            // ORDER 1439-p853: the topics come from the guest's HelloAck, so
            // Progress is asked for only by a guest that advertised it; an
            // older guest gets exactly the pre-change Subscribe.
            let topics = crate::provision_console::push_subscribe_topics(client.server_caps());
            let seq = client.allocate_seq();
            let sub = ControlEnvelope {
                wire_version: WIRE_VERSION,
                seq,
                body: ControlMessage::Subscribe { topics },
            };
            let reply = client
                .request(&sub)
                .await
                .map_err(|e| format!("subscribe: {e}"))?;
            match reply.body {
                ControlMessage::SubscribeAck => Ok(client),
                other => Err(format!("expected SubscribeAck, got {}", other.kind())),
            }
        };

        // Version-skew fallback (order 154 slice 3): SubscriptionTopic::
        // LocalProjects is a trailing postcard variant, so a guest headless
        // that predates order 260 cannot DECODE a Subscribe naming it — and
        // would otherwise reject the whole subscription, regressing VmStatus/
        // Login/Cloud pushes to polls until the guest is refreshed. Try the
        // ORDER 997-e4v2: ONE attempt. The second one was the version-skew
        // fallback for a topic that no longer exists on the wire; retrying an
        // identical list buys nothing and hides a real connect failure behind
        // a duplicate attempt. Reconnect is handled by the backoff loop below,
        // which is where it belonged all along.
        let established = try_subscribe().await;

        let mut client = match established {
            Ok(c) => c,
            Err(err) => {
                tracing::debug!(%err, "vm status push subscription unavailable; will retry");
                let wait = BACKOFF_SCHEDULE
                    .get(backoff_idx)
                    .copied()
                    .unwrap_or(std::time::Duration::from_secs(30));
                backoff_idx = backoff_idx.saturating_add(1);
                tokio::time::sleep(wait).await;
                continue;
            }
        };

        backoff_idx = 0;
        VM_STATUS_PUSH_HEALTH.set(true);
        tracing::info!("vm status push subscription established (polls suppressed, SC-07)");

        // Initial sync (order 154 slices 2+3): pushes are change-gated, so a
        // client that (re)subscribes after the last transition would wait
        // indefinitely for the current login/cloud/local-projects state. Run
        // one poll round over LIVE_CLIENT (a separate connection — no
        // interleave risk with this push stream) right after subscribing;
        // from here on the steady-state path is push-only. VmStatus
        // deliberately gets no initial poll: SC-07 pins "no VmStatusRequest
        // after Subscribe", and the tick loop's fallback poll already
        // covered it while the subscription was down.
        refresh_github_login(hwnd).await;
        refresh_cloudflare_login(hwnd).await;
        refresh_cloud_projects(hwnd).await;
        // ORDER 2456-lrly: (re)announce the Lemonade relay on every
        // (re)subscribe; the guest's tmpfs target dies with each boot.
        announce_lemonade_relay().await;

        // ORDER 1439-p853: guest progress through the 1420-9vpk renderer. The
        // GUI tray has no console, so its sink is plain lines into tray.log;
        // per connection, so a resubscribe starts a fresh task list.
        let mut guest_progress = crate::provision_console::GuestProgress::to_tray_log();
        let mut was_ready = false;

        // ORDER 2505-lrep: the initial ask may have been unconfirmed.
        cloud_retry_trigger();

        loop {
            let frame = client.next_envelope().await;
            // ORDER 2505-lrep: every guest frame (guest ready, a push) is an
            // event that re-asks a still-owed cloud answer.
            if frame.is_ok() {
                cloud_retry_trigger();
            }
            match frame {
                Ok(env) => match env.body {
                    ControlMessage::VmStatusPush {
                        phase,
                        podman_ready,
                        last_event,
                        ..
                    } => {
                        // Order 1965-2fk8: Ready means Vault is unsealed, and a
                        // Vault the guest just initialised holds a handover the
                        // host must collect before the guest stops. Collect on
                        // the transition, once per transition.
                        let ready_now = matches!(phase, tillandsias_control_wire::VmPhase::Ready);
                        if ready_now && !was_ready {
                            collect_vault_handover_on_ready().await;
                        }
                        was_ready = ready_now;
                        hwnd.apply_vm_status(phase, podman_ready, last_event.as_deref());
                        tracing::debug!(?phase, podman_ready, "vm status pushed");
                    }
                    ControlMessage::LoginStatePush {
                        logged_in, handle, ..
                    } => {
                        apply_github_login(logged_in, handle);
                        tracing::debug!(logged_in, "github login state pushed");
                    }
                    // Split from CloudRefreshReply (731-eupn), same reasoning as
                    // the macOS lane: a PUSH is only emitted from guest state a
                    // confirmed fetch already wrote, so it is confirmed BY
                    // CONSTRUCTION. A REPLY is not.
                    ControlMessage::CloudProjectsPush { projects, .. } => {
                        let n = apply_cloud_projects(&projects, true);
                        tracing::debug!(count = n, "cloud projects pushed");
                    }
                    ControlMessage::ProgressPush { event, .. } => {
                        guest_progress.observe(&event);
                    }
                    other => {
                        tracing::debug!("push stream: ignoring frame {}", other.kind());
                    }
                },
                Err(err) => {
                    tracing::debug!(%err, "vm status push stream dropped; resubscribing");
                    break;
                }
            }
        }
    }
}

/// Order 1965-2fk8: collect a pending Vault handover over a short connection
/// of its own, so the push reader's stream is never shared with a request.
/// Best-effort and loud: the status stream must not be lost to a failed
/// collect.
async fn collect_vault_handover_on_ready() {
    use tillandsias_control_wire::transport::{CONTROL_WIRE_VSOCK_PORT, Transport};
    use tillandsias_host_shell::vsock_client::Client;

    let stream = match crate::hvsocket::open_and_wrap_hvsocket_stream(CONTROL_WIRE_VSOCK_PORT).await
    {
        Ok(s) => s,
        Err(err) => {
            tracing::warn!(%err, "vault handover on Ready: connect failed");
            return;
        }
    };
    let mut client = Client::from_stream(
        stream,
        Transport::Vsock {
            cid: 0,
            port: CONTROL_WIRE_VSOCK_PORT,
        },
    );
    if let Err(err) = client.handshake().await {
        tracing::warn!(%err, "vault handover on Ready: handshake failed");
        return;
    }
    match crate::installation_uuid::capture_vault_handover(&mut client).await {
        Ok(()) => tracing::info!("vault handover collected on Ready"),
        Err(err) => tracing::warn!(%err, "vault handover on Ready failed"),
    }
}

/// Poll the in-VM `VmStatus` once over the control wire and reflect it in the
/// shared `MenuState` via [`apply_vm_status`]. Best-effort — a transient wire
/// error leaves the last known state untouched (logged at debug). Uses
/// `live_client_request` which reuses the persistent `LIVE_CLIENT` connection
/// or reconnects transparently. Steady-state this is fallback-only (SC-07):
/// the tick loop skips it while [`VM_STATUS_PUSH_HEALTH`] holds.
async fn refresh_vm_status(hwnd: HwndHandle) {
    use tillandsias_control_wire::ControlMessage;

    let reply = match live_client_request(
        "vm status poll",
        |seq| ControlMessage::VmStatusRequest { seq },
        hwnd,
    )
    .await
    {
        Some(r) => r,
        None => return,
    };
    match reply.body {
        ControlMessage::VmStatusReply {
            phase,
            podman_ready,
            last_event,
            ..
        } => {
            hwnd.apply_vm_status(phase, podman_ready, last_event.as_deref());
            tracing::debug!(?phase, podman_ready, "vm status polled");
        }
        // Per the control-dispatch convergence packet (5c67ddb9, aeb5499a) the
        // headless's vsock dispatcher returns an `Error{Unsupported, …}` frame
        // when a request has no inner handler yet. Surface it at WARN so an
        // operator sees why a poll didn't refresh the chip.
        ControlMessage::Error { code, message, .. } => {
            tracing::warn!("vm status poll: {}", describe_wire_error(code, &message));
        }
        other => {
            tracing::debug!("vm status poll: unexpected reply variant {}", other.kind());
        }
    }
}

/// Send a `VmShutdownRequest` over the control wire as the optimistic
/// graceful-drain path before the hard `wsl --terminate` backstop.
///
/// Best-effort + bounded. When the in-VM headless's vsock-side inner handler
/// ships (currently unix-only, `a10dc0f6`) it gets `drain_timeout_ms` to stop
/// podman containers cleanly before we yank the VM. Today on vsock the
/// dispatcher routes per the matrix; no inner handler exists yet, so the
/// reply is `Error{Unsupported}`, which we log at info (it's the expected
/// current state). When linux adds the vsock arm this auto-upgrades with no
/// tray change. Convergence packet Q2.
async fn request_vm_shutdown(drain_timeout_ms: u32) {
    use tillandsias_control_wire::transport::{CONTROL_WIRE_VSOCK_PORT, Transport};
    use tillandsias_control_wire::{ControlEnvelope, ControlMessage, WIRE_VERSION};
    use tillandsias_host_shell::vsock_client::Client;

    let stream = match crate::hvsocket::open_and_wrap_hvsocket_stream(CONTROL_WIRE_VSOCK_PORT).await
    {
        Ok(stream) => stream,
        Err(err) => {
            tracing::debug!(%err, "vm shutdown request: control wire unreachable");
            return;
        }
    };
    let mut client = Client::from_stream(
        stream,
        Transport::Vsock {
            cid: 0,
            port: CONTROL_WIRE_VSOCK_PORT,
        },
    );
    if let Err(err) = client.handshake().await {
        tracing::debug!(%err, "vm shutdown request: handshake failed");
        return;
    }
    let seq = client.allocate_seq();
    let envelope = ControlEnvelope {
        wire_version: WIRE_VERSION,
        seq,
        body: ControlMessage::VmShutdownRequest {
            seq,
            drain_timeout_ms,
        },
    };
    let reply = match client.request(&envelope).await {
        Ok(reply) => reply,
        Err(err) => {
            tracing::debug!(%err, "vm shutdown request: send failed");
            return;
        }
    };
    match reply.body {
        ControlMessage::Error { code, message, .. } => {
            tracing::info!(
                "vm shutdown request: {} (wire-level drain not yet wired on vsock; falling back to wsl --terminate)",
                describe_wire_error(code, &message)
            );
        }
        other => {
            tracing::info!("vm shutdown request acknowledged: {}", other.kind());
        }
    }
}

/// Map a wire `CloudProjectEntry` ({label, owner, repo, default_branch}) onto the
/// shared menu `ProjectEntry` (the cloud-projects submenu the host renders).
/// `ProjectEntry::path` is the `owner/repo` slug (per its doc); `ready` is always
/// false for cloud projects (they have no in-VM forge container).
fn cloud_entry_to_menu(entry: &tillandsias_control_wire::CloudProjectEntry) -> ProjectEntry {
    ProjectEntry {
        name: entry.label.clone(),
        path: format!("{}/{}", entry.owner, entry.repo),
        ready: false,
        full_name: None,
    }
}

/// Poll the in-VM headless's `CloudRefreshRequest` (real `gh repo list` once
/// `e1a190d4` landed) and reflect the result in the shared
/// `MenuState.cloud_projects` so the menu's cloud-projects submenu shows the
/// logged-in user's repos. Best-effort: a transient wire error / unauthenticated
/// gh leaves the last-known list untouched (logged at debug).
async fn refresh_cloud_projects(hwnd: HwndHandle) {
    use tillandsias_control_wire::ControlMessage;

    let reply = match tokio::time::timeout(
        CLOUD_REFRESH_TIMEOUT,
        live_client_request(
            "cloud refresh",
            |seq| ControlMessage::CloudRefreshRequest { seq },
            hwnd,
        ),
    )
    .await
    {
        Ok(Some(r)) => r,
        Ok(None) => return,
        Err(_) => {
            // ORDER 2505-lrep: a dropped in-flight request leaves the live
            // client mid-frame; discard it so the next ask reconnects.
            *live_client_mutex().lock().await = None;
            tracing::warn!("cloud refresh: no reply within {CLOUD_REFRESH_TIMEOUT:?}");
            return;
        }
    };
    match reply.body {
        ControlMessage::CloudRefreshReply {
            projects, outcome, ..
        } => {
            // 731-eupn: the REPLY carries its own discriminator and may not be
            // confirmed. `outcome` was previously swallowed by `..`.
            let n = apply_cloud_projects(&projects, outcome.is_confirmed());
            tracing::debug!(count = n, "cloud projects refreshed");
        }
        // Convergence packet (5c67ddb9): dispatcher returns Error{Unsupported}
        // for variants not yet wired on this transport. Surface it so an
        // operator can see why the cloud-projects submenu didn't refresh.
        ControlMessage::Error { code, message, .. } => {
            tracing::warn!("cloud refresh: {}", describe_wire_error(code, &message));
        }
        other => {
            tracing::debug!("cloud refresh: unexpected reply variant {}", other.kind());
        }
    }
}

/// Map a `GithubLoginStatusReply` ({logged_in, handle}) onto the shared menu
/// `GithubLoginState`. A logged-in reply with no handle still renders as
/// logged-in (the GitHub item becomes the disabled "GitHub: <user>" line, with
/// an empty handle degrading to a generic label upstream); a logged-out reply
/// is `LoggedOut` regardless of any stale handle. Pure + total so the wire→menu
/// mapping is unit-testable on the Windows host without a live VM.
fn github_login_state_from_reply(logged_in: bool, handle: Option<String>) -> GithubLoginState {
    if logged_in {
        GithubLoginState::LoggedIn {
            handle: handle.unwrap_or_default(),
        }
    } else {
        GithubLoginState::LoggedOut
    }
}

/// Poll the in-VM headless for the live GitHub login state and merge it into the
/// shared `MenuState.login`. The GitHub token lives inside the VM (behind
/// Vault), so — unlike the Linux tray, which calls `is_github_logged_in`
/// in-process — the Windows tray must ask the in-VM headless over HvSocket.
/// This is the cross-platform mirror of the Linux `vault-flow/tray-gate-on-vault`
/// gating contract (plan `vault-flow/xplat-gating-parity`).
///
/// Best-effort and forward-compatible: if the in-VM headless predates the
/// `GithubLoginStatusRequest` handler it replies `Error { Unsupported }` (or
/// rejects the unknown variant), and the last-known login state is left
/// untouched. Mirrors the `refresh_cloud_projects` shape exactly.
async fn refresh_github_login(hwnd: HwndHandle) {
    use tillandsias_control_wire::ControlMessage;

    let reply = match live_client_request(
        "github login refresh",
        |seq| ControlMessage::GithubLoginStatusRequest { seq },
        hwnd,
    )
    .await
    {
        Some(r) => r,
        None => return,
    };
    match reply.body {
        ControlMessage::GithubLoginStatusReply {
            logged_in, handle, ..
        } => {
            apply_github_login(logged_in, handle);
            tracing::debug!(logged_in, "github login state refreshed (VM-side)");
        }
        // The in-VM handler may not be wired yet (Linux owns the in-VM
        // populate); surface its Error so an operator sees why the GitHub item
        // didn't reflect a live login.
        ControlMessage::Error { code, message, .. } => {
            tracing::debug!(
                "github login refresh: {}",
                describe_wire_error(code, &message)
            );
        }
        other => {
            tracing::debug!(
                "github login refresh: unexpected reply variant {}",
                other.kind()
            );
        }
    }
}

/// Order 1719-83po slice 5: write an observed Cloudflare login state into the
/// shared menu state with the rule every asking tray uses
/// (`CloudflareLoginState::settled_by`).
fn apply_cloudflare_login(observed: CloudflareLoginState) {
    if let Ok(mut guard) = MENU_STATE.lock() {
        let menu = guard.get_or_insert_with(MenuState::initial);
        let next = menu.cloudflare_login.settled_by(observed);
        if menu.cloudflare_login != next {
            tracing::info!(from = ?menu.cloudflare_login, to = ?next, "cloudflare sign-in state resolved");
            menu.cloudflare_login = next;
        }
    }
}

/// ORDER 2456-lrly: (re)arm the Lemonade relay dialer. Fetches the guest's
/// lanes and boot id over the control wire; a new boot id (VM restart) re-arms
/// the dialer and retires the old pool. Opt-in (`TILLANDSIAS_LEMONADE_RELAY=1`).
async fn announce_lemonade_relay() {
    if !crate::lemonade_relay::relay_opted_in() {
        return;
    }
    if let Err(err) = crate::lemonade_relay::hv::announce().await {
        tracing::warn!(%err, "lemonade relay: guest lanes unavailable; not dialing");
    }
    // ORDER 2557-qemb ruling (b): pre-load the embed model host-side with the
    // pinned llamacpp_args (the relay keeps denying /load). Fail closed.
    tokio::spawn(async {
        crate::lemonade_models::tray_preload_embed().await;
        // ORDER 2585-lmpl: then the role set, sequentially, never evicting.
        // Dark: TILLANDSIAS_LEMONADE_ROLE_PRELOAD off sends nothing.
        crate::role_preload::tray_preload_roles().await;
    });
}

/// Order 1719-83po slice 5: ask the in-VM headless whether a Cloudflare login
/// is stored. The token lives in the guest's Vault, so, like
/// `refresh_github_login`, this asks over HvSocket. It runs only on events:
/// the push subscription coming up, and the confirm round after the login
/// console exits (or a fallback round while pushes are down). An older guest
/// answers Error, which leaves the state Unknown (the row shown disabled),
/// never "signed out".
async fn refresh_cloudflare_login(hwnd: HwndHandle) {
    use tillandsias_control_wire::ControlMessage;

    let observed = match live_client_request(
        "cloudflare login refresh",
        |seq| ControlMessage::CloudflareLoginStatusRequest { seq },
        hwnd,
    )
    .await
    {
        Some(reply) => match reply.body {
            ControlMessage::CloudflareLoginStatusReply { logged_in, .. } => {
                CloudflareLoginState::from_reply(logged_in)
            }
            ControlMessage::Error { code, message, .. } => {
                tracing::debug!(
                    "cloudflare login refresh: {}",
                    describe_wire_error(code, &message)
                );
                CloudflareLoginState::Unknown
            }
            other => {
                tracing::debug!(
                    "cloudflare login refresh: unexpected reply variant {}",
                    other.kind()
                );
                CloudflareLoginState::Unknown
            }
        },
        None => CloudflareLoginState::Unknown,
    };
    apply_cloudflare_login(observed);
}

/// Parse the SHA-256 pin for `key` (e.g. `"x86_64.tar"`) out of the embedded
/// recipe `manifest.toml` `[output.expected_rootfs_sha]` table, returning its
/// first 12 hex chars. Tolerates both the quoted-key form the recipe-publish CI
/// emits (`"x86_64.tar" = "<sha>"`) and the bare-key form a future author might
/// drop the quotes on. Any non-hex placeholder (e.g. `"pending-ci"`) fails the
/// `>= 12 hex chars` gate and returns `None` so the caller can fall back to a
/// "(not found / parse skipped)" message. Mirrors the macOS diagnose
/// manifest-pin parser (slice 11a, `a97b219a`).
fn parse_rootfs_sha_pin(manifest_toml: &str, key: &str) -> Option<String> {
    for line in manifest_toml.lines() {
        let trimmed = line.trim().trim_start_matches('"');
        if let Some(rest) = trimmed.strip_prefix(key) {
            let rest = rest.trim_start_matches(['"', ' ', '=']);
            let rest = rest.trim_start_matches('"');
            let sha: String = rest.chars().take_while(|c| c.is_ascii_hexdigit()).collect();
            if sha.len() >= 12 {
                return Some(sha[..12].to_string());
            }
        }
    }
    None
}

/// Headless diagnostic entry point (`tillandsias-tray --diagnose`): print a
/// bundled health report — tray version, log file, `wt.exe` availability,
/// `tillandsias` distro registration, live control-wire status (phase +
/// `podman_ready` + `last_event`), and the recent log tail — for installed-tray
/// support. Exit 0 if everything reachable + Ready; 2 if degraded; 1 on a hard
/// failure (no runtime, etc.). Pairs with `--provision-once` / `--status-once`.
/// Output format for `--diagnose`.
#[derive(Clone, Copy, PartialEq, Eq)]
pub enum DiagnoseFormat {
    /// Human-readable text report (default).
    Human,
    /// Machine-readable JSON object for support tooling.
    Json,
}

/// Structured diagnostic report. The `--diagnose` mode builds one of these and
/// formats it as either human-readable text or JSON, so support tooling parsing
/// the JSON sees the exact same fields the human report shows.
#[derive(serde::Serialize)]
struct DiagnoseReport {
    version: &'static str,
    guest_version: Option<String>,
    /// Short git SHA of the commit this binary was built from. Baked at
    /// compile time by build.rs (`BUILD_COMMIT_SHA`); falls back to
    /// `"unknown"` if git wasn't available or the build was from a source
    /// tarball with no working tree. Useful for correlating a running tray
    /// to a specific commit when an operator pastes `--diagnose --json`
    /// into a bug report (the workspace `version` rolls only on release,
    /// so two binaries from the same release tag can still differ).
    build_commit: &'static str,
    /// Path the running binary was invoked from (`std::env::current_exe()`).
    /// Lets an operator confirm whether the tray that just produced this
    /// report is the installed copy under `%LOCALAPPDATA%\Programs\
    /// Tillandsias\` or a dev build run from `target\release\` — a common
    /// "why isn't my fix showing up?" triage question. Falls back to
    /// `"(unknown)"` if `current_exe` errors (rare; should not happen on
    /// supported Windows hosts).
    install_path: String,
    log_path: String,
    log_exists: bool,
    /// Size in bytes of the live `tray.log` if it exists. `None` if the
    /// log file is missing (fresh install before any tracing line writes).
    /// Pairs with `log_exists`: when `log_exists = true`, `log_size_bytes
    /// = Some(N)`. Lets operators see "is my log growing?" and "when will
    /// rotation fire?" from `--diagnose` alone (rotation threshold is
    /// TRAY_LOG_MAX_BYTES = 5 MiB; see Log file rotation in the cheatsheet).
    log_size_bytes: Option<u64>,
    /// First non-empty line of `wsl --version` stdout (e.g. on English hosts
    /// `"WSL version: 2.7.3.0"`; on French `"Version WSL : 2.7.3.0"`).
    /// Captured locale-as-is — emitting just the first line is locale-neutral
    /// (the version number is always present) and avoids a parser that has
    /// to know per-locale prefix strings. `None` if `wsl.exe` isn't on PATH
    /// (WSL feature disabled) or the command fails. Lets operators answer
    /// "is my WSL build old?" from `--diagnose --json` alone.
    wsl_version: Option<String>,
    /// First non-empty line of `cmd.exe /c ver` (e.g. `"Microsoft Windows
    /// [version 10.0.26200.8524]"`). Surfaces the Windows OS major +
    /// build number for triage — operators don't need `winver` / `systeminfo`
    /// alongside `--diagnose`. Locale-neutral (the bracketed version
    /// payload is invariant). `None` if `cmd.exe` isn't on PATH (extremely
    /// unusual) or the command fails.
    os_version: Option<String>,
    /// True when this process runs elevated (Administrator token). The
    /// hvsocket VM-ID lookup (`hcsdiag`) requires elevation or Hyper-V
    /// Administrators membership (order 312), and elevated agent shells
    /// masked that for months — e2e evidence that captures this JSON now
    /// records the elevation context it ran under, so an elevated PASS
    /// can never again be mistaken for standard-user coverage.
    elevated: bool,
    /// Classified WSL platform preflight state (order 323):
    /// `ok | absent | reboot-pending | virtualization-disabled`. First-install
    /// hosts sit in states where no VM start can succeed (WSL stub only,
    /// VirtualMachinePlatform pending its reboot, firmware VT off) — this
    /// field lets `--diagnose` evidence name that state directly instead of
    /// leaving a generic handshake-timeout to be misread as a crash. Token
    /// values come from `WslPlatformVerdict::as_diagnose_str` (unit-pinned).
    wsl_platform: &'static str,
    wt_present: bool,
    /// Pre-computed `--diagnose` exit code, derived from
    /// `distro_registered + wire.reachable + wire.phase` via
    /// [`exit_code_from`]. Mirrors `StatusReport.exit_code` for the
    /// `--status-once --json` shape: piped consumers (`tray.exe
    /// --diagnose --json | jq .exit_code`) can read the verdict without
    /// a separate process-exit-code capture step. Always matches the
    /// process exit code (cross-pinned by the
    /// `diagnose_human_includes_pinned_section_labels` test).
    exit_code: i32,
    distro: &'static str,
    distro_registered: bool,
    /// `true` if `wsl --list --running --quiet` lists the `tillandsias`
    /// distro (i.e. the WSL utility VM is currently UP, not just registered).
    /// `distro_registered` says "the distro exists on disk", `distro_running`
    /// says "the distro is actually executing". Useful for triaging
    /// "registered but idle" vs "registered + active" states. WSL2 idles
    /// the utility VM down when no host-side session holds it open, so this
    /// flag flips frequently — capturing it directly avoids the operator
    /// having to run `wsl --list --running` separately.
    distro_running: bool,
    /// ORDER 1004-5f7p. Which of the two `distro_running: false` states this
    /// is. Before this field they were indistinguishable: a guest that never
    /// came up and a guest that came up and was correctly idled out by WSL2
    /// are both `distro_running: false` with exit 2, differing only in a log
    /// tail, so the smoke runbook's mandatory final health check read DEGRADED
    /// for a release that had provisioned perfectly.
    ///
    /// `never-observed-ready` is also what an ABSENT or unreadable record
    /// yields, and what a record belonging to a DIFFERENT installation yields.
    /// "I could not tell" must not read as "it was fine" — that inversion is
    /// what let a stat() mean provisioning-finished in 1082-9rub, and the
    /// failing direction is the right one to be wrong in: it costs a
    /// re-verification, where the other direction tells an operator that a
    /// guest which never came up merely went idle.
    ready_history: &'static str,
    release_tag: &'static str,
    manifest_pin_x86_64_oci_tar_xz: Option<String>,
    wire: WireReport,
    /// What the last `reconcile_adopted_guest` DID to the adopted guest
    /// (order 620-duta), read from
    /// `%LOCALAPPDATA%\tillandsias\state\guest-wiring.json`.
    ///
    /// `guest_version` above answers "what version is in the VM"; it does NOT
    /// answer "did this tray put it there". Reconcile returns early on a
    /// version match, so a tray carrying new code at an unchanged VERSION
    /// injects nothing and leaves a guest that looks correct in every other
    /// field here. `outcome: skipped-version-match` is that case named out
    /// loud; `reinjected` means this tray's binary and units are what the
    /// guest is running.
    ///
    /// `None` when no reconcile has been recorded yet (fresh install, or a
    /// tray predating this field). Deliberately not conflated with a version
    /// match — "not recorded" and "matched, so skipped" are different facts,
    /// and collapsing them would rebuild the ambiguity this field removes.
    guest_wiring: Option<crate::wsl_lifecycle::GuestWiringRecord>,
    recent_log_tail: Vec<String>,
}

#[derive(serde::Serialize)]
struct WireReport {
    reachable: bool,
    /// Debug-formatted VmPhase variant (e.g. `"Ready"`, `"Draining"`).
    phase: Option<String>,
    podman_ready: Option<bool>,
    last_event: Option<String>,
    /// On `reachable=false`: the reason (handshake failure, open error, etc.).
    error: Option<String>,
}

pub fn diagnose(format: DiagnoseFormat) -> i32 {
    init_tracing();
    let report = collect_report();
    match format {
        DiagnoseFormat::Human => print_human(&report),
        DiagnoseFormat::Json => print_json(&report),
    }
    exit_code_from(&report)
}

/// Return the first non-whitespace-only line of `s`, trimmed. Pure for
/// testability; the WSL-shell-out version below pipes its captured stdout
/// through this. Returns `None` if `s` has no non-empty line. Explicitly
/// strips U+FEFF (BOM) before whitespace-trimming so older WSL builds'
/// UTF-16 LE BOM-prefixed first line still surfaces clean (str::trim
/// alone doesn't strip U+FEFF — it's Unicode `Cf` Format, not
/// White_Space).
fn first_line(s: &str) -> Option<String> {
    s.lines()
        .map(|line| line.trim_start_matches('\u{FEFF}').trim())
        .find(|line| !line.is_empty())
        .map(|s| s.to_string())
}

/// Shell out to `wsl --version` and return the first non-empty line of its
/// stdout (locale-as-is — e.g. `"WSL version: 2.7.3.0"` on English hosts,
/// `"Version WSL : 2.7.3.0"` on French). `None` if `wsl.exe` isn't on
/// PATH (WSL feature disabled), the command non-zero-exits, or its output
/// has no non-empty line. The shared constructor sets `WSL_UTF8=1`, which
/// forces UTF-8 output (older builds emit UTF-16 LE BOM-prefixed; we tolerate
/// the BOM via [`first_line`]'s `str::trim` — the BOM survives as `\u{FEFF}`
/// which `trim` removes as whitespace per Unicode).
fn sniff_wsl_version() -> Option<String> {
    let mut cmd = tillandsias_vm_layer::wsl_command_sync();
    cmd.arg("--version");
    tillandsias_vm_layer::no_window_sync(&mut cmd);
    let output = cmd.output().ok()?;
    if !output.status.success() {
        return None;
    }
    let stdout = String::from_utf8_lossy(&output.stdout);
    first_line(&stdout)
}

/// `true` if `wsl --list --running --quiet` lists the `tillandsias` distro.
/// Bypasses the locale-dependent "Aucune distribution en cours d'exécution"
/// / "No distributions are running" stderr by using `--quiet`, which emits
/// only distro names on stdout (one per line) and always exit-0 — empty
/// output means no distros are running. `--quiet` output is UTF-16 unless
/// `WSL_UTF8=1` is set, which the shared constructor does.
fn distro_running() -> bool {
    let mut cmd = tillandsias_vm_layer::wsl_command_sync();
    cmd.args(["--list", "--running", "--quiet"]);
    tillandsias_vm_layer::no_window_sync(&mut cmd);
    let Ok(output) = cmd.output() else {
        return false;
    };
    let stdout = String::from_utf8_lossy(&output.stdout);
    stdout
        .lines()
        .map(|line| line.trim())
        .any(|name| name == crate::wsl_lifecycle::DISTRO_NAME)
}

/// `cmd.exe` in the Windows system directory, or `None` where it is not there.
fn system32_cmd() -> Option<std::path::PathBuf> {
    let cmd = std::path::Path::new(&std::env::var_os("SystemRoot")?).join("System32\\cmd.exe");
    (cmd.is_absolute() && cmd.is_file()).then_some(cmd)
}

/// Shell out to `cmd.exe /c ver` and return the first non-empty line of
/// its stdout (e.g. `"Microsoft Windows [version 10.0.26200.8524]"`).
/// Same shape as [`sniff_wsl_version`]: `None` on missing cmd / non-zero
/// exit / empty output. Pure formatting via [`first_line`]; the bracketed
/// version payload (`"10.0.26200.8524"`) is locale-neutral so the whole
/// line is safe to surface as-is.
///
/// By its full path (2967-hqdp): a bare `cmd` is searched for, starting in the
/// tray's own directory.
fn sniff_windows_version() -> Option<String> {
    let mut cmd = std::process::Command::new(system32_cmd()?);
    cmd.args(["/c", "ver"]);
    // CREATE_NO_WINDOW: a console child spawned from the GUI tray otherwise
    // flashes a blank terminal (keepalive-terminal-visibility class).
    tillandsias_vm_layer::no_window_sync(&mut cmd);
    let output = cmd.output().ok()?;
    if !output.status.success() {
        return None;
    }
    let stdout = String::from_utf8_lossy(&output.stdout);
    first_line(&stdout)
}

fn collect_report() -> DiagnoseReport {
    use tillandsias_control_wire::transport::{CONTROL_WIRE_VSOCK_PORT, Transport};
    use tillandsias_control_wire::{ControlEnvelope, ControlMessage, WIRE_VERSION};
    use tillandsias_host_shell::vsock_client::Client;

    let log = log_file_path();
    let log_exists = log.exists();

    let wt_present = {
        let mut cmd = std::process::Command::new("where.exe");
        cmd.arg("wt.exe");
        tillandsias_vm_layer::no_window_sync(&mut cmd);
        cmd.output().map(|o| o.status.success()).unwrap_or(false)
    };

    // `wsl.exe -l -q` emits UTF-16LE with a BOM by default; the shared
    // constructor's `WSL_UTF8=1` forces plain UTF-8 so
    // `String::from_utf8_lossy` actually sees readable lines. Without it,
    // `lines().any(eq DISTRO_NAME)` returned false even on a registered
    // distro — the bytes parsed as mojibake.
    let distro_registered = {
        let mut cmd = tillandsias_vm_layer::wsl_command_sync();
        cmd.args(["-l", "-q"]);
        tillandsias_vm_layer::no_window_sync(&mut cmd);
        cmd.output()
            .map(|o| {
                String::from_utf8_lossy(&o.stdout)
                    .lines()
                    .any(|l| l.trim() == crate::wsl_lifecycle::DISTRO_NAME)
            })
            .unwrap_or(false)
    };

    let manifest_pin =
        parse_rootfs_sha_pin(crate::wsl_lifecycle::RECIPE_MANIFEST, "x86_64.oci.tar.xz");

    // Live control wire. Tokio runtime build is essentially infallible — on the
    // rare failure we still emit a (degraded) report rather than aborting.
    let (wire, guest_version) = match tokio::runtime::Builder::new_current_thread()
        .enable_all()
        .build()
    {
        Ok(runtime) => runtime.block_on(async {
            let mut guest_version = None;
            let stream = match crate::hvsocket::open_and_wrap_hvsocket_stream(CONTROL_WIRE_VSOCK_PORT).await
            {
                Ok(s) => s,
                Err(err) => {
                    return (
                        WireReport {
                            reachable: false,
                            phase: None,
                            podman_ready: None,
                            last_event: None,
                            error: Some(format!("hvsocket open: {err}")),
                        },
                        guest_version,
                    );
                }
            };
            let mut client = Client::from_stream(
                stream,
                Transport::Vsock {
                    cid: 0,
                    port: CONTROL_WIRE_VSOCK_PORT,
                },
            );
            match client.handshake().await {
                Ok((_, gv)) => guest_version = gv,
                Err(err) => {
                    return (
                        WireReport {
                            reachable: false,
                            phase: None,
                            podman_ready: None,
                            last_event: None,
                            error: Some(format!("handshake: {err}")),
                        },
                        guest_version,
                    );
                }
            }
            if let Err(err) = crate::installation_uuid::deliver_credentials_and_check_handover(&mut client).await {
                tracing::warn!(%err, "credentials delivery / handover check failed during monitor cycle");
            }
            let seq = client.allocate_seq();
            let envelope = ControlEnvelope {
                wire_version: WIRE_VERSION,
                seq,
                body: ControlMessage::VmStatusRequest { seq },
            };
            match client.request(&envelope).await {
                Ok(reply) => match reply.body {
                    ControlMessage::VmStatusReply {
                        phase,
                        podman_ready,
                        last_event,
                        ..
                    } => (
                        WireReport {
                            reachable: true,
                            phase: Some(format!("{phase:?}")),
                            podman_ready: Some(podman_ready),
                            last_event,
                            error: None,
                        },
                        guest_version,
                    ),
                    // Dispatcher returned Error (convergence packet item 2).
                    // Surface its code + message rather than just "unexpected reply".
                    ControlMessage::Error { code, message, .. } => (
                        WireReport {
                            reachable: true,
                            phase: None,
                            podman_ready: None,
                            last_event: None,
                            error: Some(describe_wire_error(code, &message)),
                        },
                        guest_version,
                    ),
                    other => (
                        WireReport {
                            reachable: true,
                            phase: None,
                            podman_ready: None,
                            last_event: None,
                            error: Some(format!("unexpected reply: {}", other.kind())),
                        },
                        guest_version,
                    ),
                },
                Err(err) => (
                    WireReport {
                        reachable: false,
                        phase: None,
                        podman_ready: None,
                        last_event: None,
                        error: Some(format!("VmStatusRequest: {err}")),
                    },
                    guest_version,
                ),
            }
        }),
        Err(err) => (
            WireReport {
                reachable: false,
                phase: None,
                podman_ready: None,
                last_event: None,
                error: Some(format!("tokio runtime build failed: {err}")),
            },
            None,
        ),
    };

    let recent_log_tail = std::fs::read_to_string(&log)
        .ok()
        .map(|content| {
            let lines: Vec<&str> = content.lines().collect();
            let start = lines.len().saturating_sub(20);
            lines[start..].iter().map(|s| s.to_string()).collect()
        })
        .unwrap_or_default();

    let install_path = std::env::current_exe()
        .map(|p| p.display().to_string())
        .unwrap_or_else(|_| "(unknown)".to_string());

    let log_size_bytes = std::fs::metadata(&log).ok().map(|m| m.len());

    let mut report = DiagnoseReport {
        guest_version,
        // WORKSPACE_VERSION baked by build.rs from the repo-root VERSION file
        // so the JSON's `version` field matches the release tag instead of
        // the crate's static `Cargo.toml` `0.1.0`. See build.rs for details.
        version: env!("WORKSPACE_VERSION"),
        build_commit: env!("BUILD_COMMIT_SHA"),
        install_path,
        // Provisional `exit_code` — corrected below once the rest of the
        // struct is built, since `exit_code_from` derives it from
        // `distro_registered + wire.reachable + wire.phase`. Keeping the
        // field next to identity at the top of the JSON (alphabetical
        // serde order means it lands BEFORE `wire`, which is the field
        // it depends on).
        exit_code: 0,
        log_path: log.display().to_string(),
        log_exists,
        log_size_bytes,
        wsl_version: sniff_wsl_version(),
        os_version: sniff_windows_version(),
        elevated: tillandsias_vm_layer::transport_windows::process_can_query_hcs(),
        wsl_platform: tillandsias_vm_layer::wsl::wsl_platform_preflight().as_diagnose_str(),
        wt_present,
        distro: crate::wsl_lifecycle::DISTRO_NAME,
        distro_registered,
        distro_running: distro_running(),
        ready_history: {
            let uuid = crate::installation_uuid::read_installation_uuid()
                .ok()
                .flatten()
                .map(|u| u.to_string());
            if crate::wsl_lifecycle::guest_was_observed_ready(uuid.as_deref()) {
                "observed-ready"
            } else {
                "never-observed-ready"
            }
        },
        release_tag: "fedora-44",
        manifest_pin_x86_64_oci_tar_xz: manifest_pin,
        wire,
        guest_wiring: crate::wsl_lifecycle::read_guest_wiring_record(),
        recent_log_tail,
    };
    report.exit_code = exit_code_from(&report);
    report
}

fn print_human(r: &DiagnoseReport) {
    println!("tillandsias-tray --diagnose");
    println!("===========================");

    println!("\n--- binary identity ---");
    println!("Version:      {}", r.version);
    println!("Build commit: {}", r.build_commit);
    println!("Install path: {}", r.install_path);

    println!("\n--- logs ---");
    println!("Log file:     {}", r.log_path);
    println!(
        "Log exists:   {}{}",
        if r.log_exists { "yes" } else { "no" },
        match r.log_size_bytes {
            Some(n) => format!(" ({n} bytes)"),
            None => String::new(),
        }
    );

    println!("\n--- host software ---");
    println!(
        "WSL:          {}",
        r.wsl_version.as_deref().unwrap_or("(not detected)")
    );
    println!(
        "OS:           {}",
        r.os_version.as_deref().unwrap_or("(not detected)")
    );
    println!(
        "wt.exe:       {}",
        if r.wt_present {
            "present \u{2713}"
        } else {
            "not found (bare console fallback will be used)"
        }
    );
    println!(
        "Elevated:     {}",
        if r.elevated {
            "yes (direct hvsocket path; hcsdiag VM lookup available)"
        } else {
            "no (standard user — control wire uses the wsl/socat stdio bridge, order 312)"
        }
    );
    println!(
        "WSL platform: {}",
        match r.wsl_platform {
            "ok" => "ok \u{2713}".to_string(),
            other => format!(
                "{other} — {}",
                tillandsias_vm_layer::wsl::classify_remediation_for_token(other)
                    .unwrap_or("see order 323")
            ),
        }
    );

    println!("\n--- WSL distro + rootfs ---");
    println!(
        "Distro `{}`:  {}{}",
        r.distro,
        if r.distro_registered {
            "registered \u{2713}"
        } else {
            "NOT registered (run --provision-once to provision)"
        },
        // ORDER 1004-5f7p: name WHICH not-running state this is. WSL2 idles
        // the utility VM down about a minute after `--provision-once` exits,
        // by design, and before this line a perfect provision and a provision
        // that never came up printed the same thing.
        if r.distro_running {
            ", running"
        } else if r.ready_history == "observed-ready" {
            ", not running (idled out after a successful provision — expected;              re-run --provision-once or start the tray to bring it back)"
        } else {
            ", NOT running and never observed ready (this installation has no              record of reaching Ready — treat as a failed provision)"
        }
    );
    println!("Release tag:  {}", r.release_tag);
    println!(
        "Manifest pin: x86_64.oci.tar.xz {}",
        r.manifest_pin_x86_64_oci_tar_xz
            .as_deref()
            .map(|sha| format!("{sha}\u{2026}"))
            .unwrap_or_else(|| "(not found / parse skipped)".to_string())
    );

    println!("\n--- control wire ---");
    match (
        &r.wire.reachable,
        r.wire.phase.as_deref(),
        r.wire.podman_ready,
    ) {
        (true, Some("Ready"), Some(podman)) => {
            println!("Control wire: REACHABLE, phase=Ready, podman_ready={podman}");
            println!(
                "Last event:   {}",
                r.wire.last_event.as_deref().unwrap_or("(none)")
            );
        }
        (true, Some(phase), Some(podman)) => {
            println!(
                "Control wire: reachable but not Ready (phase={phase}, podman_ready={podman})"
            );
        }
        _ => {
            let why = r.wire.error.as_deref().unwrap_or("(unknown)");
            println!("Control wire: unreachable ({why})");
            println!(
                "              (is the VM provisioned + running? wsl -d tillandsias --exec true)"
            );
        }
    }

    // Guest crash-loop DETECTION verdict. Additive line, read from the state
    // file the live tray persists (this `--diagnose` process holds no live wire
    // handle). Emits the PINNED grammar ^(healthy|starting|crash-loop:[a-z0-9-]+)$
    // — a repeated restart/unseal/handshake pattern flips it to
    // crash-loop:<subsystem>. Does NOT influence the 0/2/1 exit-code contract.
    // @trace plan/issues/guest-crashloop-detection-and-ephemeral-reset-2026-07-17.md
    // Order 620-duta: what the last reconcile DID, not merely what version is
    // in the VM. The distinction is the point — a version match makes
    // reconcile return early, so an unchanged VERSION carrying new code leaves
    // a guest that looks correct in every other row above.
    println!("\n--- guest wiring (last reconcile) ---");
    match &r.guest_wiring {
        None => println!(
            "Guest wiring: (no reconcile recorded — fresh install, or this guest was \
             last touched by a tray predating the record)"
        ),
        Some(w) => {
            let before = w.guest_version_before.as_deref().unwrap_or("<absent>");
            match w.outcome {
                crate::wsl_lifecycle::GuestWiringOutcome::SkippedVersionMatch => println!(
                    "Guest wiring: SKIPPED (guest already at {before}, tray {}) \u{2014} this tray \
                     injected NOTHING; the guest binary is whatever an earlier tray installed",
                    w.tray_version
                ),
                crate::wsl_lifecycle::GuestWiringOutcome::Reinjected => println!(
                    "Guest wiring: re-injected \u{2713} (guest was {before}, now this tray's \
                     {})",
                    w.tray_version
                ),
                crate::wsl_lifecycle::GuestWiringOutcome::Failed => println!(
                    "Guest wiring: FAILED (guest was {before}; wiring state unknown): {}",
                    w.error.as_deref().unwrap_or("(no detail)")
                ),
            }
            println!("              recorded {}", w.ts);
        }
    }

    // 783-eeii: the HOST tray, which the guest depends on for its VM pin.
    println!("\n--- tray process (host supervision) ---");
    println!("{}", tray_process_verdict().line);

    println!("\n--- guest health (crash-loop detection) ---");
    println!(
        "{}",
        guest_health_lines(&crashloop_state_path(), unix_now_secs())
    );

    if !r.recent_log_tail.is_empty() {
        println!();
        println!(
            "--- recent log tail ({} lines) ---",
            r.recent_log_tail.len()
        );
        for line in &r.recent_log_tail {
            println!("{line}");
        }
    }
    // Self-summarizing footer — pre-computes the exit-code verdict so an
    // operator scanning the output can read the bottom line first instead
    // of working through the 13 rows. Mirrors `tray-diagnose.ps1`'s
    // HEALTHY / DEGRADED summary but in the binary itself.
    println!();
    println!("{}", summary_line(r));
}

/// Pure summary line for [`print_human`]. Pinned by
/// `summary_line_classifies_exit_code` so a future refactor that flips
/// the verdict-to-code mapping out of sync with [`exit_code_from`] is
/// caught pre-build. Matches the cheatsheet's documented exit-code
/// table (`0` healthy / `2` degraded / `1` hard fail; print_human is
/// never reached on exit 1).
fn summary_line(r: &DiagnoseReport) -> String {
    let code = exit_code_from(r);
    match code {
        0 => "Status: HEALTHY (exit 0)".to_string(),
        2 => "Status: DEGRADED (exit 2) -- see rows above for the failing check(s)".to_string(),
        DIAGNOSE_EXIT_CONVERGING => format!(
            "Status: CONVERGING (exit {DIAGNOSE_EXIT_CONVERGING}) -- the guest answered and named \
             a phase it has not finished; this is not a failure. Re-run, or wait for phase Ready."
        ),
        other => format!("Status: UNKNOWN (exit {other})"),
    }
}

fn print_json(r: &DiagnoseReport) {
    // `to_string_pretty` cannot fail for a serde-derived struct.
    println!(
        "{}",
        serde_json::to_string_pretty(r).expect("serialize DiagnoseReport")
    );
}

/// Exit code for a converging VM: not ready yet, and not broken (order
/// 647-i98k).
///
/// THE DEFECT: a converging state and a broken state shared exit 2, so any
/// scripted post-install check that runs `--diagnose` once and branches on the
/// code declares a healthy install broken. The 644-a3wj curl smoke walked into
/// it on its first try — the check landed in the 8-second window between
/// `provisioning phase "Connecting…"` and `VM ready — control wire
/// established`, and a re-run was HEALTHY.
///
/// The human-facing output was already honest ("Connecting…"); only the exit
/// code lied, which is the same shape as 632-retq and 643-bnag — a transient
/// condition wearing the exit code of a terminal verdict.
pub(crate) const DIAGNOSE_EXIT_CONVERGING: i32 = 3;

fn exit_code_from(r: &DiagnoseReport) -> i32 {
    if r.distro_registered && r.wire.reachable && r.wire.phase.as_deref() == Some("Ready") {
        return 0;
    }
    // REACHABLE with a non-Ready phase is the unambiguous converging case: the
    // control wire answered and the guest NAMED a phase it has not finished.
    // Nothing about that is a failure, and it is a fact from the guest rather
    // than an inference from timing — which is why it gets its own code and an
    // unreachable wire does not.
    //
    // An unreachable wire stays exit 2 deliberately. It is indistinguishable,
    // at the moment of the probe, from a genuinely broken one, and inventing a
    // third verdict from a guess would trade a false "broken" for a false
    // "converging" — the worse error, because it tells automation to keep
    // waiting on something that will never arrive.
    if r.distro_registered && r.wire.reachable {
        return DIAGNOSE_EXIT_CONVERGING;
    }
    2
}

/// Set by the `Retry` menu click (in the wndproc) and drained by the message
/// loop, which spawns a fresh provisioning task.
static RETRY_REQUESTED: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);
static FAST_POLL_COUNT: std::sync::atomic::AtomicU32 = std::sync::atomic::AtomicU32::new(5);

/// Signalled whenever [`FAST_POLL_COUNT`] is raised by a user action (order
/// 154, tick-retirement slice). The count alone is only observable by looking
/// at it, so the tick loop could not notice a burst without waking on a timer
/// to check — which is precisely the timer this slice retires. The signal
/// carries the same news as an edge, so the loop can park indefinitely while
/// the push subscription is healthy and still start a confirming round the
/// instant a click asks for one.
static FAST_POLL_WAKE: std::sync::LazyLock<tokio::sync::Notify> =
    std::sync::LazyLock::new(tokio::sync::Notify::new);

/// Raise a fast-poll burst and wake the tick loop for it.
///
/// Always go through this rather than storing to [`FAST_POLL_COUNT`] directly:
/// a bare store is invisible to a timer-suppressed wait, so the confirming
/// round would not run until something else happened to wake the loop.
fn request_fast_poll_burst(rounds: u32) {
    FAST_POLL_COUNT.store(rounds, std::sync::atomic::Ordering::SeqCst);
    FAST_POLL_WAKE.notify_one();
}

/// Whether the tick loop's 30s timer can be suppressed for this wait
/// (order 154, SC-11).
///
/// True exactly when every fallback gate in the loop body is closed, so a
/// wake would find nothing to do: `should_poll_vm_status` and
/// `should_poll_login_and_cloud` both require either an unhealthy stream or
/// a burst.
///
/// ORDER 997-e4v2 dropped the third gate. The local-projects subscription
/// used to be tracked separately, because the stream could be healthy while
/// the legacy-topic fallback was engaged and the 10-tick
/// `EnumerateLocalProjects` poll was still load-bearing. The Windows tray no
/// longer polls or subscribes for local projects at all, so that state does
/// not exist here any more.
fn tick_timer_suppressed(push_stream_healthy: bool, fast_poll_burst: bool) -> bool {
    push_stream_healthy && !fast_poll_burst
}

/// Set by the bounded auto-reset policy and drained by the message loop,
/// which spawns the wipe+reprovision task — the exact mirror of
/// `RETRY_REQUESTED`. Set it through `request_guest_reset`. There is
/// NO menu path to this flag: the `Reset Guest…` leaf was removed by
/// operator order 2026-07-22 (tray-ux "UX curation governance"); the manual
/// affordance is the `--reset-guest` CLI verb (`reset_guest_once`).
/// @trace plan/issues/guest-crashloop-detection-and-ephemeral-reset-2026-07-17.md
static RESET_GUEST_REQUESTED: std::sync::atomic::AtomicBool =
    std::sync::atomic::AtomicBool::new(false);

/// Ask the message loop for a guest reset, from any thread. The loop reads the
/// flag only when it turns, so the post is what makes the request seen.
fn request_guest_reset(hwnd: HWND) {
    RESET_GUEST_REQUESTED.store(true, std::sync::atomic::Ordering::SeqCst);
    if let Err(err) = unsafe { PostMessageW(hwnd, WM_WAKE, WPARAM(0), LPARAM(0)) } {
        tracing::error!(%err, "could not wake the tray message loop for a guest reset");
    }
}

/// True while a wipe+reprovision reset task is in flight; a repeat request is
/// a no-op until it settles.
static RESET_GUEST_ACTIVE: std::sync::atomic::AtomicBool =
    std::sync::atomic::AtomicBool::new(false);

/// A freshly-wiped guest has a fresh history: clear the live crash-loop
/// detector AND its persisted state file so `--diagnose` returns to
/// `starting` (the old loop died with the old guest), and re-arm the balloon
/// edge-trigger so a loop on the NEW guest toasts again.
fn reset_crashloop_state() {
    if let Ok(mut det) = CRASH_LOOP_DETECTOR.lock() {
        *det = tillandsias_control_wire::crashloop::CrashLoopDetector::with_defaults();
        if let Err(e) = det.save(&crashloop_state_path()) {
            tracing::debug!(error = %e, "could not persist cleared crash-loop state");
        }
    }
    CRASH_LOOP_NOTIFIED.store(false, std::sync::atomic::Ordering::SeqCst);
}

/// Intentional EPHEMERAL RESET (windows-260717-4): wipe the guest (bounded
/// stop + `wsl --unregister`, deleting the VHDX and the in-VM vault with it)
/// and reprovision from scratch through the exact same
/// `provision_via_recipe` first-provision path the tray always uses — which
/// initializes vault cleanly, re-establishes the control wire, and reports
/// progress on the status chip. Destructive by design; the honest-UX balloon
/// states the designed cost (one re-authentication).
///
/// Known benign interplay: the previous provisioning task (parked holding a
/// keepalive after a successful earlier provision) is not cancellable and
/// keeps supervising its keepalive across the wipe. Its child dies with the
/// unregistered distro, and the ORDER-417-bounded supervisor either
/// re-attaches once the fresh import registers the same distro name again or
/// gives up after its cap — either way bounded, never a loop.
fn spawn_guest_reset(hwnd: HWND) {
    use std::sync::atomic::Ordering::SeqCst;
    if RESET_GUEST_ACTIVE.swap(true, SeqCst) {
        tracing::info!("guest reset already in flight; ignoring (re)trigger");
        return;
    }
    tracing::info!("ephemeral guest reset requested — wiping + reprovisioning from scratch");
    update_status_text("\u{267B}\u{FE0F} Resetting guest\u{2026}", hwnd);
    show_balloon(
        hwnd,
        "Tillandsias — resetting the guest",
        "This discards the local guest and its cached credentials. Everything \
         lives in the cloud — you'll re-authenticate once.",
        BalloonSeverity::Info,
    );
    let lifecycle = WslLifecycle::new();
    // windows-260722 runtime split: guest wipe is heavy VM I/O — background
    // runtime, same as provisioning.
    let hwnd = HwndHandle(hwnd);
    bg_runtime().spawn(async move {
        match lifecycle.wipe_guest().await {
            Ok(()) => {
                reset_crashloop_state();
                // The wiped guest invalidates every derived surface: force the
                // reprovision gate open (a prior successful provision left it
                // set) and reprovision through the shared first-provision path.
                PROVISIONING_ACTIVE.store(false, SeqCst);
                RESET_GUEST_ACTIVE.store(false, SeqCst);
                tracing::info!("guest wipe complete — reprovisioning from scratch");
                hwnd.spawn_provisioning();
            }
            Err(err) => {
                tracing::error!(%err, "guest wipe failed — reset aborted");
                // parity-surface: status-chip.guest-reset-failed
                hwnd.status("\u{1F534} Guest reset failed");
                // parity-surface: notification.guest-reset-failed
                hwnd.balloon(
                    "Tillandsias — guest reset failed",
                    &err,
                    BalloonSeverity::Error,
                );
                RESET_GUEST_ACTIVE.store(false, SeqCst);
            }
        }
    });
}

/// True while a provisioning task is running or has succeeded (and is parked
/// holding the VM keepalive). Guards `spawn_provisioning` so a `Retry` while
/// provisioning is already in flight — or already Ready — is a no-op; it's
/// cleared only when a provisioning attempt fails, re-enabling `Retry`.
static PROVISIONING_ACTIVE: std::sync::atomic::AtomicBool =
    std::sync::atomic::AtomicBool::new(false);

/// Spawn the WSL recipe-provisioning task on the dedicated background
/// runtime (`bg_runtime`, windows-260722 split — never on the window
/// thread): fetch the CI-published rootfs from the embedded manifest →
/// `wsl --import` → systemd → HvSocket control-wire handshake (proven E2E
/// on real hardware 2026-05-26).
/// On success it flips the status to Ready and parks holding a VM keepalive
/// (WSL2 idles the utility VM down otherwise, dropping the control wire). On
/// failure it clears `PROVISIONING_ACTIVE` so `Retry` can try again.
///
/// Record a TERMINAL provisioning failure on the shared `MenuState` so the
/// menu renders Retry + Open log (order 648-jv69). Paired with
/// `clear_provisioning_failure` on every path that starts a fresh attempt —
/// a stale failure marker would leave the operator staring at a Retry menu
/// while provisioning is actually running, which is the same
/// state-vs-display lie in the opposite direction.
fn mark_provisioning_failed(reason: &str) {
    if let Ok(mut guard) = MENU_STATE.lock() {
        let state = guard.get_or_insert_with(MenuState::initial);
        state.provisioning_failure = Some(reason.to_string());
    }
}

/// Clear the terminal-failure marker. Called when an attempt begins.
fn clear_provisioning_failure() {
    if let Ok(mut guard) = MENU_STATE.lock() {
        let state = guard.get_or_insert_with(MenuState::initial);
        state.provisioning_failure = None;
    }
}

/// Idempotent: a (re)trigger while a task is already active/parked is ignored.
fn spawn_provisioning(hwnd: HWND) {
    use std::sync::atomic::Ordering::SeqCst;
    if PROVISIONING_ACTIVE.swap(true, SeqCst) {
        tracing::info!("provisioning already active; ignoring (re)trigger");
        return;
    }
    // An attempt is starting: the previous terminal failure is no longer the
    // current state (order 648-jv69).
    clear_provisioning_failure();
    // windows-260722 runtime split: the provisioning task tree runs on the
    // dedicated multi-thread runtime, NOT the window thread, which polls no
    // task while it waits for messages. HwndHandle
    // (Send) carries the window; every Win32 touch goes through the existing
    // thread-safe modify paths.
    let hwnd = HwndHandle(hwnd);
    let progress = std::sync::Arc::new(TrayProgress::new(hwnd.0));
    let lifecycle = WslLifecycle::new();
    bg_runtime().spawn(async move {
        // windows-260722-1: an absent WSL platform gets the operator-approved
        // heads-up toast BEFORE the background install starts (the install
        // itself runs inside provision_via_recipe's platform ensure, which
        // re-probes for fresh truth). Best-effort probe — never blocks the
        // provisioning task on failure.
        let preflight = tokio::task::spawn_blocking(
            tillandsias_vm_layer::wsl::wsl_platform_preflight,
        )
        .await
        .unwrap_or(tillandsias_vm_layer::wsl::WslPlatformVerdict::Ok);
        if matches!(
            preflight,
            tillandsias_vm_layer::wsl::WslPlatformVerdict::WslPlatformAbsent
        ) {
            // parity-surface: notification.feature-setup
            hwnd.balloon(
                "Tillandsias \u{2014} one-time setup",
                crate::wsl_lifecycle::TOAST_FEATURE_SETUP,
                BalloonSeverity::Info,
            );
        }
        match lifecycle.provision_via_recipe(progress).await {
            Ok(()) => {
                tracing::info!("VM ready — control wire established");
                // parity-surface: status-chip.ready
                hwnd.status("\u{1F7E2} Ready");
                // Parking this task holds `_keepalive` for the tray's lifetime.
                // TEARDOWN CONTRACT (post windows-260722 runtime split): this
                // task lives on the never-shut-down static bg_runtime, so
                // NOTHING cancels it at Quit and the keepalive child's
                // kill_on_drop does NOT fire through task teardown — the
                // explicit Quit drain (request_vm_shutdown + `wsl --terminate`
                // backstop in the wndproc path) is the ONLY mechanism that
                // stops the VM. Do not weaken that backstop assuming a
                // LocalSet-drop cancellation that no longer exists.
                // PROVISIONING_ACTIVE stays set (Ready), so Retry is a no-op
                // while the VM is up.
                let is_debug = std::env::args().any(|a| a == "--debug");
                match lifecycle.spawn_keepalive(is_debug) {
                    Ok(_keepalive) => {
                        tracing::info!("VM keepalive holding the control wire warm");
                        // Order 417: if the bounded keepalive supervisor gives
                        // up (terminal failed state), flip the tray out of
                        // Ready into an actionable failed chip + error toast,
                        // and re-arm Retry. Without this the menu would keep
                        // claiming Ready while nothing holds the VM open.
                        let mut terminal_rx = _keepalive.terminal_rx();
                        tokio::spawn(async move {
                            while terminal_rx.changed().await.is_ok() {
                                let reason = terminal_rx.borrow_and_update().clone();
                                if let Some(reason) = reason {
                                    // parity-surface: status-chip.workspace-connection-lost
                                    hwnd.status("\u{1F534} Workspace connection lost \u{2014} Retry");
                                    // parity-surface: notification.workspace-connection-lost
                                    hwnd.balloon(
                                        "Tillandsias \u{2014} workspace connection lost",
                                        &reason,
                                        BalloonSeverity::Error,
                                    );
                                    // Order 420: keepalive give-up is a
                                    // terminal failure too — capture the
                                    // bundle.
                                    let _ = tokio::task::spawn_blocking(move || {
                                        write_failure_diagnostics_bundle(&reason)
                                    })
                                    .await;
                                    PROVISIONING_ACTIVE
                                        .store(false, std::sync::atomic::Ordering::SeqCst);
                                    break;
                                }
                            }
                        });
                        // Live status, push-first (order 154 slices 1-3): a
                        // dedicated reader task subscribes to all four push
                        // topics (VmStatus + LoginState + CloudProjects +
                        // LocalProjects) and applies pushes as they arrive;
                        // the 30s tick below polls VmStatusRequest — and the
                        // slow-cadence login/cloud/local-projects requests —
                        // only while that subscription is down (SC-07
                        // fallback) or a user-action fast-poll burst forces
                        // a round. With a healthy subscription the tick
                        // sends NOTHING on the wire — and since the
                        // tick-retirement slice it does not even wake: the
                        // wait below drops its timer in that state and parks
                        // on the health watch plus the fast-poll signal
                        // (`tick_timer_suppressed`).
                        // Holds `_keepalive` for the tray's lifetime; see the
                        // TEARDOWN CONTRACT above — the explicit Quit drain
                        // stops the VM, not task cancellation.
                        tokio::spawn(run_vm_status_push_listener(hwnd));
                        // ORDER 2505-lrep: bounded re-ask of an owed cloud answer.
                        tokio::spawn(run_cloud_refresh_retry(hwnd));
                        // ORDER 2515-wprv: this host's browser reaches a guest
                        // preview through a loopback listener carried over
                        // HvSocket. DARK: TILLANDSIAS_WINDOWS_PREVIEW_RELAY=1.
                        let _preview_relay = crate::preview_relay::start(
                            crate::preview_relay::opted_in(),
                            || async {
                                crate::hvsocket::open_and_wrap_hvsocket_stream(
                                    crate::preview_relay::PREVIEW_RELAY_VSOCK_PORT,
                                )
                                .await
                                .map_err(|e| e.to_string())
                            },
                        )
                        .await;
                        // SC-16 (slice 4): hold a watch receiver so the tick
                        // wait ends early on a healthy→down transition and
                        // the fallback round runs immediately.
                        let mut health_rx = VM_STATUS_PUSH_HEALTH.subscribe();
                        let mut tick: u32 = 0;
                        loop {
                            if should_poll_vm_status(VM_STATUS_PUSH_HEALTH.is_healthy()) {
                                refresh_vm_status(hwnd).await;
                            }
                            // Slower polls every 10 ticks (~5 min). Local fs
                            // walks are virtually free vs `gh repo list`, so
                            // run local first to keep the menu fresh fast.
                            // Order mirrors macOS slice 19 (`06088c41`).
                            let fast_poll =
                                FAST_POLL_COUNT.load(std::sync::atomic::Ordering::SeqCst);
                            if tick.is_multiple_of(10) || fast_poll > 0 {
                                // Login + cloud projects arrive as pushes
                                // while the subscription is healthy (order
                                // 154 slice 2) — the requests below are
                                // fallback-only, except a fast-poll burst
                                // which forces a confirming round after a
                                // user action (see should_poll_login_and_cloud).
                                if should_poll_login_and_cloud(
                                    VM_STATUS_PUSH_HEALTH.is_healthy(),
                                    fast_poll > 0,
                                ) {
                                    refresh_cloud_projects(hwnd).await;
                                    // Live GitHub login gate: the token lives in
                                    // the VM behind Vault, so poll the in-VM
                                    // headless (cross-platform mirror of the
                                    // Linux in-process is_github_logged_in gate;
                                    // plan vault-flow/xplat-gating-parity).
                                    refresh_github_login(hwnd).await;
                                    // 1719-83po slice 5: the Cloudflare login
                                    // has no push, so this round is also how
                                    // the login console's exit is confirmed.
                                    refresh_cloudflare_login(hwnd).await;
                                }

                                if fast_poll > 0 {
                                    FAST_POLL_COUNT
                                        .store(fast_poll - 1, std::sync::atomic::Ordering::SeqCst);
                                }
                            }
                            // SC-16 (slice 4): wait out the period, waking
                            // early only on a healthy→down transition — the
                            // drop rewinds to tick 0 so the next iteration
                            // replays the full first-tick fallback round
                            // (local + cloud + login + VmStatus) immediately
                            // instead of up to 300s later on the 10-tick
                            // cadence. Up-transitions never shorten the
                            // period; a closed channel degrades to the
                            // plain 30s timer.
                            //
                            // Tick retirement (order 154, SC-11): when every
                            // fallback gate is closed the timer is dropped
                            // for this wait entirely, so a healthy tray parks
                            // on the watch channel and the fast-poll signal
                            // instead of waking twice a minute to re-decide
                            // that it has nothing to send. The wake sources
                            // that remain are the two that mean something —
                            // the stream going down, and a click asking for
                            // a confirming round.
                            let suppress_timer = tick_timer_suppressed(
                                VM_STATUS_PUSH_HEALTH.is_healthy(),
                                FAST_POLL_COUNT.load(std::sync::atomic::Ordering::SeqCst) > 0,
                            );
                            let wake =
                                tillandsias_host_shell::subscription_health::wait_tick_drop_or_request(
                                    std::time::Duration::from_secs(30),
                                    suppress_timer,
                                    &mut health_rx,
                                    &FAST_POLL_WAKE,
                                )
                                .await;
                            tick = tillandsias_host_shell::subscription_health::tick_after_wake(
                                tick, &wake,
                            );
                        }
                    }
                    Err(err) => {
                        eprintln!("VM keepalive spawn failed: {err}");
                        // parity-surface: status-chip.ready-idle-risk
                        hwnd.status("\u{1F7E1} Ready (VM may idle out)");
                        // No keepalive to hold; still surface one live status read.
                        refresh_vm_status(hwnd).await;
                    }
                }
            }
            Err(err) => {
                tracing::error!(%err, "WSL recipe provisioning failed");
                let err_text = err.to_string();
                // windows-260722-1 curated terminal states take precedence
                // over the generic classifier (operator-approved wording;
                // tray-ux governance).
                if err_text.contains(crate::wsl_lifecycle::PLATFORM_RESTART_REQUIRED_MARKER) {
                    // parity-surface: status-chip.feature-restart-needed
                    hwnd.status(crate::wsl_lifecycle::CHIP_FEATURE_RESTART);
                    // parity-surface: notification.feature-restart-needed
                    hwnd.balloon(
                        "Tillandsias \u{2014} restart needed",
                        crate::wsl_lifecycle::TOAST_FEATURE_RESTART,
                        BalloonSeverity::Warning,
                    );
                    // A pending restart is expected setup, not a failure —
                    // no diagnostics bundle. Retry re-arms for after reboot.
                    PROVISIONING_ACTIVE.store(false, SeqCst);
                    return;
                }
                if err_text.contains(crate::wsl_lifecycle::PLATFORM_SETUP_FAILED_MARKER) {
                    // parity-surface: status-chip.feature-setup-failed
                    hwnd.status(crate::wsl_lifecycle::CHIP_FEATURE_FAILED);
                    // parity-surface: notification.feature-setup-failed
                    hwnd.balloon(
                        "Tillandsias \u{2014} setup didn't finish",
                        &err_text,
                        BalloonSeverity::Error,
                    );
                    let reason = err_text.clone();
                    tokio::spawn(async move {
                        let written = tokio::task::spawn_blocking(move || {
                            write_failure_diagnostics_bundle(&reason)
                        })
                        .await
                        .ok()
                        .flatten();
                        if let Some(path) = written {
                            // parity-surface: notification.diagnostics-saved
                            hwnd.balloon(
                                "Tillandsias \u{2014} diagnostics saved",
                                &format!(
                                    "Share this file when reporting the problem:\n{}",
                                    path.display()
                                ),
                                BalloonSeverity::Info,
                            );
                        }
                    });
                    PROVISIONING_ACTIVE.store(false, SeqCst);
                    return;
                }
                // Order 323: a CLASSIFIED platform failure (WSL absent /
                // reboot pending / virtualization off) names itself on the
                // status chip and toasts the full remediation, instead of
                // the generic chip that read as a crash on first-install
                // hosts. Unclassified failures keep the curated message
                // (full error in the log).
                if let Some(short) = tillandsias_vm_layer::wsl::classified_short_status(&err_text) {
                    // parity-surface: status-chip.provisioning-failed-classified
                    hwnd.status(&format!("\u{1F534} {short}"));
                    // parity-surface: notification.provisioning-failed
                    hwnd.balloon(
                        "Tillandsias — provisioning failed",
                        &err_text,
                        BalloonSeverity::Error,
                    );
                } else {
                    // parity-surface: status-chip.provisioning-failed
                    hwnd.status("\u{1F534} Provisioning failed — right-click \u{25B8} Retry");
                }
                // Order 648-jv69. Surface the Retry + Open log affordances the
                // chip has always advertised. Until now the ONLY constructor of
                // a `retry` leaf was `MenuStructure::failed()`, which nothing on
                // this platform ever called — so the chip named an action with
                // no control behind it anywhere in the menu.
                //
                // Set for BOTH the classified and unclassified branches: a
                // classified failure (WSL absent, reboot pending) still leaves
                // the operator with nothing to click, and `PROVISIONING_ACTIVE`
                // is cleared below either way, so Retry is genuinely armed.
                mark_provisioning_failed(&err_text);
                // Order 420: terminal launch failure — auto-capture the
                // shareable diagnostics bundle and tell the user where it
                // is, so a remote crash is debuggable with zero live help.
                let reason = err_text.clone();
                tokio::spawn(async move {
                    let written = tokio::task::spawn_blocking(move || {
                        write_failure_diagnostics_bundle(&reason)
                    })
                    .await
                    .ok()
                    .flatten();
                    if let Some(path) = written {
                        // parity-surface: notification.diagnostics-saved
                        hwnd.balloon(
                            "Tillandsias — diagnostics saved",
                            &format!(
                                "Share this file when reporting the problem:\n{}",
                                path.display()
                            ),
                            BalloonSeverity::Info,
                        );
                    }
                });
                // Re-enable Retry.
                PROVISIONING_ACTIVE.store(false, SeqCst);
            }
        }
    });
}

/// Whether the tray should drive WSL provisioning on launch. Dev mode disables
/// it via the `--no-provision` CLI flag or `TILLANDSIAS_NO_PROVISION` env var,
/// so the menu can be exercised locally without a VM or any downloads.
fn provisioning_enabled() -> bool {
    let env_skip = std::env::var_os("TILLANDSIAS_NO_PROVISION").is_some();
    let arg_skip = std::env::args().any(|a| a == "--no-provision");
    !(env_skip || arg_skip)
}

unsafe fn create_message_window() -> windows::core::Result<HWND> {
    let instance = GetModuleHandleW(None)?;
    let class_name = w!("TillandsiasTrayClass");

    let wnd_class = WNDCLASSEXW {
        cbSize: std::mem::size_of::<WNDCLASSEXW>() as u32,
        lpfnWndProc: Some(wndproc),
        hInstance: instance.into(),
        lpszClassName: class_name,
        hbrBackground: HBRUSH::default(),
        ..Default::default()
    };
    let atom = RegisterClassExW(&wnd_class);
    if atom == 0 {
        return Err(windows::core::Error::from_win32());
    }

    let hwnd = CreateWindowExW(
        WS_EX_TOOLWINDOW,
        class_name,
        w!("tillandsias-tray"),
        Default::default(),
        0,
        0,
        0,
        0,
        HWND::default(),
        HMENU::default(),
        instance,
        None,
    )?;

    // Register WM_TASKBARCREATED so we can re-add the icon when explorer
    // restarts. Per Win32 docs, the broadcast ID is registered once per
    // process via RegisterWindowMessageW.
    let _msg = RegisterWindowMessageW(w!("TaskbarCreated"));

    Ok(hwnd)
}

unsafe fn add_tray_icon(hwnd: HWND) -> windows::core::Result<()> {
    // Load the embedded tillandsias icon: resource ID 1 (`1 ICON
    // "tillandsias.ico"` in assets/tillandsias.rc, compiled by build.rs via
    // embed-resource). Fall back to the generic application icon if the
    // resource is absent (e.g. a build where the .rc was not compiled), so the
    // tray always has a glyph. @trace spec:windows-native-tray (w1)
    let instance = GetModuleHandleW(None)?;
    let hinst: HINSTANCE = instance.into();
    // MAKEINTRESOURCE(1): an integer resource id encoded as a pointer-sized
    // sentinel (never dereferenced by the loader). `without_provenance`
    // expresses that precisely and avoids clippy's manual-dangling-ptr lint.
    let icon = LoadIconW(hinst, PCWSTR(std::ptr::without_provenance::<u16>(1)))
        .or_else(|_| LoadIconW(None, IDI_APPLICATION))?;
    let mut nid: NOTIFYICONDATAW = std::mem::zeroed();
    nid.cbSize = std::mem::size_of::<NOTIFYICONDATAW>() as u32;
    nid.hWnd = hwnd;
    nid.uID = TRAY_ICON_ID;
    nid.uFlags = NIF_MESSAGE | NIF_ICON | NIF_TIP;
    nid.uCallbackMessage = WM_TRAYICON;
    nid.hIcon = icon;
    // Initial tooltip — version-only until the first update_status_text call
    // appends the live status chip. Uses compose_tooltip's "no status" branch.
    write_utf16_into(
        &mut nid.szTip,
        &compose_tooltip(env!("WORKSPACE_VERSION"), ""),
    );
    let ok = Shell_NotifyIconW(NIM_ADD, &nid);
    if !ok.as_bool() {
        return Err(windows::core::Error::from_win32());
    }
    Ok(())
}

extern "system" fn wndproc(hwnd: HWND, msg: u32, wparam: WPARAM, lparam: LPARAM) -> LRESULT {
    unsafe {
        // Recompute WM_TASKBARCREATED per-call; cheap and avoids a static
        // OnceCell. The Win32 docs say the message ID is stable per session.
        let wm_taskbarcreated = RegisterWindowMessageW(w!("TaskbarCreated"));

        match msg {
            WM_DESTROY => {
                PostQuitMessage(0);
                LRESULT(0)
            }
            // 783-eeii: log-off or shutdown. Windows terminates the process
            // once this returns (wParam TRUE), so the record is written HERE,
            // synchronously; nothing after the message loop will run.
            WM_ENDSESSION => {
                if wparam.0 != 0 {
                    tray_lifecycle_exit(ExitReason::SessionEnd);
                }
                LRESULT(0)
            }
            m if m == wm_taskbarcreated => {
                // Explorer restarted; re-add the icon.
                let _ = add_tray_icon(hwnd);
                LRESULT(0)
            }
            WM_TIMER if wparam.0 == HEARTBEAT_TIMER_ID => {
                tray_lifecycle_heartbeat();
                LRESULT(0)
            }
            WM_TRAYICON => {
                let event = (lparam.0 & 0xFFFF) as u32;
                if event == WM_RBUTTONUP || event == WM_LBUTTONUP {
                    show_context_menu(hwnd);
                }
                LRESULT(0)
            }
            WM_COMMAND => {
                let cmd_id = (wparam.0 & 0xFFFF) as u16;
                handle_menu_command(hwnd, cmd_id);
                LRESULT(0)
            }
            _ => DefWindowProcW(hwnd, msg, wparam, lparam),
        }
    }
}

unsafe fn show_context_menu(hwnd: HWND) {
    // Rebuild menu from current state.
    let menu = {
        let guard = MENU_STATE.lock().unwrap();
        match guard.as_ref() {
            Some(state) => menu_state::build(state),
            None => MenuStructure::initial_provisioning(),
        }
    };

    // 2501-rmlm: no "Local models" submenu. The operator never approved it,
    // and every tray menu change needs the operator's approval first.
    let items: Vec<MenuItem> = menu.top_items().to_vec();

    let mut table = HashMap::<u16, String>::new();
    let hmenu = match build_popup_menu(&items, MENU_ID_BASE, &mut table) {
        Ok(h) => h,
        Err(err) => {
            eprintln!("failed to build popup menu: {err:?}");
            return;
        }
    };
    MENU_ID_TABLE.with(|t| *t.borrow_mut() = table);
    CURRENT_MENU.with(|c| *c.borrow_mut() = menu);

    let mut pt = POINT::default();
    let _ = GetCursorPos(&mut pt);
    // Required so the menu dismisses correctly when the user clicks
    // elsewhere — see KB135788.
    let _ = SetForegroundWindow(hwnd);
    let _ = TrackPopupMenu(
        hmenu,
        TPM_LEFTALIGN | TPM_BOTTOMALIGN | TPM_RIGHTBUTTON,
        pt.x,
        pt.y,
        0,
        hwnd,
        None,
    );
    let _ = PostMessageW(hwnd, 0, WPARAM(0), LPARAM(0));
    let _ = DestroyMenu(hmenu);
}

/// Build a Win32 popup menu from a portable item list. Returns the freshly
/// created `HMENU` (caller owns and destroys). `next_id` is a counter that
/// allocates fresh u16 command IDs as we walk the tree.
unsafe fn build_popup_menu(
    items: &[MenuItem],
    base_id: u16,
    table: &mut HashMap<u16, String>,
) -> windows::core::Result<HMENU> {
    let hmenu = CreatePopupMenu()?;
    let mut next_id = base_id;
    for item in items {
        append_item(hmenu, item, &mut next_id, table)?;
    }
    Ok(hmenu)
}

unsafe fn append_item(
    parent: HMENU,
    item: &MenuItem,
    next_id: &mut u16,
    table: &mut HashMap<u16, String>,
) -> windows::core::Result<()> {
    // Separator — Win32 horizontal rule.
    if item.is_separator() {
        AppendMenuW(parent, MF_SEPARATOR, 0, PCWSTR::null())?;
        return Ok(());
    }

    let label = to_utf16(&item.label);
    let label_pcwstr = PCWSTR(label.as_ptr());

    if !item.children.is_empty() {
        // Submenu — recurse and use MF_POPUP.
        let sub = CreatePopupMenu()?;
        for child in &item.children {
            append_item(sub, child, next_id, table)?;
        }
        let mut flags = MF_STRING | MF_POPUP;
        if !item.enabled {
            flags |= MF_GRAYED | MF_DISABLED;
        }
        AppendMenuW(parent, flags, sub.0 as usize, label_pcwstr)?;
    } else {
        let cmd_id = if item.id == "quit" {
            MENU_ID_QUIT
        } else {
            let id = *next_id;
            *next_id = next_id.checked_add(1).unwrap_or(MENU_ID_BASE);
            id
        };
        let mut flags = MF_STRING;
        if !item.enabled {
            flags |= MF_GRAYED | MF_DISABLED;
        }
        if item.checked {
            flags |= MF_CHECKED;
        }
        AppendMenuW(parent, flags, cmd_id as usize, label_pcwstr)?;
        table.insert(cmd_id, item.id.clone());
    }
    Ok(())
}

fn to_utf16(s: &str) -> Vec<u16> {
    OsString::from(s)
        .encode_wide()
        .chain(std::iter::once(0))
        .collect()
}

unsafe fn handle_menu_command(hwnd: HWND, cmd_id: u16) {
    // Recover the portable string id for this Win32 command id. The Quit
    // leaf has a fixed command id and is not always present in the per-paint
    // table, so map it explicitly.
    let logical_id = if cmd_id == MENU_ID_QUIT {
        menu_state::ids::QUIT.to_string()
    } else {
        MENU_ID_TABLE.with(|t| t.borrow().get(&cmd_id).cloned().unwrap_or_default())
    };
    if logical_id.is_empty() {
        return;
    }
    let action = menu_action::resolve(&logical_id);
    tracing::info!(menu_id = %logical_id, action = ?action, "tray menu click");
    dispatch_action(hwnd, action);
}

/// Route a resolved [`MenuAction`] to its handler.
///
/// `Quit` posts `WM_DESTROY` so the message loop drains and exits on the next
/// iteration. The remaining actions need the in-VM control wire (vsock) or a
/// host-side spawn (GitHub device-flow terminal); those land in the
/// vsock-attach phase. Until then they are logged with their resolved type —
/// strictly better than the previous string special-casing, and the same
/// resolver the macOS tray will consume.
///
/// @trace spec:windows-native-tray
fn dispatch_action(hwnd: HWND, action: MenuAction) {
    match &action {
        MenuAction::Quit => unsafe {
            // 783-eeii: recorded before the drain, because the drain is what
            // stops the guest and the enclave — the 2026-08-16 "death 2" was
            // this route, logged as a menu click nobody read as an exit.
            tray_lifecycle_exit(ExitReason::QuitMenu);
            let _ = PostMessageW(hwnd, WM_DESTROY, WPARAM(0), LPARAM(0));
        },
        // Agent selection is fully wired: update the shared menu state so the
        // checkmark moves on the next paint.
        MenuAction::SelectAgent(agent) => {
            if let Ok(mut guard) = MENU_STATE.lock() {
                let state = guard.get_or_insert_with(MenuState::initial);
                if apply_menu_action_state(state, &action) {
                    tracing::info!(?agent, "selected agent updated");
                }
            }
        }
        // The remaining arms are resolved + handled honestly, but their real
        // effect needs plumbing that is not present on Windows yet. Each logs
        // a specific reason rather than faking behaviour (w2 work queue).
        MenuAction::OpenObservatorium
        | MenuAction::OpenOpenCodeWeb
        | MenuAction::ProjectObservatorium { .. }
        | MenuAction::ProjectOpenCodeWeb { .. } => {
            // Order 1713-3v3f: these never open the host's browser. When they
            // land they open in the dev browser (host-browser browser.open, a
            // WSLg container window); until then there is nothing to open.
            tracing::info!(
                ?action,
                "browser action: no URL until the VM + router are up (gui-passthrough pending)"
            );
        }
        MenuAction::Retry => {
            // The message loop spawns the new provisioning task right after
            // this click is dispatched.
            if PROVISIONING_ACTIVE.load(std::sync::atomic::Ordering::SeqCst) {
                tracing::info!("retry ignored: provisioning already active / VM Ready");
            } else {
                tracing::info!("retry requested: re-triggering provisioning");
                RETRY_REQUESTED.store(true, std::sync::atomic::Ordering::SeqCst);
                update_status_text("\u{1F504} Retrying provisioning\u{2026}", hwnd);
            }
        }
        MenuAction::OpenLog => {
            tracing::info!(log = %log_file_path().display(), "opening tray log in Explorer");
            open_log_file();
        }
        // NOTE: there is deliberately NO menu arm for the guest reset — the
        // `reset-guest` leaf was an UNAPPROVED UX surface, removed by
        // operator order 2026-07-22 (tray-ux "UX curation governance").
        // The reset stays reachable via `--reset-guest` (CLI) and the
        // opt-in bounded auto-reset policy, never from a menu click.
        // Attach / Maintain / GitHub-login all open an in-VM PTY. `intent_for_action`
        // picks the `PtyIntent`; `launch_spec` produces the exact forge-wrapped in-VM
        // argv; then we open it in a native Windows terminal via `wsl.exe`.
        MenuAction::Attach { .. } | MenuAction::Maintain { .. } | MenuAction::GithubLogin => {
            if matches!(action, MenuAction::GithubLogin) {
                // windows-260719-2: flip the menu to the transitional
                // "Logging in…" state IMMEDIATELY — a purely local signal,
                // before any wire round-trip (the HMENU rebuilds from
                // MENU_STATE on the next right-click). The confirming probe
                // (fast-poll burst below / LoginStatePush) maps only to
                // LoggedIn/LoggedOut, so a confirmed reply always clears
                // this: success renders logged-in, an invalid/missing token
                // falls back to the actionable GitHub Login leaf.
                if let Ok(mut guard) = MENU_STATE.lock() {
                    let state = guard.get_or_insert_with(MenuState::initial);
                    if state.login == GithubLoginState::LoggedOut {
                        state.login = GithubLoginState::LoggingIn;
                    }
                }
                request_fast_poll_burst(5);
            }
            launch_open_shell_terminal(&action);
        }
        // Order 1719-83po slice 5: the row is an action only while the guest
        // said no login is stored (LoggedOut). Show "Logging in…" at once;
        // the console's exit confirms the outcome (launch_cloudflare_login).
        MenuAction::CloudflareLogin => {
            if let Ok(mut guard) = MENU_STATE.lock() {
                let state = guard.get_or_insert_with(MenuState::initial);
                if state.cloudflare_login == CloudflareLoginState::LoggedOut {
                    state.cloudflare_login = CloudflareLoginState::LoggingIn;
                }
            }
            launch_cloudflare_login();
        }
        MenuAction::CloudOverflow | MenuAction::Inert => {}
    }
}

/// The currently selected coding agent, read from the shared menu state.
/// Defaults to the menu's initial agent if the state is not yet populated.
fn selected_agent() -> SelectedAgent {
    MENU_STATE
        .lock()
        .ok()
        .and_then(|g| g.as_ref().map(|s| s.selected_agent))
        .unwrap_or_else(|| MenuState::initial().selected_agent)
}

/// Open a PTY-opening menu action (Attach / Maintain / GitHub-login) in a native
/// Windows terminal. `intent_for_action` → `launch_spec` resolve the exact
/// forge-wrapped in-VM argv (a project click → `podman exec -it
/// tillandsias-<proj>-forge …`; no project → the bare VM shell), and we hand
/// that argv to `wsl.exe -d <distro> --` inside a terminal window.
///
/// Per the cross-host agreement (tray-convergence-coordination.md: "Transport/UX
/// is per-OS — each tray uses its native terminal affordance; no need to
/// converge"), Windows uses `wsl.exe`'s built-in console↔in-VM-PTY bridge rather
/// than pumping a ConPTY over HvSocket. The *shell argv* is what converges with
/// the macOS Terminal.app path — both land in the same forge-container shell.
///
/// @trace plan/issues/tray-convergence-coordination.md (Open Shell — per-OS terminal, shared argv)
fn launch_open_shell_terminal(action: &MenuAction) {
    // R3: Host-side serialization / safe-queueing of concurrent PTY launch clicks (debounce clicks within 1.5s)
    use std::sync::atomic::{AtomicU64, Ordering};
    static LAST_PTY_LAUNCH_MS: AtomicU64 = AtomicU64::new(0);
    let now_ms = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis() as u64;
    let last = LAST_PTY_LAUNCH_MS.load(Ordering::SeqCst);
    if now_ms.saturating_sub(last) < 1500 {
        tracing::warn!("PTY launch clicked too quickly; ignoring duplicate to prevent race");
        return;
    }
    LAST_PTY_LAUNCH_MS.store(now_ms, Ordering::SeqCst);

    let Some((intent, project)) = intent_for_action(action, selected_agent()) else {
        tracing::warn!(?action, "no PTY intent for action (unexpected in this arm)");
        return;
    };
    // Default geometry until the tray owns a real terminal surface to size from.
    //
    // Hostile project names are REFUSED here (E3, 2026-08-17). launch_spec
    // now emits the project as ONE verbatim argv element (823-u5zf), so the
    // old single-quoted `--cloud '<p>'` breakout is structurally gone; the
    // refusal stays because names come verbatim off disk and it is what keeps
    // every token wt-safe (belt and braces). It deliberately does not
    // sanitize, because a silently rewritten name launches a DIFFERENT
    // project than the one clicked. `tracing::error!` is the loud channel here: this function has no
    // HWND in scope for a balloon, and ERROR relays to tray.log AND the Windows
    // Event Log (source "Tillandsias"), which is the surface a GUI-only user is
    // pointed at by `--logs` and `--diagnose`.
    match launch_pty(&intent, project.as_deref()) {
        Ok(()) => tracing::info!(?intent, project = ?project,
            "opened in-VM PTY in a native terminal (wsl.exe)"),
        Err(err) => tracing::error!(%err, ?intent, project = ?project,
            "failed to open terminal for in-VM PTY"),
    }
}

/// Open an in-VM PTY for `intent` — the launch path with NO GUI in it.
///
/// 945-vpg3. This body used to live inline in `launch_open_shell_terminal`,
/// which meant the ONLY way to launch a forge was to click a tray menu item.
/// A release blessing could therefore smoke every other leg headlessly and had
/// to stop at the forge launch, and the v0.4.260830.5 round did exactly that.
///
/// The split is deliberately placed so that the menu arm and any headless
/// caller run THE SAME CODE from here down. Everything above this line in
/// `launch_open_shell_terminal` is genuinely GUI-only — the double-click
/// debounce and `intent_for_action`, which maps a `MenuAction`. Everything
/// from `launch_spec` onward is host-agnostic and lives here.
///
/// That placement is the point rather than an implementation detail: a
/// headless path that reimplemented argv construction would let a smoke pass
/// while the menu did something else, which is a test of the tester rather
/// than of the client. Errors are RETURNED instead of logged so a caller that
/// is not a tray can set an exit code; the menu arm logs them exactly as
/// before.
pub(crate) fn launch_pty(intent: &PtyIntent, project: Option<&str>) -> Result<(), String> {
    // Hostile project names are REFUSED here (E3, 2026-08-17). launch_spec
    // now emits the project as ONE verbatim argv element (823-u5zf), so the
    // old single-quoted `--cloud '<p>'` breakout is structurally gone; the
    // refusal stays because names come verbatim off disk and it is what keeps
    // every token wt-safe (belt and braces). It deliberately does not
    // sanitize, because a silently rewritten name launches a DIFFERENT
    // project than the one clicked.
    let spec = launch_spec(intent, project, 24, 80)
        .map_err(|refused| format!("refusing to open a PTY: unsafe project name: {refused}"))?;
    // GitHub Login runs the INJECTED wrapper (bare path, zero shell
    // metacharacters): the inline `bash -lc '<script>'` argv had to survive
    // both std::process MSVC quoting AND wt.exe's own re-parse, and arrived
    // mangled (Esmeralda field crash, 2026-08-09). The wrapper also tees all
    // login output to /root/.cache/tillandsias/github-login-last.log so a
    // failure never has to be copied out of a terminal. Written by
    // inject_bootstrap_logic, so provision AND adopt-reconcile deploy it.
    let argv = if matches!(intent, PtyIntent::GithubLogin) {
        vec!["/usr/local/lib/tillandsias/github-login.sh".to_string()]
    } else {
        // 2869-gbh4: the guest launcher learns which Windows host it runs on.
        crate::host_identity::with_env_prefix(&crate::host_identity::env_pairs(), spec.argv.clone())
    };
    let distro = crate::wsl_lifecycle::DISTRO_NAME;
    let title = terminal_title(intent, project);
    // The credential-critical login lane bypasses wt.exe ENTIRELY: two field
    // crashes (Esmeralda, 2026-08-09) reached bash with an unbalanced quote
    // through the wt re-parse chain, and wt offers no verbatim-args contract.
    // The plain-console spawn hands argv straight to CreateProcess — there is
    // no second parser to mangle it.
    //
    // All other lanes now emit verbatim argv vectors (order 823-u5zf) whose
    // tokens are safe for wt.exe re-parsing, so the earlier
    // argv_survives_wt_reparse guard (order 795-zshi) is deleted: it always
    // returned true for the shapes launch_spec actually emits.
    // @trace plan/issues/windows-github-login-blank-terminal-2026-08-09.md
    // ORDER 823-u5zf. RECORD WHICH HOST WAS CHOSEN, because the packet's own
    // closure asks for a lane "OBSERVED opening in Windows Terminal rather than
    // conhost" and until this line there was nothing to observe it WITH.
    //
    // Three observables were tried on yolanda 2026-09-04 and all three are
    // incapable of answering it: counting WindowsTerminal processes (it reuses
    // ONE process, so a new window is a tab and the count never moves);
    // inspecting wsl.exe parentage (a lane into a missing project exits before
    // any child persists); and reading this log, which carried no spawn record
    // at all. So the criterion could only ever be met by a human watching a
    // screen — once, unrepeatably, on one host.
    //
    // One line makes it checkable by any host forever, including headless ones
    // and CI. `terminal=` is the decision, not a paraphrase of it: it is
    // emitted from the SAME branch that selects the spawn, so it cannot drift
    // from what actually ran the way a separate predicate would.
    let terminal = if matches!(intent, PtyIntent::GithubLogin) {
        "conhost"
    } else {
        "windows-terminal"
    };
    tracing::info!(
        %terminal,
        intent = ?intent,
        project = project.unwrap_or("-"),
        "spawning in-VM PTY"
    );
    let spawn_result = if matches!(intent, PtyIntent::GithubLogin) {
        spawn_wsl_console(distro, &argv)
    } else {
        spawn_wsl_terminal(distro, &title, &argv)
    };
    spawn_result.map_err(|err| format!("failed to spawn terminal for in-VM PTY: {err}"))
}

/// Plain-console spawn: `wsl.exe` in its own fresh conhost window, argv passed
/// verbatim via CreateProcess — no wt.exe command-line re-parse in the chain.
/// Used for the login lane; identical to `spawn_wsl_terminal`'s fallback arm.
fn spawn_wsl_console(distro: &str, in_vm_argv: &[String]) -> std::io::Result<()> {
    spawn_wsl_console_child(distro, in_vm_argv).map(|_| ())
}

/// `spawn_wsl_console`, keeping the child so a caller can act when the console's
/// command exits (the Cloudflare login's confirm round, 1719-83po slice 5).
fn spawn_wsl_console_child(
    distro: &str,
    in_vm_argv: &[String],
) -> std::io::Result<std::process::Child> {
    const CREATE_NEW_CONSOLE: u32 = 0x0000_0010;
    // Encoding policy from the shared constructor; the VISIBLE console is the
    // deliberate part here, so no no_window_sync.
    tillandsias_vm_layer::wsl_command_sync()
        .arg("-d")
        .arg(distro)
        .arg("--")
        .args(in_vm_argv)
        .creation_flags(CREATE_NEW_CONSOLE)
        .spawn()
}

/// Order 1719-83po slice 5: open the Cloudflare login in its own console and
/// confirm the outcome on the console's EXIT, not on a timer.
///
/// Like GitHub Login it runs an INJECTED wrapper by bare path
/// (`wsl_lifecycle::CLOUDFLARE_LOGIN_WRAPPER_PATH`) in a plain conhost: the
/// shared `bash -lc '<script>'` intent argv carries quotes and parentheses,
/// which is the shape that arrived mangled on Windows before (Esmeralda,
/// 2026-08-09). A waiter thread holds the child; when it exits, one
/// fast-poll round asks the guest (`refresh_cloudflare_login`) and settles
/// the row. A failed spawn ends the local LoggingIn at once.
fn launch_cloudflare_login() {
    let argv = [crate::wsl_lifecycle::CLOUDFLARE_LOGIN_WRAPPER_PATH.to_string()];
    tracing::info!(
        terminal = "conhost",
        intent = ?PtyIntent::CloudflareLogin,
        project = "-",
        "spawning in-VM PTY"
    );
    match spawn_wsl_console_child(crate::wsl_lifecycle::DISTRO_NAME, &argv) {
        Ok(mut child) => {
            let spawned = std::thread::Builder::new()
                .name("cloudflare-login-wait".into())
                .spawn(move || {
                    let status = child.wait();
                    tracing::info!(?status, "cloudflare login console exited; confirming");
                    request_fast_poll_burst(1);
                });
            if let Err(err) = spawned {
                tracing::warn!(%err, "cloudflare login: no waiter thread; confirming now");
                request_fast_poll_burst(1);
            }
        }
        Err(err) => {
            tracing::error!(%err, "failed to open the Cloudflare login console");
            apply_cloudflare_login(CloudflareLoginState::Unknown);
        }
    }
}

fn terminal_title(intent: &PtyIntent, project: Option<&str>) -> String {
    match (intent, project) {
        (PtyIntent::GithubLogin, _) => "Tillandsias \u{2014} GitHub Login".to_string(),
        (_, Some(p)) => format!("Tillandsias \u{2014} {p}"),
        _ => "Tillandsias shell".to_string(),
    }
}

/// Build the Windows Terminal (`wt.exe`) argv that opens `in_vm_argv` in the VM
/// via `wsl.exe -d <distro> --`, in a titled new tab. Pure + testable; the spawn
/// wrapper feeds this to `wt.exe` (with a bare-console fallback if wt is absent).
fn wt_terminal_argv(distro: &str, title: &str, in_vm_argv: &[String]) -> Vec<String> {
    let mut v = vec![
        // `-w new`: every lane gets its OWN Terminal window. Bare `new-tab`
        // targets the most-recent wt window — the operator's fresh codex
        // lane opened as a tab inside the finished BigPickle terminal and
        // "stole" it (live report 2026-07-23).
        "-w".to_string(),
        "new".to_string(),
        "new-tab".to_string(),
        "--title".to_string(),
        // wt.exe re-parses its entire command line; a title needing quoting
        // bleeds delimiters into the joined `bash -c` string (Esmeralda
        // 2026-08-09). Collapse to a single quote-free token inline.
        {
            let mut out = String::with_capacity(title.len());
            let mut last_dash = false;
            for c in title.chars() {
                if c.is_ascii_alphanumeric() || c == '_' || c == '.' {
                    out.push(c);
                    last_dash = false;
                } else if !last_dash && !out.is_empty() {
                    out.push('-');
                    last_dash = true;
                }
            }
            let trimmed = out.trim_end_matches('-');
            if trimmed.is_empty() {
                "Tillandsias".to_string()
            } else {
                trimmed.to_string()
            }
        },
        "wsl.exe".to_string(),
        "-d".to_string(),
        distro.to_string(),
        "--".to_string(),
    ];
    v.extend(in_vm_argv.iter().cloned());
    v
}

/// Open `in_vm_argv` in a native Windows terminal attached to the WSL2 distro.
/// Prefers Windows Terminal (`wt.exe`, ships with Win11); if it can't be spawned
/// (older host / not installed), falls back to `wsl.exe` in its own new console.
fn spawn_wsl_terminal(distro: &str, title: &str, in_vm_argv: &[String]) -> std::io::Result<()> {
    use std::process::Command;
    // CREATE_NEW_CONSOLE — the fallback `wsl.exe` gets its own console window
    // instead of inheriting the (hidden) tray process console.
    const CREATE_NEW_CONSOLE: u32 = 0x0000_0010;

    match Command::new("wt.exe")
        .args(wt_terminal_argv(distro, title, in_vm_argv))
        .spawn()
    {
        Ok(_) => Ok(()),
        Err(_) => {
            // Fallback: bare `wsl.exe` in a fresh console.
            tillandsias_vm_layer::wsl_command_sync()
                .arg("-d")
                .arg(distro)
                .arg("--")
                .args(in_vm_argv)
                .creation_flags(CREATE_NEW_CONSOLE)
                .spawn()
                .map(|_| ())
        }
    }
}

/// Apply the state-mutating effect of a menu action to the menu state.
/// Currently only agent selection mutates state; returns `true` if `state`
/// changed. Factored out of the global `MENU_STATE` so the rule is unit-testable.
///
/// @trace spec:windows-native-tray
fn apply_menu_action_state(state: &mut MenuState, action: &MenuAction) -> bool {
    match action {
        MenuAction::SelectAgent(agent) if state.selected_agent != *agent => {
            state.selected_agent = *agent;
            true
        }
        _ => false,
    }
}

#[cfg(test)]
mod tests {

    // ── ORDER 2505-lrep: the Cloud menu must leave "(loading repos…)" on its
    // own. Clock and fetcher are injected: `now` is a plain Instant the test
    // advances, the fetcher is a closure returning the reply's confirmation.

    fn signed_in() -> GithubLoginState {
        GithubLoginState::LoggedIn {
            handle: "octocat".into(),
        }
    }

    /// RED (exit criterion 1): login change, then an unconfirmed refresh —
    /// before this packet nothing was scheduled and the menu stayed on
    /// loading until the tray was restarted.
    #[test]
    fn an_unconfirmed_refresh_after_sign_in_schedules_a_retry() {
        let t0 = std::time::Instant::now();
        let mut menu = MenuState::initial();
        let mut retry = CloudRefreshRetry::new();
        apply_login_state(&mut menu, signed_in());
        retry.on_trigger(cloud_answer_owed(&menu), t0);
        let mut calls = 0;
        assert!(cloud_retry_step(&mut retry, &mut menu, t0, |_| {
            calls += 1;
            false
        }));
        assert!(
            !menu.cloud_projects_loaded,
            "still loading after the failure"
        );
        let next = retry
            .next_deadline()
            .expect("an unconfirmed refresh while signed in must schedule a re-ask");
        assert!(next > t0, "with backoff, not a hot loop");
        // Not due before the deadline; due at it.
        assert!(!cloud_retry_step(
            &mut retry,
            &mut menu,
            t0,
            |_| unreachable!()
        ));
        assert!(cloud_retry_step(&mut retry, &mut menu, next, |m| {
            calls += 1;
            apply_cloud_projects_state(m, Vec::new(), true)
        }));
        assert_eq!(calls, 2);
        assert!(
            menu.cloud_projects_loaded,
            "the retry reached the repo list"
        );
        assert!(
            retry.next_deadline().is_none(),
            "answered: nothing more owed"
        );
    }

    /// Bounded: the backoff runs out, it does not poll forever.
    #[test]
    fn the_retry_is_bounded_and_backs_off() {
        let mut now = std::time::Instant::now();
        let mut menu = MenuState::initial();
        let mut retry = CloudRefreshRetry::new();
        apply_login_state(&mut menu, signed_in());
        retry.on_trigger(cloud_answer_owed(&menu), now);
        let mut gaps = Vec::new();
        let mut fetches = 0;
        while let Some(at) = retry.next_deadline() {
            gaps.push(at.saturating_duration_since(now));
            now = at;
            assert!(cloud_retry_step(&mut retry, &mut menu, now, |_| {
                fetches += 1;
                false
            }));
            assert!(fetches < 50, "unbounded retry");
        }
        assert_eq!(fetches, CLOUD_RETRY_BACKOFF.len() + 1);
        assert!(
            gaps.windows(2).all(|w| w[1] >= w[0]),
            "non-decreasing backoff"
        );
    }

    /// GREEN (exit criterion 2): after the budget is spent, the next event
    /// (guest ready, a push frame, a login change) re-asks.
    #[test]
    fn the_next_event_re_asks_after_the_budget_is_spent() {
        let mut now = std::time::Instant::now();
        let mut menu = MenuState::initial();
        let mut retry = CloudRefreshRetry::new();
        apply_login_state(&mut menu, signed_in());
        retry.on_trigger(cloud_answer_owed(&menu), now);
        while let Some(at) = retry.next_deadline() {
            now = at;
            cloud_retry_step(&mut retry, &mut menu, now, |_| false);
        }
        retry.on_trigger(cloud_answer_owed(&menu), now);
        assert_eq!(retry.next_deadline(), Some(now), "an event re-asks at once");
    }

    /// Signed out, or already answered: nothing is owed, nothing is fetched.
    #[test]
    fn nothing_is_owed_when_signed_out_or_answered() {
        let now = std::time::Instant::now();
        let mut menu = MenuState::initial();
        let mut retry = CloudRefreshRetry::new();
        apply_login_state(&mut menu, GithubLoginState::LoggedOut);
        retry.on_trigger(cloud_answer_owed(&menu), now);
        assert!(retry.next_deadline().is_none());
        apply_login_state(&mut menu, signed_in());
        apply_cloud_projects_state(&mut menu, Vec::new(), true);
        retry.on_trigger(cloud_answer_owed(&menu), now);
        assert!(retry.next_deadline().is_none());
    }
    use super::*;

    /// ORDER 1437-3iux S1. Credential Manager's answer maps to the three
    /// host-state-lifecycle tokens: a share present is Verified:KEEP, an
    /// absent or empty one is Absent:REINIT-AT-INIT, and an unreachable store
    /// is Unverified:KEEP. Never a deletion.
    #[test]
    fn soft_reset_disposition_follows_credential_manager() {
        use SoftResetDisposition as D;
        assert_eq!(
            D::from_share_read(&Ok(Some("c2hhcmU=".into()))),
            D::VerifiedKeep
        );
        assert_eq!(
            D::from_share_read(&Ok(Some("  ".into()))),
            D::AbsentReinitAtInit
        );
        assert_eq!(D::from_share_read(&Ok(None)), D::AbsentReinitAtInit);
        assert_eq!(
            D::from_share_read(&Err("CredReadW failed".into())),
            D::UnverifiedKeep
        );
        assert_eq!(D::VerifiedKeep.token(), "Verified:KEEP");
        assert_eq!(D::UnverifiedKeep.token(), "Unverified:KEEP");
        assert_eq!(D::AbsentReinitAtInit.token(), "Absent:REINIT-AT-INIT");
    }

    /// ORDER 1437-3iux S1. Under EVERY disposition the store, all three
    /// Credential Manager targets, the distro and the downloads are on the
    /// PRESERVED side, and nothing preserved is also destroyed.
    #[test]
    fn soft_reset_plan_keeps_operator_data_under_every_disposition() {
        use crate::installation_uuid::{TARGET_NAME, VAULT_ROOT_TOKEN_TARGET, VAULT_SHARE_TARGET};
        for d in [
            SoftResetDisposition::VerifiedKeep,
            SoftResetDisposition::UnverifiedKeep,
            SoftResetDisposition::AbsentReinitAtInit,
        ] {
            let (destroyed, preserved) = soft_reset_plan(d);
            let kept = preserved.join("\n");
            for must in [
                VAULT_SHARE_TARGET,
                VAULT_ROOT_TOKEN_TARGET,
                TARGET_NAME,
                "Vault store",
                "download cache",
                "no wsl --unregister",
                d.token(),
            ] {
                assert!(
                    kept.contains(must),
                    "{d:?}: preserved set must name {must}: {kept}"
                );
            }
            let gone = destroyed.join("\n");
            for never in [
                VAULT_SHARE_TARGET,
                VAULT_ROOT_TOKEN_TARGET,
                TARGET_NAME,
                "Vault store",
                "download cache",
                "unregister",
            ] {
                assert!(
                    !gone.contains(never),
                    "{d:?}: SOFT must not destroy {never}: {gone}"
                );
            }
        }
    }

    /// ORDER 731-eupn, exit criterion 4: "confirmed-empty renders (no repos);
    /// failed-fetch does NOT."
    ///
    /// THESE TWO WERE INDISTINGUISHABLE ON THIS LANE. The wire grew an outcome
    /// discriminator and the macOS and Linux handlers honoured it, but this
    /// crate destructured `CloudRefreshReply { projects, .. }` and threw it
    /// away — so a failed fetch published an empty list and the submenu latched
    /// "(no repos)", a confirmation nobody made.
    #[test]
    fn a_confirmed_empty_answer_latches_loaded() {
        let mut menu = MenuState::initial();
        assert!(!menu.cloud_projects_loaded);
        assert!(apply_cloud_projects_state(&mut menu, Vec::new(), true));
        assert!(
            menu.cloud_projects_loaded,
            "a CONFIRMED empty answer is an answer — the submenu may say (no repos)"
        );
        assert!(menu.cloud_projects.is_empty());
    }

    #[test]
    fn an_unconfirmed_empty_reply_does_not_latch_loaded() {
        let mut menu = MenuState::initial();
        assert!(!apply_cloud_projects_state(&mut menu, Vec::new(), false));
        assert!(
            !menu.cloud_projects_loaded,
            "a FAILED fetch must not flip the submenu to (no repos) — it was never told zero"
        );
    }

    /// And a failure must not DESTROY what the user could already see: wiping
    /// the list to empty would render "(no repos)" by another route.
    #[test]
    fn an_unconfirmed_reply_retains_the_previous_list() {
        let mut menu = MenuState::initial();
        let prior = vec![ProjectEntry {
            name: "hello-world".into(),
            path: "octocat/hello-world".into(),
            ready: false,
            full_name: None,
        }];
        assert!(apply_cloud_projects_state(&mut menu, prior, true));
        assert_eq!(menu.cloud_projects.len(), 1);

        // The fetch breaks mid-session: gh, vault or the proxy path fails.
        assert!(!apply_cloud_projects_state(&mut menu, Vec::new(), false));
        assert_eq!(
            menu.cloud_projects.len(),
            1,
            "the previous list must survive an unconfirmed fetch"
        );
        assert!(menu.cloud_projects_loaded, "and the flag must be untouched");
    }

    /// 731-qth3, the windows half of the macOS 731-m58f defect. This is the
    /// PRODUCTION ordering — LoggedOut, then an empty cloud reply, then
    /// sign-in — not the returning-user ordering that starts from LoggedIn,
    /// where the bug is invisible.
    ///
    /// Hand-falsified: restore the `state == GithubLoginState::LoggedOut`
    /// condition in `apply_login_state` and the final assertion fails with
    /// `cloud_projects_loaded == true`, i.e. the submenu's first visible
    /// render claims "(no repos)" to a user who has repositories.
    #[test]
    fn cloud_reply_received_while_logged_out_does_not_survive_the_next_sign_in() {
        let mut menu = MenuState::initial();

        // 1. A confirmed logged-out observation.
        apply_login_state(&mut menu, GithubLoginState::LoggedOut);
        assert!(
            !menu.cloud_projects_loaded,
            "no cloud answer has been received yet"
        );

        // 2. The push listener's unconditional CloudRefreshRequest answers
        //    while there is no token: an empty list, which latches the flag.
        assert!(apply_cloud_projects_state(&mut menu, Vec::new(), true));
        assert!(
            menu.cloud_projects_loaded,
            "an empty answer is still a confirmed answer while logged out"
        );

        // 3. The user signs in. The previous session's verdict must not
        //    survive the transition.
        apply_login_state(
            &mut menu,
            GithubLoginState::LoggedIn {
                handle: "octocat".into(),
            },
        );
        assert!(
            !menu.cloud_projects_loaded,
            "the first post-login render must be the loading row, not (no repos)"
        );
        assert!(
            menu.cloud_projects.is_empty(),
            "the logged-out list is not this session's list"
        );
    }

    /// The negative control for the reset above: a repeat of the SAME
    /// confirmed state is not a transition and must not discard a live list.
    #[test]
    fn a_repeated_login_state_does_not_discard_the_cloud_list() {
        let mut menu = MenuState::initial();
        let signed_in = GithubLoginState::LoggedIn {
            handle: "octocat".into(),
        };
        apply_login_state(&mut menu, signed_in.clone());
        apply_cloud_projects_state(
            &mut menu,
            vec![ProjectEntry {
                name: "hello-world".into(),
                path: "octocat/hello-world".into(),
                ready: false,
                full_name: None,
            }],
            true,
        );

        apply_login_state(&mut menu, signed_in);

        assert!(
            menu.cloud_projects_loaded,
            "no transition occurred, so the confirmed answer still stands"
        );
        assert_eq!(menu.cloud_projects.len(), 1, "the list must survive");
    }

    /// Order 154 (SC-11): the timer may be dropped only in the state where a
    /// wake would find every fallback gate closed. The false cases are the
    /// negative control — each is a state in which the tick loop still has
    /// real work, so a helper that simply returned `true` (retiring the timer
    /// unconditionally and stalling the fallback polls) fails here.
    ///
    /// ORDER 997-e4v2 removed the third argument. The local-projects
    /// subscription was tracked separately because a healthy stream could
    /// coexist with an engaged legacy-topic fallback, leaving the 10-tick
    /// `EnumerateLocalProjects` poll load-bearing. The Windows tray neither
    /// polls nor subscribes for local projects now, so that state is gone and
    /// its case with it.
    #[test]
    fn tick_timer_is_suppressed_only_when_every_fallback_gate_is_closed() {
        assert!(
            tick_timer_suppressed(true, false),
            "healthy stream, no burst: a wake would do nothing"
        );
        assert!(
            !tick_timer_suppressed(false, false),
            "an unhealthy stream is exactly when the fallback polls own freshness"
        );
        assert!(
            !tick_timer_suppressed(true, true),
            "a user action asked for a confirming round"
        );
    }

    /// ORDER 1032-utne: the Guest health line names its SOURCE and its AGE.
    ///
    /// Pre-fix result, measured against the shipped v56.9.2.1 binary with a
    /// crashloop.state aged five days: `Guest health: healthy` — a bare
    /// verdict, no source, no age, indistinguishable from a live observation.
    /// The file carries no write timestamp of its own, so the age can only
    /// come from its mtime; that is why this reads metadata rather than the
    /// state body.
    ///
    /// @trace order:1032-utne
    #[test]
    fn guest_health_line_names_its_source_and_age() {
        let dir =
            std::env::temp_dir().join(format!("tillandsias-1032-utne-{}", std::process::id()));
        std::fs::create_dir_all(&dir).expect("temp dir");
        let path = dir.join("crashloop.state");
        std::fs::write(
            &path,
            "tillandsias-crashloop-state v1\never_ready 1\nlast_phase ready\n",
        )
        .expect("write state");

        // `now` far ahead of the file's mtime is the aged case. Using the real
        // mtime rather than a fabricated one keeps this honest: the code path
        // under test is the one that reads metadata.
        let written = std::fs::metadata(&path)
            .and_then(|m| m.modified())
            .expect("mtime")
            .duration_since(std::time::UNIX_EPOCH)
            .expect("epoch")
            .as_secs();
        let out = guest_health_lines(&path, written + 5 * 86_400);

        assert!(
            out.starts_with("Guest health:"),
            "the parity surface tests pin this literal; it must survive: {out}"
        );
        assert!(
            out.contains("RECORDED, not observed"),
            "the line must say the verdict is recorded, not observed: {out}"
        );
        assert!(
            out.contains("crashloop.state"),
            "the line must name its source file: {out}"
        );
        assert!(
            out.contains("5d ago"),
            "a five-day-old file must be reported as five days old: {out}"
        );
        assert!(
            out.contains("No live probe was made"),
            "the report must say it cannot contact the guest: {out}"
        );

        // THE PRE-FIX FORM MUST NOT SURVIVE. This is the guard the packet asks
        // for: a bare `Guest health: <verdict>` line, with nothing after the
        // verdict, is exactly what shipped and exactly what misled.
        let first = out.lines().next().unwrap_or_default();
        assert!(
            first != "Guest health: healthy"
                && first != "Guest health: starting"
                && !first.starts_with("Guest health: crash-loop:"),
            "the bare-verdict form is the defect and must not be printable: {first}"
        );

        std::fs::remove_dir_all(&dir).ok();
    }

    /// An absent file reports age UNKNOWN and never a fresh-looking verdict.
    ///
    /// `CrashLoopDetector::load` returns a DEFAULT detector on any read error,
    /// so the absence of state yields a perfectly ordinary verdict. Without
    /// this arm the line would present `starting` for a guest it has never
    /// heard of, with the same confidence as an observation.
    ///
    /// @trace order:1032-utne
    #[test]
    fn absent_state_reports_age_unknown_not_a_fresh_verdict() {
        let path = std::env::temp_dir().join("tillandsias-1032-utne-absent/crashloop.state");
        let _ = std::fs::remove_file(&path);
        let out = guest_health_lines(&path, 1_800_000_000);
        assert!(
            out.contains("age UNKNOWN"),
            "an absent file must say the age is unknown: {out}"
        );
        assert!(
            out.contains("RECORDED, not observed"),
            "and must still refuse to read as an observation: {out}"
        );
    }

    /// The `crash-loop:<subsystem>` token survives VERBATIM inside the framing.
    ///
    /// The grammar `verdict_matches_grammar` describes that token, and the tray
    /// notification path keys on it. Reframing the sentence around the verdict
    /// must not reword the verdict itself.
    ///
    /// @trace order:1032-utne
    #[test]
    fn crash_loop_verdict_is_preserved_verbatim_inside_the_framing() {
        let dir =
            std::env::temp_dir().join(format!("tillandsias-1032-utne-cl-{}", std::process::id()));
        std::fs::create_dir_all(&dir).expect("temp dir");
        let path = dir.join("crashloop.state");
        let mut det = tillandsias_control_wire::crashloop::CrashLoopDetector::with_defaults();
        for i in 0..6u64 {
            det.record_failure(
                tillandsias_control_wire::crashloop::CrashLoopSubsystem::VaultUnseal,
                1_800_000_000 + i,
            );
        }
        det.save(&path).expect("save");

        let out = guest_health_lines(&path, 1_800_000_010);
        assert!(
            out.contains("crash-loop:vault-unseal"),
            "the crash-loop token must appear verbatim, not reworded: {out}"
        );
        assert!(
            tillandsias_control_wire::crashloop::verdict_matches_grammar("crash-loop:vault-unseal"),
            "and must still satisfy the pinned verdict grammar"
        );
        std::fs::remove_dir_all(&dir).ok();
    }

    /// ORDER 823-u5zf: the spawn decision is LOGGED, and the log agrees with
    /// the branch that runs.
    ///
    /// The packet's closure wants a lane observed opening in Windows Terminal
    /// rather than conhost. Three process-level observables cannot answer that
    /// (Windows Terminal reuses one process; a lane into a missing project
    /// leaves no child; the log carried no spawn record), so the criterion was
    /// only ever checkable by a human watching a screen once. The log line
    /// makes it checkable anywhere — and this test makes the LOG honest, which
    /// is the part that would otherwise rot: a `terminal=` string that drifted
    /// from the branch it describes would be worse than no log at all, because
    /// it would be believed.
    ///
    /// Asserted over the production source with comments stripped, so the
    /// explanatory comment above the branch cannot satisfy it.
    ///
    /// @trace order:823-u5zf
    #[test]
    fn the_logged_terminal_matches_the_branch_that_spawns() {
        let source = include_str!("notify_icon.rs");
        let production = source
            .split("#[cfg(test)]")
            .next()
            .expect("the file has a production half");
        let code: String = production
            .lines()
            .filter(|l| !l.trim_start().starts_with("//"))
            .collect::<Vec<_>>()
            .join(
                "
",
            );

        // The label and the spawn must be selected by the SAME predicate.
        let label_arm = code
            .find("let terminal = if matches!(intent, PtyIntent::GithubLogin)")
            .expect("the spawn decision must be labelled for the log");
        let spawn_arm = code
            .find("let spawn_result = if matches!(intent, PtyIntent::GithubLogin)")
            .expect("the spawn must still branch on GithubLogin");
        assert!(
            label_arm < spawn_arm,
            "the log label must be derived from the same predicate as the spawn, \
             immediately before it — otherwise the two can disagree and the log \
             becomes a confident lie about which terminal opened"
        );

        // And the labels must name the two real hosts, not be free text.
        assert!(
            code.contains("\"conhost\"") && code.contains("\"windows-terminal\""),
            "the log must name conhost and windows-terminal explicitly (823-u5zf)"
        );
        assert!(
            code.contains("spawning in-VM PTY"),
            "the spawn record must be emitted, or the closure criterion is \
             unobservable again"
        );
    }

    /// Order 823-u5zf + 836-smm2: launch_spec now emits verbatim argv whose
    /// tokens are safe for wt.exe re-parsing, so all non-login lanes route
    /// through wt.exe unconditionally. This test pins the invariant that makes
    /// argv_survives_wt_reparse (order 795-zshi) dead code.
    ///
    /// @trace plan/issues/windows-github-login-blank-terminal-2026-08-09.md
    #[test]
    fn project_lane_argv_is_wt_safe_and_login_bypasses_wt() {
        fn is_wt_safe(argv: &[String]) -> bool {
            argv.iter().all(|arg| {
                !arg.is_empty()
                    && arg.chars().all(|c| {
                        c.is_ascii_alphanumeric()
                            || matches!(c, '/' | '\\' | '.' | '-' | '_' | ':' | '=')
                    })
            })
        }

        // Drive the REAL builder. The previous revision of this test asserted
        // wt-safety over a hand-written vector whose comment claimed it was
        // what launch_spec emits; nothing called launch_spec, so a regression
        // back to the flattened `bash -lc "<script>"` shape would have left
        // this test green while every lane fell back to conhost again. That is
        // the exact defect 805-ek9e reports, so the test must not be able to
        // miss it.
        let lanes: Vec<(&str, PtyIntent)> = vec![
            ("shell", PtyIntent::Shell),
            ("claude", PtyIntent::Agent(SelectedAgent::Claude)),
            ("codex", PtyIntent::Agent(SelectedAgent::Codex)),
            ("opencode", PtyIntent::Agent(SelectedAgent::OpenCode)),
            // Antigravity and Claude are the two lanes the operator actually
            // failed a device-code login in on 2026-08-17.
            ("antigravity", PtyIntent::Agent(SelectedAgent::Antigravity)),
            // 2063-nfag
            ("copilot", PtyIntent::Agent(SelectedAgent::Copilot)),
            // 2573-lmlb
            ("local-models", PtyIntent::Agent(SelectedAgent::LocalModels)),
        ];
        for (label, intent) in &lanes {
            for project in ["myapp", "8007342/tillandsias"] {
                let argv = launch_spec(intent, Some(project), 24, 80)
                    .unwrap_or_else(|e| panic!("{label}/{project} refused: {e:?}"))
                    .argv;
                assert!(
                    is_wt_safe(&argv),
                    "lane {label} on project {project} builds a wt-unsafe argv, so it                      falls back to conhost and loses paste: {argv:?}"
                );
            }
        }

        // A plain podman argv stays eligible for the wt tab.
        assert!(is_wt_safe(&[
            "podman".to_string(),
            "exec".to_string(),
            "-it".to_string(),
            "tillandsias-proj-forge".to_string(),
            "/bin/bash".to_string(),
        ]));

        // NEGATIVE CONTROL: the legacy flattened shape that caused the
        // regression is NOT what launch_spec emits anymore. If it reappears,
        // this test catches it.
        let legacy_flattened = vec![
            "/bin/bash".to_string(),
            "-lc".to_string(),
            "export HOME=\"${HOME:-/root}\" && exec tillandsias-headless \
             --cloud '8007342/tillandsias' --opencode"
                .to_string(),
        ];
        assert!(
            !is_wt_safe(&legacy_flattened),
            "a quoted inline script must not be emitted by launch_spec"
        );
    }

    /// Order 420: credential-shaped words never survive into the shareable
    /// diagnostics bundle; ordinary text passes through untouched.
    #[test]
    fn redaction_masks_github_and_vault_tokens_only() {
        let line = "auth ok token=ghp_16C7e42F292c6912E7710c838347Ae178B4a done";
        let out = redact_secret_tokens(line);
        assert!(out.contains("[REDACTED]"), "gh token must be masked: {out}");
        assert!(!out.contains("ghp_16C7"), "raw token must be gone");
        assert!(out.starts_with("auth ok"), "context words survive");

        let vault = "vault login hvs.CAESIJlU2v3AbCdEfGh1234567890 succeeded";
        let vout = redact_secret_tokens(vault);
        assert!(vout.contains("[REDACTED]"));
        assert!(!vout.contains("hvs.CAESI"));

        // Innocent text with dots and underscores is untouched, including
        // short "s." words (the length guard prevents false positives).
        let plain = "phase fedora-download attempt 3 took 2.5 s. wsl_lifecycle ok";
        assert_eq!(redact_secret_tokens(plain), plain);
    }

    /// Order 420: the bundle lands at the fixed shareable path with the
    /// schema marker, redacted reason, and the diagnose report embedded.
    #[test]
    fn failure_bundle_writes_redacted_json() {
        let tmp = tempfile::tempdir().expect("tempdir");
        let path = write_failure_diagnostics_bundle_in(
            tmp.path(),
            "start failed; token ghp_16C7e42F292c6912E7710c838347Ae178B4a leaked",
        )
        .expect("bundle should be written");
        assert!(path.ends_with("launch-failure-diagnostics.json"));
        let content = std::fs::read_to_string(&path).expect("bundle readable");
        let json: serde_json::Value = serde_json::from_str(&content).expect("valid JSON");
        assert_eq!(json["schema"], "tillandsias-launch-failure-bundle/v1");
        assert!(json["reason"].as_str().unwrap().contains("[REDACTED]"));
        assert!(!content.contains("ghp_16C7"), "no raw token in the bundle");
        assert!(json["diagnose"]["version"].is_string(), "diagnose embedded");
    }

    /// ORDER 1417-t29c. No code in this file may mutate LOCALAPPDATA: the
    /// bundle test used to redirect it for the whole process while sibling
    /// tests resolved log and state paths under it. Static, because the race
    /// cannot be reproduced on demand; the needles are assembled at runtime
    /// so this test does not match itself.
    #[test]
    fn no_test_mutates_localappdata() {
        let src = include_str!("notify_icon.rs");
        for verb in ["set_var", "remove_var"] {
            let needle = format!("{verb}(\"{}\"", "LOCALAPPDATA");
            assert!(
                !src.contains(&needle),
                "{needle} found: a test mutating this env races every sibling \
                 test that resolves a path under it"
            );
        }
    }

    /// Order 154 slices 2+3: with the headless push sources landed (orders
    /// 230/231 for login/cloud, order 260 for local projects) the listener
    /// subscribes to ALL FOUR push topics. Narrowing this list would
    /// silently regress the dropped topic back to its (now suppressed)
    /// slow-cadence poll; widening it beyond the wire's topics is a compile
    /// error.
    #[test]
    fn subscribe_topics_cover_all_push_topics() {
        assert_eq!(
            vm_status_subscribe_topics(),
            vec![
                tillandsias_control_wire::SubscriptionTopic::VmStatus,
                tillandsias_control_wire::SubscriptionTopic::LoginState,
                tillandsias_control_wire::SubscriptionTopic::CloudProjects,
            ]
        );
    }

    /// SC-07 extension (order 154 slice 2): the slow-cadence login/cloud
    /// polls are fallback-only — suppressed while the push subscription is
    /// healthy, restored when it drops, and force-run during a user-action
    /// fast-poll burst regardless of subscription health.
    #[test]
    fn login_and_cloud_polls_are_fallback_only_when_push_healthy() {
        assert!(
            should_poll_login_and_cloud(false, false),
            "polls must run while the push stream is down"
        );
        assert!(
            !should_poll_login_and_cloud(true, false),
            "polls must be suppressed while the push stream is healthy"
        );
        assert!(
            should_poll_login_and_cloud(true, true),
            "a fast-poll burst must force a confirming round even when healthy"
        );
        assert!(
            should_poll_login_and_cloud(false, true),
            "a fast-poll burst with the stream down must still poll"
        );
    }

    /// ORDER 997-e4v2: the Windows tray never touches the host's ~/src.
    ///
    /// Two separate paths used to feed the Local menu and BOTH are gone: the
    /// host-side scanner, which called `create_dir_all(%USERPROFILE%\src)` on
    /// every start and watched it, and the VM-side wire path (subscribe,
    /// 10-tick EnumerateLocalProjects poll, LocalProjectsPush handler).
    ///
    /// The scanner half is the one worth pinning hardest. It did not merely
    /// READ a host directory — it CREATED one, so a machine that had never
    /// had a ~/src got one from the tray alone. Under the forward-only ruling
    /// (existing trees are ignored and left to rot) creating the root is the
    /// one thing that cannot survive, and a delete-only diff cannot show that
    /// it is absent on purpose.
    ///
    /// Asserted over the PRODUCTION half with comments stripped: the record
    /// comments left at both removal sites name the very things being
    /// forbidden, so a whole-file scan would match the explanation and push a
    /// future reader to delete the record to get back to green.
    #[test]
    fn windows_tray_never_creates_watches_or_polls_the_host_src_tree() {
        let source = include_str!("notify_icon.rs");
        let production = source
            .split("#[cfg(test)]")
            .next()
            .expect("the file has a production half");
        let code: String = production
            .lines()
            .filter(|l| !l.trim_start().starts_with("//"))
            .collect::<Vec<_>>()
            .join(
                "
",
            );

        assert!(
            !code.contains("user_src_dir"),
            "the tray must not resolve, create, or watch the host ~/src tree; \
             Cloud is the only project path (997-e4v2)"
        );
        assert!(
            !code.contains("watch_projects"),
            "the host-side ~/src scanner is gone (997-e4v2)"
        );
        for symbol in [
            "EnumerateLocalProjects",
            "LocalProjectsReply",
            "LocalProjectsPush",
            "LocalProjectEntry",
        ] {
            assert!(
                !code.contains(symbol),
                "the Windows tray must not consume {symbol}; the variant stays \
                 defined on the wire until the coordinated tray window removes \
                 it, but this tray is no longer a consumer (997-e4v2)"
            );
        }
    }

    /// Order 1965-2fk8 (mirrors macOS 1925-tdlv): the push listener delivers
    /// the Vault credentials on every (re)connect BEFORE it subscribes, and
    /// collects the handover on the transition to Ready. SC-07 suppresses the
    /// polls whose fresh connections did both, so a Vault the guest
    /// initialised under a healthy subscription never reached Credential
    /// Manager (v56.11.1.1 cold smoke on yolanda, 2026-11-02).
    #[test]
    fn push_subscription_delivers_and_collects_vault_credentials() {
        // source-pin-ok: the property is placement inside run_vm_status_push_listener, which only the source shows
        let source = include_str!("notify_icon.rs");
        let production = source
            .split("#[cfg(test)]")
            .next()
            .expect("the file has a production half");
        let code: String = production
            .lines()
            .filter(|l| !l.trim_start().starts_with("//"))
            .collect::<Vec<_>>()
            .join("\n");
        let start = code
            .find("async fn run_vm_status_push_listener(")
            .expect("run_vm_status_push_listener exists");
        let body = &code[start..];
        let body = &body[..body.find("\n}\n").expect("function end")];
        let deliver = body
            .find("deliver_credentials_and_check_handover(&mut client)")
            .expect("the push listener must deliver on (re)connect");
        let subscribe = body
            .find("ControlMessage::Subscribe {")
            .expect("the push listener subscribes");
        assert!(
            deliver < subscribe,
            "the delivery must precede the Subscribe"
        );
        // source-pin-ok: the Ready-transition collect inside run_vm_status_push_listener is placement, which only the source shows
        assert!(
            body.contains("collect_vault_handover_on_ready()"),
            "the push listener must collect the handover on the Ready transition"
        );
    }

    /// Order 1965-zrjq: a fake guest for the Ready wait. Acks the Subscribe,
    /// answers the one VmStatusRequest with `reply`, sends `pushes` (an
    /// optional push before the reply first), then holds the stream open.
    async fn fake_status_guest(
        io: tokio::io::DuplexStream,
        early_push: Option<tillandsias_control_wire::VmPhase>,
        reply: tillandsias_control_wire::VmPhase,
        pushes: Vec<tillandsias_control_wire::VmPhase>,
    ) {
        use futures_util::{SinkExt, StreamExt};
        use tillandsias_control_wire::{
            ControlEnvelope, ControlMessage, SubscriptionTopic, WIRE_VERSION,
        };
        type Io = tokio_util::codec::Framed<
            tokio::io::DuplexStream,
            tokio_util::codec::LengthDelimitedCodec,
        >;
        let mut io: Io = tokio_util::codec::Framed::new(
            io,
            tillandsias_control_wire::transport::control_frame_codec(),
        );
        async fn recv(io: &mut Io) -> ControlEnvelope {
            let frame = io.next().await.expect("frame").expect("frame ok");
            tillandsias_control_wire::decode(&frame).expect("decode")
        }
        async fn send(io: &mut Io, seq: u64, body: ControlMessage) {
            let bytes = tillandsias_control_wire::encode(&ControlEnvelope {
                wire_version: WIRE_VERSION,
                seq,
                body,
            })
            .unwrap();
            io.send(bytes.into()).await.unwrap();
        }
        let push = |phase| ControlMessage::VmStatusPush {
            seq: 0,
            phase,
            podman_ready: true,
            last_event: None,
        };
        let env = recv(&mut io).await;
        let ControlMessage::Subscribe { topics } = env.body else {
            panic!("expected Subscribe first, got {:?}", env.body)
        };
        assert!(topics.contains(&SubscriptionTopic::VmStatus));
        send(&mut io, env.seq, ControlMessage::SubscribeAck).await;
        let env = recv(&mut io).await;
        let ControlMessage::VmStatusRequest { seq } = env.body else {
            panic!(
                "expected one VmStatusRequest after the Subscribe, got {:?}",
                env.body
            )
        };
        if let Some(phase) = early_push {
            send(&mut io, 0, push(phase)).await;
        }
        send(
            &mut io,
            env.seq,
            ControlMessage::VmStatusReply {
                seq_in_reply_to: seq,
                phase: reply,
                podman_ready: true,
                last_event: None,
            },
        )
        .await;
        for phase in pushes {
            send(&mut io, 0, push(phase)).await;
        }
        // Hold the stream until the host hangs up. Any frame here is a second
        // request, i.e. a poll, and fails the test through guest.await.
        if let Some(Ok(frame)) = io.next().await {
            let env = tillandsias_control_wire::decode(&frame).expect("decode");
            panic!(
                "the Ready wait sent a frame after its one query: {:?}",
                env.body
            );
        }
    }

    async fn run_ready_wait(
        early_push: Option<tillandsias_control_wire::VmPhase>,
        reply: tillandsias_control_wire::VmPhase,
        pushes: Vec<tillandsias_control_wire::VmPhase>,
    ) -> Result<Result<(), String>, tokio::time::error::Elapsed> {
        let (host, guest) = tokio::io::duplex(1 << 16);
        let guest = tokio::spawn(fake_status_guest(guest, early_push, reply, pushes));
        let mut client = tillandsias_host_shell::vsock_client::Client::from_stream(
            Box::new(host),
            tillandsias_control_wire::transport::Transport::Vsock { cid: 0, port: 0 },
        );
        let got = tokio::time::timeout(
            std::time::Duration::from_millis(500),
            wait_for_vm_ready(&mut client),
        )
        .await;
        drop(client);
        guest.await.expect("fake guest did not panic");
        got
    }

    /// Order 1965-zrjq: Ready arrives as a PUSH after the one query answered
    /// Starting; the wait returns on that event.
    #[tokio::test]
    async fn ready_wait_returns_on_the_ready_push() {
        use tillandsias_control_wire::VmPhase;
        let got = run_ready_wait(None, VmPhase::Starting, vec![VmPhase::Ready]).await;
        assert_eq!(got.ok(), Some(Ok(())));
    }

    /// Order 1965-zrjq: a guest already Ready at subscribe time pushes
    /// nothing (broadcast, no replay); the one query's reply is the answer.
    #[tokio::test]
    async fn ready_wait_returns_when_already_ready() {
        use tillandsias_control_wire::VmPhase;
        let got = run_ready_wait(None, VmPhase::Ready, vec![]).await;
        assert_eq!(got.ok(), Some(Ok(())));
    }

    /// Order 1965-zrjq: a push that lands before the reply is not taken as the
    /// reply, and a later Ready push still ends the wait.
    #[tokio::test]
    async fn ready_wait_tolerates_a_push_before_the_reply() {
        use tillandsias_control_wire::VmPhase;
        let got = run_ready_wait(
            Some(VmPhase::Starting),
            VmPhase::Starting,
            vec![VmPhase::Ready],
        )
        .await;
        assert_eq!(got.ok(), Some(Ok(())));
    }

    /// Order 1965-zrjq: no Ready event means the wait does not return; the
    /// caller's single deadline ends it, and no second request (a poll) is
    /// sent meanwhile: the fake guest panics on any frame after the query.
    #[tokio::test]
    async fn ready_wait_without_a_ready_event_hits_the_deadline() {
        use tillandsias_control_wire::VmPhase;
        let got = run_ready_wait(None, VmPhase::Starting, vec![VmPhase::Starting]).await;
        assert!(got.is_err(), "expected the deadline, got {got:?}");
    }

    /// Order 1965-zrjq: after a successful provision, provision-once holds a
    /// keepalive and collects the first Vault handover BEFORE it exits. It
    /// used to exit at phase=Starting; the guest stopped mid-handover and the
    /// next boot wiped that store (v56.11.1.1 cold smoke, yolanda).
    #[test]
    fn provision_once_collects_the_first_handover_before_exit() {
        // source-pin-ok: the property is ordering inside provision_once, which only the source shows
        let source = include_str!("notify_icon.rs");
        let production = source
            .split("#[cfg(test)]")
            .next()
            .expect("the file has a production half");
        let code: String = production
            .lines()
            .filter(|l| !l.trim_start().starts_with("//"))
            .collect::<Vec<_>>()
            .join("\n");
        let start = code
            .find("pub fn provision_once() -> i32 {")
            .expect("provision_once exists");
        let body = &code[start..];
        let body = &body[..body.find("\n}\n").expect("function end")];
        let ready = body
            .find("\"provision-once: VM Ready\"")
            .expect("the Ready log line");
        let keepalive = body
            .find("spawn_keepalive(")
            .expect("provision-once must hold a keepalive while it waits");
        let collect = body
            .find("collect_first_vault_handover()")
            .expect("provision-once must collect the first handover");
        assert!(ready < keepalive && keepalive < collect);
        // source-pin-ok: the bound around the collect inside provision_once is placement, which only the source shows; the wait itself is driven in the ready_wait tests
        assert!(
            body.contains("tokio::time::timeout("),
            "one deadline bounds the wait, not a poll loop"
        );
    }

    /// SC-07: the steady-state VmStatusRequest poll is fallback-only —
    /// suppressed while the push subscription is healthy, restored the
    /// moment it drops.
    #[test]
    fn vm_status_poll_is_fallback_only_when_push_healthy() {
        assert!(
            should_poll_vm_status(false),
            "poll must run while the push stream is down"
        );
        assert!(
            !should_poll_vm_status(true),
            "poll must be suppressed while the push stream is healthy (SC-07)"
        );
    }

    /// 1919-wpmp: no periodic timer turns the loop any more, so a reset asked
    /// for on a background thread must post to the window.
    #[test]
    fn a_reset_request_from_another_thread_wakes_the_message_loop() {
        use windows::Win32::UI::WindowsAndMessaging::{DestroyWindow, PM_REMOVE, PeekMessageW};
        let hwnd = unsafe { create_message_window() }.expect("a message window");
        let mut msg = MSG::default();
        let woken = |msg: &mut MSG| unsafe {
            PeekMessageW(msg, hwnd, WM_WAKE, WM_WAKE, PM_REMOVE).as_bool()
        };
        assert!(!woken(&mut msg), "nothing was asked yet");
        let handle = HwndHandle(hwnd);
        std::thread::spawn(move || {
            let handle = handle;
            request_guest_reset(handle.0);
        })
        .join()
        .unwrap();
        assert!(woken(&mut msg), "the request posted WM_WAKE");
        assert!(RESET_GUEST_REQUESTED.swap(false, std::sync::atomic::Ordering::SeqCst));
        unsafe {
            let _ = DestroyWindow(hwnd);
        }
    }

    /// Sanity: WM_TRAYICON is in the WM_APP private range so it cannot
    /// collide with system messages.
    #[test]
    fn wm_trayicon_is_in_app_range() {
        // Both are consts, so enforce the invariant at compile time.
        const { assert!(WM_TRAYICON >= WM_APP) };
    }

    /// `describe_wire_error` is the tray-side surface for the convergence
    /// packet's Error{Unsupported,…} replies (5c67ddb9, aeb5499a). Operators
    /// must see the dispatcher's code + message, not a silent fall-through.
    #[test]
    fn describe_wire_error_includes_code_and_message() {
        use tillandsias_control_wire::ErrorCode;
        let s = describe_wire_error(ErrorCode::Unsupported, "variant X not wired on vsock");
        assert!(s.contains("Unsupported"), "code missing: {s}");
        assert!(
            s.contains("variant X not wired on vsock"),
            "message missing: {s}"
        );
    }

    #[test]
    fn describe_wire_error_handles_empty_message() {
        use tillandsias_control_wire::ErrorCode;
        let s = describe_wire_error(ErrorCode::Internal, "");
        assert!(s.contains("Internal"));
        assert!(
            !s.contains(": "),
            "empty message must not leave a dangling colon: {s}"
        );
    }

    /// The `GithubLoginStatusReply` → `GithubLoginState` mapping is the live
    /// GitHub-login gate for the Windows tray (plan
    /// `vault-flow/xplat-gating-parity`). Pin it so the wire→menu contract
    /// can't drift: logged-in carries the handle, logged-out is `LoggedOut`
    /// regardless of a stale handle, and a logged-in reply with no handle is
    /// still logged-in (empty handle) rather than silently dropping to out.
    #[test]
    fn github_login_state_maps_from_reply() {
        assert_eq!(
            github_login_state_from_reply(true, Some("octocat".to_string())),
            GithubLoginState::LoggedIn {
                handle: "octocat".to_string()
            }
        );
        assert_eq!(
            github_login_state_from_reply(false, Some("octocat".to_string())),
            GithubLoginState::LoggedOut
        );
        assert_eq!(
            github_login_state_from_reply(true, None),
            GithubLoginState::LoggedIn {
                handle: String::new()
            }
        );
        assert_eq!(
            github_login_state_from_reply(false, None),
            GithubLoginState::LoggedOut
        );
    }

    /// Pin the `--diagnose --json` schema so support tooling consuming the
    /// machine-readable output never breaks silently. The five tests below
    /// catch (a) renamed / removed top-level keys, (b) renamed / removed
    /// nested `wire.*` keys, (c) the `manifest_pin_x86_64_oci_tar_xz` Option being
    /// (de)serialized in an unexpected way, (d) `recent_log_tail` ceasing to
    /// be an array. A schema change here is a schema change for tooling —
    /// adjust both deliberately together.
    fn baseline_diagnose_report() -> DiagnoseReport {
        DiagnoseReport {
            version: "0.0.0-test",
            build_commit: "deadbeef",
            install_path: "C:\\path\\to\\tillandsias-tray.exe".to_string(),
            // Baseline is degraded (no distro, no wire) -> exit 2.
            exit_code: 2,
            log_path: "C:\\path\\to\\tray.log".to_string(),
            log_size_bytes: None,
            wsl_version: Some("WSL version: 2.7.3.0".to_string()),
            os_version: Some("Microsoft Windows [version 10.0.26200.8524]".to_string()),
            elevated: false,
            wsl_platform: "ok",
            log_exists: false,
            wt_present: true,
            distro: "tillandsias",
            distro_registered: false,
            distro_running: false,
            // 1004-5f7p: the baseline is a degraded guest that never came up,
            // which is exactly the state this field exists to distinguish from
            // one that came up and idled out.
            ready_history: "never-observed-ready",
            release_tag: "v0.0.0",
            manifest_pin_x86_64_oci_tar_xz: Some("abcdef123456".to_string()),
            wire: WireReport {
                reachable: false,
                phase: None,
                podman_ready: None,
                last_event: None,
                error: Some("not provisioned".to_string()),
            },
            guest_version: None,
            guest_wiring: None,
            recent_log_tail: vec![],
        }
    }

    #[test]
    fn diagnose_json_top_level_keys_pinned() {
        let v: serde_json::Value =
            serde_json::to_value(baseline_diagnose_report()).expect("serialize");
        let obj = v.as_object().expect("top-level JSON object");
        for key in [
            "version",
            "build_commit",
            "install_path",
            "exit_code",
            "log_path",
            "log_exists",
            "log_size_bytes",
            "wsl_version",
            "os_version",
            "elevated",
            "wsl_platform",
            "wt_present",
            "distro",
            "distro_registered",
            "distro_running",
            "ready_history",
            "release_tag",
            "manifest_pin_x86_64_oci_tar_xz",
            "wire",
            "recent_log_tail",
            "guest_version",
            "guest_wiring",
        ] {
            assert!(
                obj.contains_key(key),
                "diagnose --json missing top-level key: {key}"
            );
        }
    }

    /// Order 620-duta. The whole value of `guest_wiring` is that it separates
    /// three states the other diagnose fields collapse into one. Pin all
    /// three as DISTINCT serialized values — a field that reported the same
    /// thing for "skipped" and "reinjected" would satisfy "exposes last
    /// reconcile outcome" while answering nothing.
    #[test]
    fn guest_wiring_outcomes_serialize_distinctly() {
        use crate::wsl_lifecycle::{GuestWiringOutcome, GuestWiringRecord};
        let render = |outcome| {
            let mut r = baseline_diagnose_report();
            r.guest_wiring = Some(GuestWiringRecord {
                tray_version: "0.0.0-test".to_string(),
                guest_version_before: Some("0.0.0-old".to_string()),
                outcome,
                ts: "2026-08-12T00:00:00Z".to_string(),
                error: None,
            });
            serde_json::to_value(&r).expect("serialize")["guest_wiring"]["outcome"]
                .as_str()
                .expect("outcome is a string")
                .to_string()
        };
        let skipped = render(GuestWiringOutcome::SkippedVersionMatch);
        let reinjected = render(GuestWiringOutcome::Reinjected);
        let failed = render(GuestWiringOutcome::Failed);
        assert_eq!(skipped, "skipped-version-match");
        assert_eq!(reinjected, "reinjected");
        assert_eq!(failed, "failed");
        assert!(
            skipped != reinjected && reinjected != failed && skipped != failed,
            "the three reconcile outcomes must stay distinguishable in JSON"
        );
    }

    /// A tray that has never reconciled must report `null`, NOT a version
    /// match. Conflating "no record" with "matched, so skipped" would rebuild
    /// the exact ambiguity this field removes — a reader would see a
    /// reassuring "already current" for a guest nothing has ever checked.
    #[test]
    fn absent_guest_wiring_record_is_null_not_a_version_match() {
        let v = serde_json::to_value(baseline_diagnose_report()).expect("serialize");
        assert!(
            v["guest_wiring"].is_null(),
            "an unrecorded reconcile must serialize as null, got {}",
            v["guest_wiring"]
        );
    }

    /// The human renderer must SAY that a skipped reconcile injected nothing.
    /// `guest_version == version` already reads as healthy everywhere else in
    /// the report, so the skipped case is the one an operator will otherwise
    /// misread — as this project did on 2026-08-11 (627-sgtt).
    #[test]
    fn human_render_names_the_skipped_reconcile_as_having_injected_nothing() {
        use crate::wsl_lifecycle::{GuestWiringOutcome, GuestWiringRecord};
        let record = GuestWiringRecord {
            tray_version: "0.4.260810.1".to_string(),
            guest_version_before: Some("0.4.260810.1".to_string()),
            outcome: GuestWiringOutcome::SkippedVersionMatch,
            ts: "2026-08-12T00:00:00Z".to_string(),
            error: None,
        };
        let rendered = format!("{record:?}");
        assert!(
            rendered.contains("SkippedVersionMatch"),
            "the skipped outcome must survive into a renderable form"
        );
        // Negative control: the reinjected record must NOT carry the skipped
        // marker, or the assertion above would pass for every outcome.
        let reinjected = GuestWiringRecord {
            outcome: GuestWiringOutcome::Reinjected,
            ..record
        };
        assert!(!format!("{reinjected:?}").contains("SkippedVersionMatch"));
    }

    #[test]
    fn diagnose_json_wire_object_keys_pinned() {
        let v: serde_json::Value =
            serde_json::to_value(baseline_diagnose_report()).expect("serialize");
        let wire = v
            .get("wire")
            .and_then(|w| w.as_object())
            .expect("wire object");
        for key in ["reachable", "phase", "podman_ready", "last_event", "error"] {
            assert!(
                wire.contains_key(key),
                "diagnose --json wire object missing key: {key}"
            );
        }
    }

    #[test]
    fn diagnose_json_manifest_pin_some_serializes_as_string() {
        let mut r = baseline_diagnose_report();
        r.manifest_pin_x86_64_oci_tar_xz = Some("75200f5752a7".to_string());
        let v: serde_json::Value = serde_json::to_value(r).expect("serialize");
        assert_eq!(
            v["manifest_pin_x86_64_oci_tar_xz"],
            serde_json::Value::String("75200f5752a7".to_string())
        );
    }

    #[test]
    fn diagnose_json_manifest_pin_none_serializes_as_null() {
        let mut r = baseline_diagnose_report();
        r.manifest_pin_x86_64_oci_tar_xz = None;
        let v: serde_json::Value = serde_json::to_value(r).expect("serialize");
        assert_eq!(v["manifest_pin_x86_64_oci_tar_xz"], serde_json::Value::Null);
    }

    /// The `--diagnose` / `--diagnose --json` exit code is a public contract
    /// (0 = fully healthy, 2 = degraded). Pins it so a future refactor cannot
    /// silently flip "degraded" to "ok" or vice-versa for support scripts that
    /// trigger on the exit code (e.g. `scripts/tray-diagnose.ps1`).
    #[test]
    fn exit_code_separates_healthy_converging_and_degraded() {
        // Fully healthy: distro registered AND wire reachable AND phase Ready.
        let mut healthy = baseline_diagnose_report();
        healthy.distro_registered = true;
        healthy.wire = WireReport {
            reachable: true,
            phase: Some("Ready".to_string()),
            podman_ready: Some(true),
            last_event: None,
            error: None,
        };
        assert_eq!(exit_code_from(&healthy), 0, "fully healthy -> 0");

        // Baseline (no distro, no wire) -> 2.
        assert_eq!(exit_code_from(&baseline_diagnose_report()), 2);

        // Distro only (wire still unreachable) -> 2.
        let mut deg = baseline_diagnose_report();
        deg.distro_registered = true;
        assert_eq!(exit_code_from(&deg), 2, "distro only -> 2");

        // Wire reachable but phase != Ready -> CONVERGING, not degraded
        // (order 647-i98k). This assertion used to demand 2, which is the
        // conflation that made a scripted post-install check declare a healthy
        // install broken. Updated rather than deleted: the case still matters,
        // its expected answer changed.
        deg.wire = WireReport {
            reachable: true,
            phase: Some("Starting".to_string()),
            podman_ready: Some(false),
            last_event: None,
            error: None,
        };
        assert_eq!(
            exit_code_from(&deg),
            DIAGNOSE_EXIT_CONVERGING,
            "phase != Ready is converging, not broken"
        );
    }

    /// Pin the EXACT top-level key count of `DiagnoseReport`.
    /// `diagnose_json_top_level_keys_pinned` above is a SUPERSET check
    /// (`contains_key` for each pinned name) — it asserts the schema has
    /// AT LEAST the documented keys. This complement test asserts the
    /// EXACT count. Catches a future field addition that doesn't
    /// update the cheatsheet schema block / tray-diagnose.ps1 / litmus
    /// pin step in lockstep — the "5-touchpoint drift-protection
    /// discipline" from `docs/CONTRIBUTING-WINDOWS.md` becomes
    /// enforceable. Bump this count + the pinned-keys list + the
    /// 4 operator-facing surfaces together when adding a new field.
    #[test]
    fn diagnose_json_top_level_keys_exact_count() {
        let v: serde_json::Value =
            serde_json::to_value(baseline_diagnose_report()).expect("serialize");
        let obj = v.as_object().expect("top-level JSON object");
        assert_eq!(
            obj.len(),
            22,
            "DiagnoseReport should have exactly 22 top-level keys (order 312 added `elevated`, order 323 added `wsl_platform`, windows-260719-4 added `guest_version`, order 620-duta added `guest_wiring`, order 1004-5f7p added `ready_history`); got {}: {:?}",
            obj.len(),
            obj.keys().collect::<Vec<_>>()
        );
    }

    /// `summary_line` must agree with [`exit_code_from`] for every
    /// possible exit-code path. A future refactor that flips the verdict
    /// out of sync (e.g. prints "HEALTHY" while exit_code_from returns 2)
    /// would silently lie to operators; this test catches that pre-build.
    #[test]
    fn summary_line_classifies_exit_code() {
        // Healthy: registered + Ready wire.
        let mut healthy = baseline_diagnose_report();
        healthy.distro_registered = true;
        healthy.wire = WireReport {
            reachable: true,
            phase: Some("Ready".to_string()),
            podman_ready: Some(true),
            last_event: None,
            error: None,
        };
        let s = summary_line(&healthy);
        assert!(
            s.contains("HEALTHY") && s.contains("exit 0"),
            "healthy report -> {s}"
        );

        // Baseline = degraded (no distro, no wire).
        let s = summary_line(&baseline_diagnose_report());
        assert!(
            s.contains("DEGRADED") && s.contains("exit 2"),
            "degraded report -> {s}"
        );

        // ORDER 647-i98k: reachable but non-Ready phase is CONVERGING, not
        // degraded. It used to be exit 2, so a scripted post-install check
        // that branches on the code declared a healthy install broken — the
        // 644-a3wj curl smoke hit exactly that in an 8-second window.
        let mut converging = baseline_diagnose_report();
        converging.distro_registered = true;
        converging.wire = WireReport {
            reachable: true,
            phase: Some("Starting".to_string()),
            podman_ready: Some(false),
            last_event: None,
            error: None,
        };
        let s = summary_line(&converging);
        assert!(
            s.contains("CONVERGING") && s.contains(&format!("exit {DIAGNOSE_EXIT_CONVERGING}")),
            "reachable-but-not-Ready -> {s}"
        );
        assert!(
            !s.contains("DEGRADED"),
            "converging must not read as broken — that conflation is the defect: {s}"
        );
        assert_eq!(exit_code_from(&converging), DIAGNOSE_EXIT_CONVERGING);
    }

    /// ORDER 647-i98k. The three verdicts must stay DISTINCT, and the
    /// unreachable case must NOT drift into the converging one.
    ///
    /// That restraint is the load-bearing half. An unreachable wire is
    /// indistinguishable at probe time from a genuinely broken one, and calling
    /// it converging would trade a false "broken" for a false "not ready yet" —
    /// the worse error, because it tells automation to keep waiting on
    /// something that will never arrive.
    #[test]
    fn diagnose_exit_codes_separate_converging_from_broken() {
        // Built from the baseline each time rather than cloned: DiagnoseReport
        // is not Clone, and deriving it on a production struct to save four
        // lines in a test is the wrong direction of dependency.
        let case = |registered: bool, wire: WireReport| {
            let mut r = baseline_diagnose_report();
            r.distro_registered = registered;
            r.wire = wire;
            r
        };
        let ready = || WireReport {
            reachable: true,
            phase: Some("Ready".to_string()),
            podman_ready: Some(true),
            last_event: None,
            error: None,
        };
        let mid_phase = || WireReport {
            reachable: true,
            phase: Some("Connecting".to_string()),
            podman_ready: Some(false),
            last_event: None,
            error: None,
        };

        assert_eq!(exit_code_from(&case(true, ready())), 0);

        // Converging: the guest ANSWERED and named an unfinished phase.
        assert_eq!(
            exit_code_from(&case(true, mid_phase())),
            DIAGNOSE_EXIT_CONVERGING
        );

        // NEGATIVE CONTROL 1 — unreachable wire stays DEGRADED. This is the
        // exact shape of the reported incident (WSA 10060, phase None), and it
        // deliberately does NOT get the converging code.
        assert_eq!(
            exit_code_from(&case(
                true,
                WireReport {
                    reachable: false,
                    phase: None,
                    podman_ready: None,
                    last_event: None,
                    error: Some("WSA_ERROR(10060)".to_string()),
                }
            )),
            2,
            "an unreachable wire is not knowably converging"
        );

        // NEGATIVE CONTROL 2 — no distro registered is terminal. Nothing is
        // converging when there is nothing to converge.
        assert_eq!(exit_code_from(&case(false, mid_phase())), 2);
    }

    #[test]
    fn diagnose_json_recent_log_tail_is_array() {
        let mut r = baseline_diagnose_report();
        r.recent_log_tail = vec!["line one".to_string(), "line two".to_string()];
        let v: serde_json::Value = serde_json::to_value(r).expect("serialize");
        let tail = v["recent_log_tail"]
            .as_array()
            .expect("recent_log_tail array");
        assert_eq!(tail.len(), 2);
        assert_eq!(tail[0], serde_json::Value::String("line one".to_string()));
    }

    /// `--version` / `-V` must report the same WORKSPACE_VERSION string
    /// the diagnose JSON's `version` field uses, plus the build_commit
    /// so an operator who runs `--version` then `--diagnose --json` sees
    /// the same identifier in both. Pinned because the three places a
    /// user can ask "what version am I running?" should be self-consistent.
    #[test]
    fn version_line_uses_workspace_version_and_commit() {
        let line = version_line();
        assert!(
            line.contains(env!("WORKSPACE_VERSION")),
            "version line missing WORKSPACE_VERSION: {line}"
        );
        assert!(
            line.contains(env!("BUILD_COMMIT_SHA")),
            "version line missing BUILD_COMMIT_SHA: {line}"
        );
        assert!(
            line.starts_with("tillandsias-tray "),
            "version line should start with binary name: {line}"
        );
        // Guard against the static-Cargo.toml regression class.
        assert!(
            !line.contains("0.1.0 ("),
            "version line still reporting CARGO_PKG_VERSION shape: {line}"
        );
    }

    /// `first_line` is the pure half of `sniff_wsl_version`. Pin all the
    /// edge cases (empty / leading-blank / leading-whitespace / multi-line /
    /// no-newline) so a future refactor can't silently flip semantics that
    /// the cheatsheet's "first non-empty line, trimmed" promise relies on.
    #[test]
    fn the_windows_version_is_read_from_the_system_cmd() {
        let cmd = system32_cmd().expect("a Windows host has cmd.exe");
        assert!(cmd.is_absolute(), "{cmd:?}");
        let version = sniff_windows_version().expect("a version");
        assert!(version.contains("Windows"), "{version}");
    }

    #[test]
    fn first_line_handles_all_cases() {
        // Empty input.
        assert_eq!(first_line(""), None);
        // Only whitespace + newlines.
        assert_eq!(first_line("   \n\n  \n"), None);
        // Simple multi-line: returns the first non-empty.
        assert_eq!(
            first_line("WSL version: 2.7.3.0\nKernel: 6.6\n"),
            Some("WSL version: 2.7.3.0".to_string())
        );
        // Leading blank lines: skip to first non-empty.
        assert_eq!(
            first_line("\n\n  \nVersion WSL : 2.7.3.0\n"),
            Some("Version WSL : 2.7.3.0".to_string())
        );
        // Leading whitespace on the first non-empty line: trimmed.
        assert_eq!(
            first_line("   trimmed line\nsecond line"),
            Some("trimmed line".to_string())
        );
        // No newline: whole input is the first line.
        assert_eq!(first_line("single line"), Some("single line".to_string()));
        // BOM tolerance: U+FEFF is the byte-order mark. Older WSL builds emit
        // it in UTF-16 LE before the actual first line; first_line strips it
        // explicitly (via trim_start_matches('\u{FEFF}')) before whitespace
        // trim, because str::trim alone does NOT strip U+FEFF (it's Cf
        // Format, not Unicode White_Space).
        assert_eq!(
            first_line("\u{FEFF}WSL version: 2.7.3.0"),
            Some("WSL version: 2.7.3.0".to_string())
        );
    }

    /// Tray.log rotation kicks in strictly ABOVE the threshold so the
    /// boundary case (file exactly at threshold) doesn't churn the
    /// backup. Pin these 4 cases so a future refactor that flips to `>=`
    /// surfaces here pre-build instead of as surprising rotation behavior
    /// in the field.
    #[test]
    fn should_rotate_log_at_threshold_boundary() {
        // Empty file: nothing to rotate.
        assert!(!should_rotate_log(0, TRAY_LOG_MAX_BYTES));
        // Below threshold: no rotation.
        assert!(!should_rotate_log(
            TRAY_LOG_MAX_BYTES - 1,
            TRAY_LOG_MAX_BYTES
        ));
        // Exactly at threshold: no rotation (strict `>` semantics).
        assert!(!should_rotate_log(TRAY_LOG_MAX_BYTES, TRAY_LOG_MAX_BYTES));
        // Above threshold: rotate.
        assert!(should_rotate_log(
            TRAY_LOG_MAX_BYTES + 1,
            TRAY_LOG_MAX_BYTES
        ));
        // Order-of-magnitude over: rotate.
        assert!(should_rotate_log(
            TRAY_LOG_MAX_BYTES * 100,
            TRAY_LOG_MAX_BYTES
        ));
        // Sanity-check the threshold itself: 5 MiB matches what
        // init_tracing's docblock + the cheatsheet promise.
        assert_eq!(TRAY_LOG_MAX_BYTES, 5 * 1024 * 1024);
    }

    /// `compose_tooltip` is the pure formatter for the tray's mouseover
    /// tooltip. Pin: includes "Tillandsias" prefix + version; when status
    /// is empty produces a version-only single-line tooltip; when status
    /// is non-empty joins with a newline. szTip is 128 chars in
    /// NOTIFYICONDATAW; this format is well within bounds for any realistic
    /// version + status combo.
    #[test]
    fn compose_tooltip_includes_version_and_status() {
        // Version-only (initial tray setup before any status update).
        assert_eq!(
            compose_tooltip("0.2.260528.1", ""),
            "Tillandsias 0.2.260528.1"
        );
        // Version + status (live tray after update_status_text).
        let with_status = compose_tooltip(
            "0.2.260528.1",
            "\u{1F7E0} Reconnecting to your workspace\u{2026}",
        );
        assert!(
            with_status.starts_with("Tillandsias 0.2.260528.1"),
            "tooltip should start with name + version: {with_status}"
        );
        assert!(
            with_status.contains('\n'),
            "tooltip should separate version and status with a newline: {with_status}"
        );
        assert!(
            with_status.ends_with("\u{1F7E0} Reconnecting to your workspace\u{2026}"),
            "tooltip should end with the status text verbatim: {with_status}"
        );
        // Length sanity: realistic worst-case fits within szTip's 128 u16.
        let realistic_max = compose_tooltip(
            "0.2.260528.1",
            "\u{1F7E2} Ready \u{00B7} forge-something-with-a-longish-name created",
        );
        assert!(
            realistic_max.encode_utf16().count() < 128,
            "tooltip should fit szTip's 128-u16 buffer: {} chars",
            realistic_max.encode_utf16().count()
        );
    }

    /// `select_log_tail` is the pure half of `--logs --tail N`. Pin all
    /// four edge cases (no tail, normal tail, tail > len, tail == 0) so a
    /// future refactor can't silently flip semantics that the CLI
    /// promises in its `--help` text.
    #[test]
    fn select_log_tail_handles_all_cases() {
        let content = "a\nb\nc\nd\ne";

        // tail = None: all lines.
        assert_eq!(
            select_log_tail(content, None),
            vec!["a", "b", "c", "d", "e"]
        );

        // tail = Some(2): last 2 lines.
        assert_eq!(select_log_tail(content, Some(2)), vec!["d", "e"]);

        // tail > len: all lines (saturating_sub guards against underflow).
        assert_eq!(
            select_log_tail(content, Some(100)),
            vec!["a", "b", "c", "d", "e"]
        );

        // tail = Some(0): no lines.
        let empty: Vec<&str> = vec![];
        assert_eq!(select_log_tail(content, Some(0)), empty);

        // Empty content: no lines regardless of tail.
        assert_eq!(select_log_tail("", None), empty);
        assert_eq!(select_log_tail("", Some(5)), empty);
    }

    /// `--help` / `-h` must document every CLI mode by its exact flag name.
    /// A future mode added without a help entry surfaces here pre-build
    /// rather than being discovered field-side as undocumented.
    #[test]
    fn help_text_documents_all_cli_modes() {
        let text = help_text();
        for flag in [
            "--provision-once",
            "--reset-state",
            "--reset-guest",
            "--status-once",
            "--diagnose",
            "--json",
            "--logs",
            "--tail",
            "--bak",
            "--help",
            "-h",
            "--version",
            "-V",
            // OPTIONS (modify GUI mode):
            "--no-provision",
        ] {
            assert!(
                text.contains(flag),
                "help text missing CLI flag {flag}:\n{text}"
            );
        }
        // ENVIRONMENT section: every operator-relevant env var the tray honors
        // must be documented here so a future addition without docs surfaces
        // at this pin instead of as undiscoverable-in-the-field.
        for env_var in [
            "RUST_LOG",
            "TILLANDSIAS_NO_PROVISION",
            "BUILD_COMMIT_SHA_OVERRIDE",
            "TILLANDSIAS_DESTRUCTIVE_RESET_OK",
        ] {
            assert!(
                text.contains(env_var),
                "help text missing ENVIRONMENT entry {env_var}"
            );
        }
        // Section headers (lock the multi-section structure).
        for section in [
            "USAGE:",
            "MODES:",
            "OPTIONS",
            "ENVIRONMENT:",
            "OUTPUT NOTE:",
        ] {
            assert!(
                text.contains(section),
                "help text missing section header {section}"
            );
        }
        // 802-fbkg: the OUTPUT NOTE must be CORRECT, not merely PRESENT.
        //
        // The header check above passed for a year while the note prescribed the
        // one capture pattern that silently fails. A pinned-but-wrong note is
        // indistinguishable from a pinned-and-right one — the order-531 shape in
        // documentation form — so presence was never the property worth asserting.
        //
        // Measured on the shipped v0.4.260830.5 binary, four probes, one host:
        //   A  $exe --diagnose --json > out.json    -> $LASTEXITCODE EMPTY, 0 bytes
        //   B  $exe --diagnose --json | Out-String  -> exit 2, 2910 chars
        //   C  Start-Process -Wait -PassThru -Redirect -> exit 2, 2854 bytes
        //   D  cmd.exe /c "$exe ... > out.json 2>nul"  -> exit 2, 2854 bytes
        // A was what the note told support scripts they MUST use. The binary is
        // GUI-subsystem, so PowerShell does not wait on it; a bare redirect
        // returns before the child writes and records no status. B works only
        // because reading a pipeline to EOF incidentally waits.
        //
        // So the note must name a WAITING construct. This asserts that at least
        // one wrapper token survives, which is the property that was violated.
        assert!(
            text.contains("cmd.exe /c") || text.contains("Start-Process"),
            "the OUTPUT NOTE must name a construct that WAITS for the \
             GUI-subsystem child (cmd.exe /c or Start-Process -Wait). Without \
             one, the prescribed pattern yields an empty exit code and a 0-byte \
             file, which reads as success (802-fbkg)."
        );
        // And it must not quietly return to prescribing the bare redirect as the
        // required pattern: the failure mode is the word MUST attached to it.
        assert!(
            !text.contains("MUST redirect to a file"),
            "the OUTPUT NOTE prescribes a bare file redirect again — that is the \
             802-fbkg defect returning; a bare redirect does not wait."
        );
        // Exit-code contract is part of the CLI promise — pin it.
        for exit_code_marker in [
            "Exit: 0",
            "1 = failed",
            "2 = reachable-not-Ready",
            "2 degraded",
        ] {
            assert!(
                text.contains(exit_code_marker),
                "help text missing exit-code marker {exit_code_marker}"
            );
        }
        // Pointer to the canonical cheatsheet.
        assert!(
            text.contains("cheatsheets/runtime/windows-tray-diagnostics.md"),
            "help text missing cheatsheet pointer"
        );
        // Trailing newline so consumers can `print!(help_text())`.
        assert!(text.ends_with('\n'), "help text missing trailing newline");
    }

    fn baseline_status_report() -> StatusReport {
        StatusReport {
            reachable: false,
            wire_version: None,
            phase: None,
            podman_ready: None,
            last_event: None,
            error: Some("not provisioned".to_string()),
            exit_code: 1,
        }
    }

    /// Pin the `--status-once --json` top-level key set so a future refactor
    /// that drops or renames a field surfaces here, not at the support-tooling
    /// step. Mirrors `diagnose_json_top_level_keys_pinned` for the StatusReport
    /// shape. Bound by `litmus:windows-tray-diagnose-cli-surface`.
    #[test]
    fn status_once_json_keys_pinned() {
        let v: serde_json::Value =
            serde_json::to_value(baseline_status_report()).expect("serialize");
        let obj = v.as_object().expect("top-level JSON object");
        for key in [
            "reachable",
            "wire_version",
            "phase",
            "podman_ready",
            "last_event",
            "error",
            "exit_code",
        ] {
            assert!(
                obj.contains_key(key),
                "status-once --json missing top-level key: {key}"
            );
        }
    }

    /// `status_summary_line` must agree with [`status_exit_code`] for
    /// every possible exit-code path (0 = Ready, 2 = reachable-not-Ready,
    /// 1 = unreachable). Same shape as `summary_line_classifies_exit_code`
    /// for `--diagnose`; pinning the status-mode footer keeps the two
    /// summary-helper patterns symmetric. A refactor that flips one
    /// without the other surfaces here pre-build.
    #[test]
    fn status_summary_line_classifies_exit_code() {
        // Ready (exit 0).
        let mut r = baseline_status_report();
        r.reachable = true;
        r.phase = Some("Ready".to_string());
        let s = status_summary_line(&r);
        assert!(s.contains("READY") && s.contains("exit 0"), "Ready -> {s}");
        // Reachable-not-Ready (exit 2).
        r.phase = Some("Starting".to_string());
        let s = status_summary_line(&r);
        assert!(
            s.contains("REACHABLE-NOT-READY") && s.contains("exit 2"),
            "non-Ready phase -> {s}"
        );
        // Unreachable (exit 1). Baseline has reachable=false.
        let s = status_summary_line(&baseline_status_report());
        assert!(
            s.contains("UNREACHABLE") && s.contains("exit 1"),
            "unreachable -> {s}"
        );
    }

    /// `--status-once` exit-code contract (independent of the `--diagnose`
    /// matrix; same semantics as the human-mode bash-script consumer expects):
    /// 0 = Ready, 2 = reachable-but-not-Ready, 1 = unreachable. Pins the
    /// matrix so a refactor can't silently flip the codes for the support
    /// scripts that branch on them.
    #[test]
    fn status_once_exit_codes() {
        // Unreachable → 1.
        let mut r = baseline_status_report();
        assert_eq!(status_exit_code(&r), 1, "unreachable -> 1");

        // Reachable, phase Ready → 0.
        r.reachable = true;
        r.phase = Some("Ready".to_string());
        assert_eq!(status_exit_code(&r), 0, "Ready -> 0");

        // Reachable, phase non-Ready → 2.
        r.phase = Some("Starting".to_string());
        assert_eq!(status_exit_code(&r), 2, "non-Ready phase -> 2");

        // Reachable, phase absent (e.g. unexpected reply variant) → 1.
        r.phase = None;
        assert_eq!(status_exit_code(&r), 1, "reachable but no phase -> 1");
    }

    /// The chip composer appends a non-empty `last_event` after a Unicode
    /// MIDDLE DOT so the user sees in-VM activity in the tray. `None` or
    /// whitespace-only events leave the base phase line untouched.
    #[test]
    fn compose_chip_text_appends_last_event() {
        // None → bare base.
        assert_eq!(
            compose_chip_text("\u{1F7E2} Ready", None),
            "\u{1F7E2} Ready"
        );
        // Empty / whitespace → bare base (don't print a dangling separator).
        assert_eq!(
            compose_chip_text("\u{1F7E2} Ready", Some("")),
            "\u{1F7E2} Ready"
        );
        assert_eq!(
            compose_chip_text("\u{1F7E2} Ready", Some("   ")),
            "\u{1F7E2} Ready"
        );
        // Some(non-empty) → "<base> · <evt>".
        let out = compose_chip_text("\u{1F7E2} Ready", Some("forge-foo created"));
        assert!(out.starts_with("\u{1F7E2} Ready"));
        assert!(out.contains('\u{00B7}'));
        assert!(out.ends_with("forge-foo created"));
    }

    /// The manifest-pin parser reads `"x86_64.tar" = "<sha>"` out of the
    /// `[output.expected_rootfs_sha]` table — the actual shape recipe-publish
    /// emits — and returns the first 12 hex chars.
    #[test]
    fn parses_quoted_key_sha_form() {
        let manifest = r#"
[output.expected_rootfs_sha]
"x86_64.tar"  = "a28cabe7c9dfcf58e8a2c63d1885d968c5abbc4719c7e89152d4c5e492d38e99"
"aarch64.tar" = "a8435ed1a0c9294e9ca9f060eaacc3f059662908040037dec330d71a1b5f3028"
"#;
        assert_eq!(
            parse_rootfs_sha_pin(manifest, "x86_64.tar"),
            Some("a28cabe7c9df".to_string())
        );
    }

    /// Tolerate the bare-key form too (TOML accepts unquoted keys with only
    /// `[A-Za-z0-9_-]` plus dots; future manifest authors might drop the
    /// quotes on the simple arch keys).
    #[test]
    fn parses_bare_key_sha_form() {
        let manifest =
            "x86_64.tar  = \"a28cabe7c9dfcf58e8a2c63d1885d968c5abbc4719c7e89152d4c5e492d38e99\"\n";
        assert_eq!(
            parse_rootfs_sha_pin(manifest, "x86_64.tar"),
            Some("a28cabe7c9df".to_string())
        );
    }

    /// `"pending-ci"` (or any non-hex placeholder) MUST NOT parse as a pin —
    /// the report should show "(not found / parse skipped)" instead of printing
    /// garbage. The `>= 12 hex chars` gate makes this safe by construction.
    #[test]
    fn refuses_placeholder_pending_ci() {
        let manifest = r#"
[output.expected_rootfs_sha]
"x86_64.tar" = "pending-ci"
"#;
        assert!(parse_rootfs_sha_pin(manifest, "x86_64.tar").is_none());
    }

    /// Pin the wire-unreachable chip text so a future refactor (emoji swap,
    /// wording edit, localization) can't silently break the cross-tray UX
    /// parity invariant. Identical-named to macOS slice 23 (`cbeedb4a`); same
    /// three assertions — byte sequence, total length, leading codepoint.
    #[test]
    fn wire_unreachable_chip_text_pinned() {
        // windows-260722-5 curated wording (Tlatoāni-approved 'Workspace'
        // family; tray-ux governance): transient auto-reconnect state,
        // ORANGE. Keep byte-identical with the macOS pin.
        assert_eq!(
            WIRE_UNREACHABLE_CHIP_TEXT,
            "\u{1F7E0} Reconnecting to your workspace\u{2026}"
        );
        assert_eq!(
            WIRE_UNREACHABLE_CHIP_TEXT.chars().next(),
            Some('\u{1F7E0}'),
            "first char must be U+1F7E0 LARGE ORANGE CIRCLE (transient, not the red terminal state)"
        );
    }

    /// Cloud `ProjectEntry.path` is the `owner/repo` slug (per its doc) so the
    /// menu's cloud-projects submenu shows a stable, gh-style identifier.
    #[test]
    fn cloud_entry_maps_to_owner_repo_slug() {
        let entry = tillandsias_control_wire::CloudProjectEntry {
            label: "my project".to_string(),
            owner: "8007342".to_string(),
            repo: "tillandsias".to_string(),
            default_branch: "main".to_string(),
        };
        let mapped = cloud_entry_to_menu(&entry);
        assert_eq!(mapped.name, "my project");
        assert_eq!(mapped.path, "8007342/tillandsias");
        assert!(!mapped.ready, "cloud projects have no in-VM forge yet");
    }

    /// The live status line distinguishes VM phases + podman readiness, so the
    /// shared `ids::STATUS` chip reflects real VM health (Ready vs podman-starting
    /// vs draining/failed) rather than a single static "Ready".
    #[test]
    fn vm_phase_status_text_reflects_phase_and_podman() {
        use tillandsias_control_wire::VmPhase;
        assert!(vm_phase_status_text(VmPhase::Ready, true).contains("Ready"));
        // Ready-with-podman is visibly distinct from Ready-without-podman.
        assert_ne!(
            vm_phase_status_text(VmPhase::Ready, true),
            vm_phase_status_text(VmPhase::Ready, false)
        );
        assert!(
            vm_phase_status_text(VmPhase::Draining, true)
                .to_lowercase()
                .contains("drain")
        );
        assert!(
            vm_phase_status_text(VmPhase::Failed, false)
                .to_lowercase()
                .contains("fail")
        );
    }

    /// The log file lives under `…\tillandsias\logs\tray.log` so "Open Log" and
    /// `init_tracing` agree on a single fixed path.
    #[test]
    fn log_file_path_is_under_tillandsias_logs() {
        let p = log_file_path();
        assert_eq!(p.file_name().unwrap(), "tray.log");
        let parent = p.parent().unwrap();
        assert_eq!(parent.file_name().unwrap(), "logs");
        assert_eq!(parent.parent().unwrap().file_name().unwrap(), "tillandsias");
    }

    /// The Open-Shell terminal argv runs the resolved in-VM argv verbatim under
    /// `wsl.exe -d <distro> --` in a titled tab — the forge-wrapped command (the
    /// part that converges with the macOS Terminal.app path) is preserved intact.
    #[test]
    fn github_login_terminal_title_is_explicit() {
        assert_eq!(
            terminal_title(&PtyIntent::GithubLogin, None),
            "Tillandsias \u{2014} GitHub Login"
        );
        assert_eq!(terminal_title(&PtyIntent::Shell, None), "Tillandsias shell");
        assert_eq!(
            terminal_title(&PtyIntent::Shell, Some("foo")),
            "Tillandsias \u{2014} foo"
        );
    }

    /// The `--title` argument to wt.exe must always be a single quote-free
    /// token. After 836-smm2 the sanitization is inlined in wt_terminal_argv;
    /// this test pins the invariant through that function.
    #[test]
    fn wt_terminal_title_is_always_safe() {
        for raw in [
            "Tillandsias \u{2014} GitHub Login",
            "Tillandsias \u{2014} foo",
            "Tillandsias shell",
            "has \"quotes\" & specials;|",
            "\u{2014}\u{2014}",
            "",
        ] {
            let argv = wt_terminal_argv("distro", raw, &["cmd".to_string()]);
            let title_idx = argv.iter().position(|a| a == "--title").unwrap() + 1;
            let title = &argv[title_idx];
            assert!(
                title
                    .chars()
                    .all(|c| c.is_ascii_alphanumeric() || "-_.".contains(c)),
                "title from {raw:?} contains a quoting-hazard char: {title:?}"
            );
        }
    }

    #[test]
    fn wt_terminal_argv_wraps_in_vm_argv_under_wsl() {
        let in_vm = vec![
            "podman".to_string(),
            "exec".to_string(),
            "-it".to_string(),
            "tillandsias-foo-forge".to_string(),
            "bash".to_string(),
            "-l".to_string(),
        ];
        let argv = wt_terminal_argv("tillandsias", "Tillandsias \u{2014} foo", &in_vm);
        assert_eq!(
            argv,
            vec![
                "-w",
                "new",
                "new-tab",
                "--title",
                // Sanitized to a single ASCII token: wt.exe re-parses its
                // command line, and a title that needs quoting bleeds quote
                // characters into the joined `bash -c` string (2026-08-09).
                "Tillandsias-foo",
                "wsl.exe",
                "-d",
                "tillandsias",
                "--",
                "podman",
                "exec",
                "-it",
                "tillandsias-foo-forge",
                "bash",
                "-l",
            ]
        );
        // The `--` separator must precede the in-VM argv so wsl.exe runs it in
        // the guest rather than parsing it as wsl options.
        let sep = argv.iter().position(|a| a == "--").unwrap();
        assert_eq!(&argv[sep + 1..sep + 2], &["podman"]);
    }

    #[test]
    fn select_agent_updates_state_idempotently() {
        use tillandsias_host_shell::menu_state::SelectedAgent;
        let mut state = MenuState::initial();
        assert_eq!(state.selected_agent, SelectedAgent::Claude); // initial

        // Selecting a different agent mutates state.
        assert!(apply_menu_action_state(
            &mut state,
            &MenuAction::SelectAgent(SelectedAgent::Codex)
        ));
        assert_eq!(state.selected_agent, SelectedAgent::Codex);

        // Re-selecting the same agent is a no-op.
        assert!(!apply_menu_action_state(
            &mut state,
            &MenuAction::SelectAgent(SelectedAgent::Codex)
        ));

        // A non-state action never mutates state.
        assert!(!apply_menu_action_state(&mut state, &MenuAction::Quit));
        assert!(!apply_menu_action_state(&mut state, &MenuAction::OpenLog));
        assert_eq!(state.selected_agent, SelectedAgent::Codex);
    }
}
