//! ORDER 920-pxg6 — the published spec-index entry as PUBLIC infrastructure.
//!
//! @trace spec:expert-serve-grounded-pipeline
//!
//! Hoisted from groundtruth.rs, where the 879-gidx resolution ladder and the
//! 394d loader (with its vectors/chunks arity refusal) lived as private
//! helpers only the grader could reach. The grounded pipeline and the
//! `expert-serve` front-end must read the SAME entry the grader grades
//! against — a second resolver would re-create exactly the producer/reader
//! split that kept the embedding step invisibly absent for weeks (801-a2by).
//! groundtruth.rs delegates here, so grade behavior is unchanged.

use crate::answer::Freshness;
use crate::gitref;
use crate::spec::Chunk;
use std::path::{Path, PathBuf};

/// A rung is taken only if its `vectors.jsonl` exists — what lets a stale
/// override HEAL instead of poison (879-gidx; see [`resolve_from`]).
pub fn rung_usable(dir: &str) -> bool {
    !dir.trim().is_empty() && Path::new(dir).join("vectors.jsonl").is_file()
}

/// Pure core: the ladder over already-fetched candidate values, so tests need
/// no env mutation. `roots` are entry-POINTER roots (root/current names the
/// entry); `dirs` are exact serving directories.
pub fn resolve_from(
    dirs: &[(&str, Option<String>)],
    roots: &[(&str, Option<String>)],
) -> Option<String> {
    for (name, val) in dirs {
        if let Some(d) = val {
            if rung_usable(d) {
                return Some(d.clone());
            }
            eprintln!(
                "note: {name}={d} names no usable index (no vectors.jsonl) — stale override skipped, trying the durable tier (879-gidx)"
            );
        }
    }
    for (_name, val) in roots {
        if let Some(root) = val {
            let fp = std::fs::read_to_string(Path::new(root).join("current"))
                .unwrap_or_default()
                .trim()
                .to_string();
            if !fp.is_empty() {
                let entry = format!("{root}/{fp}");
                if rung_usable(&entry) {
                    return Some(entry);
                }
            }
        }
    }
    None
}

/// ORDER 2889-t2mk. What to do when no rung names a usable index, for the
/// kind of host asking. macuahuitl's 2026-12-16 trial got
/// `unsupported: no usable index` on a dev host and had to find
/// `scripts/dev-host-experts.sh --enable` by hand: a dev host never builds
/// the index until it is declared one (685-yidq). In a forge the launcher
/// builds and publishes it, so the remedy there is a relaunch.
pub fn no_index_remedy() -> String {
    no_index_remedy_for(std::env::var("TILLANDSIAS_HOST_KIND").ok().as_deref())
}

/// [`no_index_remedy`] for an explicit host kind (`forge`, or anything else).
pub fn no_index_remedy_for(host_kind: Option<&str>) -> String {
    if host_kind == Some("forge") {
        "remedy: relaunch the forge (the launcher builds and publishes the spec index; on a cold host the first build takes minutes and answers not-ready: meanwhile), or run scripts/spec-index-ensure.sh inside it".to_string()
    } else {
        "remedy: on a development host run scripts/dev-host-experts.sh --enable && scripts/spec-index-ensure.sh (the first declares this host a dev environment so the index is built and refreshed; the second builds it now)".to_string()
    }
}

/// ORDER 879-gidx. Resolve the spec index the way the canonical shell ladder
/// does (801-a2by: explicit dir, forge dir, forge root, podman volume, XDG),
/// VALIDATING every rung. `None` means no rung names a usable index — the
/// caller owns the typed refusal for that (groundtruth marks it
/// ENGINE_UNAVAILABLE; the pipeline refuses `unsupported:`).
pub fn resolve_dir() -> Option<String> {
    let dirs = [
        (
            "TILLANDSIAS_SPEC_INDEX_DIR",
            std::env::var("TILLANDSIAS_SPEC_INDEX_DIR").ok(),
        ),
        (
            "FORGE_SPEC_INDEX_DIR",
            std::env::var("FORGE_SPEC_INDEX_DIR").ok(),
        ),
    ];
    let xdg_root = std::env::var("XDG_CACHE_HOME")
        .ok()
        .filter(|v| !v.is_empty())
        .or_else(|| std::env::var("HOME").ok().map(|h| format!("{h}/.cache")))
        .map(|c| format!("{c}/tillandsias/spec-index"));
    // Rung 3 of the shell ladder: the shared podman named volume. Bounded and
    // fail-soft — a hiccup degrades to XDG, never to an error (801-a2by).
    let podman_root = if std::env::var("TILLANDSIAS_SPEC_INDEX_NO_PODMAN")
        .ok()
        .as_deref()
        == Some("1")
    {
        None
    } else {
        tillandsias_podman::podman_cmd_sync()
            .args([
                "volume",
                "inspect",
                "-f",
                "{{.Mountpoint}}",
                "tillandsias-spec-index-tillandsias",
            ])
            .output_bounded(tillandsias_podman::OperationKind::Inspect.default_budget())
            .ok()
            .filter(|o| o.status.success())
            .map(|o| String::from_utf8_lossy(&o.stdout).trim().to_string())
            .filter(|s| !s.is_empty())
    };
    // Rung 4 of the shell ladder: repo-relative under the checkout's .cache/
    // (931-p26p; moved off target/ by 1003-v3dc). Ordered AFTER the podman volume and BEFORE the HOME-derived
    // cache, so every host that reaches an earlier rung is byte-identical to
    // before — Linux and macOS hit the podman volume and never see this.
    //
    // It exists because $HOME is not one value per HOST on the Windows lane.
    // The producer runs in Git Bash (HOME=/c/Users/<user>) and the forge-plan
    // MCP server answers from HOME=/root, so the xdg-cache rung resolves two
    // different roots on one machine and spec_answer refuses against an index
    // built seconds earlier. The checkout is the one thing both userlands
    // genuinely share — /c/Users/... and /mnt/c/Users/... are two spellings of
    // one directory — which is exactly how 890-t9pu fixed the timing log.
    //
    // Writability is TESTED, not assumed: a read-only checkout mount would
    // otherwise capture resolution and strand a reader on a rung nothing can
    // publish into.
    let repo_root = repo_relative_root();
    let roots = [
        (
            "FORGE_SPEC_INDEX_ROOT",
            std::env::var("FORGE_SPEC_INDEX_ROOT").ok(),
        ),
        ("podman-volume", podman_root),
        ("repo-relative", repo_root),
        ("xdg-cache", xdg_root),
    ];
    resolve_from(&dirs, &roots)
}

