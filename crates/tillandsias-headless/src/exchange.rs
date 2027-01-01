// @trace spec:forge-as-only-runtime, order:3119-xdrv
//! `/exchange` in every forge: `input`, a folder the user picked, read-only,
//! and `output`, a local folder that starts empty and is writable.
//!
//! The project's hub is a SHARED mount in podman's own mount namespace, given
//! to each forge `rslave`: a folder bound inside it appears in running forges,
//! without root. Forges run `--userns=keep-id`, as the host user, so only the
//! read-only mount protects the picked folder. Its flags are set on a private
//! staging mount BEFORE it is attached: a later remount does not reach a forge
//! (measured on macuahuitl 2026-12-29).

use std::fs;
use std::path::{Path, PathBuf};

use tillandsias_podman::{OperationKind, podman_cmd_sync};

pub(crate) const FORGE_DIR: &str = "/exchange";
pub(crate) const FORGE_OUTPUT: &str = "/exchange/output";

/// Where a drive or a user's own folder may be. An allow-list: a new system
/// folder is refused until somebody adds it.
const DRIVE_ROOTS: &[&str] = &["/run/media", "/media", "/mnt"];

/// One project's folders on the host.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct Exchange {
    base: PathBuf,
}

impl Exchange {
    pub(crate) fn new(state_dir: &Path, project: &str) -> Result<Self, String> {
        let ok = !project.is_empty()
            && !project.starts_with(['.', '-'])
            && project
                .chars()
                .all(|c| c.is_ascii_alphanumeric() || matches!(c, '.' | '_' | '-'));
        if !ok {
            return Err(format!(
                "bad-project: {project:?} is not a project name (letters, digits, '.', '_' and '-')"
            ));
        }
        Ok(Self {
            base: state_dir.join("exchange").join(project),
        })
    }

    pub(crate) fn for_project(project: &str) -> Result<Self, String> {
        Self::new(&tillandsias_core::config::state_dir(), project)
    }

    pub(crate) fn hub(&self) -> PathBuf {
        self.base.join("hub")
    }
    fn input(&self) -> PathBuf {
        self.hub().join("input")
    }
    fn stage(&self) -> PathBuf {
        self.base.join("stage")
    }
    pub(crate) fn output(&self) -> PathBuf {
        self.base.join("output")
    }
    /// The picked folder's path, for `status`; the mount itself is the truth.
    fn source_file(&self) -> PathBuf {
        self.base.join("input.source")
    }

    /// Held over every change, so two launches cannot stack two hubs.
    fn lock(&self) -> Result<fs::File, String> {
        for d in [
            self.input(),
            self.hub().join("output"),
            self.stage(),
            self.output(),
        ] {
            fs::create_dir_all(&d).map_err(|e| format!("folder: {}: {e}", d.display()))?;
        }
        let f = fs::File::create(self.base.join("lock")).map_err(|e| format!("lock: {e}"))?;
        f.lock().map_err(|e| format!("lock: {e}"))?;
        Ok(f)
    }

    /// Create the folders and make the hub a shared mount. Safe to repeat.
    pub(crate) fn prepare(&self) -> Result<(), String> {
        let _held = self.lock()?;
        self.prepare_locked().map(|_| ())
    }

    /// Whether the hub mount is new: a forge started before it cannot see what
    /// is attached inside it.
    fn prepare_locked(&self) -> Result<bool, String> {
        let hub = self.hub();
        let new = !is_mounted(&hub)?;
        if new {
            mount(&["--bind"], &[&hub, &hub])?;
        }
        mount(&["--make-shared"], &[&hub])?;
        Ok(new)
    }

