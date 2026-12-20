## Why

Experts answers were cited but did not say how old their index was relative to
the reader's HEAD, and nothing in the envelope told a small-model consumer to
read the cited span before acting. Order 2870-3339 adds both. The envelope key
list was ratified as exact, so adding keys is a contract change: the operator
ratified it on 2026-12-15.

## What Changes

- The answer envelope gains a top-level `verify` key carrying one fixed
  instruction sentence (one for answers, one for refusals).
- `freshness` gains `age` = {head_commit, days_behind, commits_behind}; each
  count is an integer or a typed `unknown:*` token.
- The citability litmus tests pin the new exact key lists.

## Impact

- Spec: forge-environment-discoverability (ADDED requirement).
- Code: crates/tillandsias-plan (answer.rs, pipeline.rs, expert_serve.rs).
- Litmus: litmus-plan-answer-envelope-citability.yaml,
  litmus-methodology-path-query-citability.yaml.
- Consumers (forge-plan.sh, project-info.sh) test keys with `has()`, so the
  new keys do not break them.
