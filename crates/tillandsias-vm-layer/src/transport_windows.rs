// @trace spec:host-guest-transport
//! Windows host→guest transport backend for WSL2 / Hyper-V sockets.
//!
//! Implements the [`GuestTransport`] facade (order 124) for
//! `GuestEndpoint::Wsl { port }`. The transport is an `AF_HYPERV` socket that
//! bridges the host's Win32 Hyper-V network to the guest's `AF_VSOCK` listener.
//!
//! **Core connection primitives** (GUID derivation, `WSAStartup`, socket
//! create/connect) live here in `tillandsias-vm-layer` so both this backend
//! **and** the Windows tray's `hvsocket.rs` can import them, avoiding
//! duplication. The tray re-exports the primitives it needs from this crate
//! (no cycle: `tillandsias-vm-layer` does not depend on
//! `tillandsias-windows-tray`).
//!
//! [`GuestTransport`]: tillandsias_control_wire::guest_transport::GuestTransport

#![cfg(target_os = "windows")]

use std::io;
use std::os::windows::io::FromRawSocket;
use std::sync::OnceLock;
use std::time::Duration;

use async_trait::async_trait;
use tillandsias_control_wire::guest_transport::{
    ExecChunk, ExecOutput, ExecRequest, GuestEndpoint, GuestTransport,
};
use tillandsias_control_wire::transport::AsyncReadWrite;
use windows::Win32::Networking::WinSock::{
    SOCK_STREAM, SOCKADDR, WSADATA, WSAETIMEDOUT, WSAGetLastError, WSAStartup, closesocket,
    connect, setsockopt, socket,
};

// ─── GUID / addressing helpers ────────────────────────────────────────────────

/// The Linux kernel's vsock↔HvSocket service-GUID template suffix.
/// A Linux vsock port `P` maps to the Hyper-V service GUID
/// `PPPPPPPP-FACB-11E6-BD58-64006A7986D3`.
const VSOCK_TEMPLATE_SUFFIX: &str = "facb-11e6-bd58-64006a7986d3";

/// Derive the HvSocket service GUID (lowercase) for a Linux vsock `port`.
pub fn vsock_service_guid(port: u32) -> String {
    format!("{port:08x}-{VSOCK_TEMPLATE_SUFFIX}")
}

fn is_guid(s: &str) -> bool {
    let groups = [8usize, 4, 4, 4, 12];
    let parts: Vec<&str> = s.split('-').collect();
    parts.len() == groups.len()
        && parts
            .iter()
            .zip(groups)
            .all(|(p, n)| p.len() == n && p.bytes().all(|b| b.is_ascii_hexdigit()))
}

/// Parse the WSL utility VM's GUID from `hcsdiag list` output.
///
/// Tolerates UTF-16LE-as-lossy-UTF-8 output (interleaved NULs): Windows
/// tooling can emit UTF-16 when stdout is a pipe from a GUI-subsystem
/// parent, and a NUL-interleaved `W\0S\0L` row never matches — the
/// 2026-07-12 operator session saw 3 minutes of "no running WSL utility
/// VM" while the VM was demonstrably up and held by the keepalive.
///
/// THE SCRUB STAYS, and this is the reason. On 2026-08-17 the sibling scrubs
/// on `wsl.exe`'s own output were deleted in favour of `WSL_UTF8=1`
/// ([`crate::wsl_command_async`]). That variable is read by **wsl.exe**.
/// `hcsdiag.exe` is a different binary and has no such switch, so its
/// UTF-16LE behaviour is untouched and this scrub is the only thing
/// protecting the parse. An audit that session listed this site among the
/// "now-unnecessary" ones; it is not, and deleting it would restore the
/// 2026-07-12 failure.
pub fn parse_wsl_vm_id(hcsdiag_list: &str) -> Option<String> {
    let cleaned = hcsdiag_list.replace('\u{0}', "");
    for line in cleaned.lines() {
        let fields: Vec<&str> = line.split(',').map(str::trim).collect();
        let is_wsl_row = fields
            .last()
            .is_some_and(|name| name.eq_ignore_ascii_case("WSL"));
        if let Some(guid) = fields.iter().find(|f| is_guid(f)).filter(|_| is_wsl_row) {
            return Some((*guid).to_string());
        }
    }
    None
}

