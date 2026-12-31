# spec: expert-serve-grounded-pipeline

<!-- # freshness: auditor=macos-tlatoanis-macbook-air-claude-20260918t210700z date=2026-09-22 verdict=synced scope=full sync of the expert-serve-grounded-pipeline change tree on its acceptance (920-pxg6 task 4.5 accepted 2026-09-20); requirements are the change deltas unmodified -->

## Status

active

## Overview

The grounded expert pipeline is ONE function with two front-ends. Both the
`expert-serve` HTTP endpoint and the `pipeline` CLI arm obtain their answers by
calling it, so a citation rule, a refusal grammar or a freshness frame cannot
drift between the surface a human uses and the surface an agent uses.

Synced from
`openspec/changes/archive/expert-serve-grounded-pipeline-completed-2026-09-22/`
when that change was accepted. The requirements below are its deltas verbatim; the change tree is
archived alongside this sync so the proposal, design and task record stay
readable without being mistaken for live spec.

@trace spec:expert-serve-grounded-pipeline

## Requirements

### Requirement: R1 — one pipeline, two front-ends
<!-- req-id: 44d714f9 -->
The grounded expert pipeline SHALL exist as exactly one function
(`tillandsias_plan::pipeline::run_grounded`), and both the `expert-serve`
HTTP endpoint and the `pipeline` CLI arm SHALL obtain their answers by
calling it. No front-end may carry its own retrieval, synthesis, validation,
or refusal logic.

#### Scenario: CLI and server agree
- **WHEN** the same query, domain, index entry, and endpoint configuration
  are presented to `tillandsias-plan pipeline` and to
  `POST /v1/chat/completions` on `expert-serve`
- **THEN** both produce an envelope from the same `run_grounded` call path —
  the same citations-only-if-used filter, the same typed refusal grammar,
  the same freshness frame

#### Scenario: no divergent copy
- **WHEN** the crate is searched for grounding logic
- **THEN** `run_grounded` is the only function that turns retrieved chunks
  plus model prose into an answer envelope for these front-ends

### Requirement: R2 — retrieval only from the published index
<!-- req-id: d1c502db -->
The pipeline SHALL retrieve exclusively from a published content-addressed
spec-index entry resolved through the 879-gidx ladder
(`spec_index::SpecIndexEntry`), and SHALL refuse — typed, before any model
request — when no usable entry resolves or when the entry holds no chunks in
the requested domain.

#### Scenario: no usable entry
- **WHEN** no rung of the resolution ladder names a directory containing
  `vectors.jsonl`
- **THEN** the pipeline returns `confidence=unsupported` with an
  `unsupported: `-prefixed answer naming the missing index, `citations=[]`,
  and no model endpoint is contacted

#### Scenario: empty domain
- **WHEN** the resolved entry contains chunks, but none whose kind matches
  the requested domain
- **THEN** the pipeline returns the typed refusal naming the domain and the
  entry directory, and no model endpoint is contacted

#### Scenario: arity refusal
- **WHEN** the entry's vector count does not equal its chunk count
- **THEN** loading refuses (the index is stale) rather than retrieving from
  a shifted pairing

### Requirement: R3 — answer or typed refusal, no third state
<!-- req-id: c2f96e3f -->
Every pipeline outcome SHALL be either an envelope whose citations
verifiably support it, or `Envelope::unsupported` with the pinned
`unsupported: <reason>` answer, `confidence=unsupported`, and
`citations=[]`. There SHALL be NO code path that returns raw model prose
without citations — no raw-model fallback under any failure.

#### Scenario: synthesis endpoint dead
- **WHEN** retrieval succeeds but every synthesis request fails or times out
- **THEN** the pipeline returns the CITED retrieval-only digest (keys
  present by construction), never uncited prose and never a crash

#### Scenario: embedding endpoint dead
- **WHEN** the embedding endpoint is unset or unreachable
- **THEN** the pipeline returns the typed refusal naming the embedding gap

#### Scenario: the dichotomy is machine-checkable
- **WHEN** any envelope leaves the pipeline
- **THEN** `confidence != unsupported` implies `citations` is non-empty, and
  `confidence == unsupported` implies the answer starts with
  `unsupported: ` and `citations` is empty

### Requirement: R4 — citations survive only if used
<!-- req-id: 3cea9203 -->
Per-variant envelopes SHALL be built through the `spec::build_envelope`
family, which keeps a retrieved chunk's citation ONLY when the answer prose
actually contains its key; an answer that used no retrieved key SHALL NOT
ship those citations as decoration.

#### Scenario: subset usage
- **WHEN** synthesis over retrieved chunks A and B produces prose that
  mentions only A's key
