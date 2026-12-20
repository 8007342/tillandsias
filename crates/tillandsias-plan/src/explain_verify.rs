//! ORDER 2778-rds6 — local-experts-router-pipeline R10, R11, R12.
//!
//! The explainer model is never asked to cite (2772-mp9f: Qwen3.5-0.8B goes
//! from 12/12 plain to 5/12 under the citation prompt). Instead this module:
//!
//! - **attaches** citations in code: each sentence of the explanation is
//!   mapped to the excerpt line window (one or two lines) with the largest
//!   token overlap (design 1.2 step 2);
//! - **verifies** the explanation whole: any sentence carrying a checkable
//!   token (number, percentage, identifier, path, flag, quoted string) found
//!   in no excerpt, or inverting a modal of its supporting span (MUST /
//!   MUST NOT / never / at most / at least, or a leading Yes/No), rejects the
//!   whole explanation (design 1.2 step 3). The explanation is never edited;
//!   a code-rendered `Sources:` line naming only the attached citations
//!   follows it, so every citation's key appears in the answer text the
//!   envelope check reads;
//! - runs the **ladder** (design 1.3): retry once on the same rung with a
//!   different seed, escalate once to a larger rung only when it is
//!   available without evicting the main lane's model, else the cited
//!   excerpts, typed degraded so the answer cache refuses them;
//! - reports **`answered_by`** (design 1.4): ids, counts and enums only.
//!
//! The thresholds are a design, not a measurement (design section 9).

use std::collections::BTreeMap;
use std::collections::BTreeSet;
use std::path::Path;
use std::time::Duration;

use crate::answer::{
    self, AnswerDevice, AnswerEngine, AnswerStage, AnsweredBy, Citation, CitationKind, Confidence,
    Degraded, Envelope, Freshness, Rejection, SkipReason, SkippedStage,
};
use crate::spec::ScoredChunk;

/// What one explainer call produced.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ExplainOutcome {
    Answered(String),
    EndpointFailed,
    TimedOut,
    /// ORDER 2778-zczq — the Local Router refused the call (would evict the
    /// main lane's model, or busy). Never retried on the same rung.
    RouterRefused(SkipReason),
}

/// One rung of the explainer ladder (design section 4).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Rung {
    /// `explain-small`, `explain-large`.
    pub name: String,
    /// The model tag the endpoint serves; may be empty (endpoint default).
    pub model: String,
    /// The `/v1` base the rung is served on.
    pub base: String,
}

pub const RUNG_SMALL: &str = "explain-small";
pub const RUNG_LARGE: &str = "explain-large";

/// Whether a larger rung can take an escalation. A STUB CAPABILITY: router
/// placement (residency, memory fit) belongs to other rows of the change;
/// until they land, the pipeline is told, never guesses. The default is
/// `None`, so nothing escalates and nothing is ever evicted.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub enum Escalation {
    /// No larger rung is configured.
    #[default]
    None,
    /// Resident, or loadable without evicting the main lane's model.
    Available(Rung),
    /// Configured, but loading it would evict the main lane's model.
    WouldEvictMain,
    /// Configured, but it does not fit beside the main model.
    DoesNotFit,
}

/// The least remaining tier budget worth spending on an escalation.
pub const ESCALATE_MIN_REMAINING: Duration = Duration::from_millis(500);

impl Escalation {
    /// The rung to escalate to, or the typed reason the stage is skipped.
    pub fn larger(&self, remaining: Duration) -> Result<&Rung, SkipReason> {
        match self {
            Escalation::None => Err(SkipReason::NoLargerRung),
            Escalation::WouldEvictMain => Err(SkipReason::WouldEvictMain),
            Escalation::DoesNotFit => Err(SkipReason::DoesNotFit),
            Escalation::Available(_) if remaining < ESCALATE_MIN_REMAINING => {
                Err(SkipReason::BudgetSpent)
            }
            Escalation::Available(r) => Ok(r),
        }
    }
}

// ── tokens ───────────────────────────────────────────────────────────────

const STOP: &[&str] = &[
    "the", "and", "for", "are", "was", "were", "with", "that", "this", "from", "into", "onto",
    "its", "it's", "they", "them", "then", "than", "but", "not", "you", "your", "our", "has",
    "have", "had", "does", "did", "can", "may", "will", "would", "should", "could", "must",
    "shall", "what", "which", "when", "where", "who", "why", "how", "yes", "there", "their",
    "these", "those", "any", "all", "each", "also", "only", "just", "about", "over", "under",
    "per", "via", "one", "out", "use", "used", "uses", "using", "been", "being", "more", "most",
    "less", "least", "some", "such", "other", "after", "before", "never", "always",
];

const NUMBER_WORDS: &[(&str, &str)] = &[
    ("two", "2"),
    ("three", "3"),
    ("four", "4"),
    ("five", "5"),
    ("six", "6"),
    ("seven", "7"),
    ("eight", "8"),
    ("nine", "9"),
    ("ten", "10"),
    ("eleven", "11"),
    ("twelve", "12"),
];

/// A checkable token (design 1.2 step 1).
#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord)]
enum Check {
    /// A bare number, unit suffixes dropped (`30s` → `30`, `three` → `3`).
    Number(String),
    /// `50%`: needs `50%` or `50 percent` in an excerpt.
    Percent(String),
    /// Path, identifier, flag, env var; matched case-insensitively.
    Ident(String),
    /// A backtick- or double-quoted string; matched case-insensitively.
    Quoted(String),
}

/// Whitespace-split words with surrounding punctuation trimmed. `--flag`
/// keeps its dashes, a trailing `%` stays.
fn raw_words(s: &str) -> Vec<String> {
    s.split_whitespace()
        .filter_map(|w| {
            let core = w
                .trim_matches(|c: char| !(c.is_alphanumeric() || c == '_' || c == '%' || c == '/'));
            let core = core.trim_start_matches('%').trim_end_matches('/');
            if core.is_empty() {
                return None;
            }
            let flagged = w.trim_start_matches(['`', '(', '"', '\'']);
            if flagged.starts_with("--") && !core.starts_with("--") {
                Some(format!("--{core}"))
            } else {
                Some(core.to_string())
            }
        })
        .collect()
}

