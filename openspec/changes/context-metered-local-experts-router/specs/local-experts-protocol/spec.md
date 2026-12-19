## ADDED Requirements

### Requirement: TRI-1 — Experts retrieve with cites and a floor
experts_retrieve SHALL return at most k (<= 6) excerpts, each carrying path, line
range, score and content sha, or REFUSE(below_floor) when the top score is below the
per-embedder floor.

### Requirement: TRI-2 — Delegation is bounded, one-way and checkable
`/v1/delegate` SHALL accept only excerpt ids or explicit slices, SHALL enforce the
profile's delegate budget (answering over_budget, never truncating silently),
SHALL give the local model no tools except a read-only experts_retrieve, and MUST
NOT call any cloud endpoint. Output SHALL list the excerpt ids it used.

#### Scenario: cloud asks a host without local chat
- **WHEN** delegate_local would be called with local_chat=false
- **THEN** the tool does not exist (CAP-2), and the router answers not-available if it
  is reached directly

### Requirement: TRI-3 — Feedback is recorded, never auto-applied
experts_feedback SHALL produce a curated event. Floors and ranking SHALL change only
by commit with `litmus-experts-accuracy` green.
