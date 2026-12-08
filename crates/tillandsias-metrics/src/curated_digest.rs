//! The ONE writer of the curated-event daily digest (A4, order 2699-thhe).
//!
//! The tray owns the metrics socket; every line it reads goes through
//! [`Digest::handle_line`], which admits it with [`crate::curated::admit`] and
//! appends the admitted event to `<dir>/curated-<YYYY-MM-DD>.jsonl`. The
//! answer is one verdict line for the sender: `ok:curated-event:<kind>` or the
//! typed refusal. Nothing is dropped silently.
//!
//! Two structural rules, each refused at [`Digest::open`]:
//! - OUT OF TREE: the digest dir must not sit inside a git work tree (any
//!   ancestor holding `.git`), so the daily digest can never be committed by
//!   accident; only the weekly rollup (an explicit command) enters the repo;
//! - ONE WRITER: `open` takes an exclusive, non-blocking lock on
//!   `<dir>/.writer.lock` for the Digest's lifetime; a second writer is
//!   refused, not interleaved.
//!
//! @trace order:2699-thhe

use std::fs::{File, OpenOptions};
use std::io::Write as _;
use std::path::{Path, PathBuf};

use chrono::NaiveDate;

use crate::curated::admit;

/// Why a digest could not be opened.
#[derive(Debug)]
pub enum OpenRefusal {
    InsideGitTree(PathBuf),
    WriterHeld,
    Io(std::io::Error),
}

impl std::fmt::Display for OpenRefusal {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            OpenRefusal::InsideGitTree(root) => write!(
                f,
                "refused:curated-digest:inside-git-tree:{}",
                root.display()
            ),
            OpenRefusal::WriterHeld => write!(f, "refused:curated-digest:writer-held"),
            OpenRefusal::Io(e) => write!(f, "refused:curated-digest:io:{}", e.kind()),
        }
    }
}

/// The single writer. Holding it holds the lock.
#[derive(Debug)]
pub struct Digest {
    dir: PathBuf,
    _lock: File,
}

fn git_root_above(dir: &Path) -> Option<PathBuf> {
    dir.ancestors()
        .find(|a| a.join(".git").exists())
        .map(Path::to_path_buf)
}

impl Digest {
    pub fn open(dir: &Path) -> Result<Digest, OpenRefusal> {
        std::fs::create_dir_all(dir).map_err(OpenRefusal::Io)?;
        let dir = dir.canonicalize().map_err(OpenRefusal::Io)?;
        if let Some(root) = git_root_above(&dir) {
            return Err(OpenRefusal::InsideGitTree(root));
        }
        let lock = OpenOptions::new()
            .create(true)
            .truncate(false)
            .write(true)
            .open(dir.join(".writer.lock"))
            .map_err(OpenRefusal::Io)?;
        match lock.try_lock() {
            Ok(()) => {}
            Err(std::fs::TryLockError::WouldBlock) => return Err(OpenRefusal::WriterHeld),
            Err(std::fs::TryLockError::Error(e)) => return Err(OpenRefusal::Io(e)),
        }
        Ok(Digest { dir, _lock: lock })
    }

    pub fn path_for(&self, day: NaiveDate) -> PathBuf {
        self.dir
            .join(format!("curated-{}.jsonl", day.format("%Y-%m-%d")))
    }

    /// Admit and append one line, dated `day`. Returns the verdict line the
    /// socket answers with.
    pub fn handle_line_on(&self, raw: &str, day: NaiveDate) -> String {
        let ev = match admit(raw.trim_end_matches(['\r', '\n'])) {
            Ok(ev) => ev,
            Err(r) => return r.to_string(),
        };
        // Re-serialise the validated object: the digest holds what admit
        // checked, never the sender's raw bytes.
        let line = serde_json::Value::Object(ev.fields).to_string();
        let res = OpenOptions::new()
            .create(true)
            .append(true)
            .open(self.path_for(day))
            .and_then(|mut f| writeln!(f, "{line}"));
        match res {
            Ok(()) => format!("ok:curated-event:{}", ev.kind),
            Err(e) => format!("could-not-run:curated-digest:io:{}", e.kind()),
        }
    }

    pub fn handle_line(&self, raw: &str) -> String {
        self.handle_line_on(raw, chrono::Utc::now().date_naive())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const GOOD: &str = r#"{"v":1,"kind":"ctx.first_turn","session":"s-1","harness":"opencode","profile":"linux-npu","model":"Qwen3-4B","tokens":2996,"token_source":"est-chars/3","chars":11810,"schema_chars":5600}"#;

    fn day() -> NaiveDate {
        NaiveDate::from_ymd_opt(2026, 12, 8).unwrap()
    }

    #[test]
    fn an_admitted_event_is_appended_and_a_refused_one_is_not() {
        let t = tempfile::tempdir().unwrap();
        let d = Digest::open(t.path()).unwrap();
        assert_eq!(
            d.handle_line_on(GOOD, day()),
            "ok:curated-event:ctx.first_turn"
        );
        let bad = GOOD.replace(r#""chars":11810"#, r#""chars":11810,"prompt":"SECRET""#);
        assert_eq!(
            d.handle_line_on(&bad, day()),
            "refused:curated-event:text-field:prompt"
        );
        assert_eq!(
            d.handle_line_on(&format!("{GOOD}\n"), day()),
            "ok:curated-event:ctx.first_turn"
        );
        let body = std::fs::read_to_string(d.path_for(day())).unwrap();
        assert_eq!(body.lines().count(), 2, "{body}");
        assert!(!body.contains("SECRET"));
        assert!(d.path_for(day()).ends_with("curated-2026-12-08.jsonl"));
    }

    #[test]
    fn a_second_writer_is_refused_while_the_first_lives() {
        let t = tempfile::tempdir().unwrap();
        let first = Digest::open(t.path()).unwrap();
        let second = Digest::open(t.path()).expect_err("second writer");
        assert_eq!(second.to_string(), "refused:curated-digest:writer-held");
        drop(first);
        assert!(
            Digest::open(t.path()).is_ok(),
            "lock released with the writer"
        );
    }

    #[test]
    fn a_digest_dir_inside_a_git_tree_is_refused() {
        let t = tempfile::tempdir().unwrap();
        std::fs::create_dir(t.path().join(".git")).unwrap();
        let r = Digest::open(&t.path().join("state/metrics")).expect_err("in tree");
        assert!(
            r.to_string()
                .starts_with("refused:curated-digest:inside-git-tree:"),
            "{r}"
        );
        assert!(!t.path().join("state/metrics/.writer.lock").exists());
    }
}