/// True when the current process can query HCS: an ENABLED membership in
/// BUILTIN\Administrators or Hyper-V Administrators. This is exactly the
/// check `hcsdiag` enforces ("insufficient privileges … administrators or
/// Hyper-V Administrators"), so the VM-ID lookup can distinguish "no VM
/// running" from "no rights to look". Membership (CheckTokenMembership),
/// NOT TokenElevation: filtered/restricted tokens carry the admin group
/// deny-only, which membership correctly reports as false while the
/// elevation flag can still read true.
/// @trace plan/index.yaml windows-tray-requires-elevation-hcsdiag (order 312)
pub fn process_can_query_hcs() -> bool {
    use windows::Win32::Foundation::BOOL;
    use windows::Win32::Security::{
        CheckTokenMembership, CreateWellKnownSid, PSID, WELL_KNOWN_SID_TYPE,
        WinBuiltinAdministratorsSid, WinBuiltinHyperVAdminsSid,
    };

    fn is_member(kind: WELL_KNOWN_SID_TYPE) -> bool {
        // SECURITY_MAX_SID_SIZE is 68 bytes.
        let mut sid_buf = [0u8; 68];
        let mut sid_len = sid_buf.len() as u32;
        unsafe {
            let sid = PSID(sid_buf.as_mut_ptr() as *mut _);
            if CreateWellKnownSid(kind, None, sid, &mut sid_len).is_err() {
                return false;
            }
            let mut member = BOOL(0);
            CheckTokenMembership(None, sid, &mut member).is_ok() && member.as_bool()
        }
    }

    is_member(WinBuiltinAdministratorsSid) || is_member(WinBuiltinHyperVAdminsSid)
}

/// The error a failed VM-ID lookup surfaces, classified by elevation.
/// Pure so the actionable text is unit-testable: a non-elevated process
/// gets the order-312 remediation, not the misleading "distro not
/// started?" that burned a full 36x5s handshake budget on the 2026-07-12
/// attended smoke.
fn vm_id_lookup_error(elevated: bool) -> io::Error {
    if elevated {
        io::Error::other("no running WSL utility VM in `hcsdiag list` (distro not started?)")
    } else {
        io::Error::other(
            "cannot enumerate the WSL utility VM: this process is NOT elevated, and \
             `hcsdiag` requires Administrator or 'Hyper-V Administrators' membership \
             (https://aka.ms/hcsadmin). Relaunch Tillandsias as administrator, or add \
             your user to the Hyper-V Administrators group and sign out/in (order 312).",
        )
    }
}

/// Run `cmd` and return its stdout, or kill it after `limit` (795-tb4a).
fn stdout_within(mut cmd: std::process::Command, limit: Duration) -> io::Result<Vec<u8>> {
    use std::io::Read as _;
    use std::process::Stdio;
    let mut child = cmd
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .spawn()?;
    let mut stdout = child.stdout.take().expect("piped above");
    let (tx, rx) = std::sync::mpsc::channel();
    std::thread::spawn(move || {
        let mut out = Vec::new();
        let read = stdout.read_to_end(&mut out).map(|_| out);
        let _ = tx.send(read);
    });
    let answer = rx.recv_timeout(limit);
    // Its output is read or given up: either way it must not hold the wait.
    let _ = child.kill();
    let _ = child.wait();
    answer.unwrap_or_else(|_| {
        Err(io::Error::new(
            io::ErrorKind::TimedOut,
            format!("no answer within {limit:?}"),
        ))
    })
}

/// Shell out to `hcsdiag list` and return the WSL utility VM's GUID.
pub fn wsl_utility_vm_id() -> io::Result<String> {
    // no_window: this runs once per handshake attempt from the GUI tray —
    // without CREATE_NO_WINDOW each retry flashed a console (2026-07-12).
    let mut cmd = std::process::Command::new("hcsdiag");
    cmd.arg("list");
    crate::no_window_sync(&mut cmd);
    // Never `TimedOut`, which means the guest did not answer a connect.
    let stdout = stdout_within(cmd, HCSDIAG_TIMEOUT)
        .map_err(|e| io::Error::other(format!("hcsdiag list failed: {e}")))?;
    let text = String::from_utf8_lossy(&stdout);
    parse_wsl_vm_id(&text).ok_or_else(|| vm_id_lookup_error(process_can_query_hcs()))
}

/// Parse an `8-4-4-4-12` GUID string into a Win32 [`windows::core::GUID`].
pub fn parse_guid(s: &str) -> Option<windows::core::GUID> {
    let s = s.trim().trim_start_matches('{').trim_end_matches('}');
    let p: Vec<&str> = s.split('-').collect();
    if p.len() != 5
        || p[0].len() != 8
        || p[1].len() != 4
        || p[2].len() != 4
        || p[3].len() != 4
        || p[4].len() != 12
    {
        return None;
    }
    let data1 = u32::from_str_radix(p[0], 16).ok()?;
    let data2 = u16::from_str_radix(p[1], 16).ok()?;
    let data3 = u16::from_str_radix(p[2], 16).ok()?;
    let tail = format!("{}{}", p[3], p[4]);
    let mut data4 = [0u8; 8];
    for (i, b) in data4.iter_mut().enumerate() {
        *b = u8::from_str_radix(&tail[i * 2..i * 2 + 2], 16).ok()?;
    }
    Some(windows::core::GUID {
        data1,
        data2,
        data3,
        data4,
    })
}

// ─── Winsock init ─────────────────────────────────────────────────────────────

static WSA_INIT: OnceLock<Result<(), i32>> = OnceLock::new();