    /// Attach `folder` as input, read-only, in this project's running forges
    /// and later ones. Returns the resolved folder, and whether the hub is new.
    pub(crate) fn attach(&self, folder: &Path, home: &Path) -> Result<(PathBuf, bool), String> {
        let state = self.base.parent().and_then(Path::parent).unwrap_or(home);
        let real = check_folder(folder, home, state)?;
        let _held = self.lock()?;
        let new_hub = self.prepare_locked()?;
        if is_mounted(&self.input())? {
            self.detach_locked(false)?;
        }
        let stage = self.stage();
        // A failed earlier attach may have left its staging mount.
        while is_mounted(&stage)? {
            unshare(&["umount", &text(&stage)])?;
        }
        mount(&["--bind"], &[&real, &stage])?;
        let attached = mount(&["--make-private"], &[&stage])
            .and_then(|()| mount(&["-o", "remount,bind,ro,nosuid,nodev,noexec"], &[&stage]))
            .and_then(|()| mount(&["--bind"], &[&stage, &self.input()]));
        let unstaged = unshare(&["umount", &text(&stage)]).map(|_| ());
        attached.and(unstaged)?;
        fs::write(self.source_file(), text(&real)).map_err(|e| format!("record: {e}"))?;
        Ok((real, new_hub))
    }

    /// Detach the input folder. `false` when none was attached. In use, it is
    /// refused as `busy:` unless `force`, which lets open files finish.
    pub(crate) fn detach(&self, force: bool) -> Result<bool, String> {
        let _held = self.lock()?;
        self.detach_locked(force)
    }

    fn detach_locked(&self, force: bool) -> Result<bool, String> {
        let input = self.input();
        if !is_mounted(&input)? {
            return Ok(false);
        }
        let target = text(&input);
        let r = if force {
            unshare(&["umount", "--lazy", &target])
        } else {
            unshare(&["umount", &target])
        };
        match r {
            Ok(_) => {
                let _ = fs::remove_file(self.source_file());
                Ok(true)
            }
            Err(e) if e.contains("busy") => Err(
                "busy: a forge has a file of this folder open; close it, or detach with --force"
                    .to_string(),
            ),
            Err(e) => Err(e),
        }
    }

    /// The attached folder, or `None`.
    pub(crate) fn attached(&self) -> Result<Option<String>, String> {
        if !is_mounted(&self.input())? {
            return Ok(None);
        }
        Ok(Some(
            fs::read_to_string(self.source_file()).unwrap_or_else(|_| "unknown".to_string()),
        ))
    }
}

/// The host folders one forge launch mounts: `(hub, output)`. `None`, said out
/// loud, when they cannot be prepared: the forge still starts, without them.
pub(crate) fn for_launch(project: &str) -> Option<(PathBuf, PathBuf)> {
    let ready = Exchange::for_project(project).and_then(|x| {
        // Tests build argv; they never launch, and must not touch the host.
        if !cfg!(test) {
            x.prepare()?;
        }
        Ok((x.hub(), x.output()))
    });
    ready
        .map_err(|e| eprintln!("[tillandsias] no {FORGE_DIR} folder in this forge: {e}"))
        .ok()
}

/// [`for_launch`] as podman arguments. The hub goes first: output is inside it.
pub(crate) fn launch_args(project: &str) -> Vec<String> {
    let Some((hub, output)) = for_launch(project) else {
        return Vec::new();
    };
    vec![
        "--mount".into(),
        format!(
            "type=bind,source={},target={FORGE_DIR},readonly=true,bind-propagation=rslave",
            hub.display()
        ),
        "--mount".into(),
        format!(
            "type=bind,source={},target={FORGE_OUTPUT}",
            output.display()
        ),
    ]
}

/// Whether the user may share `folder`; returns it resolved, links followed.
fn check_folder(folder: &Path, home: &Path, state: &Path) -> Result<PathBuf, String> {
    let real =
        fs::canonicalize(folder).map_err(|e| format!("not-found: {}: {e}", folder.display()))?;
    if !real.is_dir() {
        return Err(format!("not-a-folder: {}", real.display()));
    }
    let home = fs::canonicalize(home).unwrap_or_else(|_| home.to_path_buf());
    let state = fs::canonicalize(state).unwrap_or_else(|_| state.to_path_buf());
    check_resolved(&real, &home, &state)?;
    Ok(real)
}

