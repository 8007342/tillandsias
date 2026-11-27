# Design — build-telemetry-otel

<!-- @trace spec:methodology-accountability -->

## 1. Context

- `plan/issues/opentelemetry-evaluation-2026-08-11.md` (682-x8df) declined the
  OTel SDK, collector and metrics pipeline. Its four invariants bind this
  design: best-effort by construction, no Python, append-only per-host records
  that fold in any order, no egress.
- The homegrown rungs stay: `timing:` (682-emvg), `flow:` (682-epud), `mcp:`
  (682-m8ek), read by `scripts/cycle-metrics.sh`.
- `plan/issues/blind-design-2026-11-11/events-design-design.md` gives the
  runtime plane (tray, forges, hub) its own typed events and says full tracing
  is a non-goal there. This change is the BUILD plane: gates, landings and
  scripts on a development host. The two share one rule, taken from that
  design: no free text in a typed record.
- Hosts are Fedora Silverblue: nothing is layered, no daemon is added, and
  every tool this uses (bash, printf, cksum, date, the plan binary) is already
  on the host or in the builder toolbox.

## 2. Decisions

| # | Decision | Reason |
|---|---|---|
| D1 | Write the OTLP JSON encoding by hand; use no OTel SDK and no exporter | 682-x8df Q2: an SDK brings a runtime and a failure surface to replace a `printf`. The encoding is small and stable. |
| D2 | One span = one line = one `ExportTraceServiceRequest` | A line is immutable and self-describing, so files union and fold in any order (682-x8df Q5), a torn line damages one span, and an `otlpjsonfile` receiver can read the file unchanged if a consumer ever exists. |
| D3 | Off unless `TILLANDSIAS_TRACE=1` or `TILLANDSIAS_TRACE_DIR` is set; no fallback path | The timing log's shared `/tmp` fallback split logs and evicted steps (1204-3s2s, 1966-ubsw). A writer with nowhere to write writes nothing. |
| D4 | Context crosses a process boundary in one variable, `TILLANDSIAS_TRACE_PARENT`, in W3C traceparent form | It is in the project namespace, so `child_env` step 2 already passes it to every door child; the standard `TRACEPARENT` name would be dropped by the fail-closed child environment. |
| D5 | The runner records each script's span; the Lua library records spans inside a script | Every script is covered with no edit to any script. The library is for the phases a script author wants to see. |
| D6 | Attributes are a closed shape | A trace is read into reports and agent context. No command line, environment value or output can enter it. |
| D7 | The report ranks the critical path, not the largest duration | Pool and lanes: only the chain that decided the end is worth shortening. |
| D8 | Every telemetry file is declared in one catalog and a guard refuses an undeclared writer | An 8.3 GiB log with no owner. |
| D9 | The first slice is opt-in | 310 gate steps and a land queue run on this path daily; a default-on change is the operator's call (Q1). |

## 3. The trace model

```
gate <tier>                         kind=gate        build.sh, written at exit
├─ <phase name>                     kind=phase       build.sh _step … _phase_close
│  └─ gate-step NNN-x.step          kind=gate-step   build.sh _gs_exec_step
│     └─ script-run <name>          kind=script-run  tillandsias-plan script run
│        ├─ <library span>          trace.span / trace.run in the script
│        │  └─ script-run <nested>  a runner the script started
│        └─ gate <tier>             a nested build.sh a fixture started
└─ <phase name> …
```

- **Serial loop**: each gate step has its own phase; the step's span is that
  phase's child.
- **Pool and lanes**: the workers are subshells of one phase in the main shell;
  their steps are that phase's children and overlap in time. A worker holds a
  copy of the open phase and never closes it (`BASH_SUBSHELL`).
- **A gate killed before its exit trap** leaves phases and steps with no root.
  The reader gathers them under a synthetic `(unrecorded parent)` root, so the
  gate that died at minute 20 is still readable.
- **Ids.** `$RANDOM` inside `$(…)` does not advance the caller's sequence and
  pool workers fork with the same one, so build.sh builds ids with `printf -v`
  in the calling shell and starts a step's id with the CRC of its file name.
  The runner hashes the clock, its pid and a counter with a per-process random
  seed.

