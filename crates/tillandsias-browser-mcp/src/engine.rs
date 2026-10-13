//! Engine-neutral window control (order 1656-twhk).
//!
//! The typed tools (navigate, evaluate, screenshot, click, type, console and
//! network tails, set_device) act on a window through [`WindowEngine`],
//! whatever the window's engine speaks:
//!
//! - a Chromium window: its one CDP session ([`WindowCdp`], 1655-urz9);
//! - a WebKit window: its launcher's control socket ([`WebKitControl`]), which
//!   runs each request with Playwright inside the container.
//!
//! Raw `browser.cdp` is CDP itself, so only a Chromium window offers it
//! ([`WindowEngine::raw_cdp`]); a WebKit window answers ENGINE_UNSUPPORTED.
//!
//! The WebKit control protocol: one JSON object per line, both ways, on a
//! Unix socket in a per-window 0700 host directory only the tray mounts, for
//! exactly one client (the tray), like the CDP relay. Requests are
//! `{"id": N, "op": "...", ...}`; replies are `{"id": N, "ok": true,
//! "result": ...}` or `{"id": N, "ok": false, "error": "..."}`.
//!
//! @trace spec:host-browser-mcp, spec:browser-window-modes

use base64::Engine as _;
use parking_lot::Mutex;
use serde_json::{Value, json};
use std::io::{BufRead, BufReader, Write};
use std::path::Path;
use std::time::Duration;

use crate::cdp_client::CdpError;
use crate::launcher::Engine;
use crate::window_cdp::{DeviceEmulation, WindowCdp};

/// What the typed tools need from a window, on any engine.
pub trait WindowEngine: Send + Sync + std::fmt::Debug {
    fn engine(&self) -> Engine;
    fn navigate(&self, url: &str) -> Result<(), CdpError>;
    fn evaluate(&self, expression: &str) -> Result<Value, CdpError>;
    fn screenshot(&self, full_page: bool) -> Result<Vec<u8>, CdpError>;
    fn click(&self, selector: &str) -> Result<(), CdpError>;
    fn type_text(&self, selector: &str, text: &str) -> Result<(), CdpError>;
    fn console_tail(&self, limit: usize) -> Result<Vec<Value>, CdpError>;
    fn network_tail(&self, limit: usize) -> Result<Vec<Value>, CdpError>;
    /// Re-emulate the window. `Some(notice)` when the user must be told
    /// something, e.g. that the page was reloaded.
    fn set_device(&self, device: DeviceEmulation) -> Result<Option<String>, CdpError>;
    /// The window's CDP session, when its engine speaks CDP.
    fn raw_cdp(&self) -> Option<&WindowCdp> {
        None
    }
}

impl WindowEngine for WindowCdp {
    fn engine(&self) -> Engine {
        Engine::Chromium
    }
    fn navigate(&self, url: &str) -> Result<(), CdpError> {
        WindowCdp::navigate(self, url)
    }
    fn evaluate(&self, expression: &str) -> Result<Value, CdpError> {
        WindowCdp::evaluate(self, expression)
    }
    fn screenshot(&self, full_page: bool) -> Result<Vec<u8>, CdpError> {
        let page = self.page()?;
        self.connection().screenshot(&page, full_page)
    }
    fn click(&self, selector: &str) -> Result<(), CdpError> {
        let page = self.page()?;
        self.connection().click(&page, selector)
    }
    fn type_text(&self, selector: &str, text: &str) -> Result<(), CdpError> {
        let page = self.page()?;
        self.connection().type_text(&page, selector, text)
    }
    fn console_tail(&self, limit: usize) -> Result<Vec<Value>, CdpError> {
        Ok(WindowCdp::console_tail(self, limit))
    }
    fn network_tail(&self, limit: usize) -> Result<Vec<Value>, CdpError> {
        Ok(WindowCdp::network_tail(self, limit))
    }
    fn set_device(&self, device: DeviceEmulation) -> Result<Option<String>, CdpError> {
        WindowCdp::set_device(self, device).map(|()| None)
    }
    fn raw_cdp(&self) -> Option<&WindowCdp> {
        Some(self)
    }
}

/// How long a WebKit control request may take (a navigation can be slow).
const CONTROL_TIMEOUT: Duration = Duration::from_secs(60);

/// The tray's client of a WebKit window's control socket.
pub struct WebKitControl {
    io: Mutex<(
        BufReader<Box<dyn std::io::Read + Send>>,
        Box<dyn std::io::Write + Send>,
    )>,
    next_id: Mutex<u64>,
    close: Box<dyn Fn() + Send + Sync>,
    /// Development mode, enforced HERE as well as in the launcher, so a
    /// bypass of one side is not enough (coordinator ruling, 1656-twhk).
    dev: bool,
}

impl std::fmt::Debug for WebKitControl {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("WebKitControl")
            .field("dev", &self.dev)
            .finish_non_exhaustive()
    }
}