/// The rule on an already resolved path.
fn check_resolved(real: &Path, home: &Path, state: &Path) -> Result<(), String> {
    let shown = real.display();
    if real == home || home.starts_with(real) {
        return Err(format!(
            "home-folder: {shown} is or contains your home folder; pick a folder inside it"
        ));
    }
    if real.starts_with(state) || state.starts_with(real) {
        return Err(format!("own-folder: {shown} belongs to Tillandsias"));
    }
    if let Ok(rest) = real.strip_prefix(home) {
        if rest
            .components()
            .any(|c| c.as_os_str().to_string_lossy().starts_with('.'))
        {
            return Err(format!(
                "hidden-folder: {shown} is in a hidden folder, where programs keep settings and keys"
            ));
        }
        return Ok(());
    }
    if DRIVE_ROOTS
        .iter()
        .any(|r| real.starts_with(r) && real != Path::new(r))
    {
        return Ok(());
    }
    Err(format!(
        "system-folder: {shown} is neither in your home folder nor on a drive under {}",
        DRIVE_ROOTS.join(", ")
    ))
}

fn text(p: &Path) -> String {
    p.to_string_lossy().into_owned()
}

fn mount(options: &[&str], paths: &[&Path]) -> Result<(), String> {
    let paths: Vec<String> = paths.iter().map(|p| text(p)).collect();
    let mut args = vec!["mount"];
    args.extend(options);
    args.push("--");
    args.extend(paths.iter().map(String::as_str));
    unshare(&args).map(|_| ())
}

/// Run a command in podman's user and mount namespace.
fn unshare(args: &[&str]) -> Result<String, String> {
    let out = podman_cmd_sync()
        .arg("unshare")
        .args(args)
        .env("LC_ALL", "C")
        .output_bounded(OperationKind::Container.default_budget())
        .map_err(|e| format!("podman-unshare: {e}"))?;
    if out.status.success() {
        return Ok(String::from_utf8_lossy(&out.stdout).into_owned());
    }
    Err(format!(
        "{} failed: {}",
        args[0],
        String::from_utf8_lossy(&out.stderr).trim()
    ))
}

fn is_mounted(target: &Path) -> Result<bool, String> {
    let table = unshare(&["cat", "/proc/self/mountinfo"])?;
    let real = fs::canonicalize(target).map_err(|e| format!("{}: {e}", target.display()))?;
    Ok(has_mountpoint(&table, &text(&real)))
}

fn has_mountpoint(mountinfo: &str, target: &str) -> bool {
    mountinfo
        .lines()
        .filter_map(|l| l.split(' ').nth(4))
        .any(|m| unescape(m) == target)
}

/// mountinfo writes space, tab, newline and backslash as octal escapes.
fn unescape(s: &str) -> String {
    s.replace("\\040", " ")
        .replace("\\011", "\t")
        .replace("\\012", "\n")
        .replace("\\134", "\\")
}

const FLAGS: &[&str] = &[
    "--exchange-attach",
    "--exchange-detach",
    "--exchange-status",
];

pub(crate) fn is_cli(args: &[String]) -> bool {
    args.iter().any(|a| FLAGS.contains(&a.as_str()))
}

pub(crate) fn run_cli(args: &[String]) -> i32 {
    match cli(args) {
        Ok(line) => {
            println!("{line}");
            0
        }
        Err(e) => {
            eprintln!("refused:exchange:{e}");
            2
        }
    }
}

