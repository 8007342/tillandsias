//! ORDER 2937-xdxy — project embedding never blocks the forge or the experts.
//!
//! `spec-index --project` (2934-qdpy) roughly triples the chunk count, and a
//! full CPU embed of a big repository takes hours. So the corpus is split:
//!
//! * `<entry>/chunks.jsonl` + `vectors.jsonl` — the existing tiers (specs,
//!   cheatsheets, top-level docs, the forge tier). Embedded and published
//!   first, exactly as before, so they answer at forge start.
//! * `<entry>/project.jsonl` — the project queue, in value order
//!   ([`crate::project_corpus::order_by_value`]): prose (specs, plan,
//!   AGENTS.md, docs), then source newest-first, then tests, then the rest.
//!
//! [`run`] embeds the queue in the BACKGROUND into segments. A segment is
//! written as `segments/.tmp-*` and becomes visible by ONE rename to
//! `segments/<seq>` (chunks.jsonl, vectors.jsonl, positions.txt), so a reader
//! never sees a half-written one and a kill leaves a readable index.
//! [`crate::spec_index::SpecIndexEntry::load_dir`] appends every published
//! segment. A restart resumes from `positions.txt` without re-embedding.
//! Vectors are reused by chunk text from the entry's own segments and from
//! the previous entry (same model + prefix), so unchanged files cost zero.
//!
//! PROGRESS: `<entry>/project.progress.json` (written by rename) carries
//! done/total per top-level directory. While done < total, experts_retrieve
//! adds the optional `index_coverage` line
//! (`lib partial 412/1290, test pending`); once complete it is absent and the
//! envelope is byte-identical to the pre-2937 one.
//!
//! YIELD: between batches the embedder waits for Lemonade's `/health` to show
//! no chat model in use (no turn in flight) and the embedder RESIDENT: for a
//! few consecutive polls at the start and after any turn, then one poll per
//! batch while the host stays quiet. (Until 2026-12-24 it was the full window
//! before every batch: 6 s of waiting per 4 texts on an idle host, so yolanda
//! indexed 0.6 texts/s on a GPU that embeds 5.6.) It never loads or unloads a model: if the embedder
//! is not resident, or /health is unreadable, it waits.

use crate::pipeline::PostError;
use crate::spec::Chunk;
use std::collections::{BTreeMap, HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::time::Duration;

pub const SEGMENTS: &str = "segments";
pub const PROGRESS: &str = "project.progress.json";
pub use crate::project_corpus::PROJECT_QUEUE as QUEUE;

/// Per-directory done/total of the project queue.
#[derive(Debug, Clone, Default, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub struct Progress {
    pub done: usize,
    pub total: usize,
    /// (top-level dir, done, total), in queue order of first appearance.
    pub dirs: Vec<(String, usize, usize)>,
}

impl Progress {
    pub fn complete(&self) -> bool {
        self.done >= self.total
    }

    /// `lib partial 412/1290, test pending` — the directories not yet
    /// complete. None when complete.
    pub fn coverage_line(&self) -> Option<String> {
        if self.complete() {
            return None;
        }
        let parts: Vec<String> = self
            .dirs
            .iter()
            .filter(|(_, d, t)| d < t)
            .map(|(dir, d, t)| {
                if *d == 0 {
                    format!("{dir} pending")
                } else {
                    format!("{dir} partial {d}/{t}")
                }
            })
            .collect();
        Some(parts.join(", "))
    }
}

fn top_dir(rel: &str) -> &str {
    match rel.split_once('/') {
        Some((d, _)) => d,
        None => "(root)",
    }
}

fn progress_of(queue: &[Chunk], done: &HashSet<usize>) -> Progress {
    let mut order: Vec<String> = Vec::new();
    let mut by: HashMap<String, (usize, usize)> = HashMap::new();
    for (i, c) in queue.iter().enumerate() {
        let d = top_dir(&c.path).to_string();
        let e = by.entry(d.clone()).or_insert_with(|| {
            order.push(d);
            (0, 0)
        });
        e.1 += 1;
        if done.contains(&i) {
            e.0 += 1;
        }
    }
    Progress {
        done: done.len().min(queue.len()),
        total: queue.len(),
        dirs: order
            .into_iter()
            .map(|d| {
                let (a, b) = by[&d];
                (d, a, b)
            })
            .collect(),
    }
}

/// The progress of a queue nothing has embedded yet (written by the chunker,
/// so a freshly published entry already reports its project dirs pending).
pub fn initial_progress(queue: &[Chunk]) -> Progress {
    progress_of(queue, &HashSet::new())
}

fn write_atomic(path: &Path, body: &str) -> std::io::Result<()> {
    let tmp = path.with_extension(format!("tmp.{}", std::process::id()));
    std::fs::write(&tmp, body)?;
    std::fs::rename(&tmp, path)
}

pub fn write_progress(entry: &Path, p: &Progress) -> std::io::Result<()> {
    let body = serde_json::to_string(p).map_err(std::io::Error::other)?;
    write_atomic(&entry.join(PROGRESS), &(body + "\n"))
}

pub fn read_progress(entry: &Path) -> Option<Progress> {
    let t = std::fs::read_to_string(entry.join(PROGRESS)).ok()?;
    serde_json::from_str(t.trim()).ok()
}

/// The `index_coverage` line for an entry, present only while its project
/// queue is partially embedded. An entry without a queue (every pre-2937
/// entry) or with a complete one has none.
pub fn partial_coverage(entry: &Path) -> Option<String> {
    read_progress(entry)?.coverage_line()
}

/// The published segment directories of an entry, in sequence order.
/// Staging (`.tmp-*`) is never listed.
pub fn segment_dirs(entry: &Path) -> Vec<PathBuf> {
    let mut v: Vec<PathBuf> = std::fs::read_dir(entry.join(SEGMENTS))
        .map(|rd| {
            rd.filter_map(|e| e.ok())
                .filter(|e| {
                    let n = e.file_name();
                    let n = n.to_string_lossy();
                    !n.starts_with('.') && n.chars().all(|c| c.is_ascii_digit())
                })
                .map(|e| e.path())
                .collect()
        })
        .unwrap_or_default();
    v.sort();
    v
}

