//! Host-mode decision for the Linux host Lemonade relay (task 2.1 of
//! `linux-host-lemonade-relay`). Host mode is armed only when the operator
//! opts in with `TILLANDSIAS_LEMONADE_HOST=1` AND a loopback
//! `GET http://localhost:13305/api/v1/health` answers 200 with `status: ok`. Without the opt-in
//! no probe is made. This module only decides and reports; launch behaviour
//! is unchanged (tasks 2.3/2.4).
//!
//! @trace order:2609-kncz

use std::io::{Read, Write};
use std::net::{TcpStream, ToSocketAddrs};
use std::time::Duration;

pub(crate) const LEMONADE_HOST_ENV: &str = "TILLANDSIAS_LEMONADE_HOST";
pub(crate) const LEMONADE_HOST_HEALTH_URL: &str = "http://localhost:13305/api/v1/health";
pub(crate) const PROBE_HOST: &str = "localhost";
pub(crate) const PROBE_PORT: u16 = 13305;
const PROBE_PATH: &str = "/api/v1/health";
const PROBE_TIMEOUT: Duration = Duration::from_secs(3);
const MAX_RESPONSE: u64 = 64 * 1024;

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum HostMode {
    /// Armed; carries the version `/health` reported, or "unknown".
    On(String),
    Off(String),
}

impl HostMode {
    /// One status-check line, per design.md "Choosing host mode":
    /// `lemonade=host:<version>` or `lemonade=host:off (<reason>)`.
    pub(crate) fn status_line(&self) -> String {
        match self {
            HostMode::On(version) => format!("lemonade=host:{version}"),
            HostMode::Off(reason) => format!("lemonade=host:off ({reason})"),
        }
    }
}

/// Pure decision: `env` is the opt-in value, `probe` returns the raw HTTP
/// response (status code, body) or Err(reason). The probe is not called
/// without the opt-in.
pub(crate) fn decide_host_mode(
    env: Option<&str>,
    probe: impl FnOnce() -> Result<(u16, String), String>,
) -> HostMode {
    if env != Some("1") {
        return HostMode::Off(format!("{LEMONADE_HOST_ENV} not set to 1"));
    }
    match probe().and_then(|(code, body)| judge_health(code, &body)) {
        Ok(version) => HostMode::On(version),
        Err(e) => HostMode::Off(format!("{LEMONADE_HOST_HEALTH_URL} unhealthy: {e}")),
    }
}

/// 200 AND a JSON body with `status: "ok"`; returns `version` or "unknown".
pub(crate) fn judge_health(code: u16, body: &str) -> Result<String, String> {
    if code != 200 {
        return Err(format!("HTTP status {code}"));
    }
    let v: serde_json::Value =
        serde_json::from_str(body).map_err(|e| format!("body not JSON: {e}"))?;
    match v.get("status").and_then(|s| s.as_str()) {
        Some("ok") => {}
        other => return Err(format!("status {other:?}, want \"ok\"")),
    }
    Ok(v.get("version")
        .and_then(|s| s.as_str())
        .filter(|s| !s.is_empty())
        .unwrap_or("unknown")
        .to_string())
}

/// Real loopback probe: HTTP/1.0 GET via `localhost`; returns (status, body).
pub(crate) fn probe_health() -> Result<(u16, String), String> {
    http_call(
        PROBE_HOST,
        PROBE_PORT,
        "GET",
        PROBE_PATH,
        None,
        PROBE_TIMEOUT,
    )
}

