## ADDED Requirements

### Requirement: R7 — retrieval-only answers for reasoning clients
`tillandsias-plan` SHALL provide a retrieval-only mode that returns the top-k
retrieved chunks, each with a repo-relative path, a line range, the cosine
score and the excerpt, plus `freshness` and `rag_source_commit`, with no
synthesis call. It SHALL be reachable as the expert-serve model id
`retrieve`, as the forge-plan MCP tool `experts_retrieve`, and as
`tellme howto --sources`. Below the refusal floor it SHALL return the typed
`unsupported:` refusal of R3. Its output SHALL be at most 6000 characters.

#### Scenario: no synthesis endpoint
- **WHEN** an embedding endpoint answers and no synthesis endpoint is set
- **THEN** `experts_retrieve` returns cited excerpts
- **AND** no request is sent to any chat-completions endpoint

#### Scenario: out of corpus
- **WHEN** the best score is below the floor for the index's model
- **THEN** the answer begins `unsupported: ` and carries zero excerpts

### Requirement: R8 — refusal floor keyed by embedding model
The refusal floor SHALL be looked up by the served index's `.model` marker.
A model with no calibrated floor SHALL use 0.62 and report
`floor=uncalibrated`. `TILLANDSIAS_RETRIEVE_REFUSAL_FLOOR` SHALL override it.

#### Scenario: Qwen3 index
- **WHEN** the index `.model` is `Qwen3-Embedding-0.6B-GGUF`
- **THEN** the floor applied is that model's row, not nomic's 0.62

### Requirement: R9 — MCP experts resolve the embed endpoint lazily
When `TILLANDSIAS_EMBED_ENDPOINT` is unset at call time, the forge-plan MCP
SHALL derive it with `resolve_embed_endpoint` (lib-embed-endpoint.sh) before
refusing. It SHALL cache a success and re-probe a failure no more often than
every 30 s. It SHALL query with the index's `.model`.

#### Scenario: inference came up after the harness
- **WHEN** the harness started before the inference endpoint answered
- **AND** the endpoint answers now
- **THEN** `spec_answer` and `experts_retrieve` answer without a restart

