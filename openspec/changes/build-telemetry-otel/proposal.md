# Proposal — build-telemetry-otel

<!-- @trace spec:methodology-accountability -->

Companions: `design.md` (the model and the decisions), `tasks.md` (what is
built, what is left), `specs/methodology-accountability/spec.md` (the delta).
Code is cited by symbol, never by line.

## Why

Operator, 2026-11-27: "Our infra had some specs and plans for OpenTelemetry,
can we start implementing some of that even in our builds? Lua shared libs
should take care of the cross-cutting concerns. We would love to find
bottlenecks and tackle them as we find them."

Three things make today's timing telemetry unable to answer "what should we
make faster":

1. **It ranks by duration, and the gate is parallel.** Since the step pool
   (2155-gpar) and lanes (2156-glan) a gate step that runs beside a longer one
   costs the gate nothing. The `timing:` line's `slowest=` names the largest
   number; the bottleneck is the chain of steps that decided when the gate
   ended. Flat `{step, duration_ms}` records carry no start time and no parent,
   so that chain cannot be computed from them.
2. **Nothing connects a step to what ran inside it.** A gate step's record and
   the `script-run` record of the Lua script it ran share at most a run id.
   Which script, which child process, how much was waiting — not recoverable.
3. **The files themselves have no declared lifecycle.**
   `.cache/metrics/command-policy-audit.jsonl` was 8.3 GiB on macuahuitl on
   2026-11-27, unbounded; three more logs were over 60 MiB. Nothing says who
   reads a file, how long it lives or what removes it.

## What changes

- **Spans, in the OpenTelemetry shape, written to local files.** The gate, each
  phase, each gate step and every Lua script run become spans with a trace id,
  a span id, a parent, start and end times, a status and attributes (step,
  tier, host, runner, schedule, lane, cache hit, exit code, wall, CPU, wait).
  One span is one OTLP-JSON line. There is no SDK, no collector, no exporter
  thread and no network.
- **A shared Lua library, `lib/lua/common/trace.lua`,** for the spans inside a
  script and for reading traces back; the runner gives it a small `tracing`
  table and records the script's own span itself.
- **A report, `scripts/lua/trace-report.lua`,** that prints the critical path
  of one recorded gate and the ten largest steps on it, and a per-tier
  p50/p90 summary of the gates a checkout still holds.
- **A catalog, `methodology/telemetry-artifacts.yaml`,** declaring for every
  file the system writes about its own work: what it is, writers, readers,
  lifespan, retention, rotation, size cap, sensitivity, location and what
  removes it. It is answerable through the methodology expert
  (`methodology_path`) with no new tool. A guard refuses a writer with no
  entry.
- **A rotation for the command-policy audit log**: 256 MiB, two generations.

## What this reverses, and what it keeps

`plan/issues/opentelemetry-evaluation-2026-08-11.md` (682-x8df) DECLINED
OpenTelemetry for v0.6. Its reasons were about the SDK, the collector and the
metrics pipeline, and every one of them still holds and is honoured here:

| 682-x8df objection | This change |
|---|---|
| OTLP to a collector is network egress the enclave forbids | No endpoint. Files only. |
| The SDK needs a language runtime; Python is forbidden | No SDK. `printf` in build.sh, `serde_json` in the runner that already exists, Lua in the library. |
| The file exporter is experimental | We do not use an exporter. We write the OTLP JSON *encoding*, which is the stable part. |
| Trace context is overhead we would not query | The pool and lanes changed this: parent and start time are exactly what the critical path needs. |
| OTel metric temporality fights the per-host fold | Spans only. No OTel metrics. Each span line is immutable and self-describing, so a union of files folds in any order. |
| It must run beside the JSONL logs, never replace them | It does. `timing:` and cycle-metrics.sh are untouched. |

What the decision record asked for before reconsidering was an external
consumer, a sanctioned egress path and a stable file exporter. None of those is
claimed. What changed is the question: the homegrown records cannot produce a
critical path, and the operator asked for one.

## Impact

- `build.sh`: `_trace_*` functions, and hooks in `_step`, `_phase_close`,
  `_gs_one`, `_gs_exec_step`, the pool and lane workers, the check trap and the
  `--gate-steps` door. All return at their first test when tracing is off.
- `crates/tillandsias-plan`: new `trace_span.rs`; `script_run.rs` opens and
  closes the run's span; `child_env.rs` hands a child the span open when it
  starts; `command_policy.rs` rotates the audit log.
- New: `lib/lua/common/trace.lua`, `scripts/lua/trace-report.lua`,
  `scripts/lua/check-telemetry-artifact-catalog.lua`, two fixtures,
  `methodology/telemetry-artifacts.yaml`.
- Off by default. `TILLANDSIAS_TRACE=1 ./build.sh --check` records one gate.