/// Initialise the Winsock runtime (WSA 2.2) exactly once; idempotent.
pub fn wsa_startup() -> io::Result<()> {
    let r = WSA_INIT.get_or_init(|| {
        let mut data = WSADATA::default();
        let rc = unsafe { WSAStartup(0x0202, &mut data) };
        if rc != 0 { Err(rc) } else { Ok(()) }
    });
    r.as_ref()
        .copied()
        .map_err(|rc| io::Error::other(format!("WSAStartup failed: {rc}")))
}

// ─── Raw AF_HYPERV connect ────────────────────────────────────────────────────

const AF_HYPERV: u16 = 34;
const HV_PROTOCOL_RAW: i32 = 1;
/// The Hyper-V socket option that bounds `connect()`, in milliseconds, at
/// level [`HV_PROTOCOL_RAW`]. `SO_SNDTIMEO` does not: measured on doris
/// 2026-12-19, an unanswered connect took 30 s with it and 5 s with this.
const HVSOCKET_CONNECT_TIMEOUT: i32 = 0x01;
/// The longest a connect to the guest may take (795-tb4a).
const CONNECT_TIMEOUT: Duration = Duration::from_secs(5);
/// The longest `hcsdiag list` may take; it answers in well under a second.
const HCSDIAG_TIMEOUT: Duration = Duration::from_secs(10);

#[repr(C)]
struct SockaddrHv {
    family: u16,
    reserved: u16,
    vm_id: windows::core::GUID,
    service_id: windows::core::GUID,
}

/// Open an `AF_HYPERV` socket and connect to the WSL2 guest's vsock listener
/// on `port`. Returns a [`std::net::TcpStream`] wrapping the SOCKET handle.
///
/// **Blocking** — always call from `tokio::task::spawn_blocking`.
pub fn connect_control_wire(port: u32) -> io::Result<std::net::TcpStream> {
    let vm = wsl_utility_vm_id()?;
    let vm_guid = parse_guid(&vm).ok_or_else(|| io::Error::other("bad WSL VM GUID"))?;
    let svc_guid = parse_guid(&vsock_service_guid(port))
        .ok_or_else(|| io::Error::other("bad service GUID"))?;

    wsa_startup()?;
    unsafe {
        let sock = match socket(AF_HYPERV as i32, SOCK_STREAM, HV_PROTOCOL_RAW) {
            Ok(s) => s,
            Err(e) => return Err(io::Error::other(format!("AF_HYPERV socket() failed: {e}"))),
        };
        let timeout_ms = CONNECT_TIMEOUT.as_millis() as u32;
        let set = setsockopt(
            sock,
            HV_PROTOCOL_RAW,
            HVSOCKET_CONNECT_TIMEOUT,
            Some(std::slice::from_raw_parts(
                &timeout_ms as *const u32 as *const u8,
                std::mem::size_of::<u32>(),
            )),
        );
        if set != 0 {
            let e = WSAGetLastError();
            tracing::warn!(error = ?e, "AF_HYPERV connect timeout not set; a hang lasts 30 s");
        }
        let addr = SockaddrHv {
            family: AF_HYPERV,
            reserved: 0,
            vm_id: vm_guid,
            service_id: svc_guid,
        };
        let rc = connect(
            sock,
            &addr as *const SockaddrHv as *const SOCKADDR,
            std::mem::size_of::<SockaddrHv>() as i32,
        );
        if rc != 0 {
            let e = WSAGetLastError();
            let _ = closesocket(sock);
            let kind = if e == WSAETIMEDOUT {
                io::ErrorKind::TimedOut
            } else {
                io::ErrorKind::Other
            };
            return Err(io::Error::new(
                kind,
                format!("AF_HYPERV connect to WSL VM (vsock {port}) failed: {e:?}"),
            ));
        }
        Ok(std::net::TcpStream::from_raw_socket(sock.0 as _))
    }
}

/// Async wrapper: `connect_control_wire` in `spawn_blocking`, then set
/// non-blocking and wrap as a tokio `TcpStream`.
pub async fn open_hvsocket_stream(port: u32) -> io::Result<tokio::net::TcpStream> {
    let std_stream = tokio::task::spawn_blocking(move || connect_control_wire(port))
        .await
        .map_err(|e| io::Error::other(format!("spawn_blocking panicked: {e}")))??;
    std_stream.set_nonblocking(true)?;
    tokio::net::TcpStream::from_std(std_stream)
}

// ─── Non-elevated fallback: WSL stdio ↔ vsock bridge (order 312) ─────────────

/// Which control-wire path this process gets. Decided by HCS queryability
/// alone: the direct `AF_HYPERV` connect needs the WSL utility-VM GUID from
/// `hcsdiag list`, which hard-fails without Administrator / Hyper-V
/// Administrators membership — so a standard-user process must bridge
/// through WSL interop instead (`wsl.exe` needs no elevation).
/// @trace plan/index.yaml windows-tray-requires-elevation-hcsdiag (order 312)
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum WirePath {
    /// Direct `AF_HYPERV` socket to the utility VM (elevated path).
    Hvsocket,
    /// `wsl.exe -d <distro> -- socat STDIO VSOCK-CONNECT:1:<port>` child
    /// whose stdio is the wire (standard-user path).
    WslStdioBridge,
}

