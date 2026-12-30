//! ORDER 2934-qdpy. The PROJECT corpus a forge's Local Experts search.
//!
//! WHY. `spec-index` was built for this repo: its roots are `openspec/specs`,
//! `cheatsheets`, `methodology` and the `crates`/`scripts`/`images` code trees,
//! plus top-level and `docs/` markdown. A forge on any other project (the
//! operator's demon_attack, Dart/Flutter, v56.12.17.1) therefore indexed 3,729
//! chunks of which 2,900 were cheatsheets and ZERO came from `lib/`, `test/`,
//! `plan/`, `AGENTS.md` or `pubspec.yaml`: the experts could not say where a
//! class of the project was defined.
//!
//! WHAT. [`chunk_project_corpus`] = the existing corpus ([`spec::chunk_corpus`],
//! unchanged, including 2889-w34i's json/tsv indexing) PLUS every other file of
//! the tree, classified:
//!   * source (dart, rs, ts/js, py, lua, sh, and the brace languages) — one
//!     chunk per symbol (class/function/method/impl), the text headed
//!     `<path>:<a>-<b> <kind> <Parent.name>`, the key the symbol's name;
//!   * markdown — by heading (`plan/issues/*.md` included);
//!   * plan fragments — one chunk per packet row (order, title, status,
//!     next_action), key the order;
//!   * manifests (pubspec.yaml, package.json, Cargo.toml, pyproject.toml) and
//!     other yaml/toml/json — by key path;
//!   * any other text — fixed 60-line windows with their line numbers;
//!   * skipped, with a reason: lockfiles, assets/binaries, generated files,
//!     generated/build/VCS directories, `.gitignore`d paths, and anything over
//!     [`MAX_FILE_BYTES`] (the 64K rule 2889-w34i applies to config data).
//!
//! The FORGE tier: files under [`FORGE_DIR`] (the forge-quick-intro skill and
//! the forge-slim-facts instructions, linked in by forge-expert-corpus.sh) and
//! their sources in this repo carry kind [`FORGE_KIND`], reported as tier
//! "forge".
//!
//! INCREMENTAL. [`FileRecord`]s (path, sha256, chunk count) are written beside
//! chunks.jsonl as files.jsonl; given the previous build's directory, a file
//! whose hash is unchanged reuses its previous chunks verbatim. The embed step
//! reuses vectors by chunk text the same way (forge-expert-corpus.sh).
//!
//! No parser dependency: the splitters are line/indent based, like
//! [`spec::chunk_code`]. A boundary one line off still lands the reader in the
//! right symbol; the invariant `verify` needs (the key is literal in the span)
//! holds by construction.
// @trace order:2934-qdpy, spec:expert-serve-grounded-pipeline

use crate::spec::{self, Chunk};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::collections::{BTreeMap, HashMap, HashSet};
use std::path::Path;
#[cfg(test)]
use std::path::PathBuf;

/// Kind (and tier) of the forge's own facts.
pub const FORGE_KIND: &str = "forge";
/// Directory forge-expert-corpus.sh builds in the corpus root for the forge tier.
pub const FORGE_DIR: &str = "tillandsias-forge";
/// The forge-tier sources as they live in THIS repo, so a Tillandsias forge
/// tags them the same way.
pub const FORGE_SOURCE_PATHS: &[&str] = &[
    "images/default/skills/forge-quick-intro/SKILL.md",
    "images/default/config-overlay/opencode/instructions/forge-slim-facts.md",
    "images/default/config-overlay/opencode/instructions/forge-quick-intro.md",
];
/// Files above this are skipped as generated data (2889-w34i's rule).
pub const MAX_FILE_BYTES: u64 = spec::CONFIG_DATA_MAX_BYTES;
/// Window size for text with no structure we recognise.
pub const WINDOW_LINES: usize = 60;
const MAX_SPAN_LINES: usize = 120;
const MAX_SPAN_CHARS: usize = 4000;

/// Directories never walked: VCS, tool caches, build output, dependencies.
pub const SKIP_DIRS: &[&str] = &[
    ".git",
    ".dart_tool",
    ".pub-cache",
    ".gradle",
    ".idea",
    ".venv",
    "venv",
    "__pycache__",
    "build",
    "target",
    "node_modules",
    "dist",
    "Pods",
    ".next",
    "coverage",
];

const LOCKFILES: &[&str] = &[
    "pubspec.lock",
    "package-lock.json",
    "yarn.lock",
    "pnpm-lock.yaml",
    "Cargo.lock",
    "poetry.lock",
    "Gemfile.lock",
    "composer.lock",
    "Podfile.lock",
    "uv.lock",
    "flake.lock",
];

const ASSET_EXTS: &[&str] = &[
    "png", "jpg", "jpeg", "gif", "webp", "bmp", "ico", "icns", "svg", "ttf", "otf", "woff",
    "woff2", "eot", "mp3", "wav", "ogg", "flac", "mp4", "webm", "mov", "pdf", "zip", "gz", "tgz",
    "xz", "zst", "bz2", "tar", "jar", "class", "so", "dylib", "dll", "exe", "a", "o", "wasm",
    "bin", "keystore", "jks", "der", "p12", "riv", "atlas", "psd", "blend", "glb", "gltf",
];

/// Dependency/package manifests, chunked by key path.
pub const MANIFESTS: &[&str] = &[
    "pubspec.yaml",
    "package.json",
    "Cargo.toml",
    "pyproject.toml",
];

/// One file the walk saw: its hash and how many chunks it produced.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct FileRecord {
    pub path: String,
    pub sha256: String,
    pub chunks: usize,
}

/// Coverage of one top-level directory (`(root)` for files at the top).
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct DirCoverage {
    pub files: usize,
    pub chunks: usize,
    pub skipped: BTreeMap<String, usize>,
}

/// The result of one project build.
#[derive(Debug, Default)]
pub struct ProjectCorpus {
    pub chunks: Vec<Chunk>,
    pub files: Vec<FileRecord>,
    pub coverage: BTreeMap<String, DirCoverage>,
    /// Files whose chunks came from the previous build unchanged.
    pub reused_files: usize,
    /// ORDER 2937-xdxy: `chunks[..base_count]` are the existing tiers
    /// (specs, cheatsheets, top-level docs, forge), embedded and published
    /// first; the rest is the project queue, embedded in the background.
    pub base_count: usize,
}

impl ProjectCorpus {
    /// One line per top-level directory, the build log's coverage report:
    /// `coverage:<dir> files=<n> chunks=<n> skipped=<n>[ <reason>=<n>,...]`.
    pub fn coverage_lines(&self) -> Vec<String> {
        self.coverage
            .iter()
            .map(|(dir, c)| {
                let skipped: usize = c.skipped.values().sum();
                let mut line = format!(
                    "coverage:{dir} files={} chunks={} skipped={skipped}",
                    c.files, c.chunks
                );
                if !c.skipped.is_empty() {
                    let reasons: Vec<String> =
                        c.skipped.iter().map(|(r, n)| format!("{r}={n}")).collect();
                    line.push(' ');
                    line.push_str(&reasons.join(","));
                }
                line
            })
            .collect()
    }
}