fn lines(path: &Path) -> Vec<String> {
    std::fs::read_to_string(path)
        .map(|t| {
            t.lines()
                .filter(|l| !l.trim().is_empty())
                .map(str::to_string)
                .collect()
        })
        .unwrap_or_default()
}

/// One published segment: its chunks and raw vector lines, index-aligned.
/// None when unreadable or misaligned (never half-served).
pub fn read_segment(dir: &Path) -> Option<(Vec<Chunk>, Vec<String>, Vec<usize>)> {
    let chunks: Vec<Chunk> = lines(&dir.join("chunks.jsonl"))
        .iter()
        .map(|l| serde_json::from_str(l).ok())
        .collect::<Option<_>>()?;
    let vectors = lines(&dir.join("vectors.jsonl"));
    let positions: Vec<usize> = lines(&dir.join("positions.txt"))
        .iter()
        .map(|l| l.trim().parse().ok())
        .collect::<Option<_>>()?;
    (chunks.len() == vectors.len() && chunks.len() == positions.len())
        .then_some((chunks, vectors, positions))
}

// ── the seams (hermetic tests stub these) ──────────────────────────────────

/// Embeds a batch; returns one JSON array line per text, in order.
pub trait Embedder {
    fn embed(&mut self, texts: &[String]) -> Result<Vec<String>, String>;
}

/// What the device is doing, between batches.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum Busy {
    /// No chat turn in flight and the embedder is resident.
    Idle,
    /// A chat turn is running (a chat model in use, or a load in flight).
    Turn(String),
    /// Not safe to embed without loading a model: embedder not resident, or
    /// the health signal is unreadable.
    Wait(String),
}

pub trait BusySignal {
    fn poll(&mut self) -> Busy;
}

#[derive(Debug, Clone)]
pub struct Opts {
    /// Texts per embed request (small: a turn waits at most one batch).
    pub batch: usize,
    /// Embedded chunks per published segment.
    pub segment: usize,
    /// Consecutive idle polls before the first batch, and before the next one
    /// after a turn was seen. While the host stays idle one poll is enough.
    pub idle_polls: u32,
    /// Interval between polls.
    pub poll: Duration,
    /// Document prefix and the per-text character cap (as the shell embed).
    pub prefix: String,
    pub max_chars: usize,
}

impl Default for Opts {
    fn default() -> Self {
        Self {
            batch: 4,
            segment: 64,
            idle_polls: 3,
            poll: Duration::from_secs(2),
            prefix: String::new(),
            max_chars: 6000,
        }
    }
}

#[derive(Debug, Default, Clone, PartialEq, Eq)]
pub struct Report {
    pub total: usize,
    pub already_done: usize,
    pub reused: usize,
    pub embedded: usize,
    /// Polls spent waiting (a turn in flight or the embedder not resident).
    pub paused_polls: usize,
    pub segments_published: usize,
    /// `current` moved to another entry, so the run stopped early.
    pub superseded: bool,
}

fn same_marker(a: &Path, b: &Path, name: &str) -> bool {
    let r = |d: &Path| {
        std::fs::read_to_string(d.join(name))
            .ok()
            .map(|s| s.trim().to_string())
    };
    r(a) == r(b)
}

/// Text → vector line from an entry's base and segments.
fn vectors_by_text(entry: &Path, into: &mut HashMap<String, String>) {
    let base_c = lines(&entry.join("chunks.jsonl"));
    let base_v = lines(&entry.join("vectors.jsonl"));
    if base_c.len() == base_v.len() {
        for (c, v) in base_c.iter().zip(base_v) {
            if let Ok(c) = serde_json::from_str::<Chunk>(c) {
                into.entry(c.text).or_insert(v);
            }
        }
    }
    for d in segment_dirs(entry) {
        if let Some((cs, vs, _)) = read_segment(&d) {
            for (c, v) in cs.into_iter().zip(vs) {
                into.entry(c.text).or_insert(v);
            }
        }
    }
}

struct Publisher<'a> {
    entry: &'a Path,
    next_seq: usize,
    published: usize,
}

impl Publisher<'_> {
    fn publish(&mut self, queue: &[Chunk], items: &[(usize, String)]) -> std::io::Result<()> {
        if items.is_empty() {
            return Ok(());
        }
        let segs = self.entry.join(SEGMENTS);
        std::fs::create_dir_all(&segs)?;
        let tmp = segs.join(format!(".tmp-{:06}-{}", self.next_seq, std::process::id()));
        let _ = std::fs::remove_dir_all(&tmp);
        std::fs::create_dir(&tmp)?;
        let (mut c, mut v, mut p) = (String::new(), String::new(), String::new());
        for (pos, vec) in items {
            c.push_str(&serde_json::to_string(&queue[*pos]).map_err(std::io::Error::other)?);
            c.push('\n');
            v.push_str(vec);
            v.push('\n');
            p.push_str(&format!("{pos}\n"));
        }
        std::fs::write(tmp.join("chunks.jsonl"), c)?;
        std::fs::write(tmp.join("vectors.jsonl"), v)?;
        std::fs::write(tmp.join("positions.txt"), p)?;
        // The ONE visibility step: a reader sees all of it or none of it.
        std::fs::rename(&tmp, segs.join(format!("{:06}", self.next_seq)))?;
        self.next_seq += 1;
        self.published += 1;
        Ok(())
    }
}

/// The lock forge-expert-corpus.sh holds in the entry while this runs.
const LOCK: &str = ".embed.lock";

/// 2995-u4dq: refresh that lock, which is reclaimed once its heartbeat is old.
/// No lock (a run by hand) is fine.
fn heartbeat(entry: &Path) {
    if let Ok(f) = std::fs::OpenOptions::new()
        .write(true)
        .open(entry.join(LOCK).join("pid"))
    {
        let _ = f.set_modified(std::time::SystemTime::now());
    }
}

/// 3121-wbzz: `<root>/current` names another entry. The queue of a replaced
/// entry is embedded for nobody, and its lock keeps a full index copy on disk;
/// the new entry reuses every vector published here. No `current` beside the
/// entry (a run by hand) is not superseded.
fn superseded(entry: &Path) -> bool {
    let Some(root) = entry.parent() else {
        return false;
    };
    match std::fs::read_to_string(root.join("current")) {
        Ok(c) if !c.trim().is_empty() => entry.file_name().is_some_and(|n| n != c.trim()),
        _ => false,
    }
}

