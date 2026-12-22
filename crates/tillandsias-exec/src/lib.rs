// @trace order:1252-fg9e, order:1553-q3wi, spec:ci-release, spec:command-runtime
//
// tillandsias-exec — run a child process and get back a VALUE.
//
// OPERATOR DIRECTIVE 2026-09-18: "We're not trying to fix a problem, we're
// trying to fix the architecture so the problem doesn't exist." This crate is
// that architecture for process invocation. 1252-hsrz, 1252-znbn and 1252-r72q
// sit on the types here.
//
// ── THE FOUR CONSTRAINTS, AND WHAT EACH ONE DELETES ─────────────────────────
//
// ARGV, NEVER A SHELL STRING. `Command::new(["git", "status"])`, and there is
// deliberately NO entry point taking `&str` to be parsed. This deletes quoting,
// word-splitting, globbing and injection as a CLASS rather than case by case,
// and it is precisely what bash cannot offer. It is also what makes the
// `pgrep -f` self-match unconstructible: argv is assembled callee-side, so the
// pattern never passes through a command line the matcher can see itself in.
//
// SEPARATE FDS. stdout and stderr are two fields, never interleaved into one.
// Measured pre-fix: scripts/run-litmus-test.sh redirects every step with
// `2>&1`, so no litmus step can distinguish them today, and a guard that reads
// "only stdout" is actually reading both.
//
// CONCURRENT DRAINING, WHICH IS A CORRECTNESS REQUIREMENT AND NOT ELEGANCE.
// A child writing past the pipe buffer (~64 KiB) on stdout while nobody drains
// stderr DEADLOCKS: the child blocks writing, the parent blocks reading the
// other fd, and neither moves. Both pipes must be drained at the same time.
// `tokio::join!` below is that, and `dual_stream_megabyte_each_completes` is
// the test that would hang forever if it regressed.
//
// EXIT STATUS IS A VALUE. `Completion` is returned, never a `bool` and never a
// process exit that `set -e` can turn into control flow at a distance. There is
// no SIGPIPE inversion to have, because there is no OS pipe between stages:
// the caller owns the bytes and matches them in Rust.
//
// RUN IDENTITY, WHICH IS NOT A NICETY. On 2026-09-18 a land was monitored with
// `until [ -f land.rc ]`; a THIRTEEN-HOUR-OLD file of that name satisfied it
// instantly and the tool reported rc=0 for a land that had not started.
// Verifying against origin is what caught it. Every `Output` carries a `RunId`
// unique to the invocation that produced it, which makes "a stale artifact read
// as a fresh result" unrepresentable rather than merely discouraged — and it is
// the same distinction 1252-hsrz needs to tell a cached verdict from a fresh one.
//
// SCOPE. This crate does NOT migrate the 669 scripts. Adoption is
// migrate-on-touch by operator ruling; a sweep is how a second substrate appears
// that the gate does not run.

use std::ffi::OsStr;
use std::ffi::OsString;
use std::path::PathBuf;
use std::process::Stdio;
use std::time::Duration;

// @trace order:1534-puyz
pub mod managed;

/// How a run ended. Exit status is a VALUE, and the three outcomes are distinct
/// cases rather than one integer a caller has to decode.
///
/// `TimedOut` exists because reporting an exit status the child never produced
/// is the specific lie this enum prevents: a killed child has no exit status,
/// and collapsing it to `Exited(143)` would be inventing one.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Completion {
    /// The child exited on its own with this status.
    Exited(i32),
    /// The child was terminated by a signal it did not choose.
    Signaled(i32),
    /// The deadline passed and we killed it. There is no exit status to report.
    TimedOut { after: Duration },
}

impl Completion {
    /// True only for a clean zero exit. Deliberately a METHOD and not a `From`
    /// impl: a caller has to ask for the collapse, so it cannot happen by
    /// coercion in an `if`.
    pub fn is_success(&self) -> bool {
        matches!(self, Completion::Exited(0))
    }
}

/// Identity of ONE invocation. Two runs of the same command never share it.
#[derive(Debug, Clone, PartialEq, Eq, Hash)]
pub struct RunId(String);

impl RunId {
    fn new() -> Self {
        RunId(uuid::Uuid::new_v4().to_string())
    }
    pub fn as_str(&self) -> &str {
        &self.0
    }
}

impl std::fmt::Display for RunId {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.0)
    }
}

/// What a run produced. Three separate values plus the identity of the run.
#[derive(Debug, Clone)]
pub struct Output {
    pub completion: Completion,
    pub stdout: Vec<u8>,
    pub stderr: Vec<u8>,
    /// The invocation that produced this. Compare it before trusting a result
    /// you did not just await.
    pub run: RunId,
    /// argv as executed, for a refusal that can name what it ran.
    pub argv: Vec<OsString>,
    /// True when either fd wrote past the capture cap (`Command::capture_bytes`)
    /// and bytes were discarded. The cap is REPORTED, never silently applied: a
    /// clipped capture that looks whole is the `| tail -1` defect in another
    /// form (1252-fg9e, order 1443-esm5).
    pub truncated: bool,
    /// How many bytes were discarded past the cap, stdout and stderr together.
    pub dropped: u64,
}

impl Output {
    pub fn stdout_lossy(&self) -> std::borrow::Cow<'_, str> {
        String::from_utf8_lossy(&self.stdout)
    }
    pub fn stderr_lossy(&self) -> std::borrow::Cow<'_, str> {
        String::from_utf8_lossy(&self.stderr)
    }
    /// Does stdout contain this needle? The replacement for `| grep -q`, and
    /// the reason the SIGPIPE inversion cannot occur: there is no pipe and no
    /// early-exiting consumer, just bytes already in hand.
    pub fn stdout_contains(&self, needle: &str) -> bool {
        self.stdout
            .windows(needle.len())
            .any(|w| w == needle.as_bytes())
    }
}

#[derive(Debug, thiserror::Error)]
pub enum ExecError {
    #[error("spawn failed for {argv:?}: {source}")]
    Spawn {
        argv: Vec<OsString>,
        #[source]
        source: std::io::Error,
    },
    #[error("io while draining {argv:?}: {source}")]
    Io {
        argv: Vec<OsString>,
        #[source]
        source: std::io::Error,
    },
    #[error("refused: empty argv — a command needs a program to run")]
    EmptyArgv,
}

/// A command described as argv. There is NO constructor taking a shell string.
#[derive(Debug, Clone)]
pub struct Command {
    argv: Vec<OsString>,
    cwd: Option<PathBuf>,
    envs: Vec<(OsString, OsString)>,
    env_clear: bool,
    timeout: Option<Duration>,
    stdin: Option<Vec<u8>>,
    group: bool,
    detach: bool,
    capture_bytes: usize,
}