/// ORDER 2937-xdxy: the project queue's file name, beside chunks.jsonl.
pub const PROJECT_QUEUE: &str = "project.jsonl";

/// ORDER 2937-xdxy: the embed order's class of a project file. 0 = specs,
/// plan, AGENTS.md, docs and other prose; 1 = source (then by recency);
/// 2 = tests; 3 = everything else (manifests, data, text).
pub fn value_class(rel: &str) -> u8 {
    let lower = rel.to_ascii_lowercase();
    let base = lower.rsplit('/').next().unwrap_or(&lower);
    let first = lower.split('/').next().unwrap_or("");
    if ["plan", "docs", "doc", "openspec", "specs", "methodology"].contains(&first)
        || base == "agents.md"
        || base == "claude.md"
        || base.starts_with("readme")
        || base.ends_with(".md")
        || base.ends_with(".markdown")
    {
        return 0;
    }
    let testy = lower.split('/').any(|seg| {
        matches!(
            seg,
            "test" | "tests" | "__tests__" | "spec" | "integration_test" | "testdata"
        )
    }) || base.contains("_test.")
        || base.contains(".test.")
        || base.contains(".spec.")
        || base.starts_with("test_");
    if testy {
        return 2;
    }
    match classify(rel, 0) {
        FileClass::Source(_) => 1,
        _ => 3,
    }
}

/// ORDER 2937-xdxy: each file's last-change time (unix seconds): the newest
/// commit touching it in `repo`'s git log, else its mtime under `root`.
pub fn file_recency<'a>(
    root: &Path,
    repo: Option<&Path>,
    paths: impl Iterator<Item = &'a str>,
) -> HashMap<String, i64> {
    let mut git: HashMap<String, i64> = HashMap::new();
    if let Some(repo) = repo
        && let Ok(o) = std::process::Command::new("git")
            .arg("-C")
            .arg(repo)
            .args(["log", "--format=%x01%ct", "--name-only", "--no-renames"])
            .stderr(std::process::Stdio::null())
            .output()
        && o.status.success()
    {
        let mut ts = 0i64;
        for l in String::from_utf8_lossy(&o.stdout).lines() {
            if let Some(t) = l.strip_prefix('\u{1}') {
                ts = t.trim().parse().unwrap_or(0);
            } else if !l.is_empty() {
                // Newest first: the first sighting is the last change.
                git.entry(l.to_string()).or_insert(ts);
            }
        }
    }
    let mut out = HashMap::new();
    for p in paths {
        if out.contains_key(p) {
            continue;
        }
        let t = git.get(p).copied().unwrap_or_else(|| {
            std::fs::metadata(root.join(p))
                .and_then(|m| m.modified())
                .ok()
                .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
                .map(|d| d.as_secs() as i64)
                .unwrap_or(0)
        });
        out.insert(p.to_string(), t);
    }
    out
}

/// ORDER 2937-xdxy: put the project queue (`chunks[base_count..]`) in value
/// order: class ([`value_class`]), source newest-first by `recency`, then
/// path; a file's own chunks keep their order. Ids are renumbered.
pub fn order_by_value(pc: &mut ProjectCorpus, recency: &HashMap<String, i64>) {
    let split = pc.base_count.min(pc.chunks.len());
    let queue = &mut pc.chunks[split..];
    queue.sort_by(|a, b| {
        let (ca, cb) = (value_class(&a.path), value_class(&b.path));
        let ra = if ca == 1 {
            recency.get(&a.path).copied().unwrap_or(0)
        } else {
            0
        };
        let rb = if cb == 1 {
            recency.get(&b.path).copied().unwrap_or(0)
        } else {
            0
        };
        ca.cmp(&cb)
            .then(rb.cmp(&ra))
            .then_with(|| a.path.cmp(&b.path))
    });
    for (i, c) in pc.chunks.iter_mut().enumerate() {
        c.id = i;
    }
}

/// The retrieve envelope's tier for a chunk kind.
pub fn tier_of(kind: &str) -> &'static str {
    match kind {
        "cheatsheet" => "cheatsheet",
        FORGE_KIND => "forge",
        _ => "project",
    }
}

fn top_dir(rel: &str) -> String {
    match rel.split_once('/') {
        Some((d, _)) => d.to_string(),
        None => "(root)".to_string(),
    }
}

fn sha256_hex(bytes: &[u8]) -> String {
    let d = Sha256::digest(bytes);
    d.iter().map(|b| format!("{b:02x}")).collect()
}

fn hash_hex(s: &str) -> String {
    use std::hash::{Hash, Hasher};
    let mut h = std::collections::hash_map::DefaultHasher::new();
    s.hash(&mut h);
    format!("{:016x}", h.finish())
}

// ── .gitignore (the cheap subset) ───────────────────────────────────────────

/// The root `.gitignore`'s simple patterns: `name`, `name/`, `/name`, `*.ext`,
/// `prefix*`. Negations and nested ignore files are not honoured (the cost of
/// a full implementation is not paid here); SKIP_DIRS covers the usual ones.
#[derive(Debug, Default)]
pub struct GitIgnore {
    pats: Vec<(String, bool, bool)>, // (glob, dir_only, anchored)
}

impl GitIgnore {
    pub fn load(root: &Path) -> Self {
        let mut pats = Vec::new();
        if let Ok(t) = std::fs::read_to_string(root.join(".gitignore")) {
            for l in t.lines() {
                let l = l.trim();
                if l.is_empty() || l.starts_with('#') || l.starts_with('!') {
                    continue;
                }
                let dir_only = l.ends_with('/');
                let l = l.trim_end_matches('/');
                let anchored = l.starts_with('/') || l.trim_start_matches('/').contains('/');
                let g = l.trim_start_matches('/').to_string();
                if !g.is_empty() && !g.contains("**") {
                    pats.push((g, dir_only, anchored));
                }
            }
        }
        GitIgnore { pats }
    }

    pub fn ignored(&self, rel: &str, is_dir: bool) -> bool {
        let base = rel.rsplit('/').next().unwrap_or(rel);
        self.pats.iter().any(|(g, dir_only, anchored)| {
            if *dir_only && !is_dir {
                return false;
            }
            if *anchored {
                glob_match(g, rel)
            } else {
                glob_match(g, base)
            }
        })
    }
}

/// `*` matches any run of non-`/` characters, `?` one character.
fn glob_match(pat: &str, s: &str) -> bool {
    let p: Vec<char> = pat.chars().collect();
    let t: Vec<char> = s.chars().collect();
    fn go(p: &[char], t: &[char]) -> bool {
        match p.first() {
            None => t.is_empty(),
            Some('*') => (0..=t.len())
                .take_while(|&i| i == 0 || t[i - 1] != '/')
                .any(|i| go(&p[1..], &t[i..])),
            Some('?') => !t.is_empty() && t[0] != '/' && go(&p[1..], &t[1..]),
            Some(c) => t.first() == Some(c) && go(&p[1..], &t[1..]),
        }
    }
    go(&p, &t)
}