fn number_word(w: &str) -> Option<&'static str> {
    let l = w.to_ascii_lowercase();
    NUMBER_WORDS.iter().find(|(n, _)| *n == l).map(|(_, d)| *d)
}

fn is_number(w: &str) -> bool {
    let w = w.replace(',', "");
    let mut parts = w.splitn(2, '.');
    let int = parts.next().unwrap_or("");
    let frac = parts.next();
    !int.is_empty()
        && int.chars().all(|c| c.is_ascii_digit())
        && frac.is_none_or(|f| !f.is_empty() && f.chars().all(|c| c.is_ascii_digit()))
}

/// Split `30s` / `8GB` / `120ms` into the number and a short alphabetic unit.
fn number_with_unit(w: &str) -> Option<String> {
    let idx = w.find(|c: char| c.is_ascii_alphabetic())?;
    let (n, unit) = w.split_at(idx);
    (is_number(n) && unit.len() <= 7 && unit.chars().all(|c| c.is_ascii_alphabetic()))
        .then(|| n.replace(',', ""))
}

fn classify(w: &str) -> Vec<Check> {
    if let Some(d) = number_word(w) {
        return vec![Check::Number(d.to_string())];
    }
    if let Some(n) = w.strip_suffix('%')
        && is_number(n)
    {
        return vec![Check::Percent(n.replace(',', ""))];
    }
    if is_number(w) {
        return vec![Check::Number(w.replace(',', ""))];
    }
    if let Some(n) = number_with_unit(w) {
        return vec![Check::Number(n)];
    }
    let has_digit = w.chars().any(|c| c.is_ascii_digit());
    let has_alpha = w.chars().any(|c| c.is_alphabetic());
    let camel = w
        .chars()
        .zip(w.chars().skip(1))
        .any(|(a, b)| a.is_lowercase() && b.is_uppercase());
    let dotted_file = w.rsplit_once('.').is_some_and(|(a, b)| {
        a.chars().count() >= 2 && b.chars().count() >= 2 && b.chars().all(char::is_alphanumeric)
    });
    let ident = (w.contains('/') && w.len() > 2 && has_alpha)
        || w.contains('_')
        || w.contains("::")
        || w.starts_with("--")
        || (has_digit && has_alpha)
        || camel
        || (dotted_file && has_alpha);
    if ident {
        return vec![Check::Ident(w.to_lowercase())];
    }
    if has_digit {
        // `130-131`, `3:00`: every digit run is a number.
        return w
            .split(|c: char| !c.is_ascii_digit())
            .filter(|r| !r.is_empty())
            .map(|r| Check::Number(r.to_string()))
            .collect();
    }
    Vec::new()
}

/// Quoted strings inside backticks or double quotes (straight or curly).
fn quoted(s: &str) -> Vec<String> {
    let mut out = Vec::new();
    for (open, close) in [('`', '`'), ('"', '"'), ('\u{201c}', '\u{201d}')] {
        let mut rest = s;
        while let Some(a) = rest.find(open) {
            let after = &rest[a + open.len_utf8()..];
            let Some(b) = after.find(close) else { break };
            let q = after[..b].trim();
            if (2..=80).contains(&q.chars().count()) {
                out.push(q.to_lowercase());
            }
            rest = &after[b + close.len_utf8()..];
        }
    }
    out
}

fn checks_of(sentence: &str) -> BTreeSet<Check> {
    let mut out: BTreeSet<Check> = raw_words(sentence)
        .iter()
        .flat_map(|w| classify(w))
        .collect();
    out.extend(quoted(sentence).into_iter().map(Check::Quoted));
    out
}

/// Lowercased content words of a text: stopwords and short words dropped,
/// number words mapped to digits.
fn content_tokens(s: &str) -> BTreeSet<String> {
    raw_words(s)
        .into_iter()
        .map(|w| match number_word(&w) {
            Some(d) => d.to_string(),
            None => w.to_lowercase(),
        })
        .filter(|w| {
            (w.len() >= 3 || w.chars().any(|c| c.is_ascii_digit())) && !STOP.contains(&w.as_str())
        })
        .collect()
}

/// Everything the excerpts say, prepared for the checkable-token test.
struct Corpus {
    text: String,
    numbers: BTreeSet<String>,
}

impl Corpus {
    fn new(excerpts: &[ScoredChunk]) -> Self {
        let mut text = String::new();
        for sc in excerpts {
            text.push_str(&sc.chunk.key);
            text.push('\n');
            text.push_str(&sc.chunk.path);
            text.push('\n');
            text.push_str(&sc.chunk.text);
            text.push('\n');
        }
        let text = text.to_lowercase();
        let mut numbers = BTreeSet::new();
        let mut run = String::new();
        let flush = |run: &mut String, numbers: &mut BTreeSet<String>| {
            let t = run.trim_end_matches(['.', ',']).replace(',', "");
            if !t.is_empty() {
                for part in t.split('.') {
                    if !part.is_empty() {
                        numbers.insert(part.to_string());
                    }
                }
                numbers.insert(t);
            }
            run.clear();
        };
        for c in text.chars() {
            if c.is_ascii_digit() || (!run.is_empty() && (c == '.' || c == ',')) {
                run.push(c);
            } else {
                flush(&mut run, &mut numbers);
            }
        }
        flush(&mut run, &mut numbers);
        for w in raw_words(&text) {
            if let Some(d) = number_word(&w) {
                numbers.insert(d.to_string());
            }
        }
        Self { text, numbers }
    }