/// Pure dispatch predicate — pinned by unit test so the standard-user
/// routing can never silently regress to the hcsdiag-only path.
pub fn wire_path(can_query_hcs: bool) -> WirePath {
    if can_query_hcs {
        WirePath::Hvsocket
    } else {
        WirePath::WslStdioBridge
    }
}

/// Distro the stdio bridge targets. `TILLANDSIAS_WSL_DISTRO` overrides the
/// canonical [`crate::wsl::DEFAULT_WSL_DISTRO`] for tests/ops.
pub fn wsl_distro_name() -> String {
    wsl_distro_name_from(std::env::var("TILLANDSIAS_WSL_DISTRO").ok().as_deref())
}

/// The parse, separated from the env read (order 1417-t29c, the 1415-nvzz
/// shape) so tests pin it WITHOUT mutating process env. The test used to
/// set_var/remove_var the variable in-process while sibling tests on other
/// threads resolved the distro through [`wsl_distro_name`].
fn wsl_distro_name_from(value: Option<&str>) -> String {
    value
        .filter(|v| !v.trim().is_empty())
        .map(str::to_string)
        .unwrap_or_else(|| crate::wsl::DEFAULT_WSL_DISTRO.to_string())
}

/// argv handed to `wsl.exe` for the bridge. Pure so the exact shape is
/// drift-pinned by test: socat is provisioned in the guest for vsock
/// loopback, and `VSOCK-CONNECT:1:<port>` (CID 1 = local) reaches the
/// guest listener from inside the same VM.
pub fn socat_bridge_argv(distro: &str, port: u32) -> Vec<String> {
    vec![
        "-d".to_string(),
        distro.to_string(),
        "--".to_string(),
        "socat".to_string(),
        "STDIO".to_string(),
        format!("VSOCK-CONNECT:1:{port}"),
    ]
}

/// A control-wire byte stream carried over a `wsl.exe … socat` child's
/// stdio. Dropping the bridge kills the child (`kill_on_drop`), which
/// tears the guest-side socat down with it.
pub struct WslStdioBridge {
    child: tokio::process::Child,
    stdin: tokio::process::ChildStdin,
    stdout: tokio::process::ChildStdout,
    stderr_buf: std::sync::Arc<std::sync::Mutex<Vec<u8>>>,
    /// Bounded grace for the reap race at EOF (order 620-cine). `None` until
    /// the first EOF is observed; then a timer the reader waits on so the
    /// child has a chance to become reapable before the EOF is called clean.
    ///
    /// The pipe closes when the child exits, but the process is not reaped at
    /// that instant, so the single non-blocking `try_wait` in the original
    /// enrichment lost the race essentially every time — measured on this host
    /// 2026-08-12, a socat failing 4091 ms after spawn (16x the startup grace)
    /// still produced a bare EOF. Best-effort that never fires is the same as
    /// absent, and the July–August N100 field logs are full of the result.
    eof_grace: Option<std::pin::Pin<Box<tokio::time::Sleep>>>,
    /// Set once the grace has been spent, so a bridge that legitimately ends
    /// at EOF cannot loop on the timer forever.
    eof_grace_spent: bool,
}

/// How long a reader waits at EOF for the child to become reapable
/// (order 620-cine).
///
/// Deliberately small. This is paid ONCE per bridge, only at end-of-stream,
/// and only on the last read of a connection that is already over — so it
/// cannot slow a working wire. It is sized for a process-table reap, which is
/// microseconds-to-milliseconds work, not for the child's own runtime: a
/// socat that takes four seconds to fail has already exited by the time its
/// pipe closes.
const EOF_REAP_GRACE: std::time::Duration = std::time::Duration::from_millis(150);