fn embed_text(opts: &Opts, t: &str) -> String {
    let t: String = t.chars().take(opts.max_chars).collect();
    format!("{}{}", opts.prefix, if t.is_empty() { " " } else { &t })
}

/// Embed `<entry>/project.jsonl` into published segments. Returns Err only
/// when the embedder fails; everything published so far stays served, and a
/// rerun resumes.
pub fn run(
    entry: &Path,
    prev: Option<&Path>,
    embedder: &mut dyn Embedder,
    busy: &mut dyn BusySignal,
    sleep: &mut dyn FnMut(Duration),
    opts: &Opts,
) -> Result<Report, String> {
    let queue: Vec<Chunk> = lines(&entry.join(QUEUE))
        .iter()
        .filter_map(|l| serde_json::from_str(l).ok())
        .collect();
    let mut rep = Report {
        total: queue.len(),
        ..Report::default()
    };
    let segs = entry.join(SEGMENTS);
    // Staging a killed run left behind is never served; drop it.
    if let Ok(rd) = std::fs::read_dir(&segs) {
        for e in rd.flatten() {
            if e.file_name().to_string_lossy().starts_with(".tmp-") {
                let _ = std::fs::remove_dir_all(e.path());
            }
        }
    }
    let mut done: HashSet<usize> = HashSet::new();
    let mut next_seq = 0usize;
    for d in segment_dirs(entry) {
        if let Some(seq) = d
            .file_name()
            .and_then(|n| n.to_str())
            .and_then(|n| n.parse::<usize>().ok())
        {
            next_seq = next_seq.max(seq + 1);
        }
        if let Some((_, _, pos)) = read_segment(&d) {
            done.extend(pos);
        }
    }
    rep.already_done = done.len();
    let mut reuse: HashMap<String, String> = HashMap::new();
    if let Some(p) = prev
        && p != entry
        && same_marker(entry, p, ".model")
        && same_marker(entry, p, ".prefix")
    {
        vectors_by_text(p, &mut reuse);
    }
    let io = |e: std::io::Error| format!("publish: {e}");
    let mut publisher = Publisher {
        entry,
        next_seq,
        published: 0,
    };
    write_progress(entry, &progress_of(&queue, &done)).map_err(io)?;

    // Pass 1: everything reusable is free — no busy wait, no embed.
    let free: Vec<(usize, String)> = (0..queue.len())
        .filter(|i| !done.contains(i))
        .filter_map(|i| reuse.get(&queue[i].text).map(|v| (i, v.clone())))
        .collect();
    for part in free.chunks(opts.segment.max(1) * 16) {
        publisher.publish(&queue, part).map_err(io)?;
        done.extend(part.iter().map(|(i, _)| *i));
        rep.reused += part.len();
        write_progress(entry, &progress_of(&queue, &done)).map_err(io)?;
    }

    // Pass 2: the rest, in queue (value) order, yielding to turns.
    let todo: Vec<usize> = (0..queue.len()).filter(|i| !done.contains(i)).collect();
    let mut pending: Vec<(usize, String)> = Vec::new();
    let mut seen_here: HashMap<String, String> = HashMap::new();
    let full = opts.idle_polls.max(1);
    let mut want = full;
    'queue: for batch in todo.chunks(opts.batch.max(1)) {
        if superseded(entry) {
            rep.superseded = true;
            break;
        }
        // Identical texts within this run embed once.
        let need: Vec<usize> = batch
            .iter()
            .copied()
            .filter(|i| !seen_here.contains_key(&queue[*i].text))
            .collect();
        if !need.is_empty() {
            let mut idle = 0u32;
            while idle < want {
                match busy.poll() {
                    Busy::Idle => idle += 1,
                    _ => {
                        idle = 0;
                        want = full;
                        rep.paused_polls += 1;
                    }
                }
                heartbeat(entry);
                if superseded(entry) {
                    rep.superseded = true;
                    break 'queue;
                }
                if idle < want {
                    sleep(opts.poll);
                }
            }
            want = 1;
            let texts: Vec<String> = need
                .iter()
                .map(|i| embed_text(opts, &queue[*i].text))
                .collect();
            let vecs = embedder.embed(&texts)?;
            if vecs.len() != texts.len() {
                return Err(format!(
                    "embedder returned {} vectors for {}",
                    vecs.len(),
                    texts.len()
                ));
            }
            rep.embedded += vecs.len();
            for (i, v) in need.iter().zip(vecs) {
                seen_here.insert(queue[*i].text.clone(), v);
            }
        }
        for i in batch {
            pending.push((*i, seen_here[&queue[*i].text].clone()));
        }
        if pending.len() >= opts.segment.max(1) {
            publisher.publish(&queue, &pending).map_err(io)?;
            done.extend(pending.iter().map(|(i, _)| *i));
            pending.clear();
            write_progress(entry, &progress_of(&queue, &done)).map_err(io)?;
        }
    }
    publisher.publish(&queue, &pending).map_err(io)?;
    done.extend(pending.iter().map(|(i, _)| *i));
    write_progress(entry, &progress_of(&queue, &done)).map_err(io)?;
    rep.segments_published = publisher.published;
    Ok(rep)
}

// ── the live seams ─────────────────────────────────────────────────────────

/// `{base}/embeddings` over the crate's one HTTP client.
pub struct HttpEmbedder {
    pub base: String,
    pub model: String,
    pub timeout: Duration,
}

/// How long one batch waits in all for a busy lane (2757-yndk). Below the 900 s
/// after which the embed lock counts as abandoned.
const BUSY_MAX: Duration = Duration::from_secs(600);
const BUSY_CAP: Duration = Duration::from_secs(60);

/// The host is busy and ran nothing: the relay's lane cap, the router's typed
/// refusal, or the relay's 503 `{"error":"busy"}`.
fn is_busy(r: &Result<serde_json::Value, PostError>) -> bool {
    match r {
        Ok(j) => j.get("error").and_then(|e| e.as_str()) == Some("busy"),
        Err(e) => matches!(e, PostError::LaneBusy | PostError::Refused(_)),
    }
}