    fn holds(&self, c: &Check) -> bool {
        match c {
            Check::Number(n) => self.numbers.contains(n),
            Check::Percent(n) => {
                self.text.contains(&format!("{n}%"))
                    || self.text.contains(&format!("{n} %"))
                    || self.text.contains(&format!("{n} percent"))
            }
            Check::Ident(s) | Check::Quoted(s) => self.text.contains(s.as_str()),
        }
    }
}

// ── sentences, windows, modals ───────────────────────────────────────────

/// Sentences: split at newlines, and at `.`/`!`/`?` followed by whitespace
/// (so `1.5` and `main.rs` stay whole).
pub fn sentences(text: &str) -> Vec<String> {
    let mut out = Vec::new();
    let mut cur = String::new();
    let chars: Vec<char> = text.chars().collect();
    for (i, &c) in chars.iter().enumerate() {
        if c == '\n' {
            out.push(std::mem::take(&mut cur));
            continue;
        }
        cur.push(c);
        if matches!(c, '.' | '!' | '?') && chars.get(i + 1).is_none_or(|n| n.is_whitespace()) {
            out.push(std::mem::take(&mut cur));
        }
    }
    out.push(cur);
    out.into_iter()
        .map(|s| s.trim().to_string())
        .filter(|s| s.chars().any(char::is_alphanumeric))
        .collect()
}

/// A supporting window: excerpt index plus 0-based line range in its text.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct Window {
    excerpt: usize,
    first: usize,
    last: usize,
    score: usize,
}

fn window_text(excerpts: &[ScoredChunk], w: &Window) -> String {
    excerpts[w.excerpt]
        .chunk
        .text
        .lines()
        .skip(w.first)
        .take(w.last - w.first + 1)
        .collect::<Vec<_>>()
        .join("\n")
}

/// The excerpt window of one or two lines sharing the most content tokens
/// with `probe`. Ties: the smaller window, then the higher-ranked excerpt,
/// then the earlier line. `None` when nothing overlaps.
fn best_window(excerpts: &[ScoredChunk], probe: &BTreeSet<String>) -> Option<Window> {
    let mut best: Option<Window> = None;
    for (ei, sc) in excerpts.iter().enumerate() {
        let lines: Vec<BTreeSet<String>> = sc.chunk.text.lines().map(content_tokens).collect();
        for first in 0..lines.len() {
            for last in first..(first + 2).min(lines.len()) {
                let mut toks = lines[first].clone();
                if last > first {
                    toks.extend(lines[last].iter().cloned());
                }
                let score = probe.intersection(&toks).count();
                if score == 0 {
                    continue;
                }
                let cand = Window {
                    excerpt: ei,
                    first,
                    last,
                    score,
                };
                let better = match &best {
                    None => true,
                    Some(b) => {
                        score > b.score || (score == b.score && (last - first) < (b.last - b.first))
                    }
                };
                if better {
                    best = Some(cand);
                }
            }
        }
    }
    best
}

fn has_word(lower: &str, word: &str) -> bool {
    lower
        .split(|c: char| !(c.is_alphanumeric() || c == '\''))
        .any(|w| w == word)
}

fn span_negative(span: &str) -> bool {
    [
        "must not",
        "shall not",
        "must never",
        "may not",
        "cannot",
        "can not",
        "is not allowed",
        "not permitted",
    ]
    .iter()
    .any(|p| span.contains(p))
        || has_word(span, "never")
}

fn span_positive_modal(span: &str) -> bool {
    !span_negative(span)
        && ["must", "shall", "always", "required"]
            .iter()
            .any(|w| has_word(span, w))
}

fn leading_yes_no(sentence_lower: &str) -> Option<bool> {
    let first = sentence_lower
        .split(|c: char| !c.is_alphanumeric())
        .find(|w| !w.is_empty())?;
    match first {
        "yes" => Some(true),
        "no" => Some(false),
        _ => None,
    }
}

fn sentence_negated(s: &str) -> bool {
    leading_yes_no(s) == Some(false)
        || s.contains("n't")
        || [
            "not",
            "never",
            "no",
            "cannot",
            "none",
            "neither",
            "nor",
            "forbidden",
            "prohibited",
            "disallowed",
        ]
        .iter()
        .any(|w| has_word(s, w))
}

fn modal_bearing(s: &str) -> bool {
    leading_yes_no(s).is_some()
        || [
            "must", "shall", "may", "can", "could", "should", "will", "would", "always", "never",
            "cannot", "allowed", "required",
        ]
        .iter()
        .any(|w| has_word(s, w))
}

/// Design 1.2 step 3: is the sentence's polarity inverted against `span`?
fn inverts(sentence: &str, span: &str, overlap: usize) -> bool {
    let s = sentence.to_lowercase();
    let span = span.to_lowercase();
    let bearing = modal_bearing(&s) || overlap >= 3;
    let neg = sentence_negated(&s);
    if span_negative(&span) && bearing && !neg {
        return true;
    }
    if span_positive_modal(&span) && modal_bearing(&s) && neg {
        return true;
    }
    if span.contains("at most")
        && ["at least", "more than", "minimum"]
            .iter()
            .any(|p| s.contains(p))
    {
        return true;
    }
    span.contains("at least")
        && ["at most", "fewer than", "less than", "maximum"]
            .iter()
            .any(|p| s.contains(p))
}

/// Judge each line of the window that carries the sentence's claim: a line
/// whose overlap is the window's largest, or at least two tokens. A
/// neighbouring line that merely shares one word ("port ... never
/// published") does not lend the sentence its modal.
fn window_inverts(
    excerpts: &[ScoredChunk],
    w: &Window,
    sentence: &str,
    probe: &BTreeSet<String>,
) -> bool {
    let text = window_text(excerpts, w);
    let lines: Vec<(&str, usize)> = text
        .lines()
        .map(|l| (l, probe.intersection(&content_tokens(l)).count()))
        .collect();
    let max = lines.iter().map(|(_, o)| *o).max().unwrap_or(0);
    lines
        .iter()
        .any(|(l, o)| *o > 0 && (*o >= 2 || *o == max) && inverts(sentence, l, *o))
}

