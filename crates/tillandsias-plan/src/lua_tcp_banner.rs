//! ORDER 2842-mnh8: `proc.tcp_banner{host, port, timeout_ms, max_bytes}` — a
//! BOUNDED read of what a TCP peer says first (an sshd's `SSH-2.0`), for the
//! Lua port of check-credential-channel.sh's host-push lane, whose
//! `_ccc_lane_banner` read 7 bytes through bash `/dev/tcp`. The runner has no
//! other TCP door and refuses to spawn a shell.
//!
//! IT CROSSES A SECURITY BOUNDARY (a script may now open a socket), so:
//! - Observing class only, installed beside `proc.run`; a Cacheable predicate
//!   never sees it.
//! - `host` is an IP literal or `localhost`: no DNS, so nothing can rebind a
//!   name to another address between the check and the connect.
//! - Only loopback, or an address in [`ALLOWLIST`], is reached. The allowlist
//!   is a constant in this file, so widening it is a reviewed diff; there is
//!   no environment seam. Anything else answers `status = "refused"` with a
//!   `why`, and NO connection is attempted.
//! - The timeout and byte count are capped ([`MAX_TIMEOUT_MS`],
//!   [`MAX_BYTES`]); values above them are clamped, not refused.
//! - It only READS. Nothing is ever written to the peer.
//!
//! Result table: `status` is one of `read` (with `bytes`, possibly empty if the
//! peer closed at once), `timed_out` (with whatever `bytes` arrived first),
//! `connect_failed` (with `error`), or `refused` (with `why`).

use mlua::{Lua, Result as LuaResult, Table as LuaTable};
use std::io::Read;
use std::net::{IpAddr, Ipv4Addr, SocketAddr, TcpStream};
use std::time::{Duration, Instant};

/// Non-loopback addresses a script may read a banner from. Empty: every
/// current caller reads a loopback service. Add an entry only with the caller
/// that needs it, in the same reviewed change.
pub const ALLOWLIST: &[IpAddr] = &[];

/// The hard ceiling on one read, connect included.
pub const MAX_TIMEOUT_MS: u64 = 10_000;
/// The most bytes one call returns.
pub const MAX_BYTES: usize = 4096;

/// What the call decided, before any Lua table is built (so tests read it).
#[derive(Debug, PartialEq, Eq)]
pub enum Outcome {
    Read(Vec<u8>),
    TimedOut(Vec<u8>),
    ConnectFailed(String),
    Refused(String),
}

/// Is `host` reachable under the rules above? `Ok(ip)` or the refusal's why.
pub fn admit(host: &str) -> Result<IpAddr, String> {
    let ip: IpAddr = if host == "localhost" {
        IpAddr::V4(Ipv4Addr::LOCALHOST)
    } else {
        host.parse().map_err(|_| {
            format!(
                "host '{host}' is not an IP literal or 'localhost': tcp_banner does no DNS, so a name cannot be rebound between the check and the connect"
            )
        })?
    };
    if ip.is_loopback() || ALLOWLIST.contains(&ip) {
        Ok(ip)
    } else {
        Err(format!(
            "host {ip} is neither loopback nor on the tcp_banner allowlist (lua_tcp_banner.rs ALLOWLIST); a script may not open a socket to it"
        ))
    }
}

/// The bounded read itself.
pub fn banner(host: &str, port: u16, timeout_ms: u64, max_bytes: usize) -> Outcome {
    let ip = match admit(host) {
        Ok(ip) => ip,
        Err(why) => return Outcome::Refused(why),
    };
    let budget = Duration::from_millis(timeout_ms.clamp(1, MAX_TIMEOUT_MS));
    let cap = max_bytes.clamp(1, MAX_BYTES);
    let start = Instant::now();
    let mut stream = match TcpStream::connect_timeout(&SocketAddr::new(ip, port), budget) {
        Ok(s) => s,
        Err(e) if e.kind() == std::io::ErrorKind::TimedOut => return Outcome::TimedOut(Vec::new()),
        Err(e) => return Outcome::ConnectFailed(e.to_string()),
    };
    let mut got = Vec::with_capacity(cap);
    let mut buf = [0u8; 512];
    while got.len() < cap {
        let left = budget.saturating_sub(start.elapsed());
        if left.is_zero() {
            return Outcome::TimedOut(got);
        }
        if stream.set_read_timeout(Some(left)).is_err() {
            return Outcome::TimedOut(got);
        }
        let want = (cap - got.len()).min(buf.len());
        match stream.read(&mut buf[..want]) {
            Ok(0) => break,
            Ok(n) => got.extend_from_slice(&buf[..n]),
            Err(e)
                if matches!(
                    e.kind(),
                    std::io::ErrorKind::WouldBlock | std::io::ErrorKind::TimedOut
                ) =>
            {
                return Outcome::TimedOut(got);
            }
            Err(e) if e.kind() == std::io::ErrorKind::Interrupted => continue,
            Err(_) => break,
        }
    }
    Outcome::Read(got)
}