// ── classification ──────────────────────────────────────────────────────────

/// How one file is indexed, or why it is not.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum FileClass {
    Source(Lang),
    Markdown,
    PlanRows,
    Manifest,
    Yaml,
    Toml,
    Json,
    Text,
    Skip(&'static str),
}

/// Languages the symbol splitter knows.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Lang {
    Dart,
    Rust,
    TsJs,
    Python,
    Lua,
    Shell,
    /// java, kotlin, swift, go, c#, c/c++: declarations by keyword only.
    Brace,
}

pub fn classify(rel: &str, size: u64) -> FileClass {
    let base = rel.rsplit('/').next().unwrap_or(rel);
    let ext = base
        .rsplit_once('.')
        .map(|(_, e)| e.to_ascii_lowercase())
        .unwrap_or_default();
    if LOCKFILES.contains(&base) || ext == "lock" {
        return FileClass::Skip("lockfile");
    }
    if ASSET_EXTS.contains(&ext.as_str()) {
        return FileClass::Skip("asset");
    }
    if base.ends_with(".g.dart")
        || base.ends_with(".freezed.dart")
        || base.ends_with(".mocks.dart")
        || base.ends_with(".min.js")
        || base.ends_with(".map")
    {
        return FileClass::Skip("generated");
    }
    if size > MAX_FILE_BYTES {
        return FileClass::Skip("over-64k");
    }
    if MANIFESTS.contains(&base) {
        return FileClass::Manifest;
    }
    if rel.starts_with("plan/") && (ext == "yaml" || ext == "yml") {
        return FileClass::PlanRows;
    }
    match ext.as_str() {
        "dart" => FileClass::Source(Lang::Dart),
        "rs" => FileClass::Source(Lang::Rust),
        "ts" | "tsx" | "js" | "jsx" | "mjs" | "cjs" => FileClass::Source(Lang::TsJs),
        "py" => FileClass::Source(Lang::Python),
        "lua" => FileClass::Source(Lang::Lua),
        "sh" | "bash" | "zsh" => FileClass::Source(Lang::Shell),
        "java" | "kt" | "kts" | "swift" | "go" | "cs" | "c" | "h" | "cc" | "cpp" | "hpp" | "m"
        | "mm" | "scala" => FileClass::Source(Lang::Brace),
        "md" | "markdown" => FileClass::Markdown,
        "yaml" | "yml" => FileClass::Yaml,
        "toml" => FileClass::Toml,
        "json" => FileClass::Json,
        _ => FileClass::Text,
    }
}

// ── the walk ────────────────────────────────────────────────────────────────

/// Every file under `root` the existing corpus does not already index, with
/// skipped dirs/files recorded against their top-level directory. Symlinks
/// are followed (the forge corpus root is a directory of links).
fn walk(root: &Path, ignore: &GitIgnore, cov: &mut BTreeMap<String, DirCoverage>) -> Vec<String> {
    let mut out = Vec::new();
    let mut stack = vec![root.to_path_buf()];
    while let Some(d) = stack.pop() {
        let Ok(rd) = std::fs::read_dir(&d) else {
            continue;
        };
        for e in rd.flatten() {
            let p = e.path();
            let rel = rel_of(root, &p);
            let name = e.file_name().to_string_lossy().to_string();
            if p.is_dir() {
                let why = if SKIP_DIRS.contains(&name.as_str()) {
                    Some("generated-dir")
                } else if name.starts_with('.') {
                    Some("hidden-dir")
                } else if ignore.ignored(&rel, true) {
                    Some("gitignored")
                } else {
                    None
                };
                match why {
                    Some(r) => {
                        *cov.entry(top_dir(&format!("{rel}/x")))
                            .or_default()
                            .skipped
                            .entry(format!("{r}:{name}"))
                            .or_insert(0) += 1;
                    }
                    None => stack.push(p),
                }
                continue;
            }
            if !p.is_file() {
                continue;
            }
            if name.starts_with('.') && name != ".gitignore" {
                continue;
            }
            if ignore.ignored(&rel, false) {
                *cov.entry(top_dir(&rel))
                    .or_default()
                    .skipped
                    .entry("gitignored".into())
                    .or_insert(0) += 1;
                continue;
            }
            out.push(rel);
        }
    }
    out.sort();
    out
}

fn rel_of(root: &Path, p: &Path) -> String {
    p.strip_prefix(root)
        .unwrap_or(p)
        .to_string_lossy()
        .replace('\\', "/")
}

/// Previous build's chunks grouped by path, and its file hashes.
pub fn load_prev(dir: &Path) -> (HashMap<String, String>, HashMap<String, Vec<Chunk>>) {
    let mut hashes = HashMap::new();
    let mut by_path: HashMap<String, Vec<Chunk>> = HashMap::new();
    if let Ok(t) = std::fs::read_to_string(dir.join("files.jsonl")) {
        for l in t.lines() {
            if let Ok(r) = serde_json::from_str::<FileRecord>(l) {
                hashes.insert(r.path, r.sha256);
            }
        }
    }
    // 2937-xdxy: the project chunks live in project.jsonl (the queue).
    for name in ["chunks.jsonl", PROJECT_QUEUE] {
        if let Ok(t) = std::fs::read_to_string(dir.join(name)) {
            for l in t.lines() {
                if let Ok(c) = serde_json::from_str::<Chunk>(l) {
                    by_path.entry(c.path.clone()).or_default().push(c);
                }
            }
        }
    }
    (hashes, by_path)
}