/// The checkout's `.cache/spec-index`, when there is a writable checkout to
/// anchor it to.
///
/// ORDER 1003-v3dc: this was `target/tillandsias-spec-index` until 2026-09-04.
/// Start-Of-Day maintenance runs `cargo clean`, which removes `target/`
/// WHOLESALE, so the index — 23,154 chunks and a cold embed measured in minutes
/// — was published into a directory a routine GC deletes. `metrics-log-path.sh`
/// had already refused `target/` for exactly this reason and moved the metrics
/// log to `.cache/`; this follows that precedent. The 931-p26p property that
/// made the checkout the right anchor is unchanged: both Windows userlands
/// genuinely share it.
///
/// THIS MUST TRACK THE SHELL BLOCK. The producer is
/// scripts/spec-index-ensure.sh and the consumer is this ladder; if they name
/// different directories the index is written where nothing reads it, which is
/// 890-t9pu's writer/reader defect. The shell side is pinned across its three
/// carriers by scripts/lua/check-spec-index-resolution-agreement.lua, and that guard
/// cannot see this file — so changing one without the other is a silent split.
///
/// Discovery mirrors the shell block in scripts/spec-index-ensure.sh and its
/// two overlay copies, which the agreement guard pins: an explicit
/// `TILLANDSIAS_SPEC_INDEX_CHECKOUT`, else the checkout holding
/// `TILLANDSIAS_PLAN_INDEX`, else the nearest ancestor of the working directory
/// containing `plan/index.yaml`.
fn repo_relative_root() -> Option<String> {
    let checkout = std::env::var("TILLANDSIAS_SPEC_INDEX_CHECKOUT")
        .ok()
        .filter(|v| !v.is_empty())
        .map(PathBuf::from)
        .or_else(|| {
            std::env::var("TILLANDSIAS_PLAN_INDEX")
                .ok()
                .filter(|v| !v.is_empty())
                .and_then(|p| {
                    PathBuf::from(p)
                        .parent()
                        .and_then(|d| d.parent())
                        .map(PathBuf::from)
                })
        })
        .or_else(|| {
            let mut dir = std::env::current_dir().ok()?;
            loop {
                if dir.join("plan/index.yaml").is_file() {
                    return Some(dir);
                }
                if !dir.pop() {
                    return None;
                }
            }
        })?;
    if !checkout.is_dir() {
        return None;
    }
    let cache = checkout.join(".cache");
    let writable = if cache.exists() {
        !is_read_only(&cache)
    } else {
        !is_read_only(&checkout)
    };
    if !writable {
        return None;
    }
    Some(cache.join("spec-index").to_string_lossy().into())
}

fn is_read_only(path: &std::path::Path) -> bool {
    std::fs::metadata(path)
        .map(|m| m.permissions().readonly())
        .unwrap_or(true)
}

/// ORDER 2557-qemb. The instruction Qwen3-Embedding queries carry; documents
/// carry no prefix. Measured on two hosts (cheatsheets/runtime/
/// lemonade-role-model-benchmark.md).
pub const QWEN3_EMBED_QUERY_PREFIX: &str = "Instruct: Given a question about this project, retrieve the relevant spec, code or documentation passage
Query: ";

/// ORDER 2844-7aax. The Lemonade embed default (lib-embed-endpoint.sh's
/// LOCAL_EXPERTS_LEMONADE_EMBED_MODEL_DEFAULT, order 2557-qemb).
pub const LEMONADE_EMBED_MODEL_DEFAULT: &str = "Qwen3-Embedding-0.6B-GGUF";
/// The ollama embed default; valid only against an ollama backend.
pub const OLLAMA_EMBED_MODEL_DEFAULT: &str = "nomic-embed-text";

/// The embedding backend an endpoint names: Lemonade serves `/api/v1`,
/// everything else is OpenAI-shaped ollama (`/v1`). Same rule as
/// lib-embed-endpoint.sh `_embed_backend_kind`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum EmbedBackend {
    Lemonade,
    Ollama,
}

impl EmbedBackend {
    pub fn of(endpoint: &str) -> Self {
        if endpoint.trim_end_matches('/').ends_with("/api/v1") {
            Self::Lemonade
        } else {
            Self::Ollama
        }
    }
}