impl WebKitControl {
    /// Connect to a window's control socket, waiting up to `budget` for the
    /// launcher to create it.
    #[cfg(unix)]
    pub fn connect(socket: &Path, budget: Duration, dev: bool) -> Result<Self, CdpError> {
        use std::os::unix::net::UnixStream;
        let deadline = std::time::Instant::now() + budget;
        loop {
            match UnixStream::connect(socket) {
                Ok(stream) => return Self::from_stream(stream, dev),
                Err(e) if std::time::Instant::now() >= deadline => {
                    return Err(CdpError::ConnectionFailed(format!(
                        "{} did not accept within {budget:?}: {e}",
                        socket.display()
                    )));
                }
                Err(_) => std::thread::sleep(Duration::from_millis(100)),
            }
        }
    }

    #[cfg(not(unix))]
    pub fn connect(socket: &Path, _budget: Duration, _dev: bool) -> Result<Self, CdpError> {
        Err(CdpError::Unsupported(format!(
            "the WebKit window control ({}) is a Unix socket; this host has no transport for it",
            socket.display()
        )))
    }

    #[cfg(unix)]
    pub fn from_stream(stream: std::os::unix::net::UnixStream, dev: bool) -> Result<Self, CdpError> {
        stream.set_read_timeout(Some(CONTROL_TIMEOUT))?;
        let reader = stream.try_clone()?;
        let closer = stream.try_clone()?;
        Ok(Self {
            io: Mutex::new((BufReader::new(Box::new(reader)), Box::new(stream))),
            next_id: Mutex::new(0),
            close: Box::new(move || {
                let _ = closer.shutdown(std::net::Shutdown::Both);
            }),
            dev,
        })
    }

    /// The broker's half of the dev gate: evaluate and the tails need a
    /// window opened with dev: true. The launcher refuses them too.
    fn dev_only(&self, op: &str) -> Result<(), CdpError> {
        if self.dev {
            Ok(())
        } else {
            Err(CdpError::DevModeRequired(op.to_string()))
        }
    }

    /// One request, one reply (the tray's calls on one window are serial).
    pub fn call(&self, op: &str, mut args: Value) -> Result<Value, CdpError> {
        let id = {
            let mut n = self.next_id.lock();
            *n += 1;
            *n
        };
        args["id"] = json!(id);
        args["op"] = json!(op);
        let mut line = serde_json::to_vec(&args).map_err(|e| CdpError::ProtocolError {
            code: -32700,
            message: format!("JSON encode error: {e}"),
        })?;
        line.push(b'\n');
        let mut io = self.io.lock();
        io.1.write_all(&line)
            .and_then(|()| io.1.flush())
            .map_err(|e| CdpError::ConnectionFailed(format!("write failed: {e}")))?;
        let mut reply = String::new();
        loop {
            reply.clear();
            match io.0.read_line(&mut reply) {
                Ok(0) => {
                    return Err(CdpError::ConnectionFailed(
                        "the WebKit window closed its control socket".into(),
                    ));
                }
                Ok(_) => {}
                Err(e)
                    if matches!(
                        e.kind(),
                        std::io::ErrorKind::WouldBlock | std::io::ErrorKind::TimedOut
                    ) =>
                {
                    return Err(CdpError::Timeout);
                }
                Err(e) => return Err(CdpError::ConnectionFailed(format!("read failed: {e}"))),
            }
            let Ok(msg) = serde_json::from_str::<Value>(reply.trim()) else {
                continue;
            };
            if msg["id"] != json!(id) {
                continue;
            }
            if msg["ok"] == true {
                return Ok(msg.get("result").cloned().unwrap_or(Value::Null));
            }
            let error = msg["error"].as_str().unwrap_or("unknown error").to_string();
            if error.starts_with("ELEMENT_NOT_FOUND") {
                return Err(CdpError::ElementNotFound {
                    selector: args["selector"].as_str().unwrap_or("").to_string(),
                });
            }
            return Err(CdpError::ProtocolError {
                code: -1,
                message: error,
            });
        }
    }
}

impl Drop for WebKitControl {
    fn drop(&mut self) {
        (self.close)();
    }
}

fn tail(result: Value) -> Vec<Value> {
    result["entries"].as_array().cloned().unwrap_or_default()
}

