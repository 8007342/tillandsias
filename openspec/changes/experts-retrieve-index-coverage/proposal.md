## Why

Order 2934-qdpy indexes the whole project, roughly tripling the chunk count; a
full CPU embed of a big repository takes hours. Order 2937-xdxy (coordinator
2026-12-17: project embedding never blocks) serves the existing tiers at once
and embeds the project tiers in the background. While that runs, an
experts_retrieve answer is drawn from a partial index, and the agent must be
told which directories are not indexed yet, or it reads "no hit" as "not in
the project".

The experts_retrieve envelope's key set is a ratified format
(answer-envelope-verify-and-age, ratified by the operator 2026-12-15), so
adding a key is a contract change. **Pending operator review.**

## What Changes

- experts_retrieve's envelope gains an OPTIONAL top-level `index_coverage`
  string, present ONLY while the project queue is partially embedded, e.g.
  `lib partial 412/1290, test pending`: each top-level directory not yet
  complete, `partial <done>/<total>` or `pending`.
- Absent once complete and for every index without a project queue: a
  complete answer is byte-identical to the envelope before this change.

## Impact

- Spec: forge-environment-discoverability (ADDED requirement).
- Code: crates/tillandsias-plan (project_embed.rs, spec_index.rs,
  pipeline.rs `with_index_coverage`, expert_serve.rs cache revision).
- Consumers (forge-plan.sh, project-info.sh) test keys with `has()`; an
  unknown optional key does not break them.