/// The per-fd capture cap when a caller sets none: 8 MiB, large enough that no
/// live caller's output changes, small enough that a runaway child cannot hold
/// the parent's memory hostage (order 1443-esm5).
pub const DEFAULT_CAPTURE_BYTES: usize = 8 * 1024 * 1024;

/// After a group leader exits: how long the rest of its group gets between TERM
/// and KILL, and how long the drain then gets to reach EOF (order 1443-8pur 1b).
pub const GROUP_TERM_GRACE: std::time::Duration = std::time::Duration::from_millis(200);
pub const GROUP_DRAIN_GRACE: std::time::Duration = std::time::Duration::from_millis(500);

/// TERM whatever is left in the leader's process group, give it
/// GROUP_TERM_GRACE, then KILL the rest. ESRCH (an empty group) is the common
/// case and costs one syscall.
#[cfg(unix)]
async fn reap_group(pgid: libc::pid_t) {
    // SAFETY: killpg takes no pointers; a stale or empty pgid fails with ESRCH.
    let alive = |sig| unsafe { libc::killpg(pgid, sig) == 0 };
    if !alive(libc::SIGTERM) {
        return;
    }
    let deadline = std::time::Instant::now() + GROUP_TERM_GRACE;
    while std::time::Instant::now() < deadline {
        tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        if !alive(0) {
            return;
        }
    }
    alive(libc::SIGKILL);
}

/// A TERM or INT to the RUNNER ends its live child groups (order 2408-fsxe).
///
/// A grouped child leads its own process group, so a signal to this process
/// never reached it: the runner died with 143, the child was reparented, and
/// the deadline that would have bounded it died with the runner (#1610 arm
/// 11b, land run 94: "live=1 left=1 rc=143"). Each grouped run registers its
/// pgid here for as long as it is live. On the first one this process installs
/// a TERM and an INT handler, but ONLY where the disposition is still the
/// default: a process that handles or ignores the signal itself keeps its own
/// behaviour. The handler TERMs every registered group, gives them
/// GROUP_TERM_GRACE, KILLs the rest, restores the default and re-raises, so the
/// runner still exits with the signal's status. Everything it calls (killpg,
/// nanosleep, signal, raise) is async-signal-safe. RESIDUAL: more than
/// `SLOTS` concurrent grouped runs go unregistered, and a descendant that
/// setsid()s out of its group escapes this as it escapes the deadline.
#[cfg(unix)]
mod term_guard {
    use std::sync::atomic::{AtomicI32, Ordering};

    const SLOTS: usize = 64;
    static GROUPS: [AtomicI32; SLOTS] = [const { AtomicI32::new(0) }; SLOTS];
    static INSTALL: std::sync::Once = std::sync::Once::new();

    /// Holds a group's slot; dropping it unregisters the group.
    pub(crate) struct Registered(Option<usize>);

    impl Drop for Registered {
        fn drop(&mut self) {
            if let Some(i) = self.0 {
                GROUPS[i].store(0, Ordering::SeqCst);
            }
        }
    }

    pub(crate) fn register(pgid: libc::pid_t) -> Registered {
        INSTALL.call_once(install);
        for (i, slot) in GROUPS.iter().enumerate() {
            if slot
                .compare_exchange(0, pgid, Ordering::SeqCst, Ordering::SeqCst)
                .is_ok()
            {
                return Registered(Some(i));
            }
        }
        Registered(None)
    }

    fn install() {
        for sig in [libc::SIGTERM, libc::SIGINT] {
            // SAFETY: sigaction with valid, zeroed structs; the handler only
            // makes async-signal-safe calls.
            unsafe {
                let mut old: libc::sigaction = std::mem::zeroed();
                if libc::sigaction(sig, std::ptr::null(), &mut old) != 0
                    || old.sa_sigaction != libc::SIG_DFL
                {
                    continue;
                }
                let mut new: libc::sigaction = std::mem::zeroed();
                new.sa_sigaction = on_signal as extern "C" fn(libc::c_int) as libc::sighandler_t;
                libc::sigemptyset(&mut new.sa_mask);
                libc::sigaction(sig, &new, std::ptr::null_mut());
            }
        }
    }

    extern "C" fn on_signal(sig: libc::c_int) {
        let each = |s: libc::c_int| {
            let mut any = false;
            for slot in &GROUPS {
                let pgid = slot.load(Ordering::SeqCst);
                // SAFETY: killpg takes no pointers; a stale pgid fails ESRCH.
                if pgid > 0 && unsafe { libc::killpg(pgid, s) } == 0 {
                    any = true;
                }
            }
            any
        };
        if each(libc::SIGTERM) {
            let step = libc::timespec {
                tv_sec: 0,
                tv_nsec: 20_000_000,
            };
            let rounds = super::GROUP_TERM_GRACE.as_millis() / 20;
            let mut left = true;
            for _ in 0..rounds {
                // SAFETY: nanosleep with a valid timespec.
                unsafe { libc::nanosleep(&step, std::ptr::null_mut()) };
                left = each(0);
                if !left {
                    break;
                }
            }
            if left {
                each(libc::SIGKILL);
            }
        }
        // SAFETY: restore the default and re-raise, so the exit status is the
        // signal's, exactly as without this handler.
        unsafe {
            libc::signal(sig, libc::SIG_DFL);
            libc::raise(sig);
        }
    }
}

/// Put `rest` on `cmd` as argv entries, ONE ENTRY EACH, byte-identical
/// (order 1553-q3wi; executor contract CRITERION 4).
///
/// Windows has no argv, only a command line the child re-parses. Rust std
/// quotes an argument only for a space, a tab or an empty string, so an
/// argument holding a newline went out bare, and an MSYS child (Git's printf)
/// split it at the newline: measured on yolanda 2026-10-08, "a\nb" arrived as
/// two entries. So on Windows an argument containing CR, LF or a glob character
/// (`*`, `?`, `[`, which an MSYS child expands: 2415-fbyd), or a quote, `{`, `~`
/// or `@` (which it drops or expands: 2860-2xge), goes out through
/// `raw_arg` with quotes FORCED by the CommandLineToArgvW / MSVC CRT rules (see
/// `win_quote`), and every other argument takes std's unchanged path, so no
/// argv that works today changes (pinned against std by
/// `arguments_without_newlines_arrive_exactly_as_std_delivers_them`). A batch
/// file's arguments all take std's path (see `is_batch_file`).
fn apply_args(cmd: &mut tokio::process::Command, rest: &[OsString]) {
    #[cfg(windows)]
    let batch = is_batch_file(cmd.as_std().get_program());
    for arg in rest {
        #[cfg(windows)]
        if !batch && win_quote::needs_forced_quotes(arg) {
            cmd.raw_arg(win_quote::quote(arg));
            continue;
        }
        cmd.arg(arg);
    }
}