impl WindowEngine for WebKitControl {
    fn engine(&self) -> Engine {
        Engine::WebKit
    }
    fn navigate(&self, url: &str) -> Result<(), CdpError> {
        self.call("navigate", json!({ "url": url })).map(drop)
    }
    fn evaluate(&self, expression: &str) -> Result<Value, CdpError> {
        self.dev_only("evaluate")?;
        self.call("evaluate", json!({ "expression": expression }))
            .map(|r| r.get("value").cloned().unwrap_or(Value::Null))
    }
    fn screenshot(&self, full_page: bool) -> Result<Vec<u8>, CdpError> {
        let r = self.call("screenshot", json!({ "full_page": full_page }))?;
        let data = r["data"]
            .as_str()
            .ok_or_else(|| CdpError::ScreenshotFailed("no data in response".into()))?;
        base64::engine::general_purpose::STANDARD
            .decode(data)
            .map_err(|e| CdpError::ScreenshotFailed(format!("base64 decode error: {e}")))
    }
    fn click(&self, selector: &str) -> Result<(), CdpError> {
        self.call("click", json!({ "selector": selector })).map(drop)
    }
    fn type_text(&self, selector: &str, text: &str) -> Result<(), CdpError> {
        self.call("type", json!({ "selector": selector, "text": text }))
            .map(drop)
    }
    fn console_tail(&self, limit: usize) -> Result<Vec<Value>, CdpError> {
        self.dev_only("console_tail")?;
        self.call("console_tail", json!({ "limit": limit })).map(tail)
    }
    fn network_tail(&self, limit: usize) -> Result<Vec<Value>, CdpError> {
        self.dev_only("network_tail")?;
        self.call("network_tail", json!({ "limit": limit })).map(tail)
    }
    /// Playwright cannot change dpr, UA or isMobile on a live context, so
    /// the launcher opens a new context at the current URL (coordinator
    /// ruling): the page is reloaded and its state is NOT preserved.
    fn set_device(&self, device: DeviceEmulation) -> Result<Option<String>, CdpError> {
        self.call(
            "set_device",
            json!({
                "context": device.playwright_context(),
                "max_touch_points": device.max_touch_points,
            }),
        )?;
        Ok(Some(
            "reloaded, page state was not preserved: a WebKit (approximates Safari) window \
             changes device by reopening its page in a new context"
                .to_string(),
        ))
    }
}

#[cfg(all(test, unix))]
pub(crate) mod tests {
    use super::*;
    use std::os::unix::net::UnixStream;

    /// A scripted stand-in for the WebKit launcher's control socket.
    pub(crate) fn fake_webkit(
        answer: impl Fn(&Value) -> Value + Send + 'static,
    ) -> (UnixStream, std::thread::JoinHandle<Vec<Value>>) {
        let (ours, theirs) = UnixStream::pair().unwrap();
        let handle = std::thread::spawn(move || {
            let mut seen = Vec::new();
            let mut writer = theirs.try_clone().unwrap();
            let reader = BufReader::new(theirs);
            for line in reader.lines() {
                let Ok(line) = line else { break };
                let msg: Value = serde_json::from_str(&line).unwrap();
                seen.push(msg.clone());
                let mut reply = answer(&msg);
                reply["id"] = msg["id"].clone();
                if writeln!(writer, "{reply}").is_err() {
                    break;
                }
            }
            seen
        });
        (ours, handle)
    }

    #[test]
    fn webkit_control_speaks_json_lines_and_maps_errors() {
        let (stream, fake) = fake_webkit(|m| match m["op"].as_str() {
            Some("evaluate") => json!({ "ok": true, "result": { "value": 2 } }),
            Some("screenshot") => json!({ "ok": true, "result": { "data": "iVBORw==" } }),
            Some("console_tail") => {
                json!({ "ok": true, "result": { "entries": [ { "type": "log", "text": "hi" } ] } })
            }
            Some("click") => json!({ "ok": false, "error": "ELEMENT_NOT_FOUND: #x" }),
            _ => json!({ "ok": false, "error": "boom" }),
        });
        let control = WebKitControl::from_stream(stream, true).unwrap();
        assert_eq!(control.engine(), Engine::WebKit);
        assert_eq!(control.evaluate("1+1").unwrap(), json!(2));
        assert_eq!(control.screenshot(false).unwrap(), b"\x89PNG");
        assert_eq!(control.console_tail(10).unwrap()[0]["text"], "hi");
        assert!(matches!(
            control.click("#x"),
            Err(CdpError::ElementNotFound { .. })
        ));
        assert!(matches!(
            control.navigate("https://x/"),
            Err(CdpError::ProtocolError { .. })
        ));
        assert!(control.raw_cdp().is_none(), "WebKit offers no raw CDP");
        drop(control);
        let seen = fake.join().unwrap();
        let ops: Vec<&str> = seen.iter().map(|m| m["op"].as_str().unwrap()).collect();
        assert_eq!(
            ops,
            ["evaluate", "screenshot", "console_tail", "click", "navigate"]
        );
        let ids: Vec<u64> = seen.iter().map(|m| m["id"].as_u64().unwrap()).collect();
        assert_eq!(ids, [1, 2, 3, 4, 5]);
    }

    /// The broker's half of the dev gate: a normal window's control refuses
    /// evaluate and the tails before anything reaches the launcher.
    #[test]
    fn a_normal_webkit_window_refuses_dev_ops_in_the_broker() {
        let (stream, fake) = fake_webkit(|_| json!({ "ok": true, "result": {} }));
        let control = WebKitControl::from_stream(stream, false).unwrap();
        assert!(matches!(control.evaluate("1+1"), Err(CdpError::DevModeRequired(_))));
        assert!(matches!(control.console_tail(5), Err(CdpError::DevModeRequired(_))));
        assert!(matches!(control.network_tail(5), Err(CdpError::DevModeRequired(_))));
        control.navigate("https://www.acme.localhost:18443/").unwrap();
        drop(control);
        let seen = fake.join().unwrap();
        let ops: Vec<&str> = seen.iter().map(|m| m["op"].as_str().unwrap()).collect();
        assert_eq!(ops, ["navigate"], "no dev op reached the launcher");
    }
}