impl tokio::io::AsyncRead for WslStdioBridge {
    fn poll_read(
        mut self: std::pin::Pin<&mut Self>,
        cx: &mut std::task::Context<'_>,
        buf: &mut tokio::io::ReadBuf<'_>,
    ) -> std::task::Poll<io::Result<()>> {
        let before = buf.filled().len();
        let poll = std::pin::Pin::new(&mut self.stdout).poll_read(cx, buf);
        if matches!(&poll, std::task::Poll::Ready(Ok(()))) && buf.filled().len() == before {
            // EOF. A socat that fails AFTER the startup grace — wsl.exe
            // launch latency alone exceeds it on low-end hosts — otherwise
            // surfaces as the handshake's bare "early eof". If the child is
            // reapable with a non-zero status, name the cause with its exit +
            // captured stderr.
            //
            // ORDER 620-cine: the reap is RACED, and the original single
            // non-blocking `try_wait` here lost that race essentially every
            // time. The stdout pipe closes when the child exits; the process
            // is reaped a moment later. So give it one bounded grace before
            // calling the EOF clean, rather than sampling once and giving up.
            //
            // The wait is paid once, at end-of-stream, on a connection that is
            // already finished — never on a healthy wire.
            if !self.eof_grace_spent && matches!(self.child.try_wait(), Ok(None)) {
                let sleep = self
                    .eof_grace
                    .get_or_insert_with(|| Box::pin(tokio::time::sleep(EOF_REAP_GRACE)));
                match sleep.as_mut().poll(cx) {
                    std::task::Poll::Pending => return std::task::Poll::Pending,
                    std::task::Poll::Ready(()) => {
                        // Grace spent: whatever `try_wait` says below is the
                        // answer, and a still-unreaped child now yields the
                        // clean EOF it always did.
                        self.eof_grace_spent = true;
                        self.eof_grace = None;
                    }
                }
            }
            if let Ok(Some(status)) = self.child.try_wait()
                && !status.success()
            {
                // No NUL scrub: this buffer holds wsl.exe's own stderr (built
                // by `wsl_command_async`, WSL_UTF8=1 → UTF-8) and socat's,
                // which is UTF-8 already — wsl.exe passes child bytes through
                // verbatim (measured 2026-08-17: 64 KiB of urandom out through
                // `wsl.exe -- cat`, SHA256 identical both sides).
                let captured = self
                    .stderr_buf
                    .lock()
                    .map(|b| String::from_utf8_lossy(&b).trim().to_string())
                    .unwrap_or_default();
                return std::task::Poll::Ready(Err(io::Error::new(
                    io::ErrorKind::UnexpectedEof,
                    format!("wsl stdio bridge exited ({status}): {captured}"),
                )));
            }
        }
        poll
    }
}

impl tokio::io::AsyncWrite for WslStdioBridge {
    fn poll_write(
        mut self: std::pin::Pin<&mut Self>,
        cx: &mut std::task::Context<'_>,
        buf: &[u8],
    ) -> std::task::Poll<io::Result<usize>> {
        std::pin::Pin::new(&mut self.stdin).poll_write(cx, buf)
    }

    fn poll_flush(
        mut self: std::pin::Pin<&mut Self>,
        cx: &mut std::task::Context<'_>,
    ) -> std::task::Poll<io::Result<()>> {
        std::pin::Pin::new(&mut self.stdin).poll_flush(cx)
    }

    fn poll_shutdown(
        mut self: std::pin::Pin<&mut Self>,
        cx: &mut std::task::Context<'_>,
    ) -> std::task::Poll<io::Result<()>> {
        std::pin::Pin::new(&mut self.stdin).poll_shutdown(cx)
    }
}

/// How long to watch a just-spawned bridge for instant death. A socat that
/// cannot connect (guest listener down, socat absent, distro stopped) exits
/// within milliseconds — catching it here surfaces socat's actual stderr
/// instead of the handshake's bare "early eof". Only the non-elevated path
/// pays this latency.
const BRIDGE_STARTUP_GRACE: std::time::Duration = std::time::Duration::from_millis(250);

/// Spawn the `wsl.exe … socat` stdio bridge to the guest vsock `port`.
///
/// No elevation required: WSL interop is available to standard users, which
/// is the entire point — this is the order-312 fallback that makes a
/// standard-user tray able to reach the control wire at all.
pub async fn open_wsl_stdio_bridge(port: u32) -> io::Result<WslStdioBridge> {
    use std::process::Stdio;

    let distro = wsl_distro_name();
    let mut cmd = crate::wsl_command_async();
    cmd.args(socat_bridge_argv(&distro, port));
    // no_window: spawned from the GUI tray on every connect attempt — same
    // console-flicker discipline as the hcsdiag path (order 311).
    crate::no_window_async(&mut cmd);
    cmd.stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true);

    let mut child = cmd
        .spawn()
        .map_err(|e| io::Error::other(format!("wsl.exe spawn for stdio bridge failed: {e}")))?;
    let stdin = child
        .stdin
        .take()
        .ok_or_else(|| io::Error::other("stdio bridge: child stdin missing"))?;
    let stdout = child
        .stdout
        .take()
        .ok_or_else(|| io::Error::other("stdio bridge: child stdout missing"))?;
    let stderr = child
        .stderr
        .take()
        .ok_or_else(|| io::Error::other("stdio bridge: child stderr missing"))?;

    // Drain stderr into a capped buffer for the whole child lifetime (a full
    // pipe would block socat; discarding it would swallow the one diagnostic
    // that explains a dead wire — order-291 class).
    let stderr_buf = std::sync::Arc::new(std::sync::Mutex::new(Vec::<u8>::new()));
    let buf_writer = std::sync::Arc::clone(&stderr_buf);
    tokio::spawn(async move {
        use tokio::io::AsyncReadExt;
        let mut stderr = stderr;
        let mut chunk = [0u8; 1024];
        while let Ok(n) = stderr.read(&mut chunk).await {
            if n == 0 {
                break;
            }
            if let Ok(mut buf) = buf_writer.lock()
                && buf.len() < 8 * 1024
            {
                buf.extend_from_slice(&chunk[..n]);
            }
        }
    });

    tokio::time::sleep(BRIDGE_STARTUP_GRACE).await;
    if let Some(status) = child.try_wait()? {
        // No NUL scrub — see the sibling capture in `poll_read`: WSL_UTF8=1 on
        // the constructor, and child bytes are passed through verbatim.
        let captured = stderr_buf
            .lock()
            .map(|b| String::from_utf8_lossy(&b).trim().to_string())
            .unwrap_or_default();
        return Err(io::Error::other(format!(
            "wsl stdio bridge (`wsl.exe -d {distro} -- socat STDIO VSOCK-CONNECT:1:{port}`) \
             exited at startup ({status}): {captured}. This is the non-elevated transport \
             fallback (order 312) — check that the distro is started and socat is \
             provisioned in the guest; the direct hvsocket path needs Administrator or \
             'Hyper-V Administrators' membership (https://aka.ms/hcsadmin)."
        )));
    }

    Ok(WslStdioBridge {
        child,
        stdin,
        stdout,
        stderr_buf,
        eof_grace: None,
        eof_grace_spent: false,
    })
}

