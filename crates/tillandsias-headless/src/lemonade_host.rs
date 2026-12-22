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
    #[cfg_attr(not(target_os = "linux"), allow(dead_code))] // the --status-check report is Linux-only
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

/// The host-side Experts commands' one way to the enclave's Lemonade (2977-45dt).
/// The host's loopback port first (macOS, Windows, a dev host that publishes
/// it); else, on a Linux host where Lemonade runs only inside the inference
/// container on the internal enclave network, a `curl` run INSIDE that
/// container through `podman exec`, so no port is ever published. `Err` names
/// both failures; a caller must report it as unreachable, never as empty.
pub(crate) fn lemonade_call(
    method: &str,
    path: &str,
    body: Option<&str>,
    timeout: Duration,
) -> Result<(u16, String), String> {
    let local = match http_call(PROBE_HOST, PROBE_PORT, method, path, body, timeout) {
        Ok(r) => return Ok(r),
        Err(e) => e,
    };
    let Some(container) = crate::accel_probe::resolve_inference_container() else {
        return Err(format!(
            "host localhost:{PROBE_PORT}: {local}; no inference container"
        ));
    };
    let argv = container_curl_argv(&container, method, path, body.is_some(), timeout);
    let out = tillandsias_podman::podman_cmd_sync()
        .args(&argv)
        .output_bounded_with_stdin(
            body.unwrap_or("").as_bytes(),
            timeout + Duration::from_secs(10),
        )
        .map_err(|e| format!("host: {local}; podman exec {container}: {e}"))?;
    if !out.status.success() {
        return Err(format!(
            "host: {local}; podman exec {container}: {}",
            String::from_utf8_lossy(&out.stderr).trim()
        ));
    }
    split_curl_output(&String::from_utf8_lossy(&out.stdout))
        .ok_or_else(|| format!("host: {local}; podman exec {container}: no status line"))
}

/// `podman exec` argv for one request to Lemonade from inside its container.
pub(crate) fn container_curl_argv(
    container: &str,
    method: &str,
    path: &str,
    has_body: bool,
    timeout: Duration,
) -> Vec<String> {
    let mut a: Vec<String> = ["exec", "-i", container, "curl", "-sS", "-m"]
        .map(String::from)
        .to_vec();
    a.push(timeout.as_secs().max(1).to_string());
    a.extend([
        "-X".into(),
        method.into(),
        "-w".into(),
        "\n%{http_code}".into(),
    ]);
    if has_body {
        a.extend(
            [
                "-H",
                "Content-Type: application/json",
                "--data-binary",
                "@-",
            ]
            .map(String::from),
        );
    }
    a.push(format!("http://localhost:{PROBE_PORT}{path}"));
    a
}

/// curl's body followed by `\n<status>` (from `-w`), split back apart.
pub(crate) fn split_curl_output(stdout: &str) -> Option<(u16, String)> {
    let (body, code) = stdout.rsplit_once('\n')?;
    let code: u16 = code.trim().parse().ok()?;
    (code != 0).then(|| (code, body.to_string()))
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
#[cfg_attr(not(target_os = "linux"), allow(dead_code))] // the --status-check report is Linux-only
pub(crate) fn current_host_mode() -> HostMode {
    let env = std::env::var(LEMONADE_HOST_ENV).ok();
    decide_host_mode(env.as_deref(), probe_health)
}

/// How long a cached "on" is trusted (2609-kncz): a lemond stop is noticed
/// within this.
#[cfg_attr(
    any(not(feature = "host-services"), not(target_os = "linux")),
    allow(dead_code)
)]
pub(crate) const CACHE_ON_TTL: Duration = Duration::from_secs(30);
/// How long a cached "off" (opt-in set, probe failed) is trusted: a lemond
/// start is noticed within this.
#[cfg_attr(
    any(not(feature = "host-services"), not(target_os = "linux")),
    allow(dead_code)
)]
pub(crate) const CACHE_OFF_TTL: Duration = Duration::from_secs(10);

#[cfg_attr(
    any(not(feature = "host-services"), not(target_os = "linux")),
    allow(dead_code)
)]
pub(crate) type HostModeCache = std::sync::Mutex<Option<(std::time::Instant, HostMode)>>;

/// Cached decision for the hot gpu.* path. The env check is never cached: an
/// opt-in other than "1" is off at once, with no probe and no cache write.
/// With the opt-in, a cached answer is reused until its TTL (on 30 s, off
/// 10 s) runs out; then `probe` runs once and the answer is stored.
#[cfg_attr(
    any(not(feature = "host-services"), not(target_os = "linux")),
    allow(dead_code)
)]
pub(crate) fn decide_host_mode_cached(
    cache: &HostModeCache,
    env: Option<&str>,
    now: std::time::Instant,
    probe: impl FnOnce() -> Result<(u16, String), String>,
) -> HostMode {
    if env != Some("1") {
        return decide_host_mode(env, probe);
    }
    let mut slot = cache.lock().unwrap_or_else(|e| e.into_inner());
    if let Some((at, mode)) = slot.as_ref() {
        let ttl = match mode {
            HostMode::On(_) => CACHE_ON_TTL,
            HostMode::Off(_) => CACHE_OFF_TTL,
        };
        if now.saturating_duration_since(*at) < ttl {
            return mode.clone();
        }
    }
    let mode = decide_host_mode(env, probe);
    // 2694-wkz5: a state change (on/off, version) rewrites CAP; the same
    // answer again does not.
    #[cfg(all(
        target_os = "linux",
        feature = "host-services",
        not(feature = "listen-vsock")
    ))]
    if crate::capability::host_mode_changed(slot.as_ref().map(|(_, m)| m), &mode) {
        crate::capability::request_refresh();
        // 2713-injn: the same change is the relay's disarm/re-arm event.
        host_mode_sender().send_replace(Some(mode.clone()));
    }
    *slot = Some((now, mode.clone()));
    mode
}