/// Model refusals (design 1.2): "NOT IN EXCERPT" and short paraphrases.
pub fn is_refusal(explanation: &str) -> bool {
    if explanation.contains("NOT IN EXCERPT") {
        return true;
    }
    let l = explanation.to_lowercase();
    l.chars().count() < 200
        && [
            "not in the excerpt",
            "not in excerpt",
            "excerpts do not",
            "excerpt does not",
            "i don't know",
            "i do not know",
            "cannot be determined",
            "no information",
        ]
        .iter()
        .any(|p| l.contains(p))
}

// ── attach + verify ──────────────────────────────────────────────────────

/// The longest sentence word (checkable first) that appears verbatim in the
/// window — the literal anchor `answer::verify` re-finds in the cited span
/// AND in the answer text.
fn anchor(sentence: &str, window: &str) -> Option<String> {
    let mut words: Vec<String> = raw_words(sentence)
        .into_iter()
        .filter(|w| w.chars().count() >= 4 && !STOP.contains(&w.to_lowercase().as_str()))
        .filter(|w| window.contains(w.as_str()))
        .collect();
    words.sort_by_key(|w| {
        (
            classify(w).is_empty(),
            std::cmp::Reverse(w.chars().count()),
            w.clone(),
        )
    });
    words.into_iter().next()
}

fn chunk_citation(sc: &ScoredChunk) -> Citation {
    let c = &sc.chunk;
    let mut authority = BTreeMap::new();
    authority.insert("key".to_string(), c.key.clone());
    Citation::new(
        c.path.clone(),
        c.line_start,
        c.line_end,
        crate::spec::citation_kind_of(&c.kind),
        authority,
    )
    .with_score(sc.score)
}

/// A citation for one window: the exact file lines with a literal anchor
/// when the chunk's text maps 1:1 onto its file lines, else the whole chunk
/// under its own key.
fn window_citation(excerpts: &[ScoredChunk], w: &Window, sentence: &str) -> Citation {
    let sc = &excerpts[w.excerpt];
    let c = &sc.chunk;
    let line_count = c.text.lines().count();
    let maps = c.line_end >= c.line_start && line_count == c.line_end - c.line_start + 1;
    let kind = crate::spec::citation_kind_of(&c.kind);
    if maps
        && kind != CitationKind::Methodology
        && let Some(a) = anchor(sentence, &window_text(excerpts, w))
    {
        let mut authority = BTreeMap::new();
        authority.insert("key".to_string(), a);
        authority.insert("section".to_string(), c.key.clone());
        return Citation::new(
            c.path.clone(),
            c.line_start + w.first,
            c.line_start + w.last,
            kind,
            authority,
        )
        .with_score(sc.score);
    }
    chunk_citation(sc)
}

/// The verifier (R10). `Ok` carries the citations code attached, one or
/// more per supported sentence, deduplicated; `Err` the first rejection.
/// The explanation itself is never changed.
pub fn verify_explanation(
    explanation: &str,
    question: &str,
    excerpts: &[ScoredChunk],
) -> Result<Vec<Citation>, Rejection> {
    let corpus = Corpus::new(excerpts);
    let sents = sentences(explanation);
    let mut citations: Vec<Citation> = Vec::new();
    let mut any_check = false;
    // A bare "Yes." / "No." is judged against the span the question and the
    // whole explanation point at.
    let mut whole_probe = content_tokens(question);
    whole_probe.extend(content_tokens(explanation));
    let whole = best_window(excerpts, &whole_probe);
    for s in &sents {
        let checks = checks_of(s);
        if checks.iter().any(|c| !corpus.holds(c)) {
            return Err(Rejection::InventedToken);
        }
        any_check |= !checks.is_empty();
        let toks = content_tokens(s);
        let own = best_window(excerpts, &toks);
        let bare_polar = leading_yes_no(&s.to_lowercase()).is_some() && toks.len() < 2;
        let (judged, probe) = if bare_polar {
            (whole.or(own), &whole_probe)
        } else {
            (own, &toks)
        };
        if let Some(w) = judged
            && window_inverts(excerpts, &w, s, probe)
        {
            return Err(Rejection::InvertedModal);
        }
        if let Some(w) = own {
            let c = window_citation(excerpts, &w, s);
            if !citations.contains(&c) {
                citations.push(c);
            }
        }
    }
    if !any_check {
        let q = content_tokens(question);
        if !q.is_empty() && !q.iter().any(|t| corpus.text.contains(t.as_str())) {
            return Err(Rejection::Ungrounded);
        }
    }
    if citations.is_empty() {
        return Err(Rejection::NoSupport);
    }
    Ok(citations)
}

/// The explanation, untouched, followed by a code-rendered `Sources:` line
/// naming ONLY the citations the verifier attached.
pub fn render_with_sources(explanation: &str, citations: &[Citation]) -> String {
    let refs: Vec<String> = citations
        .iter()
        .map(|c| {
            let key = c.authority().get("key").cloned().unwrap_or_default();
            format!("{}:{}-{} ({key})", c.path(), c.line_start(), c.line_end())
        })
        .collect();
    format!("{}\n\nSources: {}", explanation.trim_end(), refs.join("; "))
}