/// Open the control-wire byte stream to the WSL guest, routing by privilege:
/// elevated/Hyper-V-admin processes take the direct `AF_HYPERV` connect;
/// standard-user processes take the `wsl.exe … socat` stdio bridge. This is
/// the one entry point every host-side consumer (tray, GuestTransport) goes
/// through, so a standard-user install gets a working wire end-to-end.
/// @trace plan/index.yaml windows-tray-requires-elevation-hcsdiag (order 312)
pub async fn open_wsl_wire_stream(port: u32) -> io::Result<Box<dyn AsyncReadWrite + Unpin + Send>> {
    match wire_path(process_can_query_hcs()) {
        WirePath::Hvsocket => Ok(Box::new(open_hvsocket_stream(port).await?)),
        WirePath::WslStdioBridge => Ok(Box::new(open_wsl_stdio_bridge(port).await?)),
    }
}

// ─── GuestTransport implementation ───────────────────────────────────────────

/// Windows WSL2/HvSocket backend for the [`GuestTransport`] facade.
///
/// `GuestEndpoint::Wsl { port }` is the only supported variant.
pub struct WslGuestTransport;

#[async_trait]
impl GuestTransport for WslGuestTransport {
    async fn open_stream(
        &self,
        ep: &GuestEndpoint,
    ) -> io::Result<Box<dyn AsyncReadWrite + Unpin + Send>> {
        let port = wsl_port(ep)?;
        open_wsl_wire_stream(port).await
    }

    async fn exec(&self, ep: &GuestEndpoint, req: ExecRequest) -> io::Result<ExecOutput> {
        let port = wsl_port(ep)?;
        let argv_refs: Vec<&str> = req.argv.iter().map(String::as_str).collect();
        let stdin = req.stdin.unwrap_or_default();

        let stream = open_wsl_wire_stream(port).await?;
        let out = crate::vsock_exec::exec_over_stream_with_input(stream, &argv_refs, &stdin)
            .await
            .map_err(io::Error::other)?;

        Ok(ExecOutput {
            stdout: out.stdout,
            stderr: vec![],
            exit_code: out.exit.code,
        })
    }

    async fn exec_streaming(
        &self,
        ep: &GuestEndpoint,
        req: ExecRequest,
        on_chunk: &mut (dyn FnMut(ExecChunk) + Send),
    ) -> io::Result<ExecOutput> {
        let port = wsl_port(ep)?;
        let argv_refs: Vec<&str> = req.argv.iter().map(String::as_str).collect();
        let stdin = req.stdin.unwrap_or_default();

        let stream = open_wsl_wire_stream(port).await?;
        let out = crate::vsock_exec::exec_over_stream_with_input_streaming(
            stream,
            &argv_refs,
            &stdin,
            |bytes: &[u8]| on_chunk(ExecChunk::Stdout(bytes.to_vec())),
        )
        .await
        .map_err(io::Error::other)?;

        Ok(ExecOutput {
            stdout: out.stdout,
            stderr: vec![],
            exit_code: out.exit.code,
        })
    }
}