/// Whether cmd.exe will run `program` (2967-unt4). It reads the arguments again
/// by its own rules, so each must take std's batch escaping; a raw one could run
/// a command. `absolute` drops the trailing dots and spaces that Windows ignores.
#[cfg(windows)]
fn is_batch_file(program: &std::ffi::OsStr) -> bool {
    let path = std::path::absolute(program).unwrap_or_else(|_| program.into());
    path.extension()
        .is_some_and(|e| e.eq_ignore_ascii_case("bat") || e.eq_ignore_ascii_case("cmd"))
}

#[cfg(all(test, windows))]
#[test]
fn batch_files_are_known_by_any_name_windows_runs_them_under() {
    for (program, batch) in [
        ("a.bat", true),
        ("A.CmD", true),
        ("C:\\x y\\a.bat", true),
        ("a.bat. .", true),
        ("a.bat\\.", true),
        ("a.bat/b/..", true),
        ("a.bat\\b.exe", false),
        ("a.bat.exe", false),
        ("bat", false),
        ("a", false),
        // CreateProcess does not run a stream name as a batch file.
        ("x.bat::$DATA", false),
    ] {
        assert_eq!(is_batch_file(program.as_ref()), batch, "{program}");
    }
}

/// MSVC CRT / CommandLineToArgvW quoting, forced (order 1553-q3wi). Over UTF-16
/// code units so it is exact for any `OsStr`. The rules:
/// - the argument is wrapped in `"`;
/// - a run of backslashes is DOUBLED only when it precedes an embedded quote or
///   the closing quote; backslashes anywhere else stay literal;
/// - each embedded quote becomes backslash-quote.
#[cfg(any(windows, test))]
mod win_quote {
    const BACKSLASH: u16 = b'\\' as u16;
    const QUOTE: u16 = b'"' as u16;

    /// CR/LF (1553-q3wi), and the glob characters `*`, `?` and `[` (2415-fbyd):
    /// an MSYS child globs every UNQUOTED argument against its own cwd, and std
    /// leaves `*.rs` bare, so `find -name *.rs` beside a decoy.rs received
    /// `-name decoy.rs`. A quoted argument is never globbed, and a native child
    /// parses the forced quotes back to the identical bytes.
    ///
    /// `"`, `'`, `{`, `~` and `@` (2860-2xge): bare, an MSYS child drops a quote,
    /// expands `{a,b}` and `~`, and reads `@file` as a list of arguments.
    pub(crate) fn needs_forced_quotes_units(units: &[u16]) -> bool {
        units.iter().any(|&u| {
            u == u16::from(b'\n')
                || u == u16::from(b'\r')
                || u == u16::from(b'*')
                || u == u16::from(b'?')
                || u == u16::from(b'[')
                || b"\"'{~@".iter().any(|&b| u == u16::from(b))
        })
    }

    pub(crate) fn quote_units(units: &[u16]) -> Vec<u16> {
        let mut out = Vec::with_capacity(units.len() + 2);
        out.push(QUOTE);
        let mut backslashes = 0usize;
        for &u in units {
            if u == BACKSLASH {
                backslashes += 1;
                continue;
            }
            if u == QUOTE {
                // 2n backslashes then \" : n literal backslashes and a literal quote.
                out.extend(std::iter::repeat_n(BACKSLASH, backslashes * 2 + 1));
            } else {
                out.extend(std::iter::repeat_n(BACKSLASH, backslashes));
            }
            out.push(u);
            backslashes = 0;
        }
        // Before the closing quote a run must be doubled, or it would escape it.
        out.extend(std::iter::repeat_n(BACKSLASH, backslashes * 2));
        out.push(QUOTE);
        out
    }

    #[cfg(windows)]
    pub(crate) fn needs_forced_quotes(arg: &std::ffi::OsStr) -> bool {
        use std::os::windows::ffi::OsStrExt;
        needs_forced_quotes_units(&arg.encode_wide().collect::<Vec<u16>>())
    }

    #[cfg(windows)]
    pub(crate) fn quote(arg: &std::ffi::OsStr) -> std::ffi::OsString {
        use std::os::windows::ffi::{OsStrExt, OsStringExt};
        std::ffi::OsString::from_wide(&quote_units(&arg.encode_wide().collect::<Vec<u16>>()))
    }

    #[cfg(test)]
    mod tests {
        use super::*;

        fn q(s: &str) -> String {
            String::from_utf16(&quote_units(&s.encode_utf16().collect::<Vec<u16>>())).unwrap()
        }

        /// The CommandLineToArgvW / MSVC CRT table the coordinator's ruling asks
        /// for (1553-q3wi): trailing backslash, a backslash run before a quote,
        /// an embedded quote, a lone CR, CRLF, a newline mixed with a space, and
        /// backslashes NOT before a quote staying literal.
        #[test]
        fn quoting_follows_the_msvc_rules() {
            for (arg, want) in [
                ("a\nb", "\"a\nb\""),
                ("trailing\\", "\"trailing\\\\\""),
                ("a\\\"b", "\"a\\\\\\\"b\""),
                ("q\"x", "\"q\\\"x\""),
                ("lone\rcr", "\"lone\rcr\""),
                ("a\r\nb", "\"a\r\nb\""),
                ("a b\nc", "\"a b\nc\""),
                ("a\\b\nc", "\"a\\b\nc\""),
                ("two\\\\\n", "\"two\\\\\n\""),
                ("end\\\\", "\"end\\\\\\\\\""),
                ("", "\"\""),
            ] {
                assert_eq!(q(arg), want, "quoting {arg:?}");
            }
        }

        /// Only what an MSYS child would split, expand or unquote forces the raw
        /// path; everything else stays on std's.
        #[test]
        fn only_what_an_msys_child_rewrites_forces_quotes() {
            let units = |s: &str| s.encode_utf16().collect::<Vec<u16>>();
            for s in [
                "a\nb", "a\rb", "\r\n", "*.rs", "?x", "[ab]", "q\"x", "it's", "{a,b}", "~", "@f",
            ] {
                assert!(needs_forced_quotes_units(&units(s)), "{s:?}");
            }
            for s in ["plain", "", "two words", "tab\there", "back\\", "$x", "a;b"] {
                assert!(!needs_forced_quotes_units(&units(s)), "{s:?}");
            }
        }
    }
}

/// Read `r` to EOF, keeping at most `cap` bytes and COUNTING the rest.
///
/// It keeps READING past the cap. Stopping would leave the child blocked on a
/// full pipe, which is the deadlock this crate exists to make unconstructible.
/// So bytes past the cap are consumed and discarded, and their count is
/// kept so the caller can report it.
///
/// The bytes and the count live in `acc`, OUTSIDE this future, so a caller
/// that stops waiting (the group drain grace) still has what was read
/// (order 1551-af3e). The lock is never held across an await.
async fn read_bounded<R>(
    r: &mut R,
    cap: usize,
    acc: &std::sync::Mutex<(Vec<u8>, u64)>,
) -> std::io::Result<()>
where
    R: tokio::io::AsyncRead + Unpin,
{
    use tokio::io::AsyncReadExt;
    let mut buf = vec![0u8; 64 * 1024];
    loop {
        let n = r.read(&mut buf).await?;
        if n == 0 {
            break;
        }
        let mut acc = acc.lock().unwrap();
        let (kept, dropped) = &mut *acc;
        let take = cap.saturating_sub(kept.len()).min(n);
        kept.extend_from_slice(&buf[..take]);
        *dropped += (n - take) as u64;
    }
    Ok(())
}