/// The verified envelope, with a whole-chunk fallback when a line-precise
/// citation does not re-verify against `root` (a chunk whose text is not
/// its file's lines verbatim). `None` when neither verifies.
pub fn verified_envelope(
    explanation: &str,
    citations: Vec<Citation>,
    excerpts: &[ScoredChunk],
    freshness: Freshness,
    root: Option<&Path>,
) -> Envelope {
    let env = Envelope::supported(
        render_with_sources(explanation, &citations),
        citations.clone(),
        Confidence::Retrieved,
        freshness.clone(),
    );
    let Some(root) = root else { return env };
    if answer::verify(&env, root).is_empty() {
        return env;
    }
    // Coarsen each line window to its whole chunk under the chunk's key.
    let mut coarse: Vec<Citation> = Vec::new();
    for c in &citations {
        if let Some(sc) = excerpts.iter().find(|sc| {
            sc.chunk.path == c.path()
                && sc.chunk.line_start <= c.line_start()
                && c.line_end() <= sc.chunk.line_end
        }) {
            let cc = chunk_citation(sc);
            if !coarse.contains(&cc) {
                coarse.push(cc);
            }
        }
    }
    Envelope::supported(
        render_with_sources(explanation, &coarse),
        coarse,
        Confidence::Retrieved,
        freshness,
    )
}

// ── the ladder (R11) ─────────────────────────────────────────────────────

/// What the ladder settled on.
#[derive(Debug, Clone, PartialEq)]
pub enum Verdict {
    Verified {
        explanation: String,
        citations: Vec<Citation>,
    },
    /// The model refused: "don't know" with the scored excerpts.
    Refused,
    /// Serve the cited excerpts, typed degraded.
    Fallback(Degraded),
}

#[derive(Debug, Clone, PartialEq)]
pub struct LadderResult {
    pub verdict: Verdict,
    pub answered_by: AnsweredBy,
}

/// Where the main rung runs, as far as anything reports it today.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct Serving {
    pub device: AnswerDevice,
    pub engine: AnswerEngine,
}

fn by(stage: AnswerStage, rung: Option<&Rung>, serving: Serving, attempts: u8) -> AnsweredBy {
    AnsweredBy {
        stage,
        rung: rung.map(|r| r.name.clone()),
        model: rung.map(|r| r.model.clone()),
        device: if rung.is_some() {
            serving.device
        } else {
            AnswerDevice::Unknown
        },
        engine: if rung.is_some() {
            serving.engine
        } else {
            AnswerEngine::Unknown
        },
        attempts,
        verified: false,
        skipped: Vec::new(),
        rejections: Vec::new(),
        route: None,
    }
}

fn skipped(mut a: AnsweredBy, stage: AnswerStage, reason: SkipReason) -> AnsweredBy {
    a.skipped.push(SkippedStage { stage, reason });
    a
}

/// The ladder cut off from outside (the tier deadline, or the blocking task
/// died): the cited excerpts, typed degraded.
pub fn cut_short(reason: Degraded, attempts: u8) -> LadderResult {
    let skip = match reason {
        Degraded::SynthesisTimedOut => SkipReason::ExplainerTimedOut,
        _ => SkipReason::ExplainerUnavailable,
    };
    LadderResult {
        verdict: Verdict::Fallback(reason),
        answered_by: skipped(
            by(AnswerStage::Excerpts, None, Serving::default(), attempts),
            AnswerStage::Escalated,
            skip,
        ),
    }
}

/// `answered_by` for the typed out-of-coverage refusal: nothing cleared the
/// R9 floor, so no explainer ran.
pub fn below_floor() -> AnsweredBy {
    skipped(
        by(AnswerStage::DontKnow, None, Serving::default(), 0),
        AnswerStage::Explainer,
        SkipReason::BelowFloor,
    )
}