- **THEN** the envelope carries exactly A's citation, and B's is stripped

#### Scenario: zero usage falls back cited
- **WHEN** synthesis produces prose that mentions no retrieved key
- **THEN** the prose is discarded and the cited retrieval-only digest (whose
  keys are present by construction) is served instead

### Requirement: R5 — freshness from the entry's own frame
<!-- req-id: 22172e43 -->
The envelope's freshness SHALL be built from the resolved index entry: the
`.commit` marker (801-g9nn, hex-validated; the literal `unknown` when the
entry is frameless) as `source_commit`, and the entry's `chunks.jsonl`
mtime as `indexed_at`. Citations SHALL be completed with
`with_default_citation_commit(entry.commit)` BEFORE any emit-path HEAD
stamp. `Freshness::for_corpus` over the process's own checkout SHALL NOT be
used on this path.

#### Scenario: entry commit propagates
- **WHEN** the entry records `.commit` = C and the process's HEAD is H ≠ C
- **THEN** the envelope reports `freshness.source_commit = C` and every
  citation's commit is C, never H

#### Scenario: frameless entry is honest
- **WHEN** the entry records no `.commit`
- **THEN** `freshness.source_commit` is the literal `unknown` — never a
  fabricated sha, never this process's HEAD

### Requirement: R6 — OpenAI-compatible loopback endpoint
<!-- req-id: dd00413b -->
`tillandsias-plan expert-serve` SHALL serve an OpenAI-compatible surface on
127.0.0.1 (default port 11436): `POST /v1/chat/completions` accepting the
model id as the domain selector (all|spec|code|methodology|cheatsheet), in
non-stream and `stream:true` SSE forms (the stream terminated by
`data: [DONE]`), and `GET /v1/models` listing exactly those five ids; any
other route answers 404 with a JSON error body. Refusal envelopes SHALL be
rendered VERBATIM as the completion content with HTTP 200 and
`finish_reason: stop`. The process SHALL serve until stdin EOF (immediate
exit under `</dev/null`), print one pinned line on stderr at start, and
write nothing to stdout.

#### Scenario: completion shape
- **WHEN** a client POSTs `/v1/chat/completions` with `model: "spec"` and a
  user message
- **THEN** the response is `object: "chat.completion"` with
  `choices[0].message.role = "assistant"`, `finish_reason: "stop"`, and a
  top-level `rag_source_commit` equal to the served entry's `.commit`

#### Scenario: streaming shape
- **WHEN** the same request carries `stream: true`
- **THEN** the response is `text/event-stream` whose data frames carry
  `chat.completion.chunk` objects and whose final frame is `data: [DONE]`

#### Scenario: refusal over HTTP
- **WHEN** the pipeline refuses (e.g. no embedding endpoint)
- **THEN** the HTTP status is 200 and `choices[0].message.content` begins
  `unsupported: ` — the typed refusal verbatim, never an HTTP error

#### Scenario: stdin EOF lifetime
- **WHEN** `expert-serve` is started with stdin at EOF
- **THEN** it exits promptly, keeping capability-sweep litmus runs fast

### Requirement: R7 — every project's forge serves Local Experts
<!-- req-id: 2657e7a1 -->
A forge whose project carries neither `crates/tillandsias-plan` nor
`scripts/spec-index-ensure.sh` SHALL still serve expert-serve (order
2657-2i7f). The lane SHALL fall back to the image's `tillandsias-plan`, and
`images/default/forge-expert-corpus.sh` SHALL build the corpus root: links to
the checkout's top-level entries, plus `cheatsheets` pointing at the forge
cheatsheet bundle when the project has none. It SHALL chunk that root, embed
the chunks at the forge's embed endpoint (Lemonade when the launcher set
`TILLANDSIAS_LEMONADE_URL`), and publish them in the spec-index layout under
`FORGE_SPEC_INDEX_ROOT`. expert-serve SHALL validate citations against that
root. The tier/trim/collect Lua scripts SHALL be compiled into the binary and
used when the root has no `crates/tillandsias-plan/lua`.

#### Scenario: a non-tillandsias project
- **WHEN** a Local Models forge starts on a project with no spec-index producer
- **THEN** the lifecycle log shows `ok:expert-corpus:built` (or `fresh`) and
  `expert-serve | starting`, and `tellme howto <question>` answers grounded
  with cheatsheet or checkout citations, or with a typed refusal

#### Scenario: many commits, two index copies
- **WHEN** a corpus change publishes a new index copy, or a forge starts
- **THEN** only the served copy and the one it replaced remain (order
  3121-wbzz), besides a copy still being embedded or replaced within the grace
  period; and with too little free space no build starts, the served copy stays
  and the reason is logged once

