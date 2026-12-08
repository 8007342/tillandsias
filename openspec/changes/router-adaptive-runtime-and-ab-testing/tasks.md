## Lane A — decision spans and param trace (PR 1; yoga metrics, yolanda router)

- [ ] A.1 Add `router.decision` closed schema to `crates/tillandsias-metrics/src/curated.rs`; size test < 2048 bytes; text-field and unknown-field refusal tests
- [ ] A.2 Add `param_sets` to `images/default/local-models-roles.json`; canonical form + 12-hex sha256 id in router and a Rust twin with a shared fixture
- [ ] A.3 Check that `lemonade-lane.sh` resident list matches role-map param_sets (Lua/Rust check, no new .sh/.py)
- [ ] A.4 Router emits `router.decision` per turn (fire-and-forget, off the response path); NDJSON local file fallback when socket absent
- [ ] A.5 Litmus `litmus-router-decision-span.yaml`: exit criteria A1–A3 (fail on today's code)

## Lane B — hints, session layer, classifier slot (PR 2; yolanda) — absorbs 2708-6y8m

- [ ] B.1 Hint envelope `x-tillandsias-hint-<name>: v;src=;at=`; drop unsourced hints
- [ ] B.2 Minutes-scale sample (≥5 min) + warmth/PSI/power events; no sub-minute wake
- [ ] B.3 Workload descriptor (lane, CLASS-1 class, in-flight, ctx tokens) into the decision context
- [ ] B.4 Session tuning layer in memory; layer digests in spans
- [ ] B.5 Experiment arm assignment hash(session, exp); flag `TILLANDSIAS_ROUTER_EXPERIMENTS`; classifier chooser arm (flag-off)
- [ ] B.6 Litmus `litmus-router-runtime-hints.yaml`: 2708-6y8m criteria verbatim + B5

## Lane C — tray durable layers and verdicts (PR 3; memo tray/warmth, yoga metrics)

- [ ] C.1 Tuning store in tray state dir (project/host), refuse files without verdict_id/expiry; read-only mount into forge
- [ ] C.2 `tillandsias metrics-verdict <exp>`: session-level bootstrap (10k, seeded), min-sample, guardrails, contamination
- [ ] C.3 Promotion writes durable tuning; rollup gains verdict counts (counts-only allowlist)
- [ ] C.4 warmth feeds warm/cold_load_ms; load_admission applies only pinned param_sets
- [ ] C.5 Litmus `litmus-router-ab-verdict.yaml`: exit criteria C1–C3

## Lane D — live measurement (doris, evidence only)

- [ ] D.1 Run `np4-kvu-qwen3-4b` on doris to verdict; record regime (host class, driver, Lemonade version)
- [ ] D.2 Report contamination rate and whether Lemonade reports effective args (params_source)