## 4. Attributes

Resource (per line): `service.name=tillandsias-build`, `host.name`, `os.type`,
`tillandsias.run_id` (the gate's 1915-gtph run id, joining spans to `timing:`
rows).

| key | on | meaning |
|---|---|---|
| `tillandsias.kind` | all | `gate`, `phase`, `gate-step`, `script-run`, `process` |
| `tillandsias.tier` | gate, phase, gate-step | `check`, `gate-steps`, `gate-step` |
| `tillandsias.step` | gate-step | the step file name |
| `tillandsias.runner` | gate-step | `lua` or `bash` |
| `tillandsias.script` | gate-step, script-run | the script |
| `tillandsias.schedule` | gate-step | `serial`, `pool`, `lane`, `exclusive` |
| `tillandsias.lane` | gate-step | the lane, when scheduled in one |
| `tillandsias.attempt` | gate-step | 2 for a host-state retry (1765-q7rg) |
| `tillandsias.cache_hit` | gate, gate-step | true when nothing ran because nothing changed: a memoised gate, or a step the class selector skipped (2118-tnut) |
| `process.exit_code` | gate, gate-step, script-run, process | |
| `tillandsias.verdict`, `tillandsias.verdict_head` | script-run | `script_run::classify`'s closed kind, and the verdict line's first token |
| `tillandsias.wall_ms` | all but library spans | wall clock |
| `tillandsias.work_ms` | phase | time inside `_run` (785-ibu9) |
| `tillandsias.cpu_ms` | phase, gate-step, script-run | user + system CPU of the span's processes |
| `tillandsias.wait_ms` | phase, gate-step, script-run | `max(0, wall − cpu)` |
| `tillandsias.spans_dropped` | script-run | spans this run could not write |

**wait versus cpu.** `wait_ms` is wall clock no process of the span spent on a
CPU: I/O, a lock (the shared-target lock, a lane), a sleep, a poll, or a host
busy with another gate. It is the 839-veey "waited" flag as a number. Limits,
stated so the number is not over-read: parallel children make CPU exceed wall
and the wait is then 0; build.sh reads CPU with the `times` builtin at
centisecond resolution; CPU is absent, not zero, where it cannot be read.

**Not yet recorded** (tasks 4.x): cargo's own cache state (sccache hits and
misses per invocation), the litmus runner's per-test spans, podman image-build
layer reuse. Each becomes an attribute or a child span under the same model.

## 5. Files