### Requirement: R8 — the image's binary serves unless the checkout's crate is newer
<!-- req-id: be25dfec -->
A forge on a project that carries `crates/tillandsias-plan` SHALL serve Local
Experts from the image's `tillandsias-plan` with no cargo invocation unless
the checkout is newer than the commit the image recorded in
`/usr/local/lib/tillandsias/policy-bin/source-commit` (order 2683-3q5h). The
checkout is newer when its last commit under `crates/tillandsias-plan` is not
an ancestor of that commit, when the crate has uncommitted changes, or when no
commit is recorded. A newer checkout SHALL build in the background and SHALL
NOT delay expert-serve, which starts on the image binary; the build installs
into `FORGE_EXPERTS_BIN_DIR` and the cache volume, and the next launch restores
it before serving. `scripts/spec-index-ensure.sh` SHALL choose its binary by the same
rule, through the one module `images/default/lua/plan-image-bin.lua`.

#### Scenario: an unchanged checkout
- **WHEN** a forge starts on a checkout whose plan crate is unchanged since the image's commit
- **THEN** the lifecycle log shows `experts | ready (image)` and `expert-serve | starting`, and cargo is never invoked

### Requirement: R9 — retrieve says whether any hit is relevant, on a floor measured for the index's embedder
<!-- req-id: f6b0bbc2 -->
`experts-retrieve` SHALL embed the query with the query instruction of the
model named by the index's `.model` marker (Qwen3-Embedding takes
`Instruct: …\nQuery: `; documents stay unprefixed), and SHALL judge each
hit's `above_floor` and the answer's coverage on the floors of that model's
`spec::EMBEDDER_FLOORS` row, whose numbers cite a committed labelled
measurement (order 2693-masq:
`openspec/groundtruth/local-experts/floor-calibration-qwen3-embedding.jsonl`,
n=16, and `floor-calibration-qwen3-embedding-0.6b-n52.jsonl`, n=52; the 0.6b
floor 0.55 is PROVISIONAL: it was chosen on the set it is scored on and a
held-out set must confirm it).
When nothing clears the refusal floor, the answer SHALL carry
`relevance.verdict = no_relevant_hit` with a `why` (best score, floor and
its source) and a `remedy` (do not cite; fall back deliberately to code
search), while still listing every scored excerpt.
When any hit clears the per-hit floor, `results` SHALL list the above-floor
hits first, by score descending across tiers, and the below-floor hits after
them (kept, `above_floor: false`); each hit SHALL carry its `tier` (`project`
or `cheatsheet`) and the answer its `ordering`. Scores and floors are not
changed by the ordering (order 2761-kb3f).

#### Scenario: above-floor hits are listed first across tiers
- **WHEN** the project tier is under the floor with hits at 0.464, 0.434, 0.413 and 0.429, and the cheatsheet tier holds 0.657, 0.593, 0.619 and 0.480 (doris's 2026-12-10 replay, Qwen3-Embedding-0.6B, floor 0.55)
- **THEN** result 1 is the 0.657 cheatsheet hit, no below-floor hit precedes an above-floor one, and all eight hits keep their tier

#### Scenario: doris's off-topic link-page hit
- **WHEN** a Qwen3-Embedding index answers a ComfyUI-studio question with `openspec/specs/link-page/spec.md` at 0.46
- **THEN** that hit is `above_floor: false`, coverage is under the `table:qwen3-embedding-0.6b` floor, and `relevance` says `no_relevant_hit` with why and remedy

#### Scenario: an on-topic hit keeps its recall
- **WHEN** the same index answers an on-topic question at 0.589
- **THEN** the hit is `above_floor: true` and `relevance.verdict` is `relevant`

#### Scenario: the 0.6b floor holds on the larger labelled set
- **WHEN** the n=52 labelled set (two corpora, off-topic near misses) is scored at the `table:qwen3-embedding-0.6b` floor (0.55, provisional)
- **THEN** at least 23 of 26 on-topic rows are accepted, at least 25 of 26 off-topic rows are refused, doris's 0.46 is refused, and every named false refusal or false accept is recorded in the data

#### Scenario: a Qwen3-Embedding-4B index has its own measured row
- **WHEN** the index's `.model` is `Qwen3-Embedding-4B-GGUF` (or the ollama tag `qwen3-embedding:4b`)
- **THEN** the floors come from `table:qwen3-embedding-4b` (0.52, provisional: chosen on the scored set, order 2757-29dd, `openspec/groundtruth/local-experts/floor-calibration-qwen3-embedding-4b.jsonl`), not from the 0.6b row nor `default-unmeasured`, and doris's off-topic 0.46 is refused
