//! Order 2515-wprv: the Windows host browser's way to a guest preview.
//!
//! The port of the macOS tray's `preview_relay.rs` (order 1794-rf3a (b)). The
//! guest router publishes its preview listener inside the VM only, so nothing
//! on this host answered at the port every preview URL names
//! ([`VM_HOST_PREVIEW_TLS_PORT`]). The tray listens on `127.0.0.1` there and
//! carries each connection over HvSocket to the guest's preview relay
//! ([`PREVIEW_RELAY_VSOCK_PORT`]), which runs the control wire's handshake and
//! forwards the bytes to the router. The bytes are the browser's own TLS
//! session with the router; nothing here terminates or inspects it.
//!
//! Loopback ONLY, never `0.0.0.0` and never a LAN address.
//!
//! DARK: host-only opt-in `TILLANDSIAS_WINDOWS_PREVIEW_RELAY=1`. Off (unset,
//! empty, anything but an explicit yes) binds nothing and dials nothing.
//!
//! The core is platform-neutral and tested on every host; only the HvSocket
//! dial at the call site in `notify_icon.rs` is Windows-only.
//!
//! @trace spec:local-web-preview, spec:vsock-transport, order:2515-wprv

use std::future::Future;

use tokio::io::{AsyncRead, AsyncWrite};
use tokio::net::TcpListener;
use tokio::task::JoinHandle;

use tillandsias_host_shell::preview_relay::{self, listen_addr};

#[cfg(target_os = "windows")]
pub(crate) use tillandsias_control_wire::transport::PREVIEW_RELAY_VSOCK_PORT;
pub(crate) use tillandsias_control_wire::transport::VM_HOST_PREVIEW_TLS_PORT;

/// The host-only flag that turns the listener on.
pub(crate) const FLAG: &str = "TILLANDSIAS_WINDOWS_PREVIEW_RELAY";

/// Whether this tray runs the listener at all (reads [`FLAG`]).
#[cfg_attr(not(target_os = "windows"), allow(dead_code))]
pub(crate) fn opted_in() -> bool {
    opted_in_from(std::env::var(FLAG).ok().as_deref())
}

/// The flag's meaning, without the env read. Only an explicit yes is ON.
pub(crate) fn opted_in_from(value: Option<&str>) -> bool {
    value.is_some_and(|v| matches!(v.trim().to_ascii_lowercase().as_str(), "1" | "on" | "true"))
}

/// Start the relay at [`VM_HOST_PREVIEW_TLS_PORT`] when `opted_in`.
#[cfg_attr(not(target_os = "windows"), allow(dead_code))]
pub(crate) async fn start<O, F, S>(opted_in: bool, open: O) -> Option<JoinHandle<()>>
where
    O: Fn() -> F + Clone + Send + 'static,
    F: Future<Output = Result<S, String>> + Send + 'static,
    S: AsyncRead + AsyncWrite + Unpin + Send + 'static,
{
    start_at(opted_in, VM_HOST_PREVIEW_TLS_PORT, open).await
}

/// Bind `127.0.0.1:port` and serve it, or do NOTHING when not `opted_in`
/// (returns `None`: no bind, no dial). A bind failure is logged and also
/// returns `None`; previews then stay reachable from inside the guest only.
pub(crate) async fn start_at<O, F, S>(opted_in: bool, port: u16, open: O) -> Option<JoinHandle<()>>
where
    O: Fn() -> F + Clone + Send + 'static,
    F: Future<Output = Result<S, String>> + Send + 'static,
    S: AsyncRead + AsyncWrite + Unpin + Send + 'static,
{
    if !opted_in {
        return None;
    }
    let addr = listen_addr(port);
    match TcpListener::bind(addr).await {
        Ok(listener) => {
            tracing::info!(%addr, "preview relay listening");
            Some(tokio::spawn(serve(listener, open)))
        }
        Err(e) => {
            tracing::warn!(%addr, %e, "preview relay: could not listen; previews are not reachable from this host's browser");
            None
        }
    }
}

async fn serve<O, F, S>(listener: TcpListener, open: O)
where
    O: Fn() -> F + Clone + Send + 'static,
    F: Future<Output = Result<S, String>> + Send + 'static,
    S: AsyncRead + AsyncWrite + Unpin + Send + 'static,
{
    preview_relay::serve(listener, open, |line| {
        tracing::warn!("preview relay: {line}")
    })
    .await;
}

#[cfg(test)]
#[path = "preview_relay_tests.rs"]
mod tests;