fn cli(args: &[String]) -> Result<String, String> {
    const USAGE: &str = "usage: --exchange-attach <project> <folder> | --exchange-detach <project> [--force] | --exchange-status <project>";
    let force = args.iter().any(|a| a == "--force");
    let words: Vec<&str> = args
        .iter()
        .map(String::as_str)
        .filter(|a| !matches!(*a, "--force" | "--debug"))
        .collect();
    let (project, folder) = match words[..] {
        ["--exchange-attach", p, f] => (p, Some(f)),
        ["--exchange-detach" | "--exchange-status", p] => (p, None),
        _ => return Err(USAGE.to_string()),
    };
    let x = Exchange::for_project(project)?;
    if let Some(folder) = folder {
        // Not `dirs`: this module is in every build, that crate is not.
        let home = std::env::var_os("HOME")
            .filter(|h| !h.is_empty())
            .map(PathBuf::from)
            .ok_or("no-home: the home folder is unknown")?;
        let (real, new_hub) = x.attach(Path::new(folder), &home)?;
        let note = if new_hub {
            "; forges of this project that are already running see it after a relaunch"
        } else {
            ""
        };
        return Ok(format!(
            "ok:exchange:attached {} read-only at {FORGE_DIR}/input{note}",
            real.display()
        ));
    }
    if words[0] == "--exchange-detach" {
        return Ok(if x.detach(force)? {
            "ok:exchange:detached".into()
        } else {
            "ok:exchange:nothing-attached".into()
        });
    }
    let input = if x.base.is_dir() { x.attached()? } else { None };
    Ok(format!(
        "input: {}\noutput: {}",
        input.as_deref().unwrap_or("none"),
        x.output().display()
    ))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_the_users_own_folders_and_drives_may_be_shared() {
        let home = Path::new("/home/u");
        let state = Path::new("/home/u/.local/state/own");
        let check = |p: &str| check_resolved(Path::new(p), home, state);
        for ok in [
            "/home/u/Videos",
            "/home/u/a b/c",
            "/run/media/u/DRIVE",
            "/mnt/big",
        ] {
            assert_eq!(check(ok), Ok(()), "{ok}");
        }
        for (bad, rule) in [
            ("/", "home-folder"),
            ("/home", "home-folder"),
            ("/home/u", "home-folder"),
            ("/home/u/.ssh", "hidden-folder"),
            ("/home/u/Videos/.private/x", "hidden-folder"),
            ("/home/u/.local/state/own/exchange", "own-folder"),
            ("/home/u/.local", "own-folder"),
            ("/home/other", "system-folder"),
            ("/etc", "system-folder"),
            ("/run/media", "system-folder"),
            ("/run/user/1000", "system-folder"),
            ("/mnt-not-a-drive", "system-folder"),
        ] {
            let e = check(bad).expect_err(bad);
            assert!(e.starts_with(&format!("{rule}:")), "{bad}: {e}");
        }
    }

    #[test]
    fn a_link_to_a_refused_folder_is_refused() {
        let t = tempfile::tempdir().unwrap();
        let home = t.path().join("home");
        fs::create_dir_all(home.join(".ssh")).unwrap();
        fs::create_dir_all(home.join("real")).unwrap();
        std::os::unix::fs::symlink(home.join(".ssh"), home.join("innocent")).unwrap();
        let state = home.join(".state");
        let e = check_folder(&home.join("innocent"), &home, &state).unwrap_err();
        assert!(e.starts_with("hidden-folder:"), "{e}");
        check_folder(&home.join("real"), &home, &state).unwrap();
    }

    #[test]
    fn a_project_name_cannot_leave_its_folder() {
        let s = Path::new("/s");
        for bad in ["", "..", ".x", "a/b", "../x", "a,b", "-x"] {
            assert!(Exchange::new(s, bad).is_err(), "{bad:?}");
        }
        let x = Exchange::new(s, "tlatoani-explain").unwrap();
        assert_eq!(x.output(), Path::new("/s/exchange/tlatoani-explain/output"));
    }

    #[test]
    fn a_mountpoint_with_a_space_is_found() {
        let t = "36 35 98:0 /r /a\\040b/hub rw,noatime shared:1 - xfs /dev/x rw\n";
        assert!(has_mountpoint(t, "/a b/hub"));
        assert!(!has_mountpoint(t, "/a b"));
        assert!(!has_mountpoint(t, "/r"));
    }

    #[test]
    fn a_forge_gets_a_read_only_hub_and_then_a_writable_output() {
        let a = launch_args("alpha");
        assert_eq!(a.len(), 4, "{a:?}");
        assert!(
            a[1].ends_with("hub,target=/exchange,readonly=true,bind-propagation=rslave"),
            "{a:?}"
        );
        assert!(a[3].ends_with("output,target=/exchange/output"), "{a:?}");
    }

    #[test]
    fn the_command_takes_exactly_its_words() {
        let run = |a: &[&str]| cli(&a.iter().map(|s| s.to_string()).collect::<Vec<_>>());
        for bad in [
            &["--exchange-attach", "p"][..],
            &["--exchange-status"],
            &["--exchange-detach", "p", "x"],
        ] {
            assert!(run(bad).unwrap_err().starts_with("usage:"), "{bad:?}");
        }
        assert!(
            run(&["--exchange-attach", "../p", "/mnt/x"])
                .unwrap_err()
                .starts_with("bad-project:")
        );
    }
}
