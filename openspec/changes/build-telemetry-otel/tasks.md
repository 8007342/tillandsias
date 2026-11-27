# Tasks — build-telemetry-otel

<!-- @trace spec:methodology-accountability -->

`[x]` is built on `work/fable-build-otel` and exercised by a fixture named
beside it. `[ ]` is designed here and not built.

## 1. The span writer (runner)

- [x] 1.1 `crates/tillandsias-plan/src/trace_span.rs`: ids, traceparent parse
      and format, `otlp_line`, `write`, `finish_script`, the `tracing` table.
      Unit tests in the module (4).
- [x] 1.2 `script_run::cli_run` opens the span before any script code;
      `emit_timing` closes it on every exit path.
- [x] 1.3 `child_env::ChildEnv::for_runner` hands a child the span open when it
      starts.

## 2. The shared library

- [x] 2.1 `lib/lua/common/trace.lua`: `span`, `run`, `attr`, `enabled`.
- [x] 2.2 The reader: `read_text`, `read_dir`, `roots`, `critical_path`.

## 3. The gate (build.sh)

- [x] 3.1 `_trace_begin`, `_trace_end`, `_trace_span`, attribute helpers, ids.
- [x] 3.2 Phase spans (`_step`, `_phase_close`); gate-step spans
      (`_gs_exec_step`), with schedule, lane, attempt, CPU and wait; a
      class-selector skip and a memoised gate as cache hits.
- [x] 3.3 `--check`, `--gate-steps` and `--gate-step` open and close the gate's span.
- [x] 3.4 Retention: newest 20 run directories.
- [x] 3.5 Fixture `scripts/lua/test-build-trace-spans.lua`, 8 arms; arms 1, 3 and 4
      fail with the runner and build.sh hooks reverted (run 2026-11-27: spans=0).
- [ ] 3.6 Bind 3.5 as a gate step. BLOCKED on a second regime:
      `check-gate-step-regimes.lua` requires a darwin or msys record on every
      step, and none exists yet. Run the fixture on a Mac, then add
      `scripts/gate-steps.d/423-build-trace-spans.step` (STEP_LUA, STEP_SERIAL
      "runs two nested build.sh --gate-steps gates", STEP_LANES="cargo") with
      the real STEP_SECOND_REGIME line.
- [ ] 3.7 The preflight door, `--ci-full` stages, `--test` and `--install` as tiers.

## 4. More attribution

- [ ] 4.1 cargo: sccache hits and misses per invocation as attributes.
- [ ] 4.2 The litmus runner: one span per litmus test.
- [ ] 4.3 Image builds: one span per image, layer reuse as `cache_hit`.
- [ ] 4.4 One host-name resolver for build.sh, the runner and the timing log.

## 5. Landing contexts

- [ ] 5.1 `scripts/land-queue.sh`: gates run with `TILLANDSIAS_TRACE=1`; one
      `land #N` span and one span per `_lq_mark` phase; queue wait.
- [ ] 5.2 `target/land-queue-logs/<run>/trace-<N>` names each gate's trace directory.
- [ ] 5.3 `scripts/relay-preflight.sh`: one span per `item:`; keep the verdict
      and item lines in the land's run directory.
- [ ] 5.4 Tray and forge launchers export the trace and metrics locations.

## 6. The catalog

- [x] 6.1 `methodology/telemetry-artifacts.yaml`: ten artifacts, the queries,
      the cost budget; registered in `methodology.yaml` and `methodology/catalog.yaml`.
- [x] 6.2 `scripts/lua/check-telemetry-artifact-catalog.lua` and fixture
      `scripts/lua/test-telemetry-artifact-catalog.lua` (8 arms).
- [ ] 6.3 Bind 6.2 as gate steps (429, 431): BLOCKED on a second regime, as 3.6.
      Then widen the scan to files written through a literal path.
- [x] 6.4 Rotate the command-policy audit log (256 MiB, two generations);
      unit test `the_audit_log_rotates_at_its_cap_and_keeps_one_older_generation`.
- [ ] 6.5 Close the five `status: gap` entries: rotate the timing log and the
      expert usage log, prune `target/gate-fallback`, trim the land-queue
      ledgers, keep the relay preflight's output.
- [ ] 6.6 Catalogue the sixteen baseline variables, one entry each.

## 7. Verification still owed

- [ ] 7.1 Feed one recorded file to an OpenTelemetry Collector `otlpjsonfile`
      receiver (in a container, never on the host) and confirm it parses.
- [ ] 7.2 A traced `--check` on darwin (bash 3.2: `printf -v`, `BASH_REMATCH`,
      `BASH_SUBSHELL`, `cksum`).
- [ ] 7.3 A traced gate with `TILLANDSIAS_GATE_STEP_JOBS=6`, to read the pool
      and lanes on the critical path.