impl Command {
    /// The PATH the child will see when the command sets one (last write wins,
    /// as in the spawn). Windows' env is case-insensitive. Used by the `#!`
    /// resolver (2436-wsbg) so a stub dir the command puts first is searched.
    #[cfg(windows)]
    pub(crate) fn child_path(&self) -> Option<&OsStr> {
        self.envs
            .iter()
            .rev()
            .find(|(k, _)| k.eq_ignore_ascii_case("PATH"))
            .map(|(_, v)| v.as_os_str())
    }

    /// Build from an argv sequence. `Command::new(["git", "status"])`.
    pub fn new<I, S>(argv: I) -> Self
    where
        I: IntoIterator<Item = S>,
        S: AsRef<OsStr>,
    {
        Command {
            argv: argv
                .into_iter()
                .map(|s| s.as_ref().to_os_string())
                .collect(),
            cwd: None,
            envs: Vec::new(),
            env_clear: false,
            timeout: None,
            stdin: None,
            group: false,
            detach: false,
            capture_bytes: DEFAULT_CAPTURE_BYTES,
        }
    }

    /// Keep at most `n` bytes of EACH of stdout and stderr. The child keeps
    /// being drained past the cap, so it never blocks on a full pipe. The run's
    /// `Output` then says `truncated: true` and how many bytes were `dropped`.
    /// Defaults to `DEFAULT_CAPTURE_BYTES`.
    pub fn capture_bytes(mut self, n: usize) -> Self {
        self.capture_bytes = n;
        self
    }

    pub fn arg<S: AsRef<OsStr>>(mut self, a: S) -> Self {
        self.argv.push(a.as_ref().to_os_string());
        self
    }

    pub fn current_dir<P: Into<PathBuf>>(mut self, p: P) -> Self {
        self.cwd = Some(p.into());
        self
    }

    pub fn env<K: AsRef<OsStr>, V: AsRef<OsStr>>(mut self, k: K, v: V) -> Self {
        self.envs
            .push((k.as_ref().to_os_string(), v.as_ref().to_os_string()));
        self
    }

    /// Start from an empty environment. The seam that makes a run reproducible
    /// instead of inheriting whatever the caller happened to export.
    pub fn env_clear(mut self) -> Self {
        self.env_clear = true;
        self
    }

    /// Feed these bytes to the child on stdin. The replacement for `echo X | cmd`
    /// and `cmd <<<"$x"`.
    ///
    /// THIS IS THE THIRD FD AND IT IS THE SAME DEADLOCK. A child that writes
    /// past the pipe buffer on stdout while the parent is still blocked WRITING
    /// stdin hangs exactly as the two-read case does. So the writer is joined
    /// WITH the two readers below, never sequenced before them.
    pub fn stdin_bytes<B: Into<Vec<u8>>>(mut self, b: B) -> Self {
        self.stdin = Some(b.into());
        self
    }

    pub fn timeout(mut self, d: Duration) -> Self {
        self.timeout = Some(d);
        self
    }

    /// Run the child as the leader of its own process group (Unix: setsid-style
    /// `process_group(0)`, killed with `killpg`) or inside its own job object
    /// (Windows: `TerminateJobObject`), so a DEADLINE kills everything the child
    /// started, not only the child (order 1384-aixy; the 1132-r4mt and
    /// 1305-udgs defect was a killed guard leaving its grandchildren running).
    ///
    /// The group is killed when the deadline passes AND reaped (TERM, then
    /// KILL after GROUP_TERM_GRACE) as soon as the leader exits. This line used
    /// to say "only the timeout path kills the group", which was not what the
    /// code did (corrected by 2294-dtch). So nothing the leader leaves behind
    /// survives the run; `detach(true)` keeps the deadline kill but skips the
    /// exit reap. On Windows the job is created with KILL_ON_JOB_CLOSE, so
    /// anything still inside it when the run's handle is dropped goes too.
    pub fn group(mut self, on: bool) -> Self {
        self.group = on;
        self
    }

    /// Keep the group's DEADLINE and scope-close kill, but do NOT reap the
    /// group when the leader EXITS, by itself or by a signal from outside
    /// (order 2294-dtch). Requires `group(true)`; the managed scope refuses
    /// `detach` without it.
    ///
    /// WHY: a grouped run reaps its group the moment the leader exits, so a
    /// caller asking "did the subject leave a process behind?" always heard
    /// "no". The runner had already killed whatever leaked. Measured on darwin
    /// 2026-11-24: test-fleet-run arm 10 stayed green on a fleet-run mutant
    /// that leaks its step's child, and a Lua port of
    /// test-macos-vz-orphan-diagnosis read ok:4 on a helper that outlives a
    /// SIGKILLed tray.
    ///
    /// A detached run's leftovers OUTLIVE THE RUN, so the caller owns killing
    /// them. Unix only: on Windows the job object still ends every descendant
    /// when the run's handle drops (KILL_ON_JOB_CLOSE), so `detach` changes
    /// nothing there.
    pub fn detach(mut self, on: bool) -> Self {
        self.detach = on;
        self
    }

    pub fn argv(&self) -> &[OsString] {
        &self.argv
    }

    /// Run to completion. Both fds are drained CONCURRENTLY; see the header.
    pub async fn run(self) -> Result<Output, ExecError> {
        let Some((program, rest)) = self.argv.split_first() else {
            return Err(ExecError::EmptyArgv);
        };
        protect_parent_std_handles();
        let run = RunId::new();

        #[cfg(windows)]
        let rewritten = win_script::rewrite(program, rest, self.cwd.as_deref(), self.child_path());
        #[cfg(windows)]
        let (program, rest) = match &rewritten {
            Some(v) => (&v[0], &v[1..]),
            None => (program, rest),
        };
        let mut cmd = tokio::process::Command::new(program);
        apply_args(&mut cmd, rest);
        cmd.stdin(if self.stdin.is_some() {
            Stdio::piped()
        } else {
            Stdio::null()
        })
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true);
        if let Some(d) = &self.cwd {
            cmd.current_dir(d);
        }
        if self.env_clear {
            cmd.env_clear();
        }
        for (k, v) in &self.envs {
            cmd.env(k, v);
        }
        #[cfg(unix)]
        if self.group {
            // pgid = the child's pid, so killpg(pid) reaches every descendant
            // that did not leave the group itself.
            cmd.process_group(0);
        }

