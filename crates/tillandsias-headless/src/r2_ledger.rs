//! ORDER 3124-twya: the one book that every R2 write is signed in first.
//!
//! @trace order:3124-twya
//! (design: openspec/changes/r2-storage-tools)
//!
//! R2 past its free amount is billed, not stopped, so the stop is here. The
//! rules are pure over the book, the clock and what the provider reported. A
//! reservation is settled only by what storage says is there, never by time.

// A refusal carries its numbers; these calls wait on a network, not on a move.
#![allow(clippy::result_large_err)]

use chrono::{DateTime, Utc};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::collections::BTreeMap;
use std::path::PathBuf;
use std::time::Duration;

const DAY_S: u64 = 86_400;
/// An upload older than this is asked about, not waited for.
pub(crate) const STALE_S: u64 = 900;

/// Well under R2's free 10 GB, 1,000,000 Class A and 10,000,000 Class B a month
/// (developers.cloudflare.com/r2/pricing, 2026-12-31).
#[derive(Clone, Debug)]
pub(crate) struct Limits {
    pub account_bytes: u64,
    pub account_a: u64,
    pub account_b: u64,
    pub project_bytes: u64,
    pub day_a: u64,
    pub day_b: u64,
    pub day_delete: u64,
}

impl Default for Limits {
    fn default() -> Self {
        Self {
            account_bytes: 8_000_000_000,
            account_a: 500_000,
            account_b: 5_000_000,
            project_bytes: 5_000_000_000,
            day_a: 2_000,
            day_b: 20_000,
            day_delete: 200,
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub(crate) enum Op {
    /// put, list
    A,
    /// get, head
    B,
    Delete,
}

/// What the provider says the whole account uses this month.
#[derive(Clone, Copy, Debug, Default)]
pub(crate) struct Reported {
    pub bytes: u64,
    pub a: u64,
    pub b: u64,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
pub(crate) struct Object {
    pub size: u64,
    /// As storage keeps it; without one an object cannot be pinned.
    pub sha256: Option<String>,
    /// The sha256 we wrote beside it. It names the content, but storage did not
    /// check it, so it is no ground for a pin.
    #[serde(default)]
    pub note: Option<String>,
    #[serde(default)]
    pub pinned: bool,
}

impl Object {
    pub fn content(&self) -> Option<&str> {
        self.sha256.as_deref().or(self.note.as_deref())
    }
}

#[derive(Clone, Debug, Serialize, Deserialize)]
struct Held {
    size: u64,
    sha256: String,
    at: u64,
}

#[derive(Clone, Default, Serialize, Deserialize)]
struct Book {
    /// The bucket was listed once, so what was there before is counted.
    #[serde(default)]
    counted: bool,
    #[serde(default)]
    objects: BTreeMap<String, Object>,
    #[serde(default)]
    held: BTreeMap<String, Held>,
    /// Day number → [A, B, delete].
    #[serde(default)]
    days: BTreeMap<u64, [u64; 3]>,
}

impl Book {
    fn bytes(&self) -> u64 {
        self.objects.values().map(|o| o.size).sum::<u64>()
            + self
                .held
                .iter()
                .filter(|(k, _)| !self.objects.contains_key(*k))
                .map(|(_, h)| h.size)
                .sum::<u64>()
    }
}

#[derive(Clone, Default, Serialize, Deserialize)]
pub(crate) struct Ledger {
    #[serde(default)]
    projects: BTreeMap<String, Book>,
    /// "2026-12" → [A, B].
    #[serde(default)]
    months: BTreeMap<String, [u64; 2]>,
}

/// "No", in the shape every quota answers with.
#[derive(Clone, Debug, PartialEq)]
pub(crate) struct Stop {
    pub state: &'static str,
    pub reason: String,
    pub resource: &'static str,
    pub scope: &'static str,
    pub used: Option<u64>,
    pub limit: Option<u64>,
    pub unit: &'static str,
    pub retry_after_s: Option<u64>,
    pub resets_at: Option<String>,
    pub instead: String,
}

impl Stop {
    pub fn new(state: &'static str, reason: impl Into<String>, instead: impl Into<String>) -> Self {
        Self {
            state,
            reason: reason.into(),
            resource: "r2",
            scope: "project",
            used: None,
            limit: None,
            unit: "",
            retry_after_s: None,
            resets_at: None,
            instead: instead.into(),
        }
    }
    pub fn json(&self) -> Value {
        json!({
            "state": self.state, "reason": self.reason, "resource": self.resource,
            "scope": self.scope, "used": self.used, "limit": self.limit, "unit": self.unit,
            "retryable": self.retry_after_s.is_some(), "retry_after_s": self.retry_after_s,
            "resets_at": self.resets_at, "instead": self.instead,
        })
    }
}

#[derive(Debug, PartialEq)]
pub(crate) enum Reserved {
    /// The space is held: upload now.
    Go,
    AlreadyStored,
    /// The same upload is on its way.
    Uploading,
    /// An upload of this name ended without an answer: ask storage first.
    AskFirst,
}

fn iso(s: u64) -> String {
    DateTime::<Utc>::from_timestamp(s as i64, 0)
        .unwrap_or_default()
        .format("%Y-%m-%dT%H:%M:%SZ")
        .to_string()
}

fn month(now: u64) -> String {
    iso(now)[..7].to_string()
}

fn next_month(now: u64) -> String {
    let m = month(now);
    let (y, n): (u32, u32) = (m[..4].parse().unwrap_or(0), m[5..].parse().unwrap_or(0));
    let (y, n) = if n == 12 { (y + 1, 1) } else { (y, n + 1) };
    format!("{y:04}-{n:02}-01T00:00:00Z")
}

impl Ledger {
    /// Count one operation, or say which limit it would pass. Class A and
    /// delete must be counted before they are sent.
    pub fn operation(
        &mut self,
        l: &Limits,
        project: &str,
        op: Op,
        reported: Option<Reported>,
        now: u64,
    ) -> Result<(), Stop> {
        let day = now / DAY_S;
        let m = self.months.entry(month(now)).or_default();
        let r = reported.unwrap_or_default();
        let (i, resource, day_max, account) = match op {
            Op::A => (0, "r2.class_a", l.day_a, Some((m[0].max(r.a), l.account_a))),
            Op::B => (1, "r2.class_b", l.day_b, Some((m[1].max(r.b), l.account_b))),
            Op::Delete => (2, "r2.delete", l.day_delete, None),
        };
        if let Some((used, limit)) = account
            && used >= limit
        {
            return Err(Stop {
                resource,
                scope: "account",
                used: Some(used),
                limit: Some(limit),
                unit: "operations this month",
                resets_at: Some(next_month(now)),
                ..Stop::new(
                    "exhausted",
                    "account-operations",
                    "keep the file in the project until the month turns, and tell the user",
                )
            });
        }
        let book = self.projects.entry(project.to_string()).or_default();
        book.days.retain(|d, _| d + 35 > day);
        let today = book.days.entry(day).or_default();
        if today[i] >= day_max {
            return Err(Stop {
                resource,
                used: Some(today[i]),
                limit: Some(day_max),
                unit: "operations today",
                resets_at: Some(iso((day + 1) * DAY_S)),
                ..Stop::new(
                    "exhausted",
                    "project-operations",
                    "go on with other work and use storage again after the reset",
                )
            });
        }
        today[i] += 1;
        if i < 2 {
            m[i] += 1;
        }
        Ok(())
    }

    /// Hold the space for one upload. Nothing is held unless the answer is `Go`.
    #[allow(clippy::too_many_arguments)]
    pub fn reserve(
        &mut self,
        l: &Limits,
        project: &str,
        key: &str,
        size: u64,
        sha256: &str,
        reported: Reported,
        now: u64,
    ) -> Result<Reserved, Stop> {
        let account: u64 = self
            .projects
            .values()
            .map(Book::bytes)
            .sum::<u64>()
            .max(reported.bytes + self.projects.values().map(held_bytes).sum::<u64>());
        let book = self.projects.entry(project.to_string()).or_default();
        if let Some(o) = book.objects.get(key) {
            return if o.content() == Some(sha256) {
                Ok(Reserved::AlreadyStored)
            } else {
                Err(exists(key))
            };
        }
        if let Some(h) = book.held.get(key) {
            return Ok(if now.saturating_sub(h.at) >= STALE_S {
                Reserved::AskFirst
            } else if h.sha256 == sha256 {
                Reserved::Uploading
            } else {
                return Err(exists(key));
            });
        }
        let mine = book.bytes();
        for (scope, used, limit) in [
            ("project", mine, l.project_bytes),
            ("account", account, l.account_bytes),
        ] {
            if used + size > limit {
                return Err(Stop {
                    resource: "r2.storage",
                    scope,
                    used: Some(used),
                    limit: Some(limit),
                    unit: "bytes",
                    ..Stop::new(
                        "exhausted",
                        "storage-full",
                        "keep the file in the project; ask the user which stored files may go",
                    )
                });
            }
        }
        self.operation(l, project, Op::A, Some(reported), now)?;
        self.projects
            .entry(project.into())
            .or_default()
            .held
            .insert(
                key.into(),
                Held {
                    size,
                    sha256: sha256.into(),
                    at: now,
                },
            );
        Ok(Reserved::Go)
    }

    /// Storage has spoken about `key`: it is there, or it is not.
    pub fn settle(&mut self, project: &str, key: &str, there: Option<Object>) {
        let book = self.projects.entry(project.into()).or_default();
        book.held.remove(key);
        match there {
            Some(mut o) => {
                o.pinned |= book.objects.get(key).is_some_and(|x| x.pinned);
                book.objects.insert(key.into(), o);
            }
            None => {
                book.objects.remove(key);
            }
        }
    }

    pub fn object(&self, project: &str, key: &str) -> Option<&Object> {
        self.projects.get(project)?.objects.get(key)
    }

    pub fn pin(&mut self, project: &str, key: &str, on: bool) -> bool {
        self.projects
            .get_mut(project)
            .and_then(|b| b.objects.get_mut(key))
            .map(|o| o.pinned = on)
            .is_some()
    }

    pub fn pinned(&self, project: &str) -> Vec<String> {
        let book = self.projects.get(project);
        let all = book.into_iter().flat_map(|b| &b.objects);
        all.filter(|(_, o)| o.pinned)
            .map(|(k, _)| k.clone())
            .collect()
    }

    pub fn counted(&self, project: &str) -> bool {
        self.projects.get(project).is_some_and(|b| b.counted)
    }

    /// The whole bucket as listed: what is gone leaves the book, what is new
    /// enters it, and known checksums and pins stay. Only the first listing
    /// counts: a slower one, begun before it, would drop what was stored since.
    pub fn count_bucket(&mut self, project: &str, listed: Vec<(String, u64)>) {
        let book = self.projects.entry(project.into()).or_default();
        if book.counted {
            return;
        }
        let mut old = std::mem::take(&mut book.objects);
        for (key, size) in listed {
            let o = old.remove(&key).filter(|o| o.size == size);
            book.objects.insert(
                key,
                o.unwrap_or(Object {
                    size,
                    sha256: None,
                    note: None,
                    pinned: false,
                }),
            );
        }
        book.counted = true;
    }

    pub fn usage(&self, l: &Limits, project: &str, now: u64) -> Value {
        let none = Book::default();
        let b = self.projects.get(project).unwrap_or(&none);
        let d = b.days.get(&(now / DAY_S)).copied().unwrap_or_default();
        let m = self.months.get(&month(now)).copied().unwrap_or_default();
        json!({
            "project": {
                "bytes": {"used": b.bytes(), "limit": l.project_bytes},
                "files": b.objects.len(),
                "today": {
                    "class_a": {"used": d[0], "limit": l.day_a},
                    "class_b": {"used": d[1], "limit": l.day_b},
                    "delete": {"used": d[2], "limit": l.day_delete},
                },
            },
            "account": {
                "bytes": {"used": self.projects.values().map(Book::bytes).sum::<u64>(), "limit": l.account_bytes},
                "this_month": {
                    "class_a": {"used": m[0], "limit": l.account_a},
                    "class_b": {"used": m[1], "limit": l.account_b},
                },
            },
        })
    }
}

fn held_bytes(b: &Book) -> u64 {
    b.held.values().map(|h| h.size).sum()
}

fn exists(key: &str) -> Stop {
    Stop::new(
        "refused",
        "key-exists",
        format!("{key} already holds other content and is never replaced; choose a new name"),
    )
}

/// The book on disk. A book that exists and cannot be read stops everything:
/// an empty one in its place would forget what is stored and what is pinned.
pub(crate) struct File(pub PathBuf);

impl File {
    pub fn with<T>(&self, f: impl FnOnce(&mut Ledger) -> T) -> Result<T, Stop> {
        let bad = |why: String| {
            eprintln!("note:r2-ledger:{why}");
            Stop::new(
                "unknown",
                "ledger-unreadable",
                "tell the user that this computer's R2 ledger cannot be read; keep the file in the project",
            )
        };
        let _lock = crate::resource_lock::acquire("r2-ledger", Duration::from_secs(10), false)
            .map_err(bad)?;
        let mut ledger = match std::fs::read(&self.0) {
            Ok(b) => serde_json::from_slice(&b).map_err(|e| bad(e.to_string()))?,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ledger::default(),
            Err(e) => return Err(bad(e.to_string())),
        };
        let out = f(&mut ledger);
        let write = || -> std::io::Result<()> {
            if let Some(d) = self.0.parent() {
                std::fs::create_dir_all(d)?;
            }
            let part = self.0.with_extension("part");
            std::fs::write(&part, serde_json::to_vec(&ledger)?)?;
            std::fs::File::open(&part)?.sync_all()?;
            std::fs::rename(&part, &self.0)
        };
        write().map_err(|e| bad(e.to_string()))?;
        Ok(out)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const NOW: u64 = 1_798_750_000; // 2026-12-31
    fn small() -> Limits {
        Limits {
            account_bytes: 150,
            project_bytes: 100,
            day_a: 3,
            day_delete: 1,
            ..Limits::default()
        }
    }
    fn put(l: &mut Ledger, p: &str, k: &str, size: u64) -> Result<Reserved, Stop> {
        l.reserve(&small(), p, k, size, k, Reported::default(), NOW)
    }

    #[test]
    fn r2_ledger_two_uploads_cannot_pass_a_limit_together() {
        let mut l = Ledger::default();
        assert_eq!(put(&mut l, "a", "x", 60), Ok(Reserved::Go));
        let s = put(&mut l, "a", "y", 60).unwrap_err();
        assert_eq!(
            (s.state, s.scope, s.used, s.limit),
            ("exhausted", "project", Some(60), Some(100))
        );
        // The account's limit binds across projects.
        let s = put(&mut l, "b", "z", 95).unwrap_err();
        assert_eq!((s.scope, s.used), ("account", Some(60)));
        // Storage said the first never arrived: its space is free again.
        l.settle("a", "x", None);
        assert_eq!(put(&mut l, "a", "y", 60), Ok(Reserved::Go));
    }

    #[test]
    fn r2_ledger_the_higher_figure_counts_and_held_space_is_added_to_it() {
        let mut l = Ledger::default();
        let r = Reported {
            bytes: 100,
            a: 0,
            b: 0,
        };
        assert_eq!(
            l.reserve(&small(), "a", "x", 30, "s", r, NOW),
            Ok(Reserved::Go)
        );
        let s = l.reserve(&small(), "a", "y", 30, "s", r, NOW).unwrap_err();
        assert_eq!((s.scope, s.used), ("account", Some(130)));
    }

    #[test]
    fn r2_ledger_names_are_never_replaced_and_time_alone_frees_nothing() {
        let mut l = Ledger::default();
        assert_eq!(put(&mut l, "a", "x", 10), Ok(Reserved::Go));
        assert_eq!(put(&mut l, "a", "x", 10), Ok(Reserved::Uploading));
        let late = l.reserve(
            &small(),
            "a",
            "x",
            10,
            "x",
            Reported::default(),
            NOW + STALE_S,
        );
        assert_eq!(late, Ok(Reserved::AskFirst));
        assert_eq!(
            l.usage(&small(), "a", NOW + STALE_S)["project"]["bytes"]["used"],
            10
        );
        let o = Object {
            size: 10,
            sha256: Some("x".into()),
            note: None,
            pinned: false,
        };
        l.settle("a", "x", Some(o));
        assert_eq!(put(&mut l, "a", "x", 10), Ok(Reserved::AlreadyStored));
        let s = l
            .reserve(&small(), "a", "x", 10, "other", Reported::default(), NOW)
            .unwrap_err();
        assert_eq!(s.reason, "key-exists");
    }

    #[test]
    fn r2_ledger_operations_stop_at_the_day_and_the_month() {
        let mut l = Ledger::default();
        let lim = small();
        for _ in 0..3 {
            l.operation(&lim, "a", Op::A, None, NOW).unwrap();
        }
        let s = l.operation(&lim, "a", Op::A, None, NOW).unwrap_err();
        assert_eq!(s.resets_at.as_deref(), Some("2027-01-01T00:00:00Z"));
        assert!(l.operation(&lim, "b", Op::A, None, NOW).is_ok());
        assert!(l.operation(&lim, "a", Op::A, None, NOW + DAY_S).is_ok());
        l.operation(&lim, "a", Op::Delete, None, NOW).unwrap();
        assert!(l.operation(&lim, "a", Op::Delete, None, NOW).is_err());
        let r = Reported {
            a: 500_000,
            ..Default::default()
        };
        let s = l.operation(&lim, "c", Op::A, Some(r), NOW).unwrap_err();
        assert_eq!(
            (s.scope, s.resets_at.as_deref()),
            ("account", Some("2027-01-01T00:00:00Z"))
        );
    }

    #[test]
    fn r2_ledger_a_listing_keeps_pins_and_checksums_and_drops_what_is_gone() {
        let mut l = Ledger::default();
        for k in ["keep", "gone"] {
            let o = Object {
                size: 5,
                sha256: Some(k.into()),
                note: None,
                pinned: true,
            };
            l.settle("a", k, Some(o));
        }
        assert!(!l.counted("a"));
        l.count_bucket("a", vec![("keep".into(), 5), ("new".into(), 7)]);
        assert!(l.counted("a"));
        assert!(l.object("a", "keep").unwrap().pinned);
        assert!(l.object("a", "gone").is_none());
        assert_eq!(l.object("a", "new").unwrap().sha256, None);
        // Another lane's first listing, begun earlier, arrives late.
        l.count_bucket("a", vec![]);
        assert!(l.object("a", "keep").is_some() && l.object("a", "new").is_some());
    }

    #[test]
    fn r2_ledger_a_broken_book_stops_everything_and_is_not_overwritten() {
        let dir = tempfile::tempdir().unwrap();
        let f = File(dir.path().join("s/r2.json"));
        f.with(|l| l.count_bucket("a", vec![("x".into(), 1)]))
            .unwrap();
        assert!(f.with(|l| l.counted("a")).unwrap());
        std::fs::write(&f.0, "{half").unwrap();
        assert_eq!(f.with(|_| ()).unwrap_err().reason, "ledger-unreadable");
        assert_eq!(std::fs::read(&f.0).unwrap(), b"{half");
    }
}