/// An ollama model name (`nomic-embed-text`, or any `name:tag`) against a
/// Lemonade endpoint. Typed: [`std::fmt::Display`] is the refusal token
/// `refused:embed-model:ollama-name-on-lemonade:<model>`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct OllamaNameOnLemonade(pub String);

impl std::fmt::Display for OllamaNameOnLemonade {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(f, "refused:embed-model:ollama-name-on-lemonade:{}", self.0)
    }
}

fn is_ollama_name(model: &str) -> bool {
    model == OLLAMA_EMBED_MODEL_DEFAULT || model.contains(':')
}

/// ORDER 2844-7aax. The embed model for `endpoint`: `requested` (the index's
/// `.model`, else TILLANDSIAS_EMBED_MODEL) when given, else the backend's
/// default. An ollama name against Lemonade is refused by name, never sent:
/// Lemonade 404s it, and the model id keys the chunk store (2810-m76n), so a
/// Lemonade vector filed under the ollama name would share a store with real
/// nomic vectors. A changed id is a new store key and a full rebuild.
pub fn embed_model_for_endpoint(
    endpoint: &str,
    requested: Option<&str>,
) -> Result<String, OllamaNameOnLemonade> {
    let backend = EmbedBackend::of(endpoint);
    match requested.map(str::trim).filter(|m| !m.is_empty()) {
        Some(m) if backend == EmbedBackend::Lemonade && is_ollama_name(m) => {
            Err(OllamaNameOnLemonade(m.to_string()))
        }
        Some(m) => Ok(m.to_string()),
        None => Ok(match backend {
            EmbedBackend::Lemonade => LEMONADE_EMBED_MODEL_DEFAULT,
            EmbedBackend::Ollama => OLLAMA_EMBED_MODEL_DEFAULT,
        }
        .to_string()),
    }
}

/// The prefix a query against an index embedded by `model` must carry.
/// Qwen3-Embedding always takes its instruction (its documents are bare);
/// nomic-style entries embedded with a document prefix take `search_query: `;
/// anything else is embedded bare.
pub fn query_prefix_for(model: &str, doc_prefix: Option<&str>) -> &'static str {
    if model.to_ascii_lowercase().contains("qwen3-embedding") {
        QWEN3_EMBED_QUERY_PREFIX
    } else if doc_prefix.is_some_and(|p| !p.is_empty()) {
        "search_query: "
    } else {
        ""
    }
}

/// One published, content-addressed index entry, loaded whole.
///
/// The markers are the producer's (scripts/spec-index-ensure.sh): `.commit`
/// is the frame the corpus was read at (801-g9nn), `.model` the embedder that
/// wrote `vectors.jsonl`, `.prefix` the document prefix that embedding
/// applied (864-p2rk) — a non-empty prefix means queries against this entry
/// must carry the matching `search_query: ` prefix. Every marker is additive:
/// entries published before a marker existed load with the field `None`.
#[derive(Debug)]
pub struct SpecIndexEntry {
    pub dir: PathBuf,
    pub chunks: Vec<Chunk>,
    pub vectors: Vec<Vec<f32>>,
    /// Hex-validated (gitref::looks_like_sha); a malformed marker is dropped
    /// rather than stored, so the field can never carry a ref name or a
    /// truncated garbage value into a citation frame.
    pub commit: Option<String>,
    pub model: Option<String>,
    pub prefix: Option<String>,
    /// ORDER 2937-xdxy: `lib partial 412/1290, test pending` while the
    /// project queue is still embedding in the background; None once
    /// complete and for every entry without a queue.
    pub index_coverage: Option<String>,
    /// ORDER 1822-dmwz: the BM25 index over `chunks`, built on first use and
    /// then reused for the life of the entry (expert-serve caches entries).
    lexical: std::sync::OnceLock<crate::spec::Bm25>,
}

fn read_marker(dir: &Path, name: &str) -> Option<String> {
    std::fs::read_to_string(dir.join(name))
        .ok()
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
}

impl SpecIndexEntry {
    /// Resolve through the 879-gidx ladder, then load. `Err` carries a
    /// human-actionable message; distinguishing "no index on this host" from
    /// "the index is wrong" stays the CALLER's job (groundtruth prefixes the
    /// former with its ENGINE_UNAVAILABLE sentinel).
    pub fn load() -> Result<Self, String> {
        let dir = resolve_dir().ok_or_else(|| {
            "no rung of the resolution ladder (TILLANDSIAS_SPEC_INDEX_DIR, FORGE_SPEC_INDEX_DIR, FORGE_SPEC_INDEX_ROOT, the podman volume, the checkout's target/, XDG cache) names a directory containing vectors.jsonl — scripts/spec-index-ensure.sh builds and publishes one (801-a2by)".to_string()
        })?;
        Self::load_dir(Path::new(&dir))
    }