/// The whole project corpus. `prev` is the previous build's output directory
/// (files.jsonl + chunks.jsonl) for file-hash reuse.
pub fn chunk_project_corpus(root: &Path, prev: Option<&Path>) -> ProjectCorpus {
    let (prev_hash, mut prev_chunks) = prev.map(load_prev).unwrap_or_default();
    let mut pc = ProjectCorpus::default();
    let ignore = GitIgnore::load(root);

    // 1. The existing corpus, unchanged (roots, 2889-w34i's json/tsv, docs).
    let base = spec::chunk_corpus(root);
    let mut base_paths: BTreeMap<String, usize> = BTreeMap::new();
    for mut c in base {
        *base_paths.entry(c.path.clone()).or_insert(0) += 1;
        if FORGE_SOURCE_PATHS.contains(&c.path.as_str())
            || c.path.starts_with(&format!("{FORGE_DIR}/"))
        {
            c.kind = FORGE_KIND.to_string();
        }
        pc.chunks.push(c);
    }
    pc.base_count = pc.chunks.len();
    let covered: HashSet<String> = base_paths.keys().cloned().collect();

    // 2. Everything else.
    for rel in walk(root, &ignore, &mut pc.coverage) {
        let path = root.join(&rel);
        let dir = top_dir(&rel);
        if covered.contains(&rel) {
            continue;
        }
        let size = std::fs::metadata(&path).map(|m| m.len()).unwrap_or(0);
        let class = classify(&rel, size);
        if let FileClass::Skip(r) = class {
            *pc.coverage
                .entry(dir)
                .or_default()
                .skipped
                .entry(r.into())
                .or_insert(0) += 1;
            continue;
        }
        let Ok(bytes) = std::fs::read(&path) else {
            *pc.coverage
                .entry(dir)
                .or_default()
                .skipped
                .entry("unreadable".into())
                .or_insert(0) += 1;
            continue;
        };
        if bytes.iter().take(8192).any(|b| *b == 0) {
            *pc.coverage
                .entry(dir)
                .or_default()
                .skipped
                .entry("binary".into())
                .or_insert(0) += 1;
            continue;
        }
        let Ok(text) = String::from_utf8(bytes) else {
            *pc.coverage
                .entry(dir)
                .or_default()
                .skipped
                .entry("not-utf8".into())
                .or_insert(0) += 1;
            continue;
        };
        let sha = sha256_hex(text.as_bytes());
        let chunks = match (prev_hash.get(&rel), prev_chunks.remove(&rel)) {
            (Some(h), Some(old)) if *h == sha => {
                pc.reused_files += 1;
                old
            }
            _ => chunk_file(&rel, &class, &text),
        };
        pc.files.push(FileRecord {
            path: rel.clone(),
            sha256: sha,
            chunks: chunks.len(),
        });
        let e = pc.coverage.entry(dir).or_default();
        e.files += 1;
        e.chunks += chunks.len();
        if chunks.is_empty() {
            *e.skipped.entry("no-content".into()).or_insert(0) += 1;
        }
        pc.chunks.extend(chunks);
    }
    for (p, n) in &base_paths {
        let e = pc.coverage.entry(top_dir(p)).or_default();
        e.files += 1;
        e.chunks += n;
    }
    for (i, c) in pc.chunks.iter_mut().enumerate() {
        c.id = i;
    }
    pc
}

/// Chunk one file by its class.
pub fn chunk_file(rel: &str, class: &FileClass, text: &str) -> Vec<Chunk> {
    let kind = if rel.starts_with(&format!("{FORGE_DIR}/")) {
        FORGE_KIND
    } else {
        spec::PROJECT_KIND
    };
    match class {
        FileClass::Source(lang) => chunk_symbols(rel, kind, text, *lang),
        FileClass::Markdown => spec::chunk_markdown(rel, kind, text),
        FileClass::PlanRows => {
            let rows = chunk_plan_rows(rel, kind, text);
            if rows.is_empty() {
                spec::chunk_yaml(rel, kind, text)
            } else {
                rows
            }
        }
        FileClass::Manifest if rel.ends_with(".json") => spec::chunk_json(rel, kind, text),
        FileClass::Manifest if rel.ends_with(".toml") => chunk_toml(rel, kind, text),
        FileClass::Manifest | FileClass::Yaml => chunk_yaml_keys(rel, kind, text),
        FileClass::Toml => chunk_toml(rel, kind, text),
        FileClass::Json => spec::chunk_json(rel, kind, text),
        FileClass::Text => chunk_windows(rel, kind, text),
        FileClass::Skip(_) => Vec::new(),
    }
}

fn mk_chunk(
    rel: &str,
    kind: &str,
    a: usize,
    b: usize,
    key: &str,
    header: &str,
    body: &str,
) -> Chunk {
    let text = format!("{header}\n{body}");
    Chunk {
        id: 0,
        path: rel.to_string(),
        line_start: a,
        line_end: b,
        kind: kind.to_string(),
        key: key.to_string(),
        content_hash: hash_hex(&text),
        text,
    }
}

/// Push lines `a..=b` (1-indexed), split by the line and char budgets. Every
/// piece keeps the header (with its own range) and a key literal in its span.
#[allow(clippy::too_many_arguments)]
fn push_span(
    out: &mut Vec<Chunk>,
    rel: &str,
    kind: &str,
    lines: &[&str],
    a: usize,
    b: usize,
    key: &str,
    label: &str,
) {
    let mut s = a;
    let mut first = true;
    while s <= b {
        let mut e = (s + MAX_SPAN_LINES - 1).min(b);
        let mut acc = 0;
        for i in s..=e {
            acc += lines[i - 1].len() + 1;
            if acc > MAX_SPAN_CHARS && i > s {
                e = i - 1;
                break;
            }
        }
        let body = lines[s - 1..e].join("\n");
        if !body.trim().is_empty() {
            let k = if first && body.contains(key) && !key.is_empty() {
                key.to_string()
            } else {
                lines[s - 1..e]
                    .iter()
                    .map(|l| l.trim())
                    .find(|l| !l.is_empty())
                    .unwrap_or("section")
                    .chars()
                    .take(120)
                    .collect::<String>()
            };
            let cont = if first { "" } else { " (cont.)" };
            let header = format!("{rel}:{s}-{e} {label}{cont}");
            out.push(mk_chunk(rel, kind, s, e, &k, header.trim_end(), &body));
        }
        first = false;
        s = e + 1;
    }
}

// ── symbol splitter ─────────────────────────────────────────────────────────

const CONTROL: &[&str] = &[
    "if", "for", "while", "switch", "return", "catch", "else", "do", "try", "await", "throw",
    "new", "case", "assert", "super", "print", "yield", "when", "elif", "with",
];

fn ident_at(s: &str) -> Option<&str> {
    let end = s
        .char_indices()
        .find(|(_, c)| !(c.is_alphanumeric() || *c == '_' || *c == '$'))
        .map(|(i, _)| i)
        .unwrap_or(s.len());
    let id = &s[..end];
    (!id.is_empty() && !id.chars().next().unwrap().is_ascii_digit()).then_some(id)
}

/// The identifier after the first of `kws` (word-bounded) in `t`.
fn after_keyword<'a>(t: &'a str, kws: &[&str]) -> Option<(&'static str, &'a str)> {
    let words: Vec<(usize, &str)> = t
        .split(|c: char| c.is_whitespace())
        .scan(0usize, |pos, w| {
            let at = t[*pos..].find(w).map(|i| i + *pos).unwrap_or(*pos);
            *pos = at + w.len();
            Some((at, w))
        })
        .collect();
    for (i, (_, w)) in words.iter().enumerate() {
        if let Some(k) = kws.iter().find(|k| *w == **k) {
            let (at, _) = words.get(i + 1)?;
            let name = ident_at(&t[*at..])?;
            let label: &'static str = match *k {
                "class" | "object" => "class",
                "mixin" => "mixin",
                "enum" => "enum",
                "extension" => "extension",
                "interface" | "protocol" | "trait" => "interface",
                "struct" => "struct",
                "impl" => "impl",
                "mod" => "mod",
                "typedef" | "type" => "type",
                _ => "function",
            };
            return Some((label, name));
        }
        if *w == "=" || w.contains('(') {
            break;
        }
    }
    None
}

/// `name(` call-shaped declaration: the identifier before the first `(`,
/// rejected when it is a control word or the line is a statement.
fn call_shaped(t: &str) -> Option<&str> {
    let open = t.find('(')?;
    let before = t[..open].trim_end();
    let name_start = before
        .rfind(|c: char| !(c.is_alphanumeric() || c == '_' || c == '$'))
        .map(|i| i + 1)
        .unwrap_or(0);
    let name = &before[name_start..];
    let id = ident_at(name)?;
    if CONTROL.contains(&id) {
        return None;
    }
    // `foo.bar(` / `x = foo(` / `return foo(` are calls, not declarations.
    let prefix = &before[..name_start];
    if prefix.ends_with('.') || prefix.contains('=') || prefix.contains('(') {
        return None;
    }
    Some(id)
}

