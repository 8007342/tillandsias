//! Order 2515-wprv pins for the Windows preview relay.

use super::*;
use std::net::SocketAddr;
use std::pin::Pin;
use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::time::Duration;
use tokio::io::{AsyncReadExt, AsyncWriteExt, DuplexStream};

type GuestFuture = Pin<Box<dyn Future<Output = Result<DuplexStream, String>> + Send>>;

/// A free loopback port (bound and released).
fn free_port() -> u16 {
    std::net::TcpListener::bind(listen_addr(0))
        .unwrap()
        .local_addr()
        .unwrap()
        .port()
}

/// An echo guest, standing in for the guest relay + router; counts opens.
fn echo_guest(opened: Arc<AtomicUsize>) -> impl Fn() -> GuestFuture + Clone + Send + 'static {
    move || {
        opened.fetch_add(1, Ordering::SeqCst);
        Box::pin(async move {
            let (host, mut guest) = tokio::io::duplex(1024);
            tokio::spawn(async move {
                let mut buf = [0u8; 64];
                while let Ok(n) = guest.read(&mut buf).await {
                    if n == 0 || guest.write_all(&buf[..n]).await.is_err() {
                        break;
                    }
                }
            });
            Ok(host)
        })
    }
}

#[test]
fn the_flag_is_off_unless_explicitly_on() {
    assert_eq!(FLAG, "TILLANDSIAS_WINDOWS_PREVIEW_RELAY");
    assert!(!opted_in_from(None));
    for off in ["", "0", "off", "false", "no", "yes please"] {
        assert!(!opted_in_from(Some(off)), "{off:?}");
    }
    for on in ["1", "on", "TRUE", " On "] {
        assert!(opted_in_from(Some(on)), "{on:?}");
    }
}

/// RED before 2515-wprv: no Windows-tray listener at 127.0.0.1:18443.
#[tokio::test]
async fn the_preview_listener_binds_loopback_only_at_the_preview_port() {
    assert_eq!(
        listen_addr(VM_HOST_PREVIEW_TLS_PORT),
        "127.0.0.1:18443".parse::<SocketAddr>().unwrap()
    );
    let port = free_port();
    let handle = start_at(true, port, echo_guest(Arc::default()))
        .await
        .expect("opted in: the listener is bound");
    tokio::net::TcpStream::connect(listen_addr(port))
        .await
        .expect("loopback listener answers");
    handle.abort();
}

/// Off-proof (dark landing): with the flag off nothing binds and the guest
/// is never dialled.
#[tokio::test]
async fn with_the_flag_off_nothing_binds_and_nothing_dials() {
    let port = free_port();
    let opened = Arc::new(AtomicUsize::new(0));
    assert!(
        start_at(false, port, echo_guest(opened.clone()))
            .await
            .is_none()
    );
    // Nothing listens: a connect is refused.
    assert!(
        tokio::net::TcpStream::connect(listen_addr(port))
            .await
            .is_err()
    );
    tokio::time::sleep(Duration::from_millis(50)).await;
    assert_eq!(opened.load(Ordering::SeqCst), 0);
}

/// Each browser connection gets its own guest stream; bytes travel both ways.
#[tokio::test]
async fn each_browser_connection_is_relayed_to_its_own_guest_stream() {
    let port = free_port();
    let opened = Arc::new(AtomicUsize::new(0));
    let handle = start_at(true, port, echo_guest(opened.clone()))
        .await
        .expect("bound");
    for n in 0..2u8 {
        let mut browser = tokio::net::TcpStream::connect(listen_addr(port))
            .await
            .unwrap();
        browser.write_all(&[b'g', n]).await.unwrap();
        let mut back = [0u8; 2];
        tokio::time::timeout(Duration::from_secs(5), browser.read_exact(&mut back))
            .await
            .expect("relayed in time")
            .unwrap();
        assert_eq!(back, [b'g', n]);
    }
    assert_eq!(opened.load(Ordering::SeqCst), 2);
    handle.abort();
}

/// An unavailable guest relay closes the browser connection.
#[tokio::test]
async fn an_unavailable_guest_relay_closes_the_browser_connection() {
    let listener = TcpListener::bind(listen_addr(0)).await.unwrap();
    let addr = listener.local_addr().unwrap();
    tokio::spawn(serve(listener, || async {
        Err::<DuplexStream, _>("hvsocket connect: refused".to_string())
    }));
    let mut browser = tokio::net::TcpStream::connect(addr).await.unwrap();
    let mut buf = [0u8; 1];
    let n = tokio::time::timeout(Duration::from_secs(5), browser.read(&mut buf))
        .await
        .expect("closed in time")
        .unwrap_or(0);
    assert_eq!(n, 0);
}