/// 2713-injn: every host-mode state change, published by
/// [`decide_host_mode_cached`]. The relay disarms and re-arms on these events
/// instead of polling.
#[cfg_attr(
    any(
        not(feature = "host-services"),
        not(target_os = "linux"),
        feature = "listen-vsock"
    ),
    allow(dead_code)
)]
fn host_mode_sender() -> &'static tokio::sync::watch::Sender<Option<HostMode>> {
    static TX: std::sync::OnceLock<tokio::sync::watch::Sender<Option<HostMode>>> =
        std::sync::OnceLock::new();
    TX.get_or_init(|| tokio::sync::watch::Sender::new(None))
}

/// Subscribe to host-mode change events (2713-injn).
#[cfg_attr(
    any(
        not(feature = "host-services"),
        not(target_os = "linux"),
        feature = "listen-vsock"
    ),
    allow(dead_code)
)]
pub(crate) fn host_mode_events() -> tokio::sync::watch::Receiver<Option<HostMode>> {
    host_mode_sender().subscribe()
}

/// The cached decision with the real env, clock and probe. Used by
/// `gpu_queue::default_lemonade`; `--status-check` uses the uncached
/// [`current_host_mode`].
#[cfg_attr(
    any(test, not(feature = "host-services"), not(target_os = "linux")),
    allow(dead_code)
)]
pub(crate) fn cached_host_mode() -> HostMode {
    static CACHE: HostModeCache = std::sync::Mutex::new(None);
    let env = std::env::var(LEMONADE_HOST_ENV).ok();
    decide_host_mode_cached(
        &CACHE,
        env.as_deref(),
        std::time::Instant::now(),
        probe_health,
    )
}

#[cfg(test)]
mod tests {
    use super::*;

    // 2977-45dt: the container route, no published port.
    #[test]
    fn the_container_route_curls_lemonade_from_inside_the_inference_container() {
        let a = container_curl_argv(
            "tillandsias-inference",
            "POST",
            "/api/v1/load",
            true,
            Duration::from_secs(30),
        );
        assert_eq!(&a[..3], ["exec", "-i", "tillandsias-inference"]);
        assert_eq!(a[3], "curl");
        assert!(a.windows(2).any(|w| w == ["--data-binary", "@-"]));
        assert_eq!(a.last().unwrap(), "http://localhost:13305/api/v1/load");
        let g = container_curl_argv("c", "GET", "/api/v1/health", false, Duration::from_secs(5));
        assert!(!g.iter().any(|x| x == "--data-binary"));
        assert_eq!(
            split_curl_output("{\"status\":\"ok\"}\n200"),
            Some((200, "{\"status\":\"ok\"}".to_string()))
        );
        // curl prints 000 when it never got an answer: that is not a reading.
        assert_eq!(split_curl_output("\n000"), None);
        assert_eq!(split_curl_output("garbage"), None);
    }
    use std::cell::Cell;

    fn ok(body: &str) -> impl FnOnce() -> Result<(u16, String), String> {
        let b = body.to_string();
        move || Ok((200, b))
    }

    #[test]
    fn cache_hits_within_ttl_and_reprobes_after_expiry() {
        let cache: HostModeCache = std::sync::Mutex::new(None);
        let t0 = std::time::Instant::now();
        let probes = Cell::new(0);
        let healthy = || {
            probes.set(probes.get() + 1);
            Ok((200, r#"{"status":"ok","version":"1"}"#.to_string()))
        };
        let m = decide_host_mode_cached(&cache, Some("1"), t0, healthy);
        assert_eq!(m, HostMode::On("1".into()));
        // Hit: 29 s later, no probe.
        let m = decide_host_mode_cached(&cache, Some("1"), t0 + Duration::from_secs(29), healthy);
        assert_eq!((m, probes.get()), (HostMode::On("1".into()), 1));
        // On expires at 30 s: re-probed, now down -> off, cached 10 s.
        let down = || {
            probes.set(probes.get() + 1);
            Err("connect: refused".to_string())
        };
        let t1 = t0 + Duration::from_secs(30);
        assert!(matches!(
            decide_host_mode_cached(&cache, Some("1"), t1, down),
            HostMode::Off(_)
        ));
        assert_eq!(probes.get(), 2);
        let m = decide_host_mode_cached(&cache, Some("1"), t1 + Duration::from_secs(9), healthy);
        assert!(matches!(m, HostMode::Off(_)), "off cached for 10 s");
        assert_eq!(probes.get(), 2);
        // Off expires at 10 s: a restarted lemond is noticed.
        let m = decide_host_mode_cached(&cache, Some("1"), t1 + Duration::from_secs(10), healthy);
        assert_eq!((m, probes.get()), (HostMode::On("1".into()), 3));
    }

    #[test]
    fn cache_env_off_bypasses_probe_and_cache() {
        let t0 = std::time::Instant::now();
        let cache: HostModeCache = std::sync::Mutex::new(Some((t0, HostMode::On("1".into()))));
        let probed = Cell::new(false);
        for env in [None, Some("0")] {
            let m = decide_host_mode_cached(&cache, env, t0, || {
                probed.set(true);
                Ok((200, r#"{"status":"ok"}"#.into()))
            });
            assert!(
                matches!(m, HostMode::Off(_)),
                "a cached on never outlives the opt-in"
            );
        }
        assert!(!probed.get());
        // The cache was neither read nor written.
        assert_eq!(*cache.lock().unwrap(), Some((t0, HostMode::On("1".into()))));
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