/// A declaration on this line: (label, name).
fn declaration(line: &str, lang: Lang) -> Option<(&'static str, String)> {
    let t = line.trim();
    if t.is_empty()
        || t.starts_with("//")
        || t.starts_with('*')
        || t.starts_with("/*")
        || (t.starts_with('#') && lang != Lang::Rust)
        || t.starts_with("--")
        || t.starts_with('@')
    {
        return None;
    }
    let ends_statement = t.ends_with(';') && !t.contains("=>");
    match lang {
        Lang::Python => {
            let r = t.strip_prefix("async ").unwrap_or(t);
            after_keyword(r, &["def", "class"])
                .filter(|_| r.starts_with("def ") || r.starts_with("class "))
                .map(|(l, n)| (l, n.to_string()))
        }
        Lang::Lua => {
            if let Some(r) = t
                .strip_prefix("local function ")
                .or_else(|| t.strip_prefix("function "))
            {
                let name: String = r
                    .chars()
                    .take_while(|c| c.is_alphanumeric() || matches!(c, '_' | '.' | ':'))
                    .collect();
                return (!name.is_empty()).then_some(("function", name));
            }
            let (lhs, rhs) = t.split_once('=')?;
            if rhs.trim_start().starts_with("function") {
                let n = lhs.trim().trim_start_matches("local ").trim();
                if !n.is_empty() && !n.contains(' ') {
                    return Some(("function", n.to_string()));
                }
            }
            None
        }
        Lang::Shell => {
            if let Some(r) = t.strip_prefix("function ") {
                return ident_at(r.trim()).map(|n| ("function", n.to_string()));
            }
            let n = ident_at(t)?;
            t[n.len()..]
                .trim_start()
                .starts_with("()")
                .then(|| ("function", n.to_string()))
        }
        Lang::Rust => {
            let (l, n) = after_keyword(
                t,
                &[
                    "fn", "struct", "enum", "trait", "impl", "mod", "type", "union",
                ],
            )?;
            if l == "impl" {
                // `impl<T> Trait for Type {` is named `Trait for Type`.
                let h = t.split_once("impl").map(|(_, r)| r).unwrap_or("").trim();
                let h = if h.starts_with('<') {
                    h.split_once('>').map(|(_, r)| r).unwrap_or(h).trim()
                } else {
                    h
                };
                let h = h
                    .split(" where ")
                    .next()
                    .unwrap_or(h)
                    .trim_end_matches('{')
                    .trim();
                return Some((
                    "impl",
                    if h.is_empty() {
                        n.to_string()
                    } else {
                        h.to_string()
                    },
                ));
            }
            if ends_statement && l == "fn" {
                return None;
            }
            Some((l, n.to_string()))
        }
        Lang::Dart | Lang::TsJs | Lang::Brace => {
            let kws: &[&str] = match lang {
                Lang::Dart => &["class", "mixin", "enum", "extension", "typedef"],
                Lang::TsJs => &[
                    "class",
                    "interface",
                    "enum",
                    "function",
                    "type",
                    "namespace",
                ],
                _ => &[
                    "class",
                    "interface",
                    "enum",
                    "struct",
                    "protocol",
                    "object",
                    "func",
                    "fun",
                    "trait",
                ],
            };
            if let Some((l, n)) = after_keyword(t, kws) {
                if l == "type" && !t.contains('=') {
                    return None;
                }
                if ends_statement && l != "type" {
                    return None;
                }
                return Some((l, n.to_string()));
            }
            if lang == Lang::TsJs {
                // `const name = (…) =>` / `= function` / `= async (`
                if let Some((lhs, rhs)) = t.split_once('=') {
                    let r = rhs.trim_start();
                    let lhs = lhs.trim();
                    if (r.starts_with("function") || r.starts_with("async") || r.starts_with('('))
                        && (r.contains("=>")
                            || r.starts_with("function")
                            || r.starts_with("async function"))
                    {
                        let name = lhs.rsplit(' ').next().unwrap_or(lhs);
                        let name = name.split(':').next().unwrap_or(name);
                        if let Some(id) = ident_at(name)
                            && (lhs.starts_with("const ")
                                || lhs.starts_with("let ")
                                || lhs.starts_with("export ")
                                || lhs.starts_with("var "))
                        {
                            return Some(("function", id.to_string()));
                        }
                    }
                }
            }
            if ends_statement || t.starts_with('}') || t.starts_with(')') || t.starts_with('.') {
                return None;
            }
            // Function / method: `Type name(args) {` / `name(args) async {` /
            // `get name =>`. Declarations open a body on this line.
            let one_line_body = t.ends_with('}') && t.contains(") {");
            let opens = t.ends_with('{') || t.contains("=>") || t.ends_with('(') || one_line_body;
            if !opens {
                return None;
            }
            if lang == Lang::Dart
                && let Some(r) = t
                    .strip_prefix("get ")
                    .or_else(|| t.split_once(" get ").map(|(_, r)| r))
            {
                return ident_at(r.trim()).map(|n| ("getter", n.to_string()));
            }
            let name = call_shaped(t)?;
            // A bare `foo(` call at statement level has no return type and no
            // modifiers in Dart; inside a class, methods are indented ≤ 4.
            let indent = line.len() - line.trim_start().len();
            if indent > 4 {
                return None;
            }
            Some(("function", name.to_string()))
        }
    }
}

fn is_doc_line(t: &str, lang: Lang) -> bool {
    t.starts_with("///")
        || t.starts_with("//")
        || t.starts_with("/**")
        || t.starts_with("* ")
        || t == "*"
        || t.starts_with("*/")
        || t.starts_with('@')
        || (lang == Lang::Rust && t.starts_with("#["))
        || (lang == Lang::Lua && t.starts_with("--"))
        || (matches!(lang, Lang::Python | Lang::Shell)
            && t.starts_with('#')
            && !t.starts_with("#!"))
}

