<!-- @trace spec:methodology-accountability -->
# methodology-accountability — delta for build-telemetry-otel

Design: `openspec/changes/build-telemetry-otel/design.md`.

## ADDED Requirements

### Requirement: Build work is recorded as OTel-shaped spans in local files

When tracing is on, the gate SHALL record itself, each phase, each gate step
and every Lua script run as a span carrying a 32-hex trace id, a 16-hex span
id, the parent span id, start and end times in unix nanoseconds, a status and
attributes. Each span SHALL be written as one line holding one OTLP-JSON
`ExportTraceServiceRequest`, appended to a file under the trace directory.
Tracing SHALL NOT open a socket, start a process that outlives the gate, or
require any package the host does not already have.

#### Scenario: A traced gate records the gate, its steps and their scripts

- **WHEN** `build.sh --gate-steps <root>` runs with `TILLANDSIAS_TRACE_DIR` set
  over a root holding one shell step and one Lua step
- **THEN** `gate.otlp.jsonl` holds one span with `tillandsias.kind=gate` and one
  span with `tillandsias.kind=gate-step` per step
- **AND** `script.otlp.jsonl` holds the Lua step's `script-run` span whose
  parent is that step's span id
- **AND** every span carries the same trace id

#### Scenario: Tracing is off unless asked for

- **WHEN** neither `TILLANDSIAS_TRACE=1` nor `TILLANDSIAS_TRACE_DIR` is set
- **THEN** no span file is written anywhere
- **AND** the gate's output and exit code are what they were before this change

#### Scenario: A nested run joins its parent's trace

- **WHEN** `tillandsias-plan script run` starts with `TILLANDSIAS_TRACE_DIR` set
  and `TILLANDSIAS_TRACE_PARENT=00-<trace id>-<span id>-01`
- **THEN** its span carries that trace id and that span id as its parent

### Requirement: Telemetry never changes what it measures

Recording a span SHALL NOT change a step's output, verdict or exit code. A span
that cannot be written SHALL be dropped and counted; the count SHALL be
recorded on the writing run's own span as `tillandsias.spans_dropped`.
A traced gate step SHALL cost at most 15 ms of wall clock for its telemetry,
and an untraced one SHALL start no process for it.

#### Scenario: A failing span body still raises

- **WHEN** a script calls `trace.span("x", fn)` and `fn` raises
- **THEN** the span is written with status code 2
- **AND** the error reaches the caller unchanged

### Requirement: Span attributes are a closed shape

An attribute key SHALL match `[a-z0-9_.]` and be at most 64 bytes. A string
value SHALL be cut at 256 bytes. No span SHALL carry a command line, an
environment value or a step's output. A span with a key outside the shape
SHALL be dropped and counted.

#### Scenario: A free-text key drops the span

- **WHEN** a script emits a span with the attribute key `Free Text`
- **THEN** the span is not written
- **AND** the script's own span carries `tillandsias.spans_dropped`

### Requirement: The bottleneck report ranks the critical path

`scripts/lua/trace-report.lua` SHALL read one trace directory and print the
critical path of the gate: from the end of a span, the child that ended last,
then the child that ended last before that one started, back to the span's
start. It SHALL rank the spans on that path by the wall clock each held and
print the ten largest with wall, CPU and wait. A step that ran beside the path
SHALL be listed as off-path, never ranked on it.

#### Scenario: The longest step is not the bottleneck

- **WHEN** a recorded gate ran a 60 s step then a 40 s step in one lane, beside
  a 90 s step then a 5 s step in another
- **THEN** the report ranks the 60 s step first and the 40 s step second
- **AND** names the 90 s step off-path

#### Scenario: A trace with no span is not an empty green

- **WHEN** the trace directory holds no parseable span
- **THEN** the report prints `could-not-run:trace-report` and exits 3

#### Scenario: A damaged line is counted

- **WHEN** one line of a trace file does not parse
- **THEN** the report answers from the rest and prints `dropped=1`

### Requirement: Every telemetry file has a declared lifecycle

`methodology/telemetry-artifacts.yaml` SHALL declare, for every file the system
writes about its own work: what it is, its path, the variable that places it,
its writers, its readers (agent, coordinator, report, operator, gate), its
lifespan (per-step, per-gate, per-land, per-forge, per-host-rolling,
durable-ledger), its retention, rotation and size cap, its sensitivity (none,
pii-possible, credential-possible), its location (checkout-cache,
checkout-target, xdg-state, forge-tmpfs, tmpdir, ledger) and what removes it.
An entry whose declared lifecycle the code does not yet implement SHALL say
`status: gap` and name what is missing. The catalog SHALL be answerable through
the methodology expert by key path, with a citation.

#### Scenario: A new writer with no entry is refused

- **WHEN** a file under `build.sh`, `scripts/`, `crates/`, `images/` or `lib/`
  names a `TILLANDSIAS_*` variable ending `_LOG`, `_LOGDIR`, `_LOG_DIR`,
  `_TRACE_DIR` or `_FALLBACK_DIR`
- **AND** no catalog entry names it as its `env`, and it is in neither
  `uncatalogued_baseline` nor `not_writers`
- **THEN** `check-telemetry-artifact-catalog.lua` prints
  `uncatalogued-writer:<NAME>` and exits 1

#### Scenario: An incomplete entry is refused

- **WHEN** an entry lacks `retention`
- **THEN** the guard prints `incomplete:<artifact>:retention` and exits 1

#### Scenario: The baseline only shrinks

- **WHEN** `uncatalogued_baseline` names a variable the tree no longer carries
- **THEN** the guard prints `baseline-stale:<NAME>` and exits 1

#### Scenario: The catalog answers by key

- **WHEN** an agent asks `methodology_path
  telemetry_artifacts.artifacts.command_policy_audit.rotation`
- **THEN** the answer is that key's text with its file and line range

### Requirement: The command-policy audit log is bounded

The command-policy audit log SHALL be rotated when it reaches its cap (default
256 MiB, `TILLANDSIAS_POLICY_AUDIT_MAX_BYTES`): the live file is renamed over
`<name>.1` and a new one starts, so at most two generations exist. A value of 0
SHALL turn rotation off. A rotation that fails SHALL NOT prevent the record
from being appended.

#### Scenario: The log rotates at its cap

- **WHEN** the audit log holds its cap or more and a decision is recorded
- **THEN** the old content is at `<name>.1` and the live file holds the new record

### Requirement: Landing contexts record traces without setup

The land queue and the relay preflight SHALL run their gates with tracing on
and SHALL record, in the land's run directory, the trace directory of each
candidate's gate, so that the spans of a land can be found from its number. The
tray and forge launchers SHALL export the trace and metrics locations a forge
writes to, so that no agent sets a path by hand.

#### Scenario: The spans of a land are found from its run directory

- **WHEN** the land queue gates candidate N
- **THEN** `target/land-queue-logs/<run>/trace-<N>` names that gate's trace directory