    /// Load one exact entry directory. The arity refusal is 394d's: a vector
    /// count that disagrees with the chunk count means a shifted pairing that
    /// answers plausibly and wrongly — refused, never served.
    pub fn load_dir(dir: &Path) -> Result<Self, String> {
        let vpath = dir.join("vectors.jsonl");
        let vtext = std::fs::read_to_string(&vpath)
            .map_err(|e| format!("read {}: {e}", vpath.display()))?;
        let mut vectors: Vec<Vec<f32>> = Vec::new();
        for (n, line) in vtext.lines().enumerate() {
            if line.trim().is_empty() {
                continue;
            }
            vectors.push(
                serde_json::from_str::<Vec<f32>>(line).map_err(|e| {
                    format!("{}:{}: not a float vector: {e}", vpath.display(), n + 1)
                })?,
            );
        }

        let cpath = dir.join("chunks.jsonl");
        let ctext = std::fs::read_to_string(&cpath)
            .map_err(|e| format!("read {}: {e}", cpath.display()))?;
        let mut chunks: Vec<Chunk> = Vec::new();
        for (n, line) in ctext.lines().enumerate() {
            if line.trim().is_empty() {
                continue;
            }
            chunks.push(
                serde_json::from_str(line).map_err(|e| {
                    format!("{}:{}: not a chunk record: {e}", cpath.display(), n + 1)
                })?,
            );
        }

        if vectors.len() != chunks.len() {
            return Err(format!(
                "index is stale: {} vectors for {} chunks. The vectors must be                  index-aligned with chunk_corpus(root); rebuild with                  scripts/spec-index-ensure.sh",
                vectors.len(),
                chunks.len()
            ));
        }

        // ORDER 2937-xdxy: the project segments published so far (each by one
        // rename, so each is whole); a misaligned one is skipped, never
        // half-served. Staging (`.tmp-*`) is not listed.
        let base_len = chunks.len();
        for seg in crate::project_embed::segment_dirs(dir) {
            if let Some((cs, vs, _)) = crate::project_embed::read_segment(&seg) {
                let parsed: Option<Vec<Vec<f32>>> =
                    vs.iter().map(|l| serde_json::from_str(l).ok()).collect();
                if let Some(parsed) = parsed {
                    vectors.extend(parsed);
                    chunks.extend(cs);
                }
            }
        }
        for (i, c) in chunks.iter_mut().enumerate().skip(base_len) {
            c.id = i;
        }
        let index_coverage = crate::project_embed::partial_coverage(dir);

        let commit = read_marker(dir, ".commit").filter(|c| gitref::looks_like_sha(c));
        let model = read_marker(dir, ".model");
        let prefix = read_marker(dir, ".prefix");

        Ok(Self {
            dir: dir.to_path_buf(),
            chunks,
            vectors,
            commit,
            model,
            prefix,
            index_coverage,
            lexical: std::sync::OnceLock::new(),
        })
    }

    /// The entry's BM25 index (order 1822-dmwz), index-aligned with
    /// `chunks` and therefore with `vectors`.
    pub fn lexical(&self) -> &crate::spec::Bm25 {
        self.lexical
            .get_or_init(|| crate::spec::Bm25::from_chunks(&self.chunks))
    }

    /// The FRAME this entry serves answers from (D2 / 801-g9nn): its own
    /// `.commit` (the literal `unknown` for a frameless entry — never a
    /// fabricated sha, never this process's HEAD) and its `chunks.jsonl`
    /// mtime. Deliberately NOT `Freshness::for_corpus(repo)`, which stamps
    /// the checkout this process stands in onto spans it never read there.
    pub fn freshness(&self) -> Freshness {
        let indexed_at = std::fs::metadata(self.dir.join("chunks.jsonl"))
            .and_then(|m| m.modified())
            .ok()
            .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
            .map(|d| crate::answer::epoch_to_iso8601(d.as_secs() as i64))
            .unwrap_or_else(|| "unknown".to_string());
        Freshness::new(
            self.commit.clone().unwrap_or_else(|| "unknown".to_string()),
            indexed_at,
        )
    }
}

// ── ORDER 2812-hm9s: typed not-ready while a build runs ─────────────────────
//
// scripts/spec-index-ensure.sh (2810-m76n) writes `<root>/.build.progress` as
// "<done> <todo> <chunks>" while it embeds, under `<root>/.build.lock` (a dir
// holding the builder's pid). A reader that sees a live build answers the
// typed `not-ready:spec-index:building:<done>/<todo>` instead of the
// ready-looking empty result doris measured (unsupported, 0 citations).
//
// A STALE progress file never blocks: with no lock dir, with a lock and progress
// both untouched for longer than the builder's own limit (2995-u4dq), or with a
// lock whose pid is dead and whose progress is older than the published
// `current`, the file is a leftover from a killed builder and is ignored.

/// The machine-readable not-ready token.
pub fn not_ready_token(done: u64, todo: u64) -> String {
    format!("not-ready:spec-index:building:{done}/{todo}")
}

fn pid_alive(pid: &str) -> Option<bool> {
    let pid = pid.trim();
    if pid.is_empty() || !pid.bytes().all(|b| b.is_ascii_digit()) {
        return Some(false);
    }
    // 2819-zayw: ask the kernel, not /proc. macOS has no /proc, so the /proc
    // probe answered None there, build_in_progress() read unknown as live, and
    // a dead builder's leftover progress blocked answers (darwin gate red on
    // dead_pid_progress_older_than_current_is_ignored). Same check as
    // coordinator_client::pid_alive: EPERM means it exists under another user.
    #[cfg(unix)]
    {
        let Ok(n) = pid.parse::<libc::pid_t>() else {
            return Some(false);
        };
        if n <= 0 {
            return Some(false);
        }
        // SAFETY: signal 0 performs only the existence/permission check.
        let rc = unsafe { libc::kill(n, 0) };
        if rc == 0 {
            return Some(true);
        }
        // Only ESRCH proves the pid is gone. EPERM means it exists under
        // another user (alive); any other errno says nothing: unknown.
        match std::io::Error::last_os_error().raw_os_error() {
            Some(e) if e == libc::ESRCH => Some(false),
            Some(e) if e == libc::EPERM => Some(true),
            _ => None,
        }
    }
    #[cfg(not(unix))]
    {
        None // the pid is Git bash's own number, which Windows does not know
    }
}