/// Embed one batch of `n` texts. A busy host is waited out with growing pauses
/// and spends no try; any other failure gets three tries. Before 2757-yndk a
/// busy lane spent them, so three refusals in 9 s stopped the whole run.
fn embed_batch(
    n: usize,
    post: &mut dyn FnMut() -> Result<serde_json::Value, PostError>,
    sleep: &mut dyn FnMut(Duration),
) -> Result<Vec<String>, String> {
    let mut tries = 0;
    let mut waited = Duration::ZERO;
    let mut pause = Duration::from_secs(3);
    loop {
        let reply = post();
        if is_busy(&reply) {
            if waited >= BUSY_MAX {
                return Err(format!("embedder busy for {} s", waited.as_secs()));
            }
            let p = pause.min(BUSY_MAX - waited);
            sleep(p);
            waited += p;
            pause = (pause * 2).min(BUSY_CAP);
            continue;
        }
        match reply {
            Ok(j) => {
                let mut d: Vec<&serde_json::Value> = j
                    .get("data")
                    .and_then(|d| d.as_array())
                    .map(|a| a.iter().collect())
                    .unwrap_or_default();
                d.sort_by_key(|x| x.get("index").and_then(|i| i.as_u64()).unwrap_or(0));
                let out: Vec<String> = d
                    .iter()
                    .filter_map(|x| x.get("embedding").filter(|e| e.is_array()))
                    .map(|e| e.to_string())
                    .collect();
                if out.len() == n {
                    return Ok(out);
                }
                if tries >= 2 {
                    return Err(format!("got {} vectors for {n}", out.len()));
                }
            }
            Err(e) if tries >= 2 => return Err(format!("embed failed: {e:?}")),
            Err(_) => {}
        }
        tries += 1;
        sleep(Duration::from_secs(3 * tries));
    }
}

impl Embedder for HttpEmbedder {
    fn embed(&mut self, texts: &[String]) -> Result<Vec<String>, String> {
        let body = serde_json::json!({"model": self.model, "input": texts});
        embed_batch(
            texts.len(),
            &mut || {
                crate::pipeline::http_post_json_typed(
                    &self.base,
                    "/embeddings",
                    &body,
                    self.timeout,
                )
            },
            &mut |d| std::thread::sleep(d),
        )
    }
}

/// Lemonade's `/health` (Linux: inference:13305/api/v1; Windows/macOS: the
/// relay's read-only GET). `all_models_loaded[]` carries each resident
/// model's `status` (loading, ready, in_use, downsizing, downsized, evicting,
/// unloaded — 2690-4e6h) and `type`.
pub fn classify_health(j: &serde_json::Value, embed_model: &str) -> Busy {
    let Some(list) = j.get("all_models_loaded").and_then(|l| l.as_array()) else {
        return Busy::Wait("health-unreadable".into());
    };
    let norm = |s: &str| s.trim_start_matches("user.").to_string();
    let want = norm(embed_model);
    let mut resident = false;
    for m in list {
        let name = m
            .get("model_name")
            .or_else(|| m.get("id"))
            .and_then(|n| n.as_str())
            .unwrap_or("");
        let status = m.get("status").and_then(|s| s.as_str()).unwrap_or("ready");
        let ty = m.get("type").and_then(|s| s.as_str()).unwrap_or("");
        let is_embedder = norm(name) == want;
        if is_embedder {
            if matches!(status, "ready" | "in_use" | "downsizing" | "downsized") {
                resident = true;
            }
            continue;
        }
        if ty.to_ascii_lowercase().contains("embed") {
            continue;
        }
        let in_flight = status == "in_use"
            || status == "loading"
            || status == "evicting"
            || m.get("is_busy").and_then(|b| b.as_bool()) == Some(true);
        if in_flight {
            return Busy::Turn(format!("{name} {status}"));
        }
    }
    if resident {
        Busy::Idle
    } else {
        Busy::Wait(format!("embedder {embed_model} not resident"))
    }
}

/// A plain GET returning the JSON body (Content-Length or chunked).
pub fn http_get_json(base: &str, route: &str, timeout: Duration) -> Option<serde_json::Value> {
    use std::io::{Read, Write};
    use std::net::{TcpStream, ToSocketAddrs};
    let (host, port, path) = crate::pipeline::parse_base(base)?;
    let addr = format!("{host}:{port}");
    let mut stream = (host.as_str(), port)
        .to_socket_addrs()
        .ok()?
        .find_map(|a| TcpStream::connect_timeout(&a, timeout).ok())?;
    let _ = stream.set_read_timeout(Some(timeout));
    let _ = stream.set_write_timeout(Some(timeout));
    let req = format!("GET {path}{route} HTTP/1.1\r\nHost: {addr}\r\nConnection: close\r\n\r\n");
    stream.write_all(req.as_bytes()).ok()?;
    let mut resp = Vec::new();
    stream.read_to_end(&mut resp).ok()?;
    let resp = String::from_utf8_lossy(&resp);
    let (head, body) = resp.split_once("\r\n\r\n")?;
    let code: u16 = head
        .lines()
        .next()?
        .split_whitespace()
        .nth(1)?
        .parse()
        .ok()?;
    if !(200..300).contains(&code) {
        return None;
    }
    let chunked = head.lines().any(|l| {
        l.to_ascii_lowercase().starts_with("transfer-encoding:")
            && l.to_ascii_lowercase().contains("chunked")
    });
    let body = if chunked {
        let mut out = String::new();
        let mut rest = body;
        while let Some((size, after)) = rest.split_once("\r\n") {
            let n = usize::from_str_radix(size.trim(), 16).ok()?;
            if n == 0 {
                break;
            }
            out.push_str(after.get(..n)?);
            rest = after.get(n..)?.trim_start_matches("\r\n");
        }
        out
    } else {
        body.to_string()
    };
    serde_json::from_str(&body).ok()
}

pub struct LemonadeHealth {
    pub base: String,
    pub model: String,
}

impl BusySignal for LemonadeHealth {
    fn poll(&mut self) -> Busy {
        match http_get_json(&self.base, "/health", Duration::from_secs(3)) {
            Some(j) => classify_health(&j, &self.model),
            None => Busy::Wait("health-unreadable".into()),
        }
    }
}

fn lower_own_priority() {
    // nice 19 + ionice idle for this process. The embed load itself is the
    // embedder's (another container); the yield to turns is the pause.
    #[cfg(unix)]
    {
        let pid = std::process::id().to_string();
        let _ = std::process::Command::new("renice")
            .args(["-n", "19", "-p", &pid])
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .status();
        let _ = std::process::Command::new("ionice")
            .args(["-c", "3", "-p", &pid])
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null())
            .status();
    }
}

