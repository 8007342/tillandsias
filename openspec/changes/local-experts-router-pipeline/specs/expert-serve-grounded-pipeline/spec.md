# expert-serve-grounded-pipeline delta

@trace order:2778-66qw, order:2769-8vnf, order:2778-rds6, order:2778-224q, order:2778-q569

## MODIFIED Requirements

### Requirement: R6 — OpenAI-compatible loopback endpoint
`tillandsias-plan expert-serve` SHALL serve an OpenAI-compatible surface on
loopback, addressed by name (`localhost`), default port 11436:
`POST /v1/chat/completions` accepting the model id as the domain selector
(all|spec|code|methodology|cheatsheet|retrieve), in non-stream and
`stream:true` SSE forms (the stream terminated by `data: [DONE]`),
`GET /v1/models` listing exactly those six ids, and `POST /v1/expand`
expanding an excerpt id; any other route answers 404 with a JSON error body.
Refusal envelopes SHALL be rendered VERBATIM as the completion content with
HTTP 200 and `finish_reason: stop`. The process SHALL serve until stdin EOF
(immediate exit under `</dev/null`), print one pinned line on stderr at start,
and write nothing to stdout.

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

#### Scenario: the served ids match this clause
- **WHEN** a litmus compares `GET /v1/models` with the ids named here
- **THEN** both list the same six ids, and the litmus fails on any drift

## ADDED Requirements

### Requirement: R10 — the explainer is never asked to cite; code attaches and verifies citations
The synthesis prompt SHALL NOT instruct the model to cite, and SHALL NOT carry
per-query source keys. After the model answers, deterministic code SHALL attach
to each sentence the excerpt line span(s) that support it, and SHALL reject the
whole explanation when any sentence carries a checkable token (number, unit,
duration, identifier, path, quoted string) found in no excerpt, or inverts a
modal (MUST / MUST NOT / never / at most) of its supporting span. The verifier
SHALL NOT edit the explanation. Citations returned to the caller SHALL be only
those the verifier attached.

#### Scenario: an invented number is rejected
- **WHEN** the explainer answers 2772-mp9f's g1q4 ("Which TCP port...") with "port 8080" and no excerpt contains 8080
- **THEN** the explanation is rejected and is not returned to the caller

#### Scenario: an inverted rule is rejected
- **WHEN** the supporting span says busy MUST NOT turn a local turn into a cloud one and the explanation answers Yes
- **THEN** the explanation is rejected

#### Scenario: a correct answer gets code-attached citations
- **WHEN** the explainer answers g1q1 with "three consecutive failures" and the excerpt holds that text at blob lines 130-131
- **THEN** the answer is accepted and its citation is the span covering lines 130-131, with no citation text produced by the model

### Requirement: R11 — retry once, escalate, then excerpts or don't know
When the explanation fails verification, the pipeline SHALL retry once on the
same rung, then escalate once to the next larger rung that is resident or
loadable without evicting the main lane's model and within the remaining tier
budget, and otherwise SHALL return the cited retrieval-only digest of R3, or a
typed "don't know" when no hit clears the R9 floor. A model refusal SHALL
produce "don't know" with the scored excerpts and SHALL NOT escalate. A
fallback, timed-out or escalation-skipped answer SHALL NOT be cached.

#### Scenario: two failures and no larger rung
- **WHEN** the explanation fails twice on `explain-small` and no larger rung fits beside the main model
- **THEN** the caller receives the cited excerpts with `answered_by.stage = "excerpts"` and `skipped` naming `would-evict-main` or `does-not-fit`

#### Scenario: escalation succeeds
- **WHEN** the explanation fails twice on `explain-small` and `explain-large` is resident
- **THEN** the answer comes from `explain-large` with `answered_by.stage = "escalated"` and `attempts = 3`

#### Scenario: a degraded answer is not cached
- **WHEN** an identical question is repeated after an `excerpts` answer caused by a timeout
- **THEN** the pipeline runs again rather than serving the earlier answer from cache

### Requirement: R12 — one answer, metadata says who answered
Every Experts answer SHALL carry `answered_by` with `stage`
(`explainer|escalated|excerpts|dont_know`), `rung`, `model`, `device`,
`engine`, `attempts`, `verified`, and a typed `skipped` list for stages not
taken. The metadata SHALL carry ids, counts and enums only, never prompt or
answer text.

#### Scenario: metadata on a first-pass answer
- **WHEN** the small explainer passes verification on its first attempt on the CPU
- **THEN** `answered_by` is `{stage: explainer, rung: explain-small, device: cpu, attempts: 1, verified: true}` with the model id and engine

### Requirement: R13 — static-first prompt
The synthesis prompt SHALL be ordered most-stable first: the static per-domain
instruction, then the context pack, then the excerpts, then the question, so
that queries in one domain share a byte-identical prefix up to the excerpts.

#### Scenario: the prefix is reused across questions
- **WHEN** two different questions in the `spec` domain are asked in turn on an engine that reports reused tokens
- **THEN** the second request's reused-prefix count covers at least the instruction and the context pack

### Requirement: R14 — standalone questions; bare follow-ups are concatenated, never rewritten by a model
The Experts tool descriptions (`experts_retrieve`, `spec_answer`,
`methodology_ask`, and the `lemon-experts` agent) SHALL tell the caller to send
a standalone question naming the file, requirement or symbol. When a request
carries more than one user turn and the last is a bare follow-up, the server
SHALL retrieve on the previous user question concatenated with it. No model
SHALL rewrite the query.

#### Scenario: a bare follow-up
- **WHEN** a request carries "How does the router back off when busy?" then "and where is that set?"
- **THEN** retrieval runs on both questions concatenated, and no chat model is called before retrieval

#### Scenario: the guidance is in the tool description
- **WHEN** an agent lists the forge-plan MCP tools
- **THEN** the descriptions of `experts_retrieve` and `spec_answer` say to send a standalone question