/// A live build's progress: counts plus the retry estimate.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct BuildProgress {
    pub done: u64,
    pub todo: u64,
    /// (todo - done) / rate, rate = done / (progress mtime - started-at).
    /// `None` when no rate is measured yet (no started-at field, done == 0,
    /// or no elapsed time): never invented.
    pub retry_after_s: Option<u64>,
}

/// Pure estimate from the progress fields; see [`BuildProgress`].
pub fn retry_after_s(
    done: u64,
    todo: u64,
    started: Option<u64>,
    written: Option<u64>,
) -> Option<u64> {
    let elapsed = written?.checked_sub(started?)?;
    if done == 0 || elapsed == 0 {
        return None;
    }
    let left = todo.saturating_sub(done);
    Some((left * elapsed).div_ceil(done))
}

/// 2995-u4dq: true when neither the lock nor the progress was touched within
/// TILLANDSIAS_SPEC_INDEX_STALE_S, the age at which the builder reclaims a
/// lock. A pid proves nothing here: every forge of a project has one hostname.
fn heartbeat_is_old(lock: &Path, progress: &Path) -> bool {
    let mtime = |p: &Path| std::fs::metadata(p).and_then(|m| m.modified()).ok();
    let limit = std::env::var("TILLANDSIAS_SPEC_INDEX_STALE_S")
        .ok()
        .and_then(|v| v.parse().ok())
        .unwrap_or(900);
    mtime(&lock.join("pid"))
        .or_else(|| mtime(lock))
        .max(mtime(progress))
        .and_then(|beat| beat.elapsed().ok())
        .is_some_and(|age| age.as_secs() > limit)
}

/// `Some((done, todo))` when `root` holds a LIVE build's progress.
pub fn build_in_progress(root: &Path) -> Option<BuildProgress> {
    let progress = root.join(".build.progress");
    let text = std::fs::read_to_string(&progress).ok()?;
    let mut it = text.split_whitespace();
    let done: u64 = it.next()?.parse().ok()?;
    let todo: u64 = it.next()?.parse().ok()?;
    let _chunks = it.next();
    let started: Option<u64> = it.next().and_then(|v| v.parse().ok());
    let written: Option<u64> = std::fs::metadata(&progress)
        .and_then(|m| m.modified())
        .ok()
        .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
        .map(|d| d.as_secs());
    let found = BuildProgress {
        done,
        todo,
        retry_after_s: retry_after_s(done, todo, started, written),
    };
    let lock = root.join(".build.lock");
    if !lock.is_dir() {
        return None; // no builder holds the lock: a leftover
    }
    if heartbeat_is_old(&lock, &progress) {
        return None; // its builder is gone; the next one reclaims the lock
    }
    let live = match std::fs::read_to_string(lock.join("pid")) {
        Err(_) => true, // lock just taken, pid not written yet
        // 2969-76pb: where the kernel cannot be asked at all, let the age rule
        // below decide; "live" kept a killed build's progress for ever.
        Ok(pid) => pid_alive(&pid).unwrap_or(cfg!(unix)),
    };
    if live {
        return Some(found);
    }
    // The pid is not alive HERE, which may be another pid namespace (a
    // builder in another container). Trust the progress only while it is
    // newer than the published index.
    let mtime = |p: &Path| std::fs::metadata(p).and_then(|m| m.modified()).ok();
    match (mtime(&progress), mtime(&root.join("current"))) {
        (Some(p), Some(c)) if p <= c => None,
        (Some(_), None) | (Some(_), Some(_)) => Some(found),
        _ => None,
    }
}

/// The not-ready answer for a reader: the parent of the resolved serving dir
/// when one resolved, else the first ladder root that holds a live build.
pub fn not_ready_for(resolved: Option<&str>) -> Option<BuildProgress> {
    let roots: Vec<PathBuf> = match resolved {
        Some(d) => Path::new(d)
            .parent()
            .map(PathBuf::from)
            .into_iter()
            .collect(),
        None => {
            let xdg = std::env::var("XDG_CACHE_HOME")
                .ok()
                .filter(|v| !v.is_empty())
                .or_else(|| std::env::var("HOME").ok().map(|h| format!("{h}/.cache")))
                .map(|c| format!("{c}/tillandsias/spec-index"));
            [
                std::env::var("FORGE_SPEC_INDEX_ROOT")
                    .ok()
                    .filter(|v| !v.is_empty()),
                repo_relative_root(),
                xdg,
            ]
            .into_iter()
            .flatten()
            .map(PathBuf::from)
            .collect()
        }
    };
    roots.iter().find_map(|r| build_in_progress(r))
}

/// The JSON answer every reader gives while not ready: tokens and numbers
/// only. `answer` IS the token; `retry_after_s` is present only when a rate
/// has been measured.
pub fn not_ready_json(p: &BuildProgress, query: &str) -> serde_json::Value {
    let token = not_ready_token(p.done, p.todo);
    let mut v = serde_json::json!({
        "confidence": "not-ready",
        "answer": token,
        "not_ready": token,
        "done": p.done,
        "todo": p.todo,
        "query": query,
        "citations": [],
        "results": [],
    });
    if let Some(s) = p.retry_after_s {
        v["retry_after_s"] = serde_json::json!(s);
    }
    v
}