        let mut child = cmd.spawn().map_err(|source| ExecError::Spawn {
            argv: self.argv.clone(),
            source,
        })?;
        // Windows: put the child in a fresh job object BEFORE awaiting anything.
        // A descendant it starts from here on is in the job too. (A process
        // started in the few instructions between spawn and assignment would
        // escape; tokio exposes no suspended-spawn to close that window.)
        #[cfg(windows)]
        let job = if self.group {
            Some(
                win_job::JobObject::assign(&child).map_err(|source| ExecError::Io {
                    argv: self.argv.clone(),
                    source,
                })?,
            )
        } else {
            None
        };
        #[cfg(unix)]
        let group_leader = if self.group { child.id() } else { None };
        // 2408-fsxe: held for the whole run, so a TERM/INT to the runner reaches it.
        #[cfg(unix)]
        let _term_guard = group_leader.map(|p| term_guard::register(p as libc::pid_t));

        // Take both pipes BEFORE awaiting anything, then drain them together.
        // Reading one to EOF and then the other is the deadlock this crate
        // exists to make unconstructible.
        let out_pipe = child.stdout.take().expect("stdout piped above");
        let err_pipe = child.stderr.take().expect("stderr piped above");
        #[cfg(not(windows))]
        let (mut out_pipe, mut err_pipe) = (out_pipe, err_pipe);
        // Windows: the readers must not belong to the runtime (order 1553-6e3q).
        #[cfg(windows)]
        let (mut out_pipe, mut err_pipe) = {
            let pumped = |p: std::io::Result<std::os::windows::io::OwnedHandle>| {
                p.map(win_pump::Pumped::spawn)
                    .map_err(|source| ExecError::Io {
                        argv: self.argv.clone(),
                        source,
                    })
            };
            (
                pumped(out_pipe.into_owned_handle())?,
                pumped(err_pipe.into_owned_handle())?,
            )
        };
        let in_pipe = child.stdin.take();
        let to_write = self.stdin.clone();
        let cap = self.capture_bytes;
        // What each fd has read so far, OUTSIDE the drain future, so a drain
        // abandoned after the group drain grace still yields its bytes (order
        // 1551-af3e).
        let out_acc = std::sync::Mutex::new((Vec::new(), 0u64));
        let err_acc = std::sync::Mutex::new((Vec::new(), 0u64));

        let drain = async {
            use tokio::io::AsyncWriteExt;
            // THREE fds, all moving at once. The write is a peer of the reads,
            // not a prelude to them: sequencing it first deadlocks on any child
            // that answers before it has finished reading.
            let feed = async {
                if let (Some(mut w), Some(bytes)) = (in_pipe, to_write) {
                    w.write_all(&bytes).await?;
                    w.shutdown().await?; // EOF, or a reader waits forever
                }
                Ok::<(), std::io::Error>(())
            };
            let (ro, re, rw) = tokio::join!(
                read_bounded(&mut out_pipe, cap, &out_acc),
                read_bounded(&mut err_pipe, cap, &err_acc),
                feed
            );
            ro?;
            re?;
            // A child that exits before consuming stdin gives us EPIPE here.
            // That is NOT an error of ours -- `head -1` legitimately does it --
            // so it is swallowed rather than turned into a spawn failure.
            match rw {
                Ok(()) => {}
                Err(err) if err.kind() == std::io::ErrorKind::BrokenPipe => {}
                Err(err) => return Err(err),
            }
            Ok::<(), std::io::Error>(())
        };
        // The capture read so far. `complete` is false when the group drain
        // grace expired; the bytes are kept and the capture is `truncated`.
        let capture = |complete: bool| {
            let (stdout, dropped_o) = std::mem::take(&mut *out_acc.lock().unwrap());
            let (stderr, dropped_e) = std::mem::take(&mut *err_acc.lock().unwrap());
            let dropped = dropped_o + dropped_e;
            (stdout, stderr, dropped, dropped > 0 || !complete)
        };

        let io_err = |source| ExecError::Io {
            argv: self.argv.clone(),
            source,
        };

        // NOTHING STARTED IN A GROUP OUTLIVES THE RUN (order 1443-8pur slice 1b,
        // measured on darwin by macbookair; POSIX, so Linux too). Two defects
        // followed from waiting for pipe EOF instead of the LEADER:
        //   3a  a grandchild that keeps the leader's stdout held the drain open,
        //       so a leader that exited 0 was reported as the DEADLINE (124);
        //   3b  a grandchild that detached its stdio let the run return at once
        //       and SURVIVED it: a command could leave a daemon past the policy.
        // So in a group: drain while waiting for the leader; when the leader
        // exits, TERM the group, a short grace, then KILL; finish the drain
        // with a bounded grace; report the LEADER's status. (A descendant that
        // setsid()s out of the group escapes this, as it escapes the deadline.)
        let group = self.group;
        let both = async {
            tokio::pin!(drain);
            if !group {
                // Drain and wait CONCURRENTLY. Waiting first would deadlock for
                // the same reason draining serially does.
                let (drained, status) = tokio::join!(&mut drain, child.wait());
                drained?;
                return Ok::<_, std::io::Error>((true, status?));
            }
            let mut drained = None;
            let status = loop {
                tokio::select! {
                    r = &mut drain, if drained.is_none() => drained = Some(r),
                    st = child.wait() => break st?,
                }
            };
            // 2294-dtch: a detached run leaves the leader's group to its caller.
            #[cfg(unix)]
            if let Some(pgid) = group_leader.filter(|_| !self.detach) {
                reap_group(pgid as libc::pid_t).await;
            }
            #[cfg(windows)]
            if let Some(j) = &job {
                j.terminate();
            }
            let complete = match drained {
                Some(r) => r.map(|()| true)?,
                None => match tokio::time::timeout(GROUP_DRAIN_GRACE, &mut drain).await {
                    Ok(r) => r.map(|()| true)?,
                    // Only a descendant that left the group can still hold the
                    // pipe now; its output is not the leader's to wait for.
                    // ORDER 1551-af3e: what was read is KEPT and the capture is
                    // reported truncated. It used to be dropped, leaving an
                    // empty capture with truncated=false that read as whole:
                    // measured through the legacy `lua` door as status=exited
                    // code=0 ok=true stdout="".
                    Err(_) => false,
                },
            };
            Ok((complete, status))
        };