/// The Lua entry: `proc.tcp_banner{host=, port=, timeout_ms=, max_bytes=}`.
pub fn lua_tcp_banner(lua: &Lua, spec: LuaTable) -> LuaResult<LuaTable> {
    let host: String = spec.get("host")?;
    let port: u16 = spec.get("port")?;
    let timeout_ms: u64 = spec.get::<Option<u64>>("timeout_ms")?.unwrap_or(3000);
    let max_bytes: usize = spec.get::<Option<usize>>("max_bytes")?.unwrap_or(256);
    let t = lua.create_table()?;
    match banner(&host, port, timeout_ms, max_bytes) {
        Outcome::Read(b) => {
            t.set("status", "read")?;
            t.set("bytes", lua.create_string(&b)?)?;
        }
        Outcome::TimedOut(b) => {
            t.set("status", "timed_out")?;
            t.set("bytes", lua.create_string(&b)?)?;
        }
        Outcome::ConnectFailed(e) => {
            t.set("status", "connect_failed")?;
            t.set("error", e)?;
        }
        Outcome::Refused(why) => {
            t.set("status", "refused")?;
            t.set("why", why)?;
        }
    }
    Ok(t)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;
    use std::net::TcpListener;

    /// A loopback listener that writes `say` to its first client, then holds
    /// the connection open for `hold`.
    fn listener(say: &'static [u8], hold: Duration) -> u16 {
        let l = TcpListener::bind("127.0.0.1:0").unwrap();
        let port = l.local_addr().unwrap().port();
        std::thread::spawn(move || {
            if let Ok((mut c, _)) = l.accept() {
                let _ = c.write_all(say);
                std::thread::sleep(hold);
            }
        });
        port
    }

    #[test]
    fn tcp_banner_reads_at_most_max_bytes_from_a_loopback_listener() {
        let port = listener(b"SSH-2.0-OpenSSH_9.9\r\n", Duration::from_millis(500));
        assert_eq!(
            banner("127.0.0.1", port, 3000, 7),
            Outcome::Read(b"SSH-2.0".to_vec())
        );
    }

    #[test]
    fn tcp_banner_accepts_localhost_as_loopback() {
        let port = listener(b"SSH-2.0", Duration::from_millis(200));
        assert_eq!(
            banner("localhost", port, 3000, 7),
            Outcome::Read(b"SSH-2.0".to_vec())
        );
    }

    /// THE REFUSAL ARM. A routable address and a name needing DNS are refused
    /// before any connect. Red by mutation: with the loopback/allowlist check
    /// removed from `admit`, 192.0.2.1 (TEST-NET-1) is admitted.
    #[test]
    fn tcp_banner_refuses_a_host_that_is_neither_loopback_nor_allowlisted() {
        for host in [
            "192.0.2.1",
            "10.0.0.1",
            "2001:db8::1",
            "example.com",
            "github.com",
        ] {
            let start = Instant::now();
            match banner(host, 22, 3000, 7) {
                Outcome::Refused(why) => assert!(!why.is_empty(), "{host}: empty why"),
                other => panic!("{host} was not refused: {other:?}"),
            }
            assert!(
                start.elapsed() < Duration::from_millis(100),
                "{host}: a refusal must not attempt a connection"
            );
        }
        assert!(admit("192.0.2.1").is_err());
        assert!(admit("::1").is_ok());
    }

    #[test]
    fn tcp_banner_times_out_on_a_silent_listener() {
        let port = listener(b"", Duration::from_millis(2000));
        let start = Instant::now();
        assert_eq!(
            banner("127.0.0.1", port, 300, 7),
            Outcome::TimedOut(Vec::new())
        );
        let took = start.elapsed();
        assert!(
            took >= Duration::from_millis(250) && took < Duration::from_millis(1500),
            "the 300 ms bound took {took:?}"
        );
    }

    #[test]
    fn tcp_banner_reports_a_closed_port_as_connect_failed() {
        let l = TcpListener::bind("127.0.0.1:0").unwrap();
        let port = l.local_addr().unwrap().port();
        drop(l);
        assert!(matches!(
            banner("127.0.0.1", port, 1000, 7),
            Outcome::ConnectFailed(_)
        ));
    }

    #[test]
    fn tcp_banner_clamps_the_timeout_and_the_byte_count() {
        let long: &'static [u8] = Box::leak(vec![b'x'; MAX_BYTES * 2].into_boxed_slice());
        let port = listener(long, Duration::from_millis(500));
        match banner("127.0.0.1", port, u64::MAX, usize::MAX) {
            Outcome::Read(b) | Outcome::TimedOut(b) => assert_eq!(b.len(), MAX_BYTES),
            other => panic!("unexpected {other:?}"),
        }
    }

    #[test]
    fn tcp_banner_is_reachable_from_lua_and_returns_a_table() {
        let lua = Lua::new();
        let f = lua.create_function(lua_tcp_banner).unwrap();
        lua.globals().set("tcp_banner", f).unwrap();
        let port = listener(b"SSH-2.0-x", Duration::from_millis(300));
        let (st, bytes): (String, String) = lua
            .load(format!(
                "local r = tcp_banner{{host='127.0.0.1', port={port}, timeout_ms=2000, max_bytes=7}} return r.status, r.bytes"
            ))
            .eval()
            .unwrap();
        assert_eq!((st.as_str(), bytes.as_str()), ("read", "SSH-2.0"));
        let (st, why): (String, String) = lua
            .load("local r = tcp_banner{host='192.0.2.1', port=22} return r.status, r.why")
            .eval()
            .unwrap();
        assert_eq!(st, "refused");
        assert!(why.contains("allowlist"));
    }
}