#[cfg(test)]
mod not_ready_tests {
    use super::*;

    fn root(tag: &str) -> tempfile::TempDir {
        tempfile::Builder::new()
            .prefix(&format!("sidx-nr-{tag}-"))
            .tempdir()
            .unwrap()
    }

    #[test]
    fn live_lock_with_progress_is_not_ready() {
        let t = root("live");
        let r = t.path();
        std::fs::write(r.join(".build.progress"), "3 10 40\n").unwrap();
        std::fs::create_dir(r.join(".build.lock")).unwrap();
        std::fs::write(r.join(".build.lock/pid"), std::process::id().to_string()).unwrap();
        assert_eq!(
            build_in_progress(r).map(|p| (p.done, p.todo, p.retry_after_s)),
            Some((3, 10, None))
        );
        let d = r.join("fp1");
        let p = not_ready_for(Some(d.to_str().unwrap())).unwrap();
        assert_eq!(
            not_ready_token(p.done, p.todo),
            "not-ready:spec-index:building:3/10"
        );
    }

    #[test]
    fn finished_index_with_no_progress_is_ready() {
        let t = root("done");
        let r = t.path();
        std::fs::write(r.join("current"), "fp1\n").unwrap();
        assert_eq!(build_in_progress(r), None);
    }

    #[test]
    fn progress_with_no_lock_is_ignored() {
        let t = root("nolock");
        let r = t.path();
        std::fs::write(r.join(".build.progress"), "3 10 40\n").unwrap();
        assert_eq!(build_in_progress(r), None);
    }

    #[test]
    #[cfg(unix)]
    fn pid_alive_asks_the_kernel_not_proc() {
        // 2819-zayw: our own pid is alive and a pid past pid_max is not, on
        // every unix, with or without /proc.
        assert_eq!(pid_alive(&std::process::id().to_string()), Some(true));
        assert_eq!(pid_alive("999999999"), Some(false));
        assert_eq!(pid_alive("0"), Some(false));
        assert_eq!(pid_alive("x"), Some(false));
    }

    #[test]
    fn dead_pid_progress_older_than_current_is_ignored() {
        let t = root("stale");
        let r = t.path();
        std::fs::write(r.join(".build.progress"), "3 10 40\n").unwrap();
        std::fs::create_dir(r.join(".build.lock")).unwrap();
        std::fs::write(r.join(".build.lock/pid"), "999999999").unwrap();
        std::thread::sleep(std::time::Duration::from_millis(20));
        std::fs::write(r.join("current"), "fp1\n").unwrap();
        assert_eq!(build_in_progress(r), None);
    }

    #[test]
    fn progress_newer_than_current_is_reported_whoever_holds_the_lock() {
        let t = root("newer");
        let r = t.path();
        std::fs::write(r.join("current"), "fp1\n").unwrap();
        std::fs::create_dir(r.join(".build.lock")).unwrap();
        std::fs::write(r.join(".build.lock/pid"), "999999999").unwrap();
        std::thread::sleep(std::time::Duration::from_millis(20));
        std::fs::write(r.join(".build.progress"), "3 10 40\n").unwrap();
        assert_eq!(build_in_progress(r).map(|p| p.done), Some(3));
    }

    /// 2995-u4dq: no published index, and a lock nobody has touched for longer
    /// than the limit. Whether its pid is dead or looks alive, no build runs.
    #[test]
    fn a_lock_with_an_old_heartbeat_is_not_a_build_even_with_no_index() {
        let hours_ago = std::time::SystemTime::now() - std::time::Duration::from_secs(7200);
        let backdate = |p: &Path| {
            let f = std::fs::OpenOptions::new().write(true).open(p).unwrap();
            f.set_modified(hours_ago).unwrap();
        };
        for pid in ["999999999".to_string(), std::process::id().to_string()] {
            let t = root("oldbeat");
            let r = t.path();
            std::fs::write(r.join(".build.progress"), "3 10 40\n").unwrap();
            std::fs::create_dir(r.join(".build.lock")).unwrap();
            std::fs::write(r.join(".build.lock/pid"), &pid).unwrap();
            assert_eq!(build_in_progress(r).map(|p| p.done), Some(3), "{pid}");
            backdate(&r.join(".build.progress"));
            // A builder waiting between batches still touches its lock.
            assert_eq!(build_in_progress(r).map(|p| p.done), Some(3), "{pid}");
            backdate(&r.join(".build.lock/pid"));
            assert_eq!(build_in_progress(r), None, "{pid}");
        }
    }

    #[test]
    fn not_ready_json_is_non_empty_and_typed() {
        let p = BuildProgress {
            done: 1,
            todo: 2,
            retry_after_s: None,
        };
        let v = not_ready_json(&p, "q");
        assert_eq!(v["confidence"], "not-ready");
        assert_eq!(v["answer"], "not-ready:spec-index:building:1/2");
        assert!(v.get("retry_after_s").is_none(), "{v}");
        assert!(v.get("why").is_none() && v.get("remedy").is_none(), "{v}");
        let v = not_ready_json(
            &BuildProgress {
                retry_after_s: Some(150),
                ..p
            },
            "q",
        );
        assert_eq!(v["retry_after_s"], 150);
    }