        match self.timeout {
            None => {
                let (complete, status) = both.await.map_err(io_err)?;
                let (stdout, stderr, dropped, truncated) = capture(complete);
                Ok(Output {
                    completion: completion_of(status),
                    stdout,
                    stderr,
                    run,
                    argv: self.argv,
                    truncated,
                    dropped,
                })
            }
            Some(d) => {
                let started = std::time::Instant::now();
                match tokio::time::timeout(d, both).await {
                    Ok(joined) => {
                        let (complete, status) = joined.map_err(io_err)?;
                        let (stdout, stderr, dropped, truncated) = capture(complete);
                        Ok(Output {
                            completion: completion_of(status),
                            stdout,
                            stderr,
                            run,
                            argv: self.argv,
                            truncated,
                            dropped,
                        })
                    }
                    Err(_elapsed) => {
                        // The deadline passed. KILL, and report TimedOut rather
                        // than an exit status the child never produced. A child
                        // that ignores SIGTERM is exactly why this is kill and
                        // not a polite terminate-and-hope.
                        #[cfg(unix)]
                        if let Some(pgid) = group_leader {
                            // SAFETY: killpg is async-signal-safe and takes no
                            // pointers; a stale pgid fails with ESRCH, harmless.
                            unsafe {
                                libc::killpg(pgid as libc::pid_t, libc::SIGKILL);
                            }
                        }
                        #[cfg(windows)]
                        if let Some(j) = &job {
                            j.terminate();
                        }
                        let _ = child.start_kill();
                        let _ = child.wait().await;
                        Ok(Output {
                            completion: Completion::TimedOut {
                                after: started.elapsed().max(d),
                            },
                            // Partial output is deliberately dropped rather than
                            // returned as if complete: a truncated capture that
                            // looks whole is the `tail -1` defect in another form.
                            stdout: Vec::new(),
                            stderr: Vec::new(),
                            run,
                            argv: self.argv,
                            // Nothing was clipped by the CAP; the whole capture
                            // was discarded by the deadline, which `completion`
                            // already says.
                            truncated: false,
                            dropped: 0,
                        })
                    }
                }
            }
        }
    }
}

fn completion_of(status: std::process::ExitStatus) -> Completion {
    #[cfg(unix)]
    {
        use std::os::unix::process::ExitStatusExt;
        if let Some(sig) = status.signal() {
            return Completion::Signaled(sig);
        }
    }
    Completion::Exited(status.code().unwrap_or(-1))
}

/// A sequence of commands where each stage's captured stdout becomes the next
/// stage's stdin — the replacement for `a | b`.
///
/// THERE IS NO OS PIPE. Stage N runs to completion, its stdout is held in
/// memory, and stage N+1 is started with those bytes on stdin. So there is no
/// early-exiting consumer, nothing to SIGPIPE, and `pipefail` has no analogue
/// to invert: the SIGPIPE class is deleted rather than avoided.
///
/// THE TRADE, STATED RATHER THAN HIDDEN: this buffers each intermediate in
/// full, so peak memory is the largest intermediate rather than a 64 KiB pipe
/// buffer, and stages do not overlap in time. For the guard-shaped work this
/// crate exists for — run a command, inspect its output — that is the right
/// trade. For streaming gigabytes between long-running processes it is not, and
/// such a caller should spawn() the stages and move bytes itself.
///
/// EVERY STAGE'S Output IS KEPT, which is the second thing a shell pipeline
/// cannot do: `a | b` discards a's exit status and stderr entirely unless
/// pipefail is set, and even then it gives you one bit. Here each stage's
/// status, stdout and stderr survive for inspection.
#[derive(Debug, Clone)]
pub struct Pipeline {
    stages: Vec<Command>,
}

/// What a pipeline produced: every stage's Output, in order.
#[derive(Debug, Clone)]
pub struct PipelineOutput {
    pub stages: Vec<Output>,
}

impl PipelineOutput {
    /// The last stage's Output, which is what `a | b` would have given you.
    pub fn last(&self) -> &Output {
        self.stages
            .last()
            .expect("a pipeline has at least one stage")
    }
    /// Every stage exited zero. The honest form of `pipefail`, and it cannot
    /// invert because no stage was killed by a downstream reader.
    pub fn all_succeeded(&self) -> bool {
        self.stages.iter().all(|s| s.completion.is_success())
    }
    /// The first stage that did not exit zero, for a refusal that can name it.
    pub fn first_failure(&self) -> Option<&Output> {
        self.stages.iter().find(|s| !s.completion.is_success())
    }
}

impl Pipeline {
    pub fn new(first: Command) -> Self {
        Pipeline {
            stages: vec![first],
        }
    }

    /// Append a stage fed by the previous stage's stdout.
    pub fn pipe_to(mut self, next: Command) -> Self {
        self.stages.push(next);
        self
    }

    /// Run every stage in order. Stops at the first stage that fails to SPAWN;
    /// a stage that RUNS and exits non-zero does not stop the pipeline, because
    /// deciding what a non-zero stage means is the caller's business and
    /// swallowing it here would rebuild the thing we are replacing.
    pub async fn run(self) -> Result<PipelineOutput, ExecError> {
        let mut outs: Vec<Output> = Vec::with_capacity(self.stages.len());
        let mut carry: Option<Vec<u8>> = None;
        for stage in self.stages {
            let stage = match carry.take() {
                Some(bytes) => stage.stdin_bytes(bytes),
                None => stage,
            };
            let out = stage.run().await?;
            carry = Some(out.stdout.clone());
            outs.push(out);
        }
        Ok(PipelineOutput { stages: outs })
    }
}

/// A child that is still running. The reaping half of the layer.
///
/// `kill_on_drop` is set on every spawn, so a `Running` that goes out of scope
/// cannot leak a process — the failure mode where a killed harness leaves an
/// orphaned gate behind (measured twice on this host tonight) is not
/// constructible through this type.
#[derive(Debug)]
pub struct Running {
    child: tokio::process::Child,
    run: RunId,
    argv: Vec<OsString>,
}

impl Running {
    pub fn run_id(&self) -> &RunId {
        &self.run
    }
    pub fn argv(&self) -> &[OsString] {
        &self.argv
    }

    /// Has it finished? Does NOT block. `None` means still running — and note
    /// that is a third state, not a falsy "no": a caller that collapses this to
    /// a bool loses the distinction between "finished unsuccessfully" and
    /// "hasn't finished".
    pub fn try_completion(&mut self) -> Result<Option<Completion>, ExecError> {
        match self.child.try_wait() {
            Ok(Some(status)) => Ok(Some(completion_of(status))),
            Ok(None) => Ok(None),
            Err(source) => Err(ExecError::Io {
                argv: self.argv.clone(),
                source,
            }),
        }
    }

    /// Wait for it, reaping the child.
    pub async fn wait(mut self) -> Result<Completion, ExecError> {
        let status = self.child.wait().await.map_err(|source| ExecError::Io {
            argv: self.argv.clone(),
            source,
        })?;
        Ok(completion_of(status))
    }

    /// Kill it and reap. SIGKILL, not SIGTERM: a child that ignores SIGTERM is
    /// exactly the case a caller reaches for this in, and a polite terminate
    /// that hangs is worse than no method at all.
    pub async fn kill(mut self) -> Result<Completion, ExecError> {
        let _ = self.child.start_kill();
        self.wait().await
    }
}

