//! Host-mode decision for the Linux host Lemonade relay (task 2.1 of
//! `linux-host-lemonade-relay`). Host mode is armed only when the operator
//! opts in with `TILLANDSIAS_LEMONADE_HOST=1` AND a loopback
//! `GET http://localhost:13305/api/v1/health` answers 200. Without the opt-in
//! no probe is made. This module only decides and reports; launch behaviour
//! is unchanged (tasks 2.3/2.4).
//!
//! @trace order:2609-kncz

use std::io::{Read, Write};
use std::net::{TcpStream, ToSocketAddrs};
use std::time::Duration;

pub(crate) const LEMONADE_HOST_ENV: &str = "TILLANDSIAS_LEMONADE_HOST";
pub(crate) const LEMONADE_HOST_HEALTH_URL: &str = "http://localhost:13305/api/v1/health";
const PROBE_HOST: &str = "localhost";
const PROBE_PORT: u16 = 13305;
const PROBE_PATH: &str = "/api/v1/health";
const PROBE_TIMEOUT: Duration = Duration::from_secs(1);

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum HostMode {
    On,
    Off(String),
}

impl HostMode {
    /// One status-check line: `lemonade-host:on (...)` or `lemonade-host:off (<reason>)`.
    pub(crate) fn status_line(&self) -> String {
        match self {
            HostMode::On => format!("lemonade-host:on ({LEMONADE_HOST_HEALTH_URL} healthy)"),
            HostMode::Off(reason) => format!("lemonade-host:off ({reason})"),
        }
    }
}

/// Pure decision: `env` is the opt-in value, `probe` returns Ok(()) on a 200
/// health answer or Err(reason). The probe is not called without the opt-in.
pub(crate) fn decide_host_mode(
    env: Option<&str>,
    probe: impl FnOnce() -> Result<(), String>,
) -> HostMode {
    if env != Some("1") {
        return HostMode::Off(format!("{LEMONADE_HOST_ENV} not set to 1"));
    }
    match probe() {
        Ok(()) => HostMode::On,
        Err(e) => HostMode::Off(format!("{LEMONADE_HOST_HEALTH_URL} unhealthy: {e}")),
    }
}

/// Real loopback probe: HTTP/1.0 GET via `localhost`, 200 required.
pub(crate) fn probe_health() -> Result<(), String> {
    let addrs = (PROBE_HOST, PROBE_PORT)
        .to_socket_addrs()
        .map_err(|e| format!("resolve {PROBE_HOST}: {e}"))?;
    let mut last = String::from("no loopback address for localhost");
    for addr in addrs.filter(|a| a.ip().is_loopback()) {
        match TcpStream::connect_timeout(&addr, PROBE_TIMEOUT) {
            Ok(mut s) => {
                s.set_read_timeout(Some(PROBE_TIMEOUT)).ok();
                s.set_write_timeout(Some(PROBE_TIMEOUT)).ok();
                let req =
                    format!("GET {PROBE_PATH} HTTP/1.0\r\nHost: {PROBE_HOST}:{PROBE_PORT}\r\n\r\n");
                s.write_all(req.as_bytes()).map_err(|e| e.to_string())?;
                let mut buf = [0u8; 64];
                let n = s.read(&mut buf).map_err(|e| e.to_string())?;
                let head = String::from_utf8_lossy(&buf[..n]);
                let status = head.split_whitespace().nth(1).unwrap_or("");
                return if status == "200" {
                    Ok(())
                } else {
                    Err(format!("HTTP status {status:?}"))
                };
            }
            Err(e) => last = format!("connect: {e}"),
        }
    }
    Err(last)
}

/// Decide from the process environment with the real probe.
pub(crate) fn current_host_mode() -> HostMode {
    let env = std::env::var(LEMONADE_HOST_ENV).ok();
    decide_host_mode(env.as_deref(), probe_health)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::cell::Cell;

    #[test]
    fn env_unset_is_off_without_probing() {
        let probed = Cell::new(false);
        for env in [None, Some("0"), Some("")] {
            let m = decide_host_mode(env, || {
                probed.set(true);
                Ok(())
            });
            assert!(matches!(m, HostMode::Off(_)));
        }
        assert!(!probed.get(), "no probe without the opt-in");
    }

    #[test]
    fn env_set_and_healthy_is_on() {
        let m = decide_host_mode(Some("1"), || Ok(()));
        assert_eq!(m, HostMode::On);
        assert!(m.status_line().starts_with("lemonade-host:on"));
    }

    #[test]
    fn env_set_and_unreachable_is_off_with_reason() {
        let m = decide_host_mode(Some("1"), || Err("connect: refused".into()));
        match &m {
            HostMode::Off(r) => assert!(r.contains("connect: refused"), "{r}"),
            HostMode::On => panic!("must be off"),
        }
        assert!(m.status_line().starts_with("lemonade-host:off ("));
    }

    #[test]
    fn probe_uses_localhost_name() {
        assert_eq!(PROBE_HOST, "localhost");
        assert!(LEMONADE_HOST_HEALTH_URL.starts_with("http://localhost:"));
    }
}