/// One chunk per declaration, from its leading doc comment to the line before
/// the next declaration. Methods carry their enclosing type (`Foo.bar`) in the
/// header, found by indentation.
pub fn chunk_symbols(rel: &str, kind: &str, text: &str, lang: Lang) -> Vec<Chunk> {
    let lines: Vec<&str> = text.lines().collect();
    if lines.is_empty() {
        return Vec::new();
    }
    // (start line idx incl. docs, decl line idx, label, qualified name, bare name)
    let mut decls: Vec<(usize, usize, &'static str, String, String)> = Vec::new();
    let mut parents: Vec<(usize, String)> = Vec::new();
    for (i, l) in lines.iter().enumerate() {
        let Some((label, name)) = declaration(l, lang) else {
            continue;
        };
        let indent = l.len() - l.trim_start().len();
        while parents.last().is_some_and(|(pi, _)| *pi >= indent) {
            parents.pop();
        }
        let qualified = match parents.last() {
            Some((_, p)) => format!("{p}.{name}"),
            None => name.clone(),
        };
        if matches!(
            label,
            "class" | "mixin" | "enum" | "extension" | "interface" | "struct" | "impl" | "mod"
        ) {
            let short = if label == "impl" {
                name.rsplit(" for ").next().unwrap_or(&name).to_string()
            } else {
                name.clone()
            };
            parents.push((indent, short));
        }
        let mut s = i;
        while s > 0 {
            let prev = lines[s - 1].trim();
            if is_doc_line(prev, lang) && decls.last().is_none_or(|d| d.1 < s - 1) {
                s -= 1;
            } else {
                break;
            }
        }
        let bare = if label == "impl" {
            let ty = name
                .rsplit(" for ")
                .next()
                .unwrap_or(&name)
                .trim_start_matches('&');
            ident_at(ty).unwrap_or("impl").to_string()
        } else {
            name.clone()
        };
        decls.push((s, i, label, qualified, bare));
    }
    let mut out = Vec::new();
    let first = decls.first().map(|d| d.0).unwrap_or(lines.len());
    if first > 0 && lines[..first].iter().any(|l| !l.trim().is_empty()) {
        push_span(&mut out, rel, kind, &lines, 1, first, "", "(file header)");
    }
    for (n, (s, _, label, qualified, bare)) in decls.iter().enumerate() {
        let end = decls.get(n + 1).map(|d| d.0).unwrap_or(lines.len());
        push_span(
            &mut out,
            rel,
            kind,
            &lines,
            s + 1,
            end,
            bare,
            &format!("{label} {qualified}"),
        );
    }
    out
}

/// Fixed windows for text we have no structure for.
pub fn chunk_windows(rel: &str, kind: &str, text: &str) -> Vec<Chunk> {
    let lines: Vec<&str> = text.lines().collect();
    let mut out = Vec::new();
    let mut s = 1;
    while s <= lines.len() {
        let e = (s + WINDOW_LINES - 1).min(lines.len());
        push_span(&mut out, rel, kind, &lines, s, e, "", "(lines)");
        s = e + 1;
    }
    out
}

// ── plan rows ───────────────────────────────────────────────────────────────

fn yaml_scalar(v: &str) -> String {
    let v = v.trim();
    let v = v
        .strip_prefix('"')
        .and_then(|x| x.strip_suffix('"'))
        .or_else(|| v.strip_prefix('\'').and_then(|x| x.strip_suffix('\'')))
        .unwrap_or(v);
    v.to_string()
}

/// One chunk per packet row of a plan fragment: header
/// `<path>:<a>-<b> plan row <order>` then `order | status | title |
/// next_action`, then the row's own lines. Key = the order (literal).
pub fn chunk_plan_rows(rel: &str, kind: &str, text: &str) -> Vec<Chunk> {
    let lines: Vec<&str> = text.lines().collect();
    let is_item = |l: &str| {
        let t = l.trim_start();
        t.starts_with("- packet_id:") || t.starts_with("- order:") || t.starts_with("- id:")
    };
    let starts: Vec<usize> = (0..lines.len()).filter(|&i| is_item(lines[i])).collect();
    let mut out = Vec::new();
    for (n, &s) in starts.iter().enumerate() {
        let item_indent = lines[s].len() - lines[s].trim_start().len();
        let mut e = starts.get(n + 1).copied().unwrap_or(lines.len());
        // A row ends where indentation returns to the list's parent.
        for (j, l) in lines.iter().enumerate().take(e).skip(s + 1) {
            if !l.trim().is_empty() && l.len() - l.trim_start().len() < item_indent {
                e = j;
                break;
            }
        }
        let mut f: HashMap<&str, String> = HashMap::new();
        for l in &lines[s..e] {
            let t = l.trim_start().trim_start_matches("- ");
            for k in [
                "order",
                "packet_id",
                "id",
                "title",
                "status",
                "next_action",
                "kind",
                "priority",
            ] {
                if let Some(v) = t.strip_prefix(k).and_then(|r| r.strip_prefix(':')) {
                    f.entry(k).or_insert_with(|| yaml_scalar(v));
                }
            }
        }
        let order = f
            .get("order")
            .or_else(|| f.get("packet_id"))
            .or_else(|| f.get("id"))
            .cloned()
            .unwrap_or_default();
        if order.is_empty() {
            continue;
        }
        let g = |k: &str| f.get(k).cloned().unwrap_or_default();
        let body = lines[s..e].join("\n");
        let summary = format!(
            "order: {order} | status: {} | title: {} | next_action: {}",
            g("status"),
            g("title"),
            g("next_action")
        );
        let header = format!("{rel}:{}-{e} plan row {order}\n{summary}", s + 1);
        let mut c = mk_chunk(rel, kind, s + 1, e, &order, &header, &body);
        if c.text.len() > MAX_SPAN_CHARS {
            let cut: String = c.text.chars().take(MAX_SPAN_CHARS).collect();
            c.text = cut;
            c.content_hash = hash_hex(&c.text);
        }
        out.push(c);
    }
    out
}

// ── manifests and config by key path ───────────────────────────────────────

/// YAML by key path: one chunk per top-level key; a top-level block longer
/// than 40 lines is split into its second-level keys (`dependencies.flame`).
pub fn chunk_yaml_keys(rel: &str, kind: &str, text: &str) -> Vec<Chunk> {
    let lines: Vec<&str> = text.lines().collect();
    let key_of = |l: &str| -> Option<String> {
        let t = l.trim_end();
        if t.trim_start().starts_with('#') || t.trim_start().starts_with('-') {
            return None;
        }
        let (k, _) = t.trim_start().split_once(':')?;
        let k = k.trim().trim_matches('"').trim_matches('\'');
        (!k.is_empty() && !k.contains(' ')).then(|| k.to_string())
    };
    let tops: Vec<(usize, String)> = lines
        .iter()
        .enumerate()
        .filter(|(_, l)| !l.starts_with(' ') && !l.starts_with('\t'))
        .filter_map(|(i, l)| key_of(l).map(|k| (i, k)))
        .collect();
    let mut out = Vec::new();
    if tops.is_empty() {
        return chunk_windows(rel, kind, text);
    }
    for (n, (s, k)) in tops.iter().enumerate() {
        let e = tops.get(n + 1).map(|t| t.0).unwrap_or(lines.len());
        if e - s <= 40 {
            push_span(
                &mut out,
                rel,
                kind,
                &lines,
                s + 1,
                e,
                k,
                &format!("key {k}"),
            );
            continue;
        }
        let child_indent = lines[s + 1..e]
            .iter()
            .find(|l| !l.trim().is_empty() && !l.trim_start().starts_with('#'))
            .map(|l| l.len() - l.trim_start().len())
            .unwrap_or(2);
        let subs: Vec<(usize, String)> = (s + 1..e)
            .filter(|&i| lines[i].len() - lines[i].trim_start().len() == child_indent)
            .filter_map(|i| key_of(lines[i]).map(|c| (i, c)))
            .collect();
        if subs.is_empty() {
            push_span(
                &mut out,
                rel,
                kind,
                &lines,
                s + 1,
                e,
                k,
                &format!("key {k}"),
            );
            continue;
        }
        push_span(
            &mut out,
            rel,
            kind,
            &lines,
            s + 1,
            subs[0].0,
            k,
            &format!("key {k}"),
        );
        for (m, (cs, ck)) in subs.iter().enumerate() {
            let ce = subs.get(m + 1).map(|t| t.0).unwrap_or(e);
            push_span(
                &mut out,
                rel,
                kind,
                &lines,
                cs + 1,
                ce,
                ck,
                &format!("key {k}.{ck}"),
            );
        }
    }
    out
}

/// TOML by table: `[a.b]` sections keyed by their path; the keys before the
/// first table are `(root)`. A table over 40 lines is split per key line.
pub fn chunk_toml(rel: &str, kind: &str, text: &str) -> Vec<Chunk> {
    let lines: Vec<&str> = text.lines().collect();
    let mut tables: Vec<(usize, String)> = Vec::new();
    for (i, l) in lines.iter().enumerate() {
        let t = l.trim();
        if t.starts_with('[') && t.ends_with(']') {
            tables.push((
                i,
                t.trim_matches(|c| c == '[' || c == ']').trim().to_string(),
            ));
        }
    }
    let mut out = Vec::new();
    let first = tables.first().map(|t| t.0).unwrap_or(lines.len());
    if first > 0 && lines[..first].iter().any(|l| !l.trim().is_empty()) {
        push_span(&mut out, rel, kind, &lines, 1, first, "", "key (root)");
    }
    for (n, (s, name)) in tables.iter().enumerate() {
        let e = tables.get(n + 1).map(|t| t.0).unwrap_or(lines.len());
        let last = name.rsplit('.').next().unwrap_or(name).trim_matches('"');
        if e - s <= 40 {
            push_span(
                &mut out,
                rel,
                kind,
                &lines,
                s + 1,
                e,
                last,
                &format!("key {name}"),
            );
            continue;
        }
        // Long table: header + one span per `key =` line group.
        let keys: Vec<(usize, String)> = (s + 1..e)
            .filter_map(|i| {
                let (k, _) = lines[i].split_once('=')?;
                let k = k.trim();
                (!k.is_empty() && !k.contains(' ') && !lines[i].starts_with(' '))
                    .then(|| (i, k.trim_matches('"').to_string()))
            })
            .collect();
        if keys.is_empty() {
            push_span(
                &mut out,
                rel,
                kind,
                &lines,
                s + 1,
                e,
                last,
                &format!("key {name}"),
            );
            continue;
        }
        push_span(
            &mut out,
            rel,
            kind,
            &lines,
            s + 1,
            keys[0].0,
            last,
            &format!("key {name}"),
        );
        for (m, (ks, k)) in keys.iter().enumerate() {
            let ke = keys.get(m + 1).map(|t| t.0).unwrap_or(e);
            push_span(
                &mut out,
                rel,
                kind,
                &lines,
                ks + 1,
                ke,
                k,
                &format!("key {name}.{k}"),
            );
        }
    }
    out
}

/// Write chunks.jsonl, files.jsonl and coverage.tsv to `out`.
pub fn write_outputs(pc: &ProjectCorpus, out: &Path) -> std::io::Result<()> {
    // 2937-xdxy: chunks.jsonl holds the existing tiers only (embedded and
    // published before anything else); project.jsonl is the project queue in
    // value order, embedded in the background (crate::project_embed).
    let split = pc.base_count.min(pc.chunks.len());
    for (name, part) in [
        ("chunks.jsonl", &pc.chunks[..split]),
        (PROJECT_QUEUE, &pc.chunks[split..]),
    ] {
        let mut body = String::new();
        for c in part {
            body.push_str(&serde_json::to_string(c).map_err(std::io::Error::other)?);
            body.push('\n');
        }
        std::fs::write(out.join(name), body)?;
    }
    let mut files = String::new();
    for f in &pc.files {
        files.push_str(&serde_json::to_string(f).map_err(std::io::Error::other)?);
        files.push('\n');
    }
    std::fs::write(out.join("files.jsonl"), files)?;
    let mut cov = String::from("dir\tfiles\tchunks\tskipped\n");
    for (d, c) in &pc.coverage {
        let s: Vec<String> = c.skipped.iter().map(|(r, n)| format!("{r}={n}")).collect();
        cov.push_str(&format!(
            "{d}\t{}\t{}\t{}\n",
            c.files,
            c.chunks,
            s.join(",")
        ));
    }
    std::fs::write(out.join("coverage.tsv"), cov)
}

#[cfg(test)]
fn scratch(tag: &str) -> PathBuf {
    use std::sync::atomic::{AtomicUsize, Ordering};
    static N: AtomicUsize = AtomicUsize::new(0);
    let name = format!(
        "tp-2934-{tag}-{}-{}",
        std::process::id(),
        N.fetch_add(1, Ordering::SeqCst)
    );
    let _ = std::fs::remove_dir_all(std::env::temp_dir().join(&name));
    crate::test_scratch::dir(name)
}

#[cfg(test)]
fn write(root: &Path, rel: &str, body: &str) -> PathBuf {
    let p = root.join(rel);
    std::fs::create_dir_all(p.parent().unwrap()).unwrap();
    std::fs::write(&p, body).unwrap();
    p
}

#[cfg(test)]
mod tests {
    use super::*;

    fn fixture() -> PathBuf {
        let d = scratch("project-corpus");
        write(
            &d,
            "lib/foo.dart",
            "import 'package:flutter/widgets.dart';\n\n/// The player ship.\nclass Foo extends StatelessWidget {\n  const Foo({super.key});\n\n  @override\n  Widget build(BuildContext context) {\n    return const SizedBox();\n  }\n\n  void fire(int power) {\n    print(power);\n  }\n}\n",
        );
        write(
            &d,
            "pubspec.yaml",
            "name: demon_attack\ndescription: A shooter.\nversion: 1.0.0+1\n\nenvironment:\n  sdk: '>=3.0.0 <4.0.0'\n\ndependencies:\n  flutter:\n    sdk: flutter\n  flame: ^1.18.0\n",
        );
        write(
            &d,
            "pubspec.lock",
            "packages:\n  flame:\n    version: \"1.18.0\"\n",
        );
        write(&d, "assets/big.txt", &"x".repeat(70 * 1024));
        write(
            &d,
            "plan/index.d/20261217t000000z-0001-abcd-memo.yaml",
            "packets:\n  - packet_id: ship-explodes\n    order: 0001-abcd\n    status: ready\n    title: \"Ship explosion animation\"\n    next_action: \"draw the sprite sheet\"\n",
        );
        write(
            &d,
            "AGENTS.md",
            "# Agents\n\n## Build\n\nRun flutter test.\n",
        );
        write(&d, "build/app.dart", "class Generated {}\n");
        write(
            &d,
            &format!("{FORGE_DIR}/forge-slim-facts.md"),
            "# Forge facts\n\nThe forge has no network except the proxy.\n",
        );
        d
    }

    fn find<'a>(pc: &'a ProjectCorpus, path: &str) -> Vec<&'a Chunk> {
        pc.chunks.iter().filter(|c| c.path == path).collect()
    }

    /// ARM 1 (red on origin/linux-next: lib/ was never walked). Lexical
    /// retrieval over the project corpus answers "where is Foo defined" with
    /// lib/foo.dart and the class's line.
    #[test]
    fn project_corpus_where_is_foo_defined() {
        let root = fixture();
        let pc = chunk_project_corpus(&root, None);
        let bm = spec::Bm25::from_chunks(&pc.chunks);
        let all: Vec<usize> = (0..pc.chunks.len()).collect();
        let top = bm.rank("where is Foo defined", Some(&all), 3);
        let c = &pc.chunks[top[0].0];
        assert_eq!(c.path, "lib/foo.dart", "{c:?}");
        assert!(c.line_start <= 4 && c.line_end >= 4, "{c:?}");
        assert!(c.text.starts_with("lib/foo.dart:3-"), "{}", c.text);
        assert!(
            c.text.lines().next().unwrap().contains("class Foo"),
            "{}",
            c.text
        );
        assert_eq!(c.key, "Foo");
        // methods are their own chunks, qualified by the class
        assert!(
            find(&pc, "lib/foo.dart").iter().any(|c| c
                .text
                .lines()
                .next()
                .unwrap()
                .contains("function Foo.fire"))
        );
    }

    #[test]
    fn project_corpus_manifest_key() {
        let pc = chunk_project_corpus(&fixture(), None);
        let deps = find(&pc, "pubspec.yaml");
        let c = deps
            .iter()
            .find(|c| c.key == "dependencies")
            .expect("dependencies chunk");
        assert!(c.text.contains("flame: ^1.18.0"), "{}", c.text);
        assert!(c.text.starts_with("pubspec.yaml:8-"), "{}", c.text);
    }

    #[test]
    fn project_corpus_plan_row() {
        let pc = chunk_project_corpus(&fixture(), None);
        let rows = find(&pc, "plan/index.d/20261217t000000z-0001-abcd-memo.yaml");
        assert_eq!(rows.len(), 1, "{rows:?}");
        assert_eq!(rows[0].key, "0001-abcd");
        assert!(rows[0].text.contains(
            "order: 0001-abcd | status: ready | title: Ship explosion animation | next_action: draw the sprite sheet"
        ));
    }

    #[test]
    fn project_corpus_forge_tier() {
        let pc = chunk_project_corpus(&fixture(), None);
        let f = find(&pc, &format!("{FORGE_DIR}/forge-slim-facts.md"));
        assert!(!f.is_empty());
        assert!(
            f.iter()
                .all(|c| c.kind == FORGE_KIND && tier_of(&c.kind) == "forge")
        );
        assert_eq!(tier_of("cheatsheet"), "cheatsheet");
        assert_eq!(tier_of("code"), "project");
    }

    /// Control: lockfiles, >64K files and build dirs produce no chunks and
    /// are reported with their reason.
    #[test]
    fn project_corpus_skips_lockfile_and_64k() {
        let pc = chunk_project_corpus(&fixture(), None);
        assert!(find(&pc, "pubspec.lock").is_empty());
        assert!(find(&pc, "assets/big.txt").is_empty());
        assert!(find(&pc, "build/app.dart").is_empty());
        assert_eq!(pc.coverage["(root)"].skipped.get("lockfile"), Some(&1));
        assert_eq!(pc.coverage["assets"].skipped.get("over-64k"), Some(&1));
        assert_eq!(
            pc.coverage["build"].skipped.get("generated-dir:build"),
            Some(&1)
        );
    }

    #[test]
    fn project_corpus_coverage_line_format() {
        let pc = chunk_project_corpus(&fixture(), None);
        let lines = pc.coverage_lines();
        let lib = lines
            .iter()
            .find(|l| l.starts_with("coverage:lib "))
            .expect("lib line");
        assert_eq!(lib, "coverage:lib files=1 chunks=4 skipped=0");
        let root = lines
            .iter()
            .find(|l| l.starts_with("coverage:(root) "))
            .unwrap();
        assert!(root.ends_with(" skipped=1 lockfile=1"), "{root}");
    }

    #[test]
    fn project_corpus_reuses_unchanged_files() {
        let root = fixture();
        let out = scratch("project-corpus-out");
        let first = chunk_project_corpus(&root, None);
        write_outputs(&first, &out).unwrap();
        let second = chunk_project_corpus(&root, Some(&out));
        assert_eq!(second.reused_files, first.files.len());
        assert_eq!(second.chunks, first.chunks);
        write(&root, "lib/foo.dart", "class Foo {}\nclass Bar {}\n");
        let third = chunk_project_corpus(&root, Some(&out));
        assert_eq!(third.reused_files, first.files.len() - 1);
        assert!(find(&third, "lib/foo.dart").iter().any(|c| c.key == "Bar"));
    }

    #[test]
    fn symbols_per_language() {
        let names = |rel: &str, lang, t: &str| -> Vec<String> {
            chunk_symbols(rel, "project", t, lang)
                .iter()
                .map(|c| c.key.clone())
                .collect()
        };
        assert_eq!(
            names(
                "a.py",
                Lang::Python,
                "import x\n\nclass A:\n    def m(self):\n        pass\n\ndef f():\n    return 1\n"
            ),
            ["import x", "A", "m", "f"]
        );
        assert_eq!(
            names(
                "a.ts",
                Lang::TsJs,
                "export class A {\n  run(x: number) {\n    go(x);\n  }\n}\nexport const f = (a) => a;\nfunction g() {\n}\n"
            ),
            ["A", "run", "f", "g"]
        );
        assert_eq!(
            names(
                "a.lua",
                Lang::Lua,
                "local M = {}\nfunction M.go(x)\nend\nlocal function h()\nend\n"
            ),
            ["local M = {}", "M.go", "h"]
        );
        assert_eq!(
            names(
                "a.rs",
                Lang::Rust,
                "pub struct S;\nimpl S {\n    pub fn new() -> Self { S }\n}\n"
            ),
            ["S", "S", "new"]
        );
        assert_eq!(
            names(
                "a.dart",
                Lang::Dart,
                "class A {\n  void fire() {}\n}\nvoid main() {}\n"
            ),
            ["A", "fire", "main"]
        );
        assert_eq!(
            names("a.sh", Lang::Shell, "set -e\nmain() {\n  :\n}\n"),
            ["set -e", "main"]
        );
    }

    #[test]
    fn gitignore_subset() {
        let d = scratch("project-corpus-gi");
        write(&d, ".gitignore", "secret/\n*.log\n/out\n");
        let g = GitIgnore::load(&d);
        assert!(g.ignored("secret", true));
        assert!(g.ignored("a/b/x.log", false));
        assert!(g.ignored("out", true));
        assert!(!g.ignored("lib/out", true));
        assert!(!g.ignored("lib/foo.dart", false));
    }
}