impl Command {
    /// Start the child and return a handle WITHOUT waiting. stdout and stderr
    /// are inherited, because a background child whose pipes nobody drains is
    /// the deadlock this crate exists to prevent — a caller who wants captured
    /// output should use `run()`, which drains concurrently.
    pub async fn spawn(self) -> Result<Running, ExecError> {
        let Some((program, rest)) = self.argv.split_first() else {
            return Err(ExecError::EmptyArgv);
        };
        protect_parent_std_handles();
        #[cfg(windows)]
        let rewritten = win_script::rewrite(program, rest, self.cwd.as_deref(), self.child_path());
        #[cfg(windows)]
        let (program, rest) = match &rewritten {
            Some(v) => (&v[0], &v[1..]),
            None => (program, rest),
        };
        let mut cmd = tokio::process::Command::new(program);
        apply_args(&mut cmd, rest);
        cmd.stdin(Stdio::null())
            .stdout(Stdio::inherit())
            .stderr(Stdio::inherit())
            .kill_on_drop(true);
        if let Some(d) = &self.cwd {
            cmd.current_dir(d);
        }
        if self.env_clear {
            cmd.env_clear();
        }
        for (k, v) in &self.envs {
            cmd.env(k, v);
        }
        let child = cmd.spawn().map_err(|source| ExecError::Spawn {
            argv: self.argv.clone(),
            source,
        })?;
        Ok(Running {
            child,
            run: RunId::new(),
            argv: self.argv,
        })
    }
}

/// A child's stdout or stderr read by a DETACHED thread (order 1553-6e3q).
///
/// A tokio pipe reader on Windows is a blocking-pool thread, and dropping the
/// read future does not cancel it. After a deadline killed only the child (an
/// ungrouped run, 1384-aixy), a grandchild that kept the pipe open held that
/// thread, and dropping the runtime waited for it: MEASURED 120.09 s for a
/// 400 ms deadline on yolanda-windows. A std thread the runtime does not own
/// cannot hold its shutdown. The thread ends at EOF, or after its next read
/// once the receiver is gone.
///
/// RESIDUAL, stated rather than claimed fixed: for an ungrouped deadline whose
/// grandchild never exits and never writes, the thread stays blocked in its
/// read for that grandchild's life. One parked thread per such orphan; it is
/// unbounded only if a long-lived process keeps timing out ungrouped commands
/// whose descendants live forever. `.group(true)` ends the tree, and with it
/// the thread.
/// ORDER 2428-cens-c: A SHEBANG SCRIPT RUNS ON WINDOWS THE WAY exec(2) RUNS IT.
///
/// CreateProcess runs only PE images. An argv naming a `#!` script (a fixture's
/// stub `gh`, `podman`, `git`; a repo hook) failed with os error 193 ("not a
/// valid Win32 application"), or was not found at all by name, because a PATH
/// search only tries PATHEXT names. Measured in the doris census, 2026-11-27:
/// 14 fixtures red on msys for exactly this, among them command-policy-consent,
/// git-mirror-relay-token-expiry and run-verb-agent-door. Unix needs nothing: the
/// kernel reads the `#!`. Here the runner does what the kernel would, through
/// Git's bash (the shell every script in this repo is written for), and only for
/// a file that IS a script: a PE, a .cmd/.bat, or a name a PATHEXT file answers
/// first is spawned exactly as before.
#[cfg(windows)]
pub(crate) mod win_script {
    use std::ffi::{OsStr, OsString};
    use std::path::{Path, PathBuf};
    use std::sync::OnceLock;

    fn is_script(p: &Path) -> bool {
        let mut b = [0u8; 2];
        match std::fs::File::open(p) {
            Ok(mut f) => {
                use std::io::Read;
                p.is_file() && f.read_exact(&mut b).is_ok() && &b == b"#!"
            }
            Err(_) => false,
        }
    }

    fn pathext() -> Vec<String> {
        std::env::var("PATHEXT")
            .unwrap_or_else(|_| ".COM;.EXE;.BAT;.CMD".into())
            .split(';')
            .filter(|e| !e.is_empty())
            .map(|e| e.to_ascii_lowercase())
            .collect()
    }

    /// Git's bash: TILLANDSIAS_POSIX_SHELL, else <git --exec-path>/../../../bin/bash.exe.
    fn shell() -> Option<&'static OsString> {
        static SH: OnceLock<Option<OsString>> = OnceLock::new();
        SH.get_or_init(|| {
            if let Some(s) = std::env::var_os("TILLANDSIAS_POSIX_SHELL").filter(|s| !s.is_empty()) {
                return Some(s);
            }
            let out = std::process::Command::new("git")
                .arg("--exec-path")
                .output()
                .ok()?;
            let ep = PathBuf::from(String::from_utf8_lossy(&out.stdout).trim());
            // <root>/<mingw64|ucrt64|...>/libexec/git-core -> <root>/bin/bash.exe
            let bash = ep
                .parent()?
                .parent()?
                .parent()?
                .join("bin")
                .join("bash.exe");
            bash.is_file().then(|| bash.into_os_string())
        })
        .as_ref()
    }

    /// The script `program` names, or None when CreateProcess should get it as-is.
    fn script_for(program: &OsStr, cwd: Option<&Path>, path: Option<&OsStr>) -> Option<PathBuf> {
        let p = Path::new(program);
        let has_sep = program.to_string_lossy().contains(['/', '\\']);
        if has_sep || p.is_absolute() {
            let full = match cwd {
                Some(d) if p.is_relative() => d.join(p),
                _ => p.to_path_buf(),
            };
            return is_script(&full).then_some(full);
        }
        if p.extension().is_some() {
            return None; // `x.exe`, `x.cmd`: CreateProcess's own business
        }
        let exts = pathext();
        let path = path
            .map(OsStr::to_os_string)
            .or_else(|| std::env::var_os("PATH"))?;
        for dir in std::env::split_paths(&path) {
            if exts.iter().any(|e| {
                dir.join(format!("{}{e}", program.to_string_lossy()))
                    .is_file()
            }) {
                return None; // a PATHEXT file is found first: unchanged behaviour
            }
            let cand = dir.join(p);
            if is_script(&cand) {
                return Some(cand);
            }
        }
        None
    }

    /// argv for a shebang script: [bash, <script>, rest...]; None leaves the argv alone.
    /// `path`: the PATH the child gets (the command's own, when it sets one).
    pub(crate) fn rewrite(
        program: &OsStr,
        rest: &[OsString],
        cwd: Option<&Path>,
        path: Option<&OsStr>,
    ) -> Option<Vec<OsString>> {
        let script = script_for(program, cwd, path)?;
        let sh = shell()?;
        let mut v = Vec::with_capacity(rest.len() + 2);
        v.push(sh.clone());
        // Forward slashes, as a kernel would hand them: `${0%/*}` in a stub found on PATH
        // is its own directory only if no `\` joins the name on (2974-q53a).
        v.push(match script.into_os_string().into_string() {
            Ok(s) => s.replace('\\', "/").into(),
            Err(raw) => raw,
        });
        v.extend(rest.iter().cloned());
        Some(v)
    }
}