    #[test]
    fn retry_after_is_measured_never_invented() {
        // 5 of 20 done in 50 s: 0.1/s, 15 left -> 150 s.
        assert_eq!(retry_after_s(5, 20, Some(1000), Some(1050)), Some(150));
        assert_eq!(retry_after_s(5, 20, None, Some(1050)), None);
        assert_eq!(retry_after_s(0, 20, Some(1000), Some(1050)), None);
        assert_eq!(retry_after_s(5, 20, Some(1050), Some(1050)), None);
    }
}

#[cfg(test)]
mod tests {
    #[test]
    fn embed_model_follows_the_backend_2844_7aax() {
        use super::*;
        // A Lemonade-backed lane resolves a Lemonade id.
        assert_eq!(
            embed_model_for_endpoint("http://inference:13305/api/v1", None).unwrap(),
            "Qwen3-Embedding-0.6B-GGUF"
        );
        assert_eq!(
            embed_model_for_endpoint(
                "http://localhost:13305/api/v1/",
                Some("nomic-embed-text-v1-GGUF")
            )
            .unwrap(),
            "nomic-embed-text-v1-GGUF"
        );
        // An ollama-backed lane keeps nomic-embed-text.
        assert_eq!(
            embed_model_for_endpoint("http://inference:11434/v1", None).unwrap(),
            "nomic-embed-text"
        );
        assert_eq!(
            embed_model_for_endpoint("http://localhost:11434/v1", Some("nomic-embed-text"))
                .unwrap(),
            "nomic-embed-text"
        );
        // A planted ollama name against a (fake) Lemonade is refused by name.
        let e = embed_model_for_endpoint("http://localhost:13305/api/v1", Some("nomic-embed-text"))
            .unwrap_err();
        assert_eq!(e, OllamaNameOnLemonade("nomic-embed-text".into()));
        assert_eq!(
            e.to_string(),
            "refused:embed-model:ollama-name-on-lemonade:nomic-embed-text"
        );
        assert!(
            embed_model_for_endpoint(
                "http://localhost:13305/api/v1",
                Some("nomic-embed-text:latest")
            )
            .is_err()
        );
    }

    /// ORDER 2889-t2mk: the no-index remedy names the step for the host kind.
    #[test]
    fn the_no_index_remedy_is_host_aware() {
        let dev = no_index_remedy_for(None);
        assert!(
            dev.contains("scripts/dev-host-experts.sh --enable && scripts/spec-index-ensure.sh"),
            "{dev}"
        );
        let forge = no_index_remedy_for(Some("forge"));
        assert!(forge.starts_with("remedy: relaunch the forge"), "{forge}");
        assert_ne!(dev, forge);
    }

    #[test]
    fn query_prefix_follows_the_index_model() {
        // 2557-qemb: Qwen3-Embedding gets its instruction, nomic keeps search_query:.
        assert_eq!(
            super::query_prefix_for("Qwen3-Embedding-0.6B-GGUF", None),
            super::QWEN3_EMBED_QUERY_PREFIX
        );
        assert_eq!(
            super::query_prefix_for("qwen3-embedding:4b", Some("search_document:")),
            super::QWEN3_EMBED_QUERY_PREFIX
        );
        assert!(super::QWEN3_EMBED_QUERY_PREFIX.ends_with(
            "
Query: "
        ));
        assert_eq!(
            super::query_prefix_for("nomic-embed-text-v1-GGUF", Some("search_document:")),
            "search_query: "
        );
        assert_eq!(super::query_prefix_for("nomic-embed-text", None), "");
    }

    use super::*;

