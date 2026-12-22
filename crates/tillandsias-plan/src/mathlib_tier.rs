//! The Mathlib tier of Local Experts (order 3024-zimc).
//!
//! A Lean project's forge runs lean-forge's `lemma-finder serve` in its service
//! slot (8007342/lean `tools/lemma-finder/PROTOCOL.md`, protocol v1). This tier
//! asks it and adds what it says to the retrieve answer as one `mathlib` object.
//! It builds no index of its own and never re-thresholds the service's scores.
//!
//! Only a project whose `lake-manifest.json` pins Mathlib gets the tier; every
//! other answer is byte-for-byte what it was before.
//!
//! The service listens on 127.0.0.1:7701 of the forge's own network namespace,
//! so only this forge reaches it (PROTOCOL.md). `TILLANDSIAS_MATHLIB_SEARCH_ADDR`
//! overrides the address, for tests.

use std::io::{BufRead, BufReader, Write};
use std::net::{SocketAddr, TcpStream, ToSocketAddrs};
use std::path::Path;
use std::time::Duration;

pub const PROTOCOL_V: u64 = 1;
pub const DEFAULT_ADDR: &str = "127.0.0.1:7701";
const CONNECT: Duration = Duration::from_millis(500);
const READ: Duration = Duration::from_secs(5);
const K: u64 = 8;

/// The Mathlib revision the project pins, from `lake-manifest.json` at the
/// project root or under `lean/`. None when the project does not use Mathlib.
pub fn manifest_commit(root: &Path) -> Option<String> {
    for rel in ["lake-manifest.json", "lean/lake-manifest.json"] {
        let Ok(text) = std::fs::read_to_string(root.join(rel)) else {
            continue;
        };
        let Ok(v) = serde_json::from_str::<serde_json::Value>(&text) else {
            continue;
        };
        let rev = v["packages"].as_array().and_then(|ps| {
            ps.iter()
                .find(|p| p["name"].as_str() == Some("mathlib"))
                .and_then(|p| p["rev"].as_str())
                .map(str::to_string)
        });
        if rev.is_some() {
            return rev;
        }
    }
    None
}

fn addr() -> String {
    std::env::var("TILLANDSIAS_MATHLIB_SEARCH_ADDR")
        .ok()
        .filter(|a| !a.trim().is_empty())
        .unwrap_or_else(|| DEFAULT_ADDR.to_string())
}

enum Ask {
    Reply(serde_json::Value),
    NotRunning(String),
    Broken(String),
}

fn ask(addr: &str, request: &serde_json::Value) -> Ask {
    let target: Option<SocketAddr> = addr.to_socket_addrs().ok().and_then(|mut a| a.next());
    let Some(target) = target else {
        return Ask::Broken(format!("{addr} is not an address"));
    };
    let mut s = match TcpStream::connect_timeout(&target, CONNECT) {
        Ok(s) => s,
        Err(e) => return Ask::NotRunning(e.to_string()),
    };
    let _ = s.set_read_timeout(Some(READ));
    let _ = s.set_write_timeout(Some(READ));
    let mut line = request.to_string();
    line.push('\n');
    if let Err(e) = s.write_all(line.as_bytes()) {
        return Ask::Broken(format!("sending to {addr}: {e}"));
    }
    let mut reply = String::new();
    match BufReader::new(s).read_line(&mut reply) {
        Ok(0) => Ask::Broken(format!("{addr} closed the connection without a reply")),
        Ok(_) => match serde_json::from_str(reply.trim()) {
            Ok(v) => Ask::Reply(v),
            Err(_) => Ask::Broken(format!("{addr} answered a line that is not JSON")),
        },
        Err(e) => Ask::Broken(format!(
            "no reply from {addr} within {}s: {e}",
            READ.as_secs()
        )),
    }
}

const START: &str = "start the project's lean-search service (`[[services]]` named lean-search in .tillandsias/config.toml), or search by name with lean_local_search meanwhile";

/// The `mathlib` object for `query`, or None for a project without Mathlib.
pub fn tier(root: &Path, query: &str) -> Option<serde_json::Value> {
    tier_at(root, query, &addr())
}

/// [`tier`] against an explicit service address.
pub fn tier_at(root: &Path, query: &str, addr: &str) -> Option<serde_json::Value> {
    let pinned = manifest_commit(root)?;
    // hybrid, explicitly: the only mode that refuses (no-confident-hit) when Mathlib
    // lacks the thing asked about; `text` never refuses (PROTOCOL.md, lean-forge).
    let request = serde_json::json!({"v": PROTOCOL_V, "kind": "search", "query": query, "k": K, "mode": "hybrid"});
    Some(judge(&pinned, addr, ask(addr, &request)))
}

fn judge(pinned: &str, addr: &str, asked: Ask) -> serde_json::Value {
    use serde_json::json;
    let reply = match asked {
        Ask::Reply(v) => v,
        Ask::NotRunning(e) => {
            return json!({"status": "not-running",
                "detail": format!("Mathlib search is not running in this project's slot ({addr}: {e})"),
                "remedy": START});
        }
        Ask::Broken(e) => {
            return json!({"status": "unavailable", "detail": e, "remedy": START});
        }
    };
    if reply["v"].as_u64() != Some(PROTOCOL_V) || reply["refused"] == "bad-version" {
        return json!({"status": "unavailable",
            "detail": format!("the Mathlib search service speaks protocol {}, this tier speaks {PROTOCOL_V}", reply["v"]),
            "remedy": "update tillandsias-plan or the lean-search service so both speak the same protocol version"});
    }
    if let Some(served) = reply["mathlib_commit"].as_str().filter(|s| *s != pinned) {
        return json!({"status": "mathlib-commit-mismatch",
                "detail": format!("the search index was built from Mathlib {served}, but this project's lake-manifest.json pins {pinned}"),
                "remedy": "restart the lean-search service so it rebuilds its index for the pinned Mathlib; until then its hits may name lemmas this project does not have"});
    }
    match reply["refused"].as_str() {
        None => {}
        Some("no-confident-hit") => {
            return json!({"status": "no-confident-hit", "mathlib_commit": pinned,
                "best_score": reply["best_score"], "floor": reply["floor"],
                "detail": "nothing in Mathlib clears the search service's floor; try the lemma's likely name, or describe its statement"});
        }
        Some("not-ready") => {
            // retry_after_s is advice only (PROTOCOL.md): reported once, never looped on.
            return json!({"status": "not-ready", "detail": reply["detail"],
                "retry_after_s": reply["retry_after_s"],
                "remedy": "ask again later; the service is warming or its embedder is down"});
        }
        Some(other) => {
            return json!({"status": "unavailable", "detail": format!("the search service refused: {other}: {}", reply["detail"]),
                "remedy": START});
        }
    }
    let hits: Vec<serde_json::Value> = reply["hits"]
        .as_array()
        .map(|hs| {
            hs.iter()
                .map(|h| {
                    json!({"name": h["name"], "kind": h["kind"], "signature": h["signature"],
                        "module": h["module"], "line": h["line"], "score": h["score"], "source": h["source"]})
                })
                .collect()
        })
        .unwrap_or_default();
    json!({"status": "ok", "mathlib_commit": pinned, "hits": hits})
}

#[cfg(test)]
#[path = "mathlib_tier_tests.rs"]
mod tests;
