## ADDED Requirements

### Requirement: Every expert answer states its index age and carries a verify instruction

@trace order:2870-3339

Ratified 2026-12-15 by operator: this changes the ratified envelope format.

The cited answer envelope's top-level keys MUST be exactly `answer`,
`citation_root`, `citations`, `confidence`, `freshness` and `verify`.
`freshness` MUST carry exactly `age`, `indexed_at` and `source_commit`.
`age` MUST carry `head_commit`, `days_behind` and `commits_behind`, measured
from `source_commit` to the reader's HEAD. Each count MUST be either a
non-negative integer or a typed `unknown:*` token
(`unknown:age-not-computed`, `unknown:head-unresolved`,
`unknown:source-commit-unknown`, `unknown:source-commit-not-in-history`). It
MUST NOT default to zero.

`verify` MUST be one of two fixed sentences. On an answer it MUST be:
"Before you edit, claim or decide on this, open each cited path:line span (read_file) and confirm it says this; retrieved by a small model, may be stale."
On a refusal it MUST be:
"No answer from Local Experts. Do not guess: find the source with grep_code or find_files, then read it with read_file."

Consumers that parse the envelope MUST tolerate these keys.

#### Scenario: A fresh answer
- **WHEN** an expert answers from an index built at the reader's HEAD
- **THEN** `freshness.age.commits_behind` and `freshness.age.days_behind` are 0
- **AND** `verify` is the answer sentence

#### Scenario: Age cannot be computed
- **WHEN** the source commit is not in the reader's history
- **THEN** the counts are `unknown:source-commit-not-in-history`, never 0

#### Scenario: A refusal
- **WHEN** the expert refuses
- **THEN** `verify` is the refusal sentence