    /// Rung 4 (931-p26p) must anchor to the checkout, NOT to $HOME.
    ///
    /// The shell agreement guard pins the three shell carriers against each
    /// other; nothing pins this Rust copy against them, so it gets its own
    /// assertion. `repo_relative_root` is called directly rather than through
    /// `resolve_dir`, because the latter reads process-wide environment and
    /// shells out to podman — untestable in parallel and dependent on the host
    /// running the suite, which is the property this rung exists to eliminate.
    #[test]
    fn the_repo_relative_rung_anchors_to_the_checkout_not_to_home() {
        let co = fixture_entry("repo-rung");
        std::fs::create_dir_all(co.join("plan")).expect("plan dir");
        std::fs::write(
            co.join("plan/index.yaml"),
            b"packets: []
",
        )
        .expect("index");

        let got = {
            // Scoped so the variable never leaks into a sibling test.
            let _guard = ();
            let prev = std::env::var("TILLANDSIAS_SPEC_INDEX_CHECKOUT").ok();
            // SAFETY: single-threaded within this test's use of the variable;
            // the value is restored before returning.
            unsafe { std::env::set_var("TILLANDSIAS_SPEC_INDEX_CHECKOUT", &co) };
            let r = repo_relative_root();
            match prev {
                Some(v) => unsafe { std::env::set_var("TILLANDSIAS_SPEC_INDEX_CHECKOUT", v) },
                None => unsafe { std::env::remove_var("TILLANDSIAS_SPEC_INDEX_CHECKOUT") },
            }
            r
        };

        let want = co.join(".cache").join("spec-index");
        assert_eq!(
            got.as_deref(),
            Some(want.to_string_lossy().as_ref()),
            "the repo-relative rung must resolve under the checkout's .cache/,              so two userlands with different $HOME on one host converge              (931-p26p); got {got:?}"
        );

        // The point of the rung, stated as an assertion rather than a comment:
        // the answer must be anchored to the CHECKOUT, not to a home directory.
        //
        // ORDER 1003-v3dc: this used to assert `!resolved.contains(".cache")`,
        // as a proxy for "did not fall through to the HOME-derived rung". That
        // proxy stopped being valid the moment rung 4 itself moved to
        // `<checkout>/.cache/spec-index` — the substring now appears in the
        // CORRECT answer, and the test failed on a passing implementation.
        //
        // Assert the property directly instead of a spelling that happened to
        // correlate with it: the resolved path must live under the checkout,
        // and must not live under $HOME. A proxy assertion is exactly what
        // 931-p26p's arm 6 exists to avoid — a check that passes for a reason
        // other than the one it names.
        let resolved = got.expect("rung resolved");
        assert!(
            resolved.starts_with(co.to_string_lossy().as_ref()),
            "the rung must anchor to the checkout {co:?}; got {resolved}"
        );
        // ORDER 1505-78sn: compare against the HOME-derived RUNG (`$HOME/.cache`,
        // see the xdg fallback above), component-wise, not against $HOME
        // itself. On Windows the scratch checkout lives under %TEMP%, which IS
        // under HOME, so a bare `starts_with(home)` fired on a correct answer
        // (measured on yolanda 2026-09-29: 394 passed, 1 failed).
        //
        // ORDER 1780-jxc3: and against the rung's own directory,
        // `$HOME/.cache/tillandsias/spec-index`, not all of `$HOME/.cache`. In
        // a forge TMPDIR is `$HOME/.cache/tillandsias-project/tmp`, so the
        // scratch checkout itself sits under `$HOME/.cache` and a correct,
        // checkout-anchored answer fired the old check (measured 2026-10-18).
        if let Ok(home) = std::env::var("HOME")
            && !home.is_empty()
        {
            let home_rung = std::path::Path::new(&home)
                .join(".cache")
                .join("tillandsias")
                .join("spec-index");
            assert!(
                !std::path::Path::new(&resolved).starts_with(&home_rung),
                "the rung leaked into the HOME-derived cache path {home_rung:?}: {resolved}"
            );
        }

        let _ = std::fs::remove_dir_all(&co);
    }

    fn fixture_entry(tag: &str) -> PathBuf {
        let dir = crate::test_scratch::path(format!("tilland-sie-{tag}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).expect("fixture dir");
        dir
    }

    fn write_chunk_line(id: usize, key: &str, kind: &str) -> String {
        serde_json::json!({
            "id": id, "path": "README.md", "line_start": 1, "line_end": 2,
            "kind": kind, "key": key, "content_hash": "0", "text": format!("{key} body"),
        })
        .to_string()
    }

    #[test]
    fn entry_loads_markers_and_validates_the_commit() {
        let dir = fixture_entry("markers");
        std::fs::write(
            dir.join("chunks.jsonl"),
            format!("{}\n", write_chunk_line(0, "k", "spec")),
        )
        .unwrap();
        std::fs::write(dir.join("vectors.jsonl"), "[0.1,0.2]\n").unwrap();
        std::fs::write(
            dir.join(".commit"),
            "abcdef1234567890abcdef1234567890abcdef12\n",
        )
        .unwrap();
        std::fs::write(dir.join(".model"), "nomic-embed-text\n").unwrap();
        std::fs::write(dir.join(".prefix"), "search_document: \n").unwrap();
        let entry = SpecIndexEntry::load_dir(&dir).expect("loads");
        assert_eq!(entry.chunks.len(), 1);
        assert_eq!(entry.vectors.len(), 1);
        assert_eq!(
            entry.commit.as_deref(),
            Some("abcdef1234567890abcdef1234567890abcdef12")
        );
        assert_eq!(entry.model.as_deref(), Some("nomic-embed-text"));
        assert_eq!(entry.prefix.as_deref(), Some("search_document:"));
        assert_eq!(
            entry.freshness().source_commit(),
            "abcdef1234567890abcdef1234567890abcdef12"
        );
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn a_malformed_commit_marker_is_dropped_not_served() {
        let dir = fixture_entry("badcommit");
        std::fs::write(
            dir.join("chunks.jsonl"),
            format!("{}\n", write_chunk_line(0, "k", "spec")),
        )
        .unwrap();
        std::fs::write(dir.join("vectors.jsonl"), "[0.1]\n").unwrap();
        std::fs::write(dir.join(".commit"), "not-a-sha\n").unwrap();
        let entry = SpecIndexEntry::load_dir(&dir).expect("loads");
        assert_eq!(entry.commit, None);
        // Frameless entries report the honest hole, never a fabricated frame.
        assert_eq!(entry.freshness().source_commit(), "unknown");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn the_arity_refusal_still_fires() {
        let dir = fixture_entry("arity");
        std::fs::write(
            dir.join("chunks.jsonl"),
            format!(
                "{}\n{}\n",
                write_chunk_line(0, "a", "spec"),
                write_chunk_line(1, "b", "spec")
            ),
        )
        .unwrap();
        std::fs::write(dir.join("vectors.jsonl"), "[0.1]\n").unwrap();
        let err = SpecIndexEntry::load_dir(&dir).expect_err("must refuse");
        assert!(err.contains("index is stale"), "got: {err}");
        let _ = std::fs::remove_dir_all(&dir);
    }
}