#[cfg(windows)]
mod win_pump {
    use std::io::Read;
    use std::pin::Pin;
    use std::task::{Context, Poll};
    use tokio::sync::mpsc;

    pub struct Pumped {
        rx: mpsc::Receiver<std::io::Result<Vec<u8>>>,
        pending: Vec<u8>,
        pos: usize,
    }

    impl Pumped {
        pub fn spawn(handle: std::os::windows::io::OwnedHandle) -> Self {
            let (tx, rx) = mpsc::channel(8);
            let mut pipe = std::fs::File::from(handle);
            std::thread::spawn(move || {
                let mut buf = vec![0u8; 64 * 1024];
                loop {
                    let msg = match pipe.read(&mut buf) {
                        Ok(0) => break,
                        Ok(n) => Ok(buf[..n].to_vec()),
                        // A closed pipe is EOF, not an error of the child's.
                        Err(e) if e.kind() == std::io::ErrorKind::BrokenPipe => break,
                        Err(e) => Err(e),
                    };
                    let failed = msg.is_err();
                    if tx.blocking_send(msg).is_err() || failed {
                        break;
                    }
                }
            });
            Pumped {
                rx,
                pending: Vec::new(),
                pos: 0,
            }
        }
    }

    impl tokio::io::AsyncRead for Pumped {
        fn poll_read(
            mut self: Pin<&mut Self>,
            cx: &mut Context<'_>,
            out: &mut tokio::io::ReadBuf<'_>,
        ) -> Poll<std::io::Result<()>> {
            if self.pos == self.pending.len() {
                match self.rx.poll_recv(cx) {
                    Poll::Ready(Some(Ok(chunk))) => {
                        self.pending = chunk;
                        self.pos = 0;
                    }
                    Poll::Ready(Some(Err(e))) => return Poll::Ready(Err(e)),
                    Poll::Ready(None) => return Poll::Ready(Ok(())),
                    Poll::Pending => return Poll::Pending,
                }
            }
            let n = out.remaining().min(self.pending.len() - self.pos);
            let start = self.pos;
            out.put_slice(&self.pending[start..start + n]);
            self.pos += n;
            Poll::Ready(Ok(()))
        }
    }
}

/// A Windows job object that owns one child and everything it starts
/// (order 1384-aixy). `terminate` kills the whole job on a deadline; dropping
/// the handle kills whatever is still inside (KILL_ON_JOB_CLOSE), the Windows
/// analogue of a process group that dies with its leader's supervisor.
#[cfg(windows)]
mod win_job {
    use windows::Win32::Foundation::{CloseHandle, HANDLE};
    use windows::Win32::System::JobObjects::{
        AssignProcessToJobObject, CreateJobObjectW, JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE,
        JOBOBJECT_EXTENDED_LIMIT_INFORMATION, JobObjectExtendedLimitInformation,
        SetInformationJobObject, TerminateJobObject,
    };
    use windows::core::PCWSTR;

    pub struct JobObject(HANDLE);

    // The handle is an owned kernel object used only through the calls below.
    unsafe impl Send for JobObject {}
    unsafe impl Sync for JobObject {}

    impl JobObject {
        pub fn assign(child: &tokio::process::Child) -> std::io::Result<Self> {
            let raw = child
                .raw_handle()
                .ok_or_else(|| std::io::Error::other("child has no process handle"))?;
            // SAFETY: plain Win32 calls on handles we own; every failure is
            // turned into an io::Error and the job handle is closed on drop.
            unsafe {
                let job = JobObject(
                    CreateJobObjectW(None, PCWSTR::null()).map_err(std::io::Error::other)?,
                );
                let mut info = JOBOBJECT_EXTENDED_LIMIT_INFORMATION::default();
                info.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
                SetInformationJobObject(
                    job.0,
                    JobObjectExtendedLimitInformation,
                    &info as *const _ as *const core::ffi::c_void,
                    std::mem::size_of::<JOBOBJECT_EXTENDED_LIMIT_INFORMATION>() as u32,
                )
                .map_err(std::io::Error::other)?;
                AssignProcessToJobObject(job.0, HANDLE(raw)).map_err(std::io::Error::other)?;
                Ok(job)
            }
        }

        pub fn terminate(&self) {
            // SAFETY: the handle is valid for the lifetime of self.
            unsafe {
                let _ = TerminateJobObject(self.0, 1);
            }
        }
    }

    impl Drop for JobObject {
        fn drop(&mut self) {
            // SAFETY: closing our own handle once; KILL_ON_JOB_CLOSE ends
            // any process still in the job.
            unsafe {
                let _ = CloseHandle(self.0);
            }
        }
    }
}

/// Clear the INHERIT flag on this process's own stdin/stdout/stderr, once,
/// before the first spawn (order 1394-mdqj).
///
/// On Windows a child is created with handle inheritance on, so it inherits
/// EVERY inheritable handle of this process, including this process's own
/// stdout. When a caller pipes this process (`tillandsias-plan lua ... | grep`),
/// that stdout IS the caller's pipe; a grandchild the child leaves behind then
/// holds the caller's pipe open, and the reader sees no EOF until it exits.
/// Measured on yolanda-windows: 30558 / 30421 ms piped against 745 / 723 ms
/// redirected to a file, with the same binary.
///
/// Clearing the flag changes nothing a child is meant to get: every spawn here
/// hands the child its own dedicated pipes (or null), and a Stdio::inherit
/// elsewhere in the process is duplicated as inheritable by std itself. It is
/// process-wide and idempotent; a no-op off Windows.
fn protect_parent_std_handles() {
    #[cfg(windows)]
    {
        static ONCE: std::sync::Once = std::sync::Once::new();
        ONCE.call_once(|| {
            use windows::Win32::Foundation::{
                HANDLE_FLAG_INHERIT, HANDLE_FLAGS, SetHandleInformation,
            };
            use windows::Win32::System::Console::{
                GetStdHandle, STD_ERROR_HANDLE, STD_INPUT_HANDLE, STD_OUTPUT_HANDLE,
            };
            for id in [STD_INPUT_HANDLE, STD_OUTPUT_HANDLE, STD_ERROR_HANDLE] {
                // SAFETY: GetStdHandle returns this process's own handle (or
                // null/invalid, which is skipped); SetHandleInformation only
                // clears a flag on it.
                unsafe {
                    if let Ok(h) = GetStdHandle(id)
                        && !h.is_invalid()
                        && !h.0.is_null()
                    {
                        let _ = SetHandleInformation(h, HANDLE_FLAG_INHERIT.0, HANDLE_FLAGS(0));
                    }
                }
            }
        });
    }
}
