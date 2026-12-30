//! The loopback half of the host browser's way to a guest preview, shared by the
//! macOS and Windows trays (order 2564-999d). Each tray opens the guest stream
//! its own way (vsock or HvSocket) and says in its own log what went wrong.
//!
//! Loopback ONLY, never `0.0.0.0` and never a LAN address.
//!
//! @trace spec:local-web-preview, spec:vsock-transport

use std::future::Future;
use std::net::{Ipv4Addr, SocketAddr};

use tokio::io::{AsyncRead, AsyncWrite};
use tokio::net::TcpListener;

/// The listener's address: this host's loopback at `port`.
pub fn listen_addr(port: u16) -> SocketAddr {
    SocketAddr::from((Ipv4Addr::LOCALHOST, port))
}

/// Accept connections until the listener fails, relaying each to a stream
/// from `open`. A connection whose guest stream cannot be opened is closed.
/// `log` gets one line for each failure.
pub async fn serve<O, F, S>(listener: TcpListener, open: O, log: fn(&str))
where
    O: Fn() -> F + Clone + Send + 'static,
    F: Future<Output = Result<S, String>> + Send,
    S: AsyncRead + AsyncWrite + Unpin + Send + 'static,
{
    loop {
        let (mut browser, _) = match listener.accept().await {
            Ok(accepted) => accepted,
            Err(e) => {
                log(&format!("accept failed: {e}"));
                return;
            }
        };
        let open = open.clone();
        tokio::spawn(async move {
            match open().await {
                Ok(mut guest) => {
                    let _ = tokio::io::copy_bidirectional(&mut browser, &mut guest).await;
                }
                Err(e) => log(&format!("guest relay unavailable: {e}")),
            }
        });
    }
}