/// One HTTP/1.0 request to `host:port`, connecting only to a loopback
/// resolution of `host` (a name, e.g. `localhost`). `body` is JSON when set.
/// Returns (status, body). Used by the probe and by `gpu_queue::HostLemonade`
/// (order 2609-kncz, task 4.1).
pub(crate) fn http_call(
    host: &str,
    port: u16,
    method: &str,
    path: &str,
    body: Option<&str>,
    timeout: Duration,
) -> Result<(u16, String), String> {
    let addrs = (host, port)
        .to_socket_addrs()
        .map_err(|e| format!("resolve {host}: {e}"))?;
    let mut last = format!("no loopback address for {host}");
    for addr in addrs.filter(|a| a.ip().is_loopback()) {
        match TcpStream::connect_timeout(&addr, timeout) {
            Ok(mut s) => {
                s.set_read_timeout(Some(timeout)).ok();
                s.set_write_timeout(Some(timeout)).ok();
                let mut req = format!("{method} {path} HTTP/1.0\r\nHost: {host}:{port}\r\n");
                if let Some(b) = body {
                    req.push_str(&format!(
                        "Content-Type: application/json\r\nContent-Length: {}\r\n",
                        b.len()
                    ));
                }
                req.push_str("\r\n");
                req.push_str(body.unwrap_or(""));
                s.write_all(req.as_bytes()).map_err(|e| e.to_string())?;
                let mut raw = Vec::new();
                (&mut s)
                    .take(MAX_RESPONSE)
                    .read_to_end(&mut raw)
                    .map_err(|e| e.to_string())?;
                return parse_response(&String::from_utf8_lossy(&raw));
            }
            Err(e) => last = format!("connect: {e}"),
        }
    }
    Err(last)
}

fn parse_response(raw: &str) -> Result<(u16, String), String> {
    let code = raw
        .split_whitespace()
        .nth(1)
        .and_then(|c| c.parse::<u16>().ok())
        .ok_or_else(|| "malformed HTTP response".to_string())?;
    let body = raw.split_once("\r\n\r\n").map(|(_, b)| b).unwrap_or("");
    Ok((code, body.to_string()))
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

    fn ok(body: &str) -> impl FnOnce() -> Result<(u16, String), String> {
        let b = body.to_string();
        move || Ok((200, b))
    }

    #[test]
    fn env_unset_is_off_without_probing() {
        let probed = Cell::new(false);
        for env in [None, Some("0"), Some("")] {
            let m = decide_host_mode(env, || {
                probed.set(true);
                Ok((200, r#"{"status":"ok"}"#.into()))
            });
            assert!(matches!(m, HostMode::Off(_)));
        }
        assert!(!probed.get(), "no probe without the opt-in");
    }

    #[test]
    fn healthy_with_version_is_on() {
        let m = decide_host_mode(Some("1"), ok(r#"{"status":"ok","version":"9.1.2"}"#));
        assert_eq!(m, HostMode::On("9.1.2".into()));
        assert_eq!(m.status_line(), "lemonade=host:9.1.2");
    }

    #[test]
    fn healthy_without_version_is_unknown() {
        let m = decide_host_mode(Some("1"), ok(r#"{"status":"ok"}"#));
        assert_eq!(m.status_line(), "lemonade=host:unknown");
    }

    #[test]
    fn status_not_ok_or_non_200_is_off() {
        for (code, body) in [
            (200, r#"{"status":"loading"}"#),
            (200, "not json"),
            (503, r#"{"status":"ok"}"#),
        ] {
            let m = decide_host_mode(Some("1"), move || Ok((code, body.to_string())));
            assert!(matches!(m, HostMode::Off(_)), "{code} {body}");
        }
    }

    #[test]
    fn unreachable_is_off_with_reason() {
        let m = decide_host_mode(Some("1"), || Err("connect: refused".into()));
        assert!(m.status_line().starts_with("lemonade=host:off ("));
        assert!(m.status_line().contains("connect: refused"));
    }

    #[test]
    fn parses_raw_http_response() {
        let (c, b) = parse_response("HTTP/1.1 200 OK\r\nA: b\r\n\r\n{\"status\":\"ok\"}").unwrap();
        assert_eq!((c, b.as_str()), (200, r#"{"status":"ok"}"#));
        assert!(parse_response("garbage").is_err());
    }

    #[test]
    fn probe_uses_localhost_name_and_3s_timeout() {
        assert_eq!(PROBE_HOST, "localhost");
        assert!(LEMONADE_HOST_HEALTH_URL.starts_with("http://localhost:"));
        assert_eq!(PROBE_TIMEOUT, Duration::from_secs(3));
    }
}