/// Run R11's ladder. `call(rung, attempt)` makes one explainer call
/// (`attempt` is 1-based, so a retry can vary the seed); `remaining` is the
/// tier budget left. Retry once on the same rung, escalate once when
/// `escalation` allows it, else fall back. A refusal is never escalated.
pub fn run_ladder(
    question: &str,
    excerpts: &[ScoredChunk],
    small: &Rung,
    escalation: &Escalation,
    serving: Serving,
    call: &mut dyn FnMut(&Rung, u8) -> ExplainOutcome,
    remaining: &dyn Fn() -> Duration,
) -> LadderResult {
    let mut rejections: Vec<Rejection> = Vec::new();
    let mut attempts: u8 = 0;
    let fallback =
        |reason: Degraded, attempts: u8, rejections: &[Rejection], skip: Option<SkipReason>| {
            let mut a = by(AnswerStage::Excerpts, None, serving, attempts);
            a.rejections = rejections.to_vec();
            if let Some(r) = skip {
                a = skipped(a, AnswerStage::Escalated, r);
            }
            LadderResult {
                verdict: Verdict::Fallback(reason),
                answered_by: a,
            }
        };
    for _ in 0..2 {
        attempts += 1;
        match call(small, attempts) {
            ExplainOutcome::TimedOut => {
                return fallback(
                    Degraded::SynthesisTimedOut,
                    attempts,
                    &rejections,
                    Some(SkipReason::ExplainerTimedOut),
                );
            }
            ExplainOutcome::EndpointFailed => {
                return fallback(
                    Degraded::SynthesisUnavailable,
                    attempts,
                    &rejections,
                    Some(SkipReason::ExplainerUnavailable),
                );
            }
            // 2778-zczq: the router refused the small rung itself, so the
            // explainer stage was not taken; the excerpts serve, with why.
            ExplainOutcome::RouterRefused(reason) => {
                let mut r = fallback(Degraded::SynthesisUnavailable, attempts, &rejections, None);
                r.answered_by = skipped(r.answered_by, AnswerStage::Explainer, reason);
                return r;
            }
            ExplainOutcome::Answered(text) => {
                if is_refusal(&text) {
                    let mut a = by(AnswerStage::DontKnow, Some(small), serving, attempts);
                    a.rejections = rejections;
                    return LadderResult {
                        verdict: Verdict::Refused,
                        answered_by: skipped(a, AnswerStage::Escalated, SkipReason::ModelRefused),
                    };
                }
                match verify_explanation(&text, question, excerpts) {
                    Ok(citations) => {
                        let mut a = by(AnswerStage::Explainer, Some(small), serving, attempts);
                        a.verified = true;
                        a.rejections = rejections;
                        return LadderResult {
                            verdict: Verdict::Verified {
                                explanation: text,
                                citations,
                            },
                            answered_by: a,
                        };
                    }
                    Err(r) => rejections.push(r),
                }
            }
        }
    }
    let large = match escalation.larger(remaining()) {
        Ok(r) => r,
        Err(reason) => {
            return fallback(
                Degraded::VerificationFailed,
                attempts,
                &rejections,
                Some(reason),
            );
        }
    };
    attempts += 1;
    match call(large, attempts) {
        ExplainOutcome::TimedOut => {
            fallback(Degraded::SynthesisTimedOut, attempts, &rejections, None)
        }
        ExplainOutcome::EndpointFailed => {
            fallback(Degraded::VerificationFailed, attempts, &rejections, None)
        }
        // 2778-zczq: the router refused the larger rung (rung down): the
        // excerpts serve, and the refusal is the escalation's skip reason.
        ExplainOutcome::RouterRefused(reason) => fallback(
            Degraded::VerificationFailed,
            attempts,
            &rejections,
            Some(reason),
        ),
        ExplainOutcome::Answered(text) => {
            if is_refusal(&text) {
                let mut a = by(
                    AnswerStage::DontKnow,
                    Some(large),
                    Serving::default(),
                    attempts,
                );
                a.rejections = rejections;
                return LadderResult {
                    verdict: Verdict::Refused,
                    answered_by: a,
                };
            }
            match verify_explanation(&text, question, excerpts) {
                Ok(citations) => {
                    // The large rung's placement is the router's to report.
                    let mut a = by(
                        AnswerStage::Escalated,
                        Some(large),
                        Serving::default(),
                        attempts,
                    );
                    a.verified = true;
                    a.rejections = rejections;
                    LadderResult {
                        verdict: Verdict::Verified {
                            explanation: text,
                            citations,
                        },
                        answered_by: a,
                    }
                }
                Err(r) => {
                    rejections.push(r);
                    fallback(Degraded::VerificationFailed, attempts, &rejections, None)
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::spec::Chunk;

    fn sc(key: &str, path: &str, line_start: usize, text: &str) -> ScoredChunk {
        let n = text.lines().count().max(1);
        ScoredChunk {
            chunk: Chunk {
                id: 0,
                path: path.to_string(),
                line_start,
                line_end: line_start + n - 1,
                kind: "spec".to_string(),
                key: key.to_string(),
                content_hash: "0".to_string(),
                text: text.to_string(),
            },
            score: 0.8,
        }
    }

    /// 2772-mp9f g1q4: the port excerpt (the enclave's inference port).
    fn port_excerpts() -> Vec<ScoredChunk> {
        vec![sc(
            "Inference endpoint",
            "openspec/specs/inference/spec.md",
            40,
            "### Inference endpoint\nThe forge reaches inference at http://inference:11434/v1.\nThe port is never published to the host.",
        )]
    }

    /// The g1q1 excerpt: the text sits at blob lines 130-131 (the window).
    fn backoff_excerpts() -> Vec<ScoredChunk> {
        let mut text = String::from("### Busy back-off\n");
        for i in 121..130 {
            text.push_str(&format!("filler line {i} about scheduling\n"));
        }
        text.push_str("The lane enters back-off after three consecutive\n");
        text.push_str("failures of the resident model, then retries.\n");
        text.push_str("Busy MUST NOT turn a local turn into a cloud one.");
        vec![sc(
            "Busy back-off",
            "openspec/specs/router/spec.md",
            120,
            &text,
        )]
    }

    fn small() -> Rung {
        Rung {
            name: RUNG_SMALL.to_string(),
            model: "qwen3.5:0.8b".to_string(),
            base: "http://stub/v1".to_string(),
        }
    }

    fn large() -> Rung {
        Rung {
            name: RUNG_LARGE.to_string(),
            model: "qwen3:1.7b".to_string(),
            base: "http://stub/v1".to_string(),
        }
    }

    fn plenty() -> Duration {
        Duration::from_secs(30)
    }

    /// R10 scenario "an invented number is rejected": g1q4 answered with
    /// port 8080 when no excerpt holds 8080.
    #[test]
    fn r10_an_invented_number_is_rejected() {
        let r = verify_explanation(
            "The inference server listens on port 8080.",
            "Which TCP port does the forge use for inference?",
            &port_excerpts(),
        );
        assert_eq!(r, Err(Rejection::InventedToken));
        // The pilot's other invention: a percentage nobody wrote.
        let r = verify_explanation(
            "About 50% of requests go to inference.",
            "Which TCP port does the forge use for inference?",
            &port_excerpts(),
        );
        assert_eq!(r, Err(Rejection::InventedToken));
        // Control: the real port passes.
        assert!(
            verify_explanation(
                "The forge reaches inference on port 11434.",
                "Which TCP port does the forge use for inference?",
                &port_excerpts(),
            )
            .is_ok()
        );
    }

    /// R10 scenario "an inverted rule is rejected": the span says busy MUST
    /// NOT turn a local turn into a cloud one, the explanation answers Yes.
    #[test]
    fn r10_an_inverted_rule_is_rejected() {
        let q = "Can busy turn a local turn into a cloud one?";
        for bad in [
            "Yes, busy can turn a local turn into a cloud one.",
            "Yes.",
            "Busy will turn a local turn into a cloud one.",
        ] {
            assert_eq!(
                verify_explanation(bad, q, &backoff_excerpts()),
                Err(Rejection::InvertedModal),
                "{bad}"
            );
        }
        assert!(
            verify_explanation(
                "No. Busy must not turn a local turn into a cloud one.",
                q,
                &backoff_excerpts()
            )
            .is_ok()
        );
        // MUST flipped the other way.
        let ex = vec![sc(
            "Sign",
            "openspec/specs/x/spec.md",
            1,
            "Every release MUST be signed by the release key.",
        )];
        assert_eq!(
            verify_explanation(
                "No, a release does not need to be signed by the release key.",
                "Must a release be signed?",
                &ex
            ),
            Err(Rejection::InvertedModal)
        );
    }

    /// R10 scenario "a correct answer gets code-attached citations": g1q1
    /// answered "three consecutive failures", the excerpt holds that text at
    /// blob lines 130-131, so the citation is exactly 130-131 and the model
    /// produced no citation text.
    #[test]
    fn r10_a_correct_answer_gets_code_attached_citations() {
        let expl = "The lane backs off after three consecutive failures.";
        let cites = verify_explanation(
            expl,
            "After how many failures does the lane back off?",
            &backoff_excerpts(),
        )
        .expect("faithful answer passes");
        assert_eq!(cites.len(), 1);
        assert_eq!(cites[0].path(), "openspec/specs/router/spec.md");
        assert_eq!((cites[0].line_start(), cites[0].line_end()), (130, 131));
        let key = cites[0].authority().get("key").unwrap();
        assert!(
            expl.contains(key.as_str()),
            "the anchor is the model's own word"
        );
        let rendered = render_with_sources(expl, &cites);
        assert!(rendered.starts_with(expl), "the explanation is not edited");
        assert!(rendered.contains("Sources: openspec/specs/router/spec.md:130-131"));
    }

    /// The pre-2778-rds6 prompt asked the model to cite; a keyless but
    /// faithful explanation used to be discarded (ProseUncited). Now it
    /// verifies on its own words.
    #[test]
    fn r10_a_keyless_faithful_explanation_is_accepted() {
        assert!(
            verify_explanation(
                "It retries after the resident model fails three consecutive times.",
                "When does the lane retry?",
                &backoff_excerpts(),
            )
            .is_ok()
        );
    }

    #[test]
    fn r10_ungrounded_and_unsupported_paraphrases_are_rejected() {
        assert_eq!(
            verify_explanation(
                "The model paraphrased away every section name entirely.",
                "what is key a",
                &[sc("fixture-key-a", "notes.md", 1, "fixture-key-a body a")]
            ),
            Err(Rejection::NoSupport)
        );
        assert_eq!(
            verify_explanation(
                "Quantum flux is managed carefully.",
                "how is quantum flux managed",
                &port_excerpts()
            ),
            Err(Rejection::Ungrounded)
        );
    }

    #[test]
    fn checkable_tokens_cover_paths_flags_ids_and_quotes() {
        let ex = vec![sc(
            "Flags",
            "docs/x.md",
            1,
            "Run `tillandsias-plan pipeline` with --domain spec and TILLANDSIAS_EMBED_ENDPOINT set; see crates/tillandsias-plan/src/pipeline.rs.",
        )];
        let q = "how do I run the pipeline";
        assert!(
            verify_explanation(
                "Run `tillandsias-plan pipeline` with --domain and TILLANDSIAS_EMBED_ENDPOINT; the code is in crates/tillandsias-plan/src/pipeline.rs.",
                q,
                &ex
            )
            .is_ok()
        );
        for bad in [
            "Pass --model to the pipeline.",
            "Set TILLANDSIAS_SYNTH_MODEL first.",
            "Edit crates/tillandsias-plan/src/router.rs.",
            "Run `plan pipeline --fast`.",
        ] {
            assert_eq!(
                verify_explanation(bad, q, &ex),
                Err(Rejection::InventedToken),
                "{bad}"
            );
        }
    }

    #[test]
    fn refusals_are_recognised() {
        assert!(is_refusal("NOT IN EXCERPT"));
        assert!(is_refusal("The excerpts do not say."));
        assert!(!is_refusal("The forge reaches inference on port 11434."));
    }

    /// Every (rung, attempt) the stub explainer was called with.
    type CallLog = std::rc::Rc<std::cell::RefCell<Vec<(String, u8)>>>;

    /// A stub explainer: replies from a script, counting calls per rung.
    fn scripted(
        replies: Vec<(&'static str, ExplainOutcome)>,
    ) -> (impl FnMut(&Rung, u8) -> ExplainOutcome, CallLog) {
        let log = std::rc::Rc::new(std::cell::RefCell::new(Vec::new()));
        let log2 = log.clone();
        let mut it = replies.into_iter();
        let f = move |r: &Rung, attempt: u8| {
            log2.borrow_mut().push((r.name.clone(), attempt));
            let (rung, out) = it.next().expect("no more scripted replies");
            assert_eq!(rung, r.name, "called the wrong rung");
            out
        };
        (f, log)
    }

    const INVENTED: &str = "The inference server listens on port 8080.";
    const FAITHFUL: &str = "The forge reaches inference on port 11434.";
    const Q: &str = "Which TCP port does the forge use for inference?";

    /// R11 scenario "two failures and no larger rung": an invented number is
    /// rejected, retried once on explain-small, then the cited excerpts with
    /// stage excerpts and a typed skip (would-evict-main / does-not-fit /
    /// no-larger-rung), never cached (degraded).
    #[test]
    fn r11_two_failures_and_no_larger_rung_falls_back_to_excerpts() {
        for (esc, reason) in [
            (Escalation::WouldEvictMain, SkipReason::WouldEvictMain),
            (Escalation::DoesNotFit, SkipReason::DoesNotFit),
            (Escalation::None, SkipReason::NoLargerRung),
        ] {
            let (mut call, log) = scripted(vec![
                (RUNG_SMALL, ExplainOutcome::Answered(INVENTED.into())),
                (RUNG_SMALL, ExplainOutcome::Answered(INVENTED.into())),
            ]);
            let r = run_ladder(
                Q,
                &port_excerpts(),
                &small(),
                &esc,
                Serving::default(),
                &mut call,
                &plenty,
            );
            assert_eq!(r.verdict, Verdict::Fallback(Degraded::VerificationFailed));
            assert_eq!(r.answered_by.stage, AnswerStage::Excerpts);
            assert_eq!(r.answered_by.attempts, 2);
            assert!(!r.answered_by.verified);
            assert_eq!(
                r.answered_by.skipped,
                vec![SkippedStage {
                    stage: AnswerStage::Escalated,
                    reason
                }]
            );
            assert_eq!(
                r.answered_by.rejections,
                vec![Rejection::InventedToken, Rejection::InventedToken]
            );
            assert_eq!(log.borrow().len(), 2, "retried exactly once, no escalation");
        }
    }

    /// R11 scenario "escalation succeeds": two failures on explain-small,
    /// explain-large available without evicting, answer from explain-large
    /// with stage escalated and attempts = 3.
    #[test]
    fn r11_escalation_succeeds_when_a_larger_rung_is_available() {
        let (mut call, log) = scripted(vec![
            (RUNG_SMALL, ExplainOutcome::Answered(INVENTED.into())),
            (RUNG_SMALL, ExplainOutcome::Answered(INVENTED.into())),
            (RUNG_LARGE, ExplainOutcome::Answered(FAITHFUL.into())),
        ]);
        let r = run_ladder(
            Q,
            &port_excerpts(),
            &small(),
            &Escalation::Available(large()),
            Serving::default(),
            &mut call,
            &plenty,
        );
        assert!(matches!(r.verdict, Verdict::Verified { .. }));
        assert_eq!(r.answered_by.stage, AnswerStage::Escalated);
        assert_eq!(r.answered_by.rung.as_deref(), Some(RUNG_LARGE));
        assert_eq!(r.answered_by.model.as_deref(), Some("qwen3:1.7b"));
        assert_eq!(r.answered_by.attempts, 3);
        assert!(r.answered_by.verified);
        assert_eq!(
            log.borrow().iter().map(|(_, a)| *a).collect::<Vec<_>>(),
            vec![1, 2, 3],
            "attempt numbers vary the retry seed"
        );
    }

    /// Available, but the tier budget is spent: skipped, typed.
    #[test]
    fn r11_escalation_is_skipped_when_the_budget_is_spent() {
        let (mut call, log) = scripted(vec![
            (RUNG_SMALL, ExplainOutcome::Answered(INVENTED.into())),
            (RUNG_SMALL, ExplainOutcome::Answered(INVENTED.into())),
        ]);
        let r = run_ladder(
            Q,
            &port_excerpts(),
            &small(),
            &Escalation::Available(large()),
            Serving::default(),
            &mut call,
            &|| Duration::from_millis(10),
        );
        assert_eq!(r.verdict, Verdict::Fallback(Degraded::VerificationFailed));
        assert_eq!(r.answered_by.skipped[0].reason, SkipReason::BudgetSpent);
        assert_eq!(log.borrow().len(), 2);
    }

    /// Design 1.2: a refusal is "don't know" and is never escalated.
    #[test]
    fn r11_a_model_refusal_is_dont_know_and_not_escalated() {
        let (mut call, log) = scripted(vec![(
            RUNG_SMALL,
            ExplainOutcome::Answered("NOT IN EXCERPT".into()),
        )]);
        let r = run_ladder(
            Q,
            &port_excerpts(),
            &small(),
            &Escalation::Available(large()),
            Serving::default(),
            &mut call,
            &plenty,
        );
        assert_eq!(r.verdict, Verdict::Refused);
        assert_eq!(r.answered_by.stage, AnswerStage::DontKnow);
        assert_eq!(r.answered_by.skipped[0].reason, SkipReason::ModelRefused);
        assert_eq!(log.borrow().len(), 1);
    }

    /// A timeout falls straight back: no retry inside a spent budget.
    #[test]
    fn r11_a_timeout_falls_back_without_retry() {
        let (mut call, log) = scripted(vec![(RUNG_SMALL, ExplainOutcome::TimedOut)]);
        let r = run_ladder(
            Q,
            &port_excerpts(),
            &small(),
            &Escalation::Available(large()),
            Serving::default(),
            &mut call,
            &plenty,
        );
        assert_eq!(r.verdict, Verdict::Fallback(Degraded::SynthesisTimedOut));
        assert_eq!(r.answered_by.stage, AnswerStage::Excerpts);
        assert_eq!(log.borrow().len(), 1);
    }

    /// R12 scenario "metadata on a first-pass answer": the small explainer
    /// passes on its first attempt on the CPU.
    #[test]
    fn r12_metadata_on_a_first_pass_answer() {
        let (mut call, _log) = scripted(vec![(
            RUNG_SMALL,
            ExplainOutcome::Answered(FAITHFUL.into()),
        )]);
        let serving = Serving {
            device: AnswerDevice::Cpu,
            engine: AnswerEngine::Ollama,
        };
        let r = run_ladder(
            Q,
            &port_excerpts(),
            &small(),
            &Escalation::None,
            serving,
            &mut call,
            &plenty,
        );
        let a = &r.answered_by;
        assert_eq!(a.stage, AnswerStage::Explainer);
        assert_eq!(a.rung.as_deref(), Some(RUNG_SMALL));
        assert_eq!(a.model.as_deref(), Some("qwen3.5:0.8b"));
        assert_eq!(a.device, AnswerDevice::Cpu);
        assert_eq!(a.engine, AnswerEngine::Ollama);
        assert_eq!(a.attempts, 1);
        assert!(a.verified);
        assert!(a.skipped.is_empty());
        // Ids, counts and enums only: no prompt or answer text serialized.
        let json = serde_json::to_string(a).unwrap();
        assert!(
            !json.contains("11434") && !json.contains("inference"),
            "{json}"
        );
        assert_eq!(
            serde_json::to_value(a).unwrap()["stage"],
            serde_json::json!("explainer")
        );
    }
}