/// `project-embed --entry D --endpoint E --model M [--prefix P] [--prev D]
/// [--health B] [--batch N] [--segment N]`. Exit 0 = complete, 2 = usage,
/// 3 = stopped early (rerun resumes).
pub fn cli(args: &[String]) -> i32 {
    let mut kv: BTreeMap<&str, String> = BTreeMap::new();
    let mut i = 0;
    while i < args.len() {
        let k = args[i].trim_start_matches("--");
        if let Some(v) = args.get(i + 1) {
            kv.insert(
                match k {
                    "entry" => "entry",
                    "endpoint" => "endpoint",
                    "model" => "model",
                    "prefix" => "prefix",
                    "prev" => "prev",
                    "health" => "health",
                    "batch" => "batch",
                    "segment" => "segment",
                    "max-chars" => "max-chars",
                    _ => {
                        eprintln!("project-embed: unknown flag {}", args[i]);
                        return 2;
                    }
                },
                v.clone(),
            );
        }
        i += 2;
    }
    let (Some(entry), Some(ep), Some(model)) =
        (kv.get("entry"), kv.get("endpoint"), kv.get("model"))
    else {
        eprintln!(
            "usage: project-embed --entry <dir> --endpoint <v1 base> --model M [--prefix P] [--prev <dir>] [--health <base>]"
        );
        return 2;
    };
    lower_own_priority();
    let num = |k: &str, d: usize| kv.get(k).and_then(|v| v.parse().ok()).unwrap_or(d);
    let opts = Opts {
        batch: num("batch", 4),
        segment: num("segment", 64),
        prefix: kv.get("prefix").cloned().unwrap_or_default(),
        max_chars: num("max-chars", 6000),
        ..Opts::default()
    };
    let ep = ep.trim_end_matches('/').to_string();
    let mut emb = HttpEmbedder {
        base: ep.clone(),
        model: model.clone(),
        timeout: Duration::from_secs(300),
    };
    let mut busy = LemonadeHealth {
        base: kv
            .get("health")
            .cloned()
            .unwrap_or(ep)
            .trim_end_matches('/')
            .to_string(),
        model: model.clone(),
    };
    let prev = kv.get("prev").map(PathBuf::from);
    match run(
        Path::new(entry),
        prev.as_deref(),
        &mut emb,
        &mut busy,
        &mut |d| std::thread::sleep(d),
        &opts,
    ) {
        Ok(r) => {
            println!(
                "ok:project-embed:total={} already={} reused={} embedded={} paused_polls={} segments={}",
                r.total, r.already_done, r.reused, r.embedded, r.paused_polls, r.segments_published
            );
            0
        }
        Err(e) => {
            println!("stopped:project-embed:{e}");
            3
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::project_corpus::{ProjectCorpus, order_by_value};
    use crate::spec_index::SpecIndexEntry;

    fn scratch(tag: &str) -> PathBuf {
        use std::sync::atomic::{AtomicUsize, Ordering};
        static N: AtomicUsize = AtomicUsize::new(0);
        let d = std::env::temp_dir().join(format!(
            "tp-2937-{tag}-{}-{}",
            std::process::id(),
            N.fetch_add(1, Ordering::SeqCst)
        ));
        let _ = std::fs::remove_dir_all(&d);
        std::fs::create_dir_all(&d).unwrap();
        // Removed at process exit (2408-rkvd: no /tmp leftovers).
        crate::test_scratch::remember(&d);
        d
    }

    /// One reply from a real socket: the relay's refusal is not JSON, so the
    /// client has to read it from the status and the text.
    fn one_reply(raw: &'static str) -> String {
        use std::io::{Read, Write};
        let l = std::net::TcpListener::bind("127.0.0.1:0").unwrap();
        let base = format!("http://{}/v1", l.local_addr().unwrap());
        std::thread::spawn(move || {
            let (mut s, _) = l.accept().unwrap();
            let (mut got, mut buf) = (Vec::new(), [0u8; 4096]);
            // The whole request: closing on unread bytes resets the reply.
            while !got.ends_with(b"{}") {
                match s.read(&mut buf) {
                    Ok(0) | Err(_) => break,
                    Ok(n) => got.extend_from_slice(&buf[..n]),
                }
            }
            let _ = s.write_all(raw.as_bytes());
        });
        base
    }

    /// 2757-yndk: doris 2026-12-10, a chat held the lane while a fresh forge
    /// indexed, and the relay refused three embeddings in a row.
    #[test]
    fn a_busy_lane_is_waited_out_and_never_stops_the_index() {
        let base = one_reply(
            "HTTP/1.1 429 Too Many Requests\r\nContent-Type: text/plain\r\n\r\n\
             refused:lemonade-relay:lane-concurrency-cap",
        );
        let refused = crate::pipeline::http_post_json_typed(
            &base,
            "/embeddings",
            &serde_json::json!({}),
            Duration::from_secs(10),
        );
        assert_eq!(refused, Err(PostError::LaneBusy));

        let good = serde_json::json!({"data": [{"index": 0, "embedding": [1.0]}]});
        let mut replies = vec![
            refused.clone(),
            refused,
            Err(PostError::LaneBusy),
            Ok(serde_json::json!({"error": "busy", "retry_after_seconds": 5})),
            Err(PostError::LaneBusy),
            Err(PostError::LaneBusy),
            Ok(good),
        ]
        .into_iter();
        let mut waits = Vec::new();
        let got = embed_batch(1, &mut || replies.next().unwrap(), &mut |d| {
            waits.push(d.as_secs())
        });
        assert_eq!(got, Ok(vec!["[1.0]".to_string()]));
        assert_eq!(waits, [3, 6, 12, 24, 48, 60]);
    }

    /// The wait is bounded below the lock's 900 s, and a real failure still
    /// ends after three tries.
    #[test]
    fn a_lane_that_stays_busy_and_a_dead_embedder_both_end() {
        let mut total = 0;
        let busy = embed_batch(1, &mut || Err(PostError::LaneBusy), &mut |d| {
            total += d.as_secs()
        });
        assert_eq!(busy, Err("embedder busy for 600 s".to_string()));
        assert_eq!(total, 600);

        let mut waits = Vec::new();
        let dead = embed_batch(1, &mut || Err(PostError::Failed), &mut |d| {
            waits.push(d.as_secs())
        });
        assert_eq!(dead, Err("embed failed: Failed".to_string()));
        assert_eq!(waits, [3, 6]);
    }

    fn chunk(path: &str, text: &str) -> Chunk {
        Chunk {
            id: 0,
            path: path.into(),
            line_start: 1,
            line_end: 1,
            kind: "project".into(),
            key: text.into(),
            content_hash: text.into(),
            text: text.into(),
        }
    }

    fn jsonl<T: serde::Serialize>(v: &[T]) -> String {
        v.iter()
            .map(|x| serde_json::to_string(x).unwrap() + "\n")
            .collect()
    }

    /// An entry: two base chunks (spec + cheatsheet) with vectors, and the
    /// project queue (unembedded), as forge-expert-corpus.sh publishes it.
    fn entry(tag: &str, queue: &[Chunk]) -> PathBuf {
        let d = scratch(tag);
        let base = vec![
            chunk("openspec/specs/a/spec.md", "spec a"),
            chunk("cheatsheets/x.md", "sheet x"),
        ];
        std::fs::write(d.join("chunks.jsonl"), jsonl(&base)).unwrap();
        std::fs::write(d.join("vectors.jsonl"), "[1.0,0.0]\n[0.0,1.0]\n").unwrap();
        std::fs::write(d.join(".model"), "embed-m\n").unwrap();
        std::fs::write(d.join(QUEUE), jsonl(queue)).unwrap();
        d
    }

    fn queue() -> Vec<Chunk> {
        vec![
            chunk("plan/index.yaml", "row 1"),
            chunk("AGENTS.md", "agents"),
            chunk("lib/a.dart", "class A"),
            chunk("lib/b.dart", "class B"),
            chunk("lib/c.dart", "class C"),
            chunk("test/a_test.dart", "test A"),
            chunk("test/b_test.dart", "test B"),
        ]
    }

    #[derive(Default)]
    struct Stub {
        calls: Vec<Vec<String>>,
        fail_after: Option<usize>,
        log: std::rc::Rc<std::cell::RefCell<Vec<String>>>,
    }
    impl Embedder for Stub {
        fn embed(&mut self, texts: &[String]) -> Result<Vec<String>, String> {
            if self.fail_after.is_some_and(|n| self.calls.len() >= n) {
                return Err("killed".into());
            }
            self.log
                .borrow_mut()
                .push(format!("embed {}", texts.join("|")));
            self.calls.push(texts.to_vec());
            Ok(texts
                .iter()
                .map(|t| format!("[{}.0,0.5]", t.len()))
                .collect())
        }
    }
    impl Stub {
        fn embedded(&self) -> usize {
            self.calls.iter().map(Vec::len).sum()
        }
    }

    /// A scripted busy signal: pops states, then idles.
    struct Script {
        states: Vec<Busy>,
        log: std::rc::Rc<std::cell::RefCell<Vec<String>>>,
    }
    impl BusySignal for Script {
        fn poll(&mut self) -> Busy {
            let b = if self.states.is_empty() {
                Busy::Idle
            } else {
                self.states.remove(0)
            };
            self.log.borrow_mut().push(format!("poll {b:?}"));
            b
        }
    }
    fn idle() -> Script {
        Script {
            states: vec![],
            log: Default::default(),
        }
    }

    fn opts(batch: usize, segment: usize) -> Opts {
        Opts {
            batch,
            segment,
            idle_polls: 2,
            poll: Duration::ZERO,
            ..Opts::default()
        }
    }

    fn texts(e: &SpecIndexEntry) -> Vec<String> {
        e.chunks.iter().map(|c| c.text.clone()).collect()
    }

    /// Arm 1: the existing tiers answer before any project chunk is embedded,
    /// and the entry reports every project dir pending.
    #[test]
    fn project_embed_existing_tiers_answer_before_any_project_chunk() {
        let d = entry("tiers", &queue());
        let q = queue();
        write_progress(&d, &progress_of(&q, &HashSet::new())).unwrap();
        let e = SpecIndexEntry::load_dir(&d).expect("base loads with the queue unembedded");
        assert_eq!(texts(&e), ["spec a", "sheet x"]);
        assert_eq!(e.vectors.len(), 2);
        assert_eq!(
            e.index_coverage.as_deref(),
            Some("plan pending, (root) pending, lib pending, test pending")
        );
    }

    /// 3121-wbzz: a run whose entry `current` no longer names stops at the next
    /// batch, keeps what it embedded, and never waits out a busy host first.
    #[test]
    fn project_embed_stops_when_current_names_another_entry() {
        struct Flip(PathBuf, usize);
        impl BusySignal for Flip {
            fn poll(&mut self) -> Busy {
                self.1 += 1;
                if self.1 == 4 {
                    std::fs::write(&self.0, "other\n").unwrap();
                }
                assert!(self.1 < 50, "a replaced entry waited for a busy host");
                if self.1 < 4 {
                    Busy::Idle
                } else {
                    Busy::Wait("busy".into())
                }
            }
        }
        let root = scratch("superseded");
        let made = entry("superseded-src", &queue());
        let d = root.join("mine");
        std::fs::rename(&made, &d).unwrap();
        std::fs::write(root.join("current"), "mine\n").unwrap();
        let mut busy = Flip(root.join("current"), 0);
        let mut s = Stub::default();
        let rep = run(&d, None, &mut s, &mut busy, &mut |_| {}, &opts(1, 64)).unwrap();
        assert!(rep.superseded);
        assert_eq!(rep.embedded, 2, "polls 1-2 and 3 let two batches through");
        assert_eq!(rep.segments_published, 1);
        assert_eq!(read_progress(&d).unwrap().done, 2);

        // Control: the same entry, still current, embeds to the end.
        std::fs::write(root.join("current"), "mine\n").unwrap();
        let mut s = Stub::default();
        let rep = run(&d, None, &mut s, &mut idle(), &mut |_| {}, &opts(1, 64)).unwrap();
        assert!(!rep.superseded);
        assert_eq!(read_progress(&d).unwrap().done, 7);
    }

    /// Arm 2: value order — prose (plan, AGENTS.md, docs) first, then source
    /// newest-first, then tests, then the rest.
    #[test]
    fn project_embed_order_specs_plan_then_lib_by_recency_then_tests() {
        let mk = |p: &str| chunk(p, p);
        let mut pc = ProjectCorpus {
            chunks: vec![
                mk("openspec/specs/base/spec.md"),
                mk("pubspec.yaml"),
                mk("test/old_test.dart"),
                mk("lib/old.dart"),
                mk("lib/new.dart"),
                mk("docs/guide.md"),
                mk("lib/mid.dart"),
                mk("AGENTS.md"),
                mk("plan/index.yaml"),
            ],
            base_count: 1,
            ..ProjectCorpus::default()
        };
        let recency: HashMap<String, i64> = [
            ("lib/old.dart", 100),
            ("lib/mid.dart", 200),
            ("lib/new.dart", 300),
        ]
        .into_iter()
        .map(|(p, t)| (p.to_string(), t))
        .collect();
        order_by_value(&mut pc, &recency);
        let order: Vec<&str> = pc.chunks.iter().map(|c| c.path.as_str()).collect();
        assert_eq!(
            order,
            [
                "openspec/specs/base/spec.md",
                "AGENTS.md",
                "docs/guide.md",
                "plan/index.yaml",
                "lib/new.dart",
                "lib/mid.dart",
                "lib/old.dart",
                "test/old_test.dart",
                "pubspec.yaml",
            ]
        );
        assert!(pc.chunks.iter().enumerate().all(|(i, c)| c.id == i));
    }

    /// Arm 2b: recency comes from the file mtime when there is no git.
    #[test]
    fn project_embed_recency_falls_back_to_mtime() {
        let d = scratch("mtime");
        std::fs::create_dir_all(d.join("lib")).unwrap();
        for (f, t) in [("lib/a.dart", 1_000_000), ("lib/b.dart", 2_000_000)] {
            std::fs::write(d.join(f), "x").unwrap();
            let file = std::fs::File::options()
                .write(true)
                .open(d.join(f))
                .unwrap();
            file.set_modified(std::time::UNIX_EPOCH + Duration::from_secs(t))
                .unwrap();
        }
        let r =
            crate::project_corpus::file_recency(&d, None, ["lib/a.dart", "lib/b.dart"].into_iter());
        assert!(r["lib/b.dart"] > r["lib/a.dart"], "{r:?}");
    }

    /// Arm 3: a partial answer carries coverage; once complete the field is
    /// absent and the retrieve envelope is byte-identical to a pre-2937
    /// entry's (control).
    #[test]
    fn project_embed_partial_carries_coverage_complete_is_byte_identical() {
        let d = entry("cov", &queue());
        let mut stub = Stub {
            fail_after: Some(1),
            ..Stub::default()
        };
        // batch 2, segment 2: the plan row + AGENTS.md publish, then stop.
        let _ = run(&d, None, &mut stub, &mut idle(), &mut |_| {}, &opts(2, 2));
        let e = SpecIndexEntry::load_dir(&d).unwrap();
        assert_eq!(
            e.index_coverage.as_deref(),
            Some("lib pending, test pending")
        );
        let envelope = serde_json::json!({"confidence": "retrieved", "results": []});
        let partial = crate::pipeline::with_index_coverage(envelope.clone(), &e);
        assert_eq!(partial["index_coverage"], "lib pending, test pending");

        let mut stub = Stub::default();
        run(&d, None, &mut stub, &mut idle(), &mut |_| {}, &opts(2, 2)).unwrap();
        let e = SpecIndexEntry::load_dir(&d).unwrap();
        assert_eq!(e.index_coverage, None);
        assert_eq!(e.chunks.len(), 2 + queue().len());
        assert_eq!(e.vectors.len(), e.chunks.len());
        let complete = crate::pipeline::with_index_coverage(envelope.clone(), &e);
        // Control: the pre-2937 envelope, byte for byte.
        assert_eq!(
            serde_json::to_string(&complete).unwrap(),
            serde_json::to_string(&envelope).unwrap()
        );
        // And a mid-dir partial reads `partial d/t`.
        let p = progress_of(&queue(), &[0, 1, 2].into_iter().collect());
        assert_eq!(p.coverage_line().unwrap(), "lib partial 1/3, test pending");
    }

    /// An idle host is indexed without a wait between batches; a turn seen
    /// before a batch brings the whole idle window back, once.
    #[test]
    fn project_embed_waits_the_full_window_only_at_the_start_and_after_a_turn() {
        let run_with = |name: &str, states: Vec<Busy>| {
            let d = entry(name, &queue());
            let mut stub = Stub::default();
            let mut busy = Script {
                states,
                log: Default::default(),
            };
            let mut sleeps = 0;
            let o = Opts {
                idle_polls: 3,
                ..opts(1, 1)
            };
            let r = run(&d, None, &mut stub, &mut busy, &mut |_| sleeps += 1, &o).unwrap();
            assert!(r.embedded >= 3, "needs several batches: {}", r.embedded);
            let polls = busy.log.borrow().len();
            (r.embedded, polls, sleeps)
        };
        // 3 polls (2 waits) first, then one poll and no wait per batch.
        let (n, polls, sleeps) = run_with("quiet", vec![]);
        assert_eq!((polls, sleeps), (3 + (n - 1), 2));
        // A turn seen before batch 2: that poll, then the full window again.
        let turn = Busy::Turn("chat".into());
        let states = vec![Busy::Idle, Busy::Idle, Busy::Idle, turn];
        let (n, polls, sleeps) = run_with("turn", states);
        assert_eq!((polls, sleeps), (3 + 1 + 3 + (n - 2), 2 + 1 + 2));
    }

    /// Arm 4: embedding pauses while a turn is in flight (or the embedder is
    /// not resident) and resumes after consecutive idle polls.
    #[test]
    fn project_embed_pauses_while_busy_and_resumes() {
        let d = entry("busy", &queue()[..2]);
        let log: std::rc::Rc<std::cell::RefCell<Vec<String>>> = Default::default();
        let mut stub = Stub {
            log: log.clone(),
            ..Stub::default()
        };
        let mut busy = Script {
            states: vec![
                Busy::Turn("chat in_use".into()),
                Busy::Idle,
                Busy::Turn("chat in_use".into()),
                Busy::Wait("embedder not resident".into()),
                Busy::Idle,
                Busy::Idle,
            ],
            log: log.clone(),
        };
        let r = run(&d, None, &mut stub, &mut busy, &mut |_| {}, &opts(4, 4)).unwrap();
        assert_eq!(r.paused_polls, 3);
        let l = log.borrow();
        let first_embed = l.iter().position(|x| x.starts_with("embed")).unwrap();
        // No embed while any of the busy polls were pending.
        assert_eq!(first_embed, 6, "{l:?}");
        assert_eq!(l[4..6], ["poll Idle".to_string(), "poll Idle".to_string()]);
    }

    /// 2995-u4dq: a lock is stale once its heartbeat is old, so a run that only
    /// waits for a chat turn must keep refreshing it.
    #[test]
    fn project_embed_refreshes_its_lock_while_it_waits() {
        let d = entry("beat", &queue()[..1]);
        let pid = d.join(LOCK).join("pid");
        std::fs::create_dir_all(d.join(LOCK)).unwrap();
        std::fs::write(&pid, "1\n").unwrap();
        let old = std::time::SystemTime::now() - Duration::from_secs(7200);
        let backdate = || {
            let f = std::fs::OpenOptions::new().write(true).open(&pid).unwrap();
            f.set_modified(old).unwrap();
        };
        backdate();
        let mut busy = Script {
            states: vec![Busy::Turn("chat in_use".into()), Busy::Idle, Busy::Idle],
            log: Default::default(),
        };
        let mut waits = 0;
        let mut on_wait = |_: Duration| {
            let m = std::fs::metadata(&pid).unwrap().modified().unwrap();
            assert!(m > old + Duration::from_secs(3600), "wait {waits}");
            waits += 1;
            backdate();
        };
        run(
            &d,
            None,
            &mut Stub::default(),
            &mut busy,
            &mut on_wait,
            &opts(4, 4),
        )
        .unwrap();
        // The turn and the first idle poll wait; the poll that completes the
        // idle window starts the batch at once.
        assert_eq!(waits, 2);
        assert_eq!(std::fs::read_to_string(&pid).unwrap(), "1\n");
    }

    /// Arm 4b: the Lemonade /health classifier.
    #[test]
    fn project_embed_health_classifier() {
        let h = |v: serde_json::Value| classify_health(&v, "nomic-embed");
        let emb = serde_json::json!({"model_name": "nomic-embed", "type": "embedding", "status": "in_use"});
        let chat = |s: &str| serde_json::json!({"model_name": "qwen", "type": "llm", "status": s});
        assert_eq!(
            h(serde_json::json!({"all_models_loaded": [emb, chat("downsized")]})),
            Busy::Idle
        );
        assert!(matches!(
            h(serde_json::json!({"all_models_loaded": [emb, chat("in_use")]})),
            Busy::Turn(_)
        ));
        assert!(matches!(
            h(serde_json::json!({"all_models_loaded": [emb, chat("loading")]})),
            Busy::Turn(_)
        ));
        assert!(matches!(
            h(serde_json::json!({"all_models_loaded": [chat("ready")]})),
            Busy::Wait(_)
        ));
        assert!(matches!(
            h(serde_json::json!({"status": "ok"})),
            Busy::Wait(_)
        ));
    }

    /// Arm 5: a kill mid-run (plus a half-written staging dir) leaves a
    /// readable index; a restart resumes without re-embedding finished chunks.
    #[test]
    fn project_embed_kill_leaves_readable_index_and_restart_resumes() {
        let d = entry("kill", &queue());
        let mut stub = Stub {
            fail_after: Some(2),
            ..Stub::default()
        };
        assert!(run(&d, None, &mut stub, &mut idle(), &mut |_| {}, &opts(2, 2)).is_err());
        assert_eq!(stub.embedded(), 4);
        // A segment being written at the kill: staging only, never served.
        let stale = d.join(SEGMENTS).join(".tmp-000002-1");
        std::fs::create_dir_all(&stale).unwrap();
        std::fs::write(stale.join("chunks.jsonl"), "{half").unwrap();
        let e = SpecIndexEntry::load_dir(&d).expect("readable after a kill");
        assert_eq!(e.chunks.len(), 2 + 4);
        assert_eq!(e.vectors.len(), e.chunks.len());

        let mut stub = Stub::default();
        let r = run(&d, None, &mut stub, &mut idle(), &mut |_| {}, &opts(2, 2)).unwrap();
        assert_eq!(r.already_done, 4);
        assert_eq!(stub.embedded(), 3, "only the unfinished chunks embed");
        assert!(!stale.exists());
        let e = SpecIndexEntry::load_dir(&d).unwrap();
        assert_eq!(e.chunks.len(), 2 + 7);
        assert_eq!(e.index_coverage, None);
    }

    /// Arm 6: unchanged files cost zero embeds — a new entry over the same
    /// queue reuses the previous entry's vectors; one changed chunk costs one.
    #[test]
    fn project_embed_unchanged_files_cost_zero() {
        let prev = entry("prev", &queue());
        run(
            &prev,
            None,
            &mut Stub::default(),
            &mut idle(),
            &mut |_| {},
            &opts(2, 2),
        )
        .unwrap();
        let next = entry("next", &queue());
        let mut stub = Stub::default();
        let r = run(
            &next,
            Some(&prev),
            &mut stub,
            &mut idle(),
            &mut |_| {},
            &opts(2, 2),
        )
        .unwrap();
        assert_eq!(stub.embedded(), 0);
        assert_eq!(r.reused, 7);
        let mut q = queue();
        q[3] = chunk("lib/b.dart", "class B2");
        let third = entry("third", &q);
        let mut stub = Stub::default();
        run(
            &third,
            Some(&next),
            &mut stub,
            &mut idle(),
            &mut |_| {},
            &opts(2, 2),
        )
        .unwrap();
        assert_eq!(stub.embedded(), 1);
        // A different model never shares vectors.
        let other = entry("other-model", &queue());
        std::fs::write(other.join(".model"), "other-m\n").unwrap();
        let mut stub = Stub::default();
        run(
            &other,
            Some(&prev),
            &mut stub,
            &mut idle(),
            &mut |_| {},
            &opts(2, 2),
        )
        .unwrap();
        assert_eq!(stub.embedded(), 7);
    }
}