fn wsl_port(ep: &GuestEndpoint) -> io::Result<u32> {
    match ep {
        GuestEndpoint::Wsl { port } => Ok(*port),
        other => Err(io::Error::other(format!(
            "WslGuestTransport: unsupported endpoint {other:?}"
        ))),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    /// 795-tb4a: a child that does not end is killed at the limit, and one
    /// that does is read in full.
    #[test]
    fn a_child_is_bounded_and_a_quick_one_is_read_whole() {
        let mut quick = std::process::Command::new("cmd");
        quick.args(["/c", "echo one& echo two"]);
        let out = stdout_within(quick, Duration::from_secs(20)).unwrap();
        assert_eq!(String::from_utf8_lossy(&out), "one\r\ntwo\r\n");
        let mut slow = std::process::Command::new("ping");
        slow.args(["-n", "8", "127.0.0.1"]);
        let began = std::time::Instant::now();
        let err = stdout_within(slow, Duration::from_millis(300)).map(|o| o.len());
        assert_eq!(err.unwrap_err().kind(), io::ErrorKind::TimedOut);
        assert!(began.elapsed() < Duration::from_secs(4));
    }

    /// 795-tb4a: no guest listens on this port, so nothing ever answers. The
    /// connect ends at its budget, and so does the runtime whose blocking
    /// thread it parks: dropping it used to take 30 s.
    #[test]
    #[ignore = "needs a running WSL VM and the right to run hcsdiag"]
    fn a_connect_nobody_answers_ends_at_its_budget() {
        let began = std::time::Instant::now();
        let runtime = tokio::runtime::Builder::new_multi_thread()
            .enable_all()
            .build()
            .unwrap();
        let early = runtime.block_on(async {
            tokio::time::timeout(Duration::from_millis(500), open_hvsocket_stream(49_997)).await
        });
        assert!(early.is_err(), "the caller gives up first");
        drop(runtime);
        let took = began.elapsed();
        assert!(took >= Duration::from_secs(3), "it did not hang: {took:?}");
        assert!(took < Duration::from_secs(9), "unbounded connect: {took:?}");
        let unanswered = connect_control_wire(49_997).unwrap_err();
        assert_eq!(unanswered.kind(), io::ErrorKind::TimedOut);
    }

    /// 795-tb4a: the one-shot commands release their runtime like this after
    /// the last line, so a parked connect does not hold the process at all.
    #[test]
    #[ignore = "needs a running WSL VM and the right to run hcsdiag"]
    fn a_released_runtime_does_not_wait_for_a_parked_connect() {
        let runtime = tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap();
        let early = runtime.block_on(async {
            tokio::time::timeout(Duration::from_millis(500), open_hvsocket_stream(49_997)).await
        });
        assert!(early.is_err(), "the connect is parked");
        let last_line = std::time::Instant::now();
        runtime.shutdown_background();
        assert!(last_line.elapsed() < Duration::from_secs(2));
    }

    /// 795-tb4a, the other side: a healthy guest is reached well inside it.
    #[test]
    #[ignore = "needs a running tillandsias guest and the right to run hcsdiag"]
    fn a_healthy_guest_is_reached_well_inside_the_budget() {
        let began = std::time::Instant::now();
        let stream = connect_control_wire(42_420).unwrap();
        assert!(began.elapsed() < Duration::from_secs(2));
        stream.set_nonblocking(true).unwrap();
        assert!(stream.take_error().unwrap().is_none());
    }

    #[test]
    fn vsock_service_guid_format() {
        assert_eq!(
            vsock_service_guid(42420),
            "0000a5b4-facb-11e6-bd58-64006a7986d3"
        );
    }

    #[test]
    fn parse_guid_mixed_endian() {
        let g = parse_guid("A5A7CF6F-FFF6-4EA9-B4A3-9557B0D5B0CA").expect("valid guid");
        assert_eq!(g.data1, 0xA5A7_CF6F);
        assert_eq!(g.data2, 0xFFF6);
        assert_eq!(g.data3, 0x4EA9);
        assert_eq!(g.data4, [0xB4, 0xA3, 0x95, 0x57, 0xB0, 0xD5, 0xB0, 0xCA]);
    }

    #[test]
    fn parse_wsl_vm_id_from_hcsdiag() {
        const FIXTURE: &str = "A5A7CF6F-FFF6-4EA9-B4A3-9557B0D5B0CA\n\
             \x20\x20\x20\x20VM,                       \tRunning, A5A7CF6F-FFF6-4EA9-B4A3-9557B0D5B0CA, WSL\n";
        assert_eq!(
            parse_wsl_vm_id(FIXTURE).as_deref(),
            Some("A5A7CF6F-FFF6-4EA9-B4A3-9557B0D5B0CA")
        );
    }

    /// Order 312: a non-elevated lookup failure must surface the
    /// remediation (Hyper-V Administrators / relaunch elevated), never
    /// the misleading "distro not started?" — and the elevated variant
    /// keeps the genuine no-VM text.
    #[test]
    fn vm_id_lookup_error_classifies_by_elevation() {
        let non_elevated = vm_id_lookup_error(false).to_string();
        assert!(
            non_elevated.contains("NOT elevated"),
            "must name the elevation problem: {non_elevated}"
        );
        assert!(
            non_elevated.contains("Hyper-V Administrators"),
            "must give the group remediation: {non_elevated}"
        );
        assert!(
            !non_elevated.contains("distro not started"),
            "must not mislead toward the distro: {non_elevated}"
        );
        let elevated = vm_id_lookup_error(true).to_string();
        assert!(
            elevated.contains("distro not started"),
            "elevated no-VM keeps the genuine diagnosis: {elevated}"
        );
    }

    /// `hcsdiag.exe` UTF-16LE piped output arrives as NUL-interleaved lossy
    /// UTF-8; the parser must still find the WSL row (2026-07-12 operator
    /// session: 3 min of false "no running WSL utility VM" during handshake).
    ///
    /// DELIBERATELY KEPT after the 2026-08-17 `WSL_UTF8=1` change, which
    /// deleted the equivalent tolerance from every reader of **wsl.exe**'s own
    /// output. The producer here is `hcsdiag.exe` — a different binary, with
    /// no `WSL_UTF8` switch — so nothing about that change reaches this path
    /// and the tolerance is still load-bearing rather than defensive.
    /// Both halves are asserted below so the distinction cannot rot.
    #[test]
    fn parse_wsl_vm_id_tolerates_hcsdiag_utf16_nul_interleaving() {
        let clean = "VM,\tRunning, A5A7CF6F-FFF6-4EA9-B4A3-9557B0D5B0CA, WSL\n";
        assert_eq!(
            parse_wsl_vm_id(clean).as_deref(),
            Some("A5A7CF6F-FFF6-4EA9-B4A3-9557B0D5B0CA"),
            "clean UTF-8 hcsdiag output must parse"
        );
        let interleaved: String = clean.chars().flat_map(|c| [c, '\u{0}']).collect();
        assert_eq!(
            parse_wsl_vm_id(&interleaved).as_deref(),
            Some("A5A7CF6F-FFF6-4EA9-B4A3-9557B0D5B0CA"),
            "hcsdiag has no WSL_UTF8 equivalent; UTF-16LE tolerance stays"
        );
    }

    /// The wsl.exe encoding policy is set by CONSTRUCTION, not by each call
    /// site remembering. This pins the constructor the stdio bridge uses; if
    /// it regresses, the NUL scrubs deleted on 2026-08-17 must come back.
    #[test]
    fn wsl_stdio_bridge_command_sets_wsl_utf8() {
        let cmd = crate::wsl_command_async();
        assert!(
            cmd.as_std()
                .get_envs()
                .any(|(k, v)| k == crate::WSL_UTF8_ENV && v == Some("1".as_ref())),
            "the wsl.exe constructor must set WSL_UTF8=1"
        );
    }

    /// Order 312 slice 2: a process that cannot query HCS MUST be routed to
    /// the stdio bridge — regressing this pin re-strands every standard-user
    /// install on the admin-only hcsdiag path.
    #[test]
    fn wire_path_routes_non_elevated_to_stdio_bridge() {
        assert_eq!(wire_path(false), WirePath::WslStdioBridge);
        assert_eq!(wire_path(true), WirePath::Hvsocket);
    }

    /// The exact `wsl.exe` argv is a contract with the guest provisioning
    /// (socat present, vsock loopback enabled): pin it so drift fails loud.
    #[test]
    fn socat_bridge_argv_shape() {
        assert_eq!(
            socat_bridge_argv("tillandsias", 42420),
            [
                "-d",
                "tillandsias",
                "--",
                "socat",
                "STDIO",
                "VSOCK-CONNECT:1:42420"
            ]
        );
    }

    /// Default distro resolves to the canonical const; the env seam wins
    /// when set. Driven through the parse, so no process env is touched
    /// (order 1417-t29c).
    #[test]
    fn wsl_distro_name_default_and_env_override() {
        assert_eq!(wsl_distro_name_from(None), crate::wsl::DEFAULT_WSL_DISTRO);
        assert_eq!(
            wsl_distro_name_from(Some("  ")),
            crate::wsl::DEFAULT_WSL_DISTRO
        );
        assert_eq!(
            wsl_distro_name_from(Some("tillandsias-test")),
            "tillandsias-test"
        );
    }

    /// ORDER 1417-t29c. The race cannot be reproduced on demand, so the
    /// evidence is static: no code in this file may mutate the distro env var,
    /// because tests on other threads resolve it. The needles are assembled
    /// at runtime so this test does not match itself.
    #[test]
    fn no_test_mutates_the_wsl_distro_env() {
        let src = include_str!("transport_windows.rs");
        for verb in ["set_var", "remove_var"] {
            let needle = format!("{verb}(\"{}\"", "TILLANDSIAS_WSL_DISTRO");
            assert!(
                !src.contains(&needle),
                "{needle} found: a test mutating this env races every sibling \
                 test that resolves the distro"
            );
        }
    }

    #[test]
    fn wsl_port_extracted_from_wsl_endpoint() {
        let ep = GuestEndpoint::Wsl { port: 42420 };
        assert_eq!(wsl_port(&ep).unwrap(), 42420);
    }

    #[test]
    fn wsl_transport_rejects_non_wsl_endpoint() {
        let ep = GuestEndpoint::Vsock {
            cid: 3,
            port: 42420,
        };
        assert!(wsl_port(&ep).is_err());
    }
}