`target/trace/<run id>/gate.otlp.jsonl` (build.sh) and `script.otlp.jsonl`
(every runner), `target/trace/latest` (the newest run's name). Each append is
one `write` of one line under `O_APPEND`. The newest 20 run directories stay
(`TILLANDSIAS_TRACE_KEEP`). A span is about 600 bytes; a 320-step gate writes
under 1 MiB. Lifecycle of these and of every other telemetry file:
`methodology/telemetry-artifacts.yaml` (§8).

## 6. The report

`trace-report.lua` reads every `*.otlp.jsonl` in one trace directory through
`common.trace.read_dir`, picks the gate's span, and walks the critical path
(`common.trace.critical_path`): from a span's end, the child that ended last;
then the child that ended last before that one started, preferring the same
lane when two end within 250 ms; back to the span's start. Time no chosen
child covers is the span's own. By default gate steps are reported whole;
`--deep` opens them to the scripts and processes inside. The ten largest rows
are printed with wall, CPU, wait and share of the gate; the largest gate steps
that ran beside the path are listed as off-path. `--summary` prints count, p50,
p90 and max per tier over the gates a checkout still holds, with memoised gates
counted apart.

The walk is a time-adjacency heuristic, not a scheduler replay: where two
lanes hand over within the same 2 ms it can name either. It needs no
knowledge of the scheduler, so it keeps working when the scheduler changes.

## 7. Land-queue and relay phases (designed, not built)

`scripts/land-queue.sh` already marks its phases (`_lq_mark`:
`timing:land-queue:#N:<phase>=<s>s`; `_lq_phase`). Each becomes a span
`land-queue <phase>` with `tillandsias.kind=land-phase`, `tillandsias.pr`,
`tillandsias.train`, under one `land #N` span per candidate; the queue exports
`TILLANDSIAS_TRACE=1` and its own `TILLANDSIAS_TRACE_PARENT` to the gate it
starts, so the gate's trace hangs under the land's. The queue writes
`target/land-queue-logs/<run>/trace-<N>` naming the gate's trace directory.
`scripts/relay-preflight.sh` does the same per `item:` line. Queue wait (time
a candidate sat before its gate started) is the first number this adds that no
record carries today. These are tasks 5.x and are deliberately not in the
first slice: the queue was running while this was written, and it evicts on
any unit whose environment changes (an override on one unit evicted two PRs).

## 8. The artifact catalog

`methodology/telemetry-artifacts.yaml`, under `methodology/` so the existing
methodology expert answers it by key path with a citation and no new tool.
Per artifact: `what`, `path`, `env`, `writers`, `readers`, `lifespan`,
`location`, `retention`, `rotation`, `size_cap`, `sensitivity`, `removed_by`,
`status` (`enforced` or `gap` with the missing piece). `queries` holds the
questions an agent asks ("where are the spans for land N", "what is the gate
p50 this week") with the command that answers each. `cost_budget` states the
per-step budget (15 ms traced, measured 6 ms; nothing spawned untraced).

`check-telemetry-artifact-catalog.lua` holds the tree to it: every entry
complete and inside the vocabulary; every writer variable (`TILLANDSIAS_*`
ending `_LOG`, `_LOGDIR`, `_LOG_DIR`, `_TRACE_DIR`, `_FALLBACK_DIR`) the `env`
of an entry, in the shrink-only `uncatalogued_baseline`, or in `not_writers`
with a reason. The scan is `git grep` over `build.sh scripts crates images
lib`, with the suffix judged in Lua on the whole name (BSD regcomp has no
`\b`). Its limit: a file written through a hard-coded path with no variable is
not seen; the catalog lists the known ones and task 6.3 widens the scan.

The first catalog has ten entries, five of them `gap`, and sixteen writer
variables in the baseline. That is the honest starting state, not a finished
one.

## 9. Risks

- **A hook changes a gate.** Every hook is behind one test of `_TRACE_ID` or
  `TILLANDSIAS_TRACE_DIR`; fixture arms 2 and 5 pin that off writes nothing.
- **Disk.** Bounded by count; the catalog states the cap.
- **Two clocks.** build.sh writes milliseconds, the runner nanoseconds; the
  reader allows 2 ms of slack between a child's end and its parent's.
- **host.name differs** between build.sh inside the builder toolbox (`toolbx`)
  and the runner (the real name) unless `TILLANDSIAS_HOST_ID` is exported. The
  same split exists in the timing log (1915-gtph). Task 4.4.
- **A trace parent is per process.** A child is parented to the span of the
  door that started it, so two doors started from different processes hand
  their children different values of `TILLANDSIAS_TRACE_PARENT`. The first
  traced gate found the one test that compared two doors' child environments
  value for value (`lua_proc::managed_script::two_doors_one_answer`); it now
  runs both doors untraced. A fixture that compares environments does the same.
- **Old plan binary.** A resolved binary without `tracing` runs scripts
  unchanged; `common.trace` treats a missing table as off.

## 10. Sources

- OTLP JSON encoding and the OTLP file format (JSON Lines of export requests):
  <https://opentelemetry.io/docs/specs/otlp/> and
  <https://opentelemetry.io/docs/specs/otel/protocol/file-exporter/>. Used from
  memory of the specification; the field names in `trace_span.rs`
  (`resourceSpans`, `scopeSpans`, hex ids, decimal-string nanoseconds and
  integers, status code 1/2) should be checked against a collector's
  `otlpjsonfile` receiver before any external consumer relies on them (task 7.1).
- W3C Trace Context, traceparent: <https://www.w3.org/TR/trace-context/>.
- OpenTelemetry semantic conventions (`service.name`, `host.name`, `os.type`,
  `process.exit_code`): <https://opentelemetry.io/docs/specs/semconv/>, already
  a provenance source of `spec:methodology-accountability`.
