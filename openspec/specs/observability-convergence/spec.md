<!-- @trace spec:observability-convergence -->
<!-- # freshness: auditor=linux-macuahuitl-fable5-20260825t195813z date=2026-08-25 verdict=updated scope=standing FRESHNESS audit (order 372; freshness-next draw, seed=20260825). LIVE — traced from crates/tillandsias-metrics/src/dashboard.rs, crates/tillandsias-headless/src/main.rs and the convergence dashboard scripts; requirements re-read and still describe the delivered metric surface. UPDATED because nine example/verification paths referenced the retired src-tauri/ tree (pre-crates architecture): corrected to crates/ so a reader reproducing the Verification section runs commands that can match real files; no requirement semantics changed. -->

# observability-convergence Specification

## Status

active

## Purpose

Track alignment between OpenSpec specs and runtime implementation via instrumented metrics. Measure code coverage of spec requirements, spec→code→trace traceability, and convergence toward spec intent. Enable data-driven decisions about spec completeness and implementation gaps.

This spec ensures:
- Specs have measurable implementation coverage
- Traces create observable links from code to spec
- Metrics feed back into prioritization
- Convergence is visible (not invisible drift)

## Requirements

### Requirement: Spec coverage metrics
<!-- req-id: d14e341e -->

Each spec requirement MUST have an associated implementation marker and coverage metric.

#### Scenario: Requirement implementation count
- **WHEN** a spec has 10 Requirements
- **THEN** the tray MUST calculate how many are referenced by `@trace spec:<name>` in the codebase
- **AND** MUST compute coverage = (traced_requirements / total_requirements) * 100
- **AND** MUST log `spec = "<name>", coverage_percent = 75, traced_requirements = 7, total_requirements = 10`

#### Scenario: Zero coverage spec
- **WHEN** a new spec is written but not yet implemented
- **THEN** coverage MUST be 0%
- **AND** the spec MUST be flagged as `status: draft` or `status: active` but not yet merged
- **AND** the tray MUST NOT measure coverage until first implementation lands

#### Scenario: 100% coverage achieved
- **WHEN** all requirements in a spec have `@trace` annotations in the codebase
- **THEN** coverage MUST be 100%
- **AND** the tray MUST emit an event `spec_converged = true, spec_name = "<name>"`
- **AND** the spec MUST be considered "locked" (further changes unlikely)

### Requirement: Trace cardinality and completeness
<!-- req-id: b67a8e60 -->

Traces MUST be counted and validated to ensure they cover the spec they reference.

#### Scenario: Trace count per spec
- **WHEN** counting all `@trace spec:<name>` annotations in the codebase
- **THEN** the tray MUST log `spec = "<name>", trace_count = 42, trace_locations = ["crates/tillandsias-headless/src/main.rs:123", ...]`
- **AND** traces MUST be grouped by file and function

#### Scenario: Dead trace detection
- **WHEN** a trace references a spec that no longer exists
- **THEN** the tray MUST log `dead_trace = true, spec = "<name>"` with file/line
- **AND** MUST emit a warning (non-blocking) during startup

#### Scenario: Untraced code in spec-implementing module
- **WHEN** a file is known to implement a spec but lacks `@trace` markers
- **THEN** the tray SHOULD suggest adding traces via a lint-style message
- **AND** SHOULD track `untraced_implementation_risk = true` for that spec

### Requirement: Requirement↔Litmus Test binding
<!-- req-id: 24dfb1ea -->

Each spec's Litmus Test section MUST reference Requirements by name, creating a bidirectional binding.

#### Scenario: Litmus test covers requirement
- **WHEN** a Litmus Test has a test function that validates Requirement X
- **THEN** the tray MUST parse the binding (e.g., `Test: <name> → Requirement: <name>`)
- **AND** MUST compute litmus_coverage = (tested_requirements / total_requirements) * 100
- **AND** MUST log `spec = "<name>", litmus_coverage_percent = 60, tested_requirements = 6`

#### Scenario: Requirement untested
- **WHEN** a Requirement exists but no Litmus Test validates it
- **THEN** the tray MUST flag it with `requirement_coverage_gap = true, spec = "<name>", requirement = "<name>"`
- **AND** SHOULD log at INFO level (visible but not blocking)

#### Scenario: Test without requirement binding
- **WHEN** a Litmus Test is present but does not reference a specific Requirement
- **THEN** the tray MUST log `test_without_requirement_binding = true, spec = "<name>", test_name = "<name>"`
- **AND** SHOULD suggest adding a binding in the test's comment

### Requirement: Implementation latency — time from spec to code
<!-- req-id: 9a68f161 -->

The tray MUST track how long a spec takes to move from "written" to "implementation merged".

#### Scenario: Spec created
- **WHEN** a new spec file is committed under `openspec/specs/`
- **THEN** the tray MUST record the commit date in spec metadata
- **AND** MUST begin tracking time-to-implementation

#### Scenario: First implementation lands
- **WHEN** a trace with `spec = "<name>"` appears in a committed file
- **THEN** the tray MUST record the commit date of the first implementation
- **AND** MUST calculate latency = (first_impl_date - spec_date)
- **AND** MUST log `spec = "<name>", latency_days = 5, status = "implemented"`

#### Scenario: Latency metrics aggregation
- **WHEN** computing aggregate stats
- **THEN** the tray MUST report:
  - Mean spec→implementation latency
  - Median latency
  - Specs with latency > 30 days (backlog risk)
  - Specs with latency < 1 day (fast convergence)

### Requirement: Spec debt and staleness
<!-- req-id: c86e8b45 -->

Specs without recent implementation or test updates MUST be flagged as stale or drifting.

#### Scenario: Spec with no recent traces
- **WHEN** a spec's most recent trace is > 30 days old
- **THEN** the tray MUST log `spec_staleness = true, spec = "<name>", last_trace_date = "2026-04-03"`
- **AND** SHOULD suggest reviewing the spec to ensure code still matches intent

#### Scenario: Requirement added to completed spec
- **WHEN** a new Requirement is added to a spec marked `status: active` (not `status: draft`)
- **THEN** the tray MUST flag `spec_debt_increase = true, spec = "<name>"` 
- **AND** MUST log the new requirement as untested/unimplemented
- **AND** MUST reset coverage_percent if it was 100%

#### Scenario: Spec version tracking
- **WHEN** a spec is modified (new requirement, clarification)
- **THEN** a `spec_version = "v1.2"` field in the spec YAML/frontmatter MUST be incremented
- **AND** the tray MUST track which code versions reference which spec versions

### Requirement: Convergence scoring
<!-- req-id: 31d9e83b -->

The tray MUST compute a convergence score reflecting how well the implementation aligns with spec intent.
This score is a coarse health indicator. Correctness-proximity residuals are
reported separately as CentiColons by `methodology/proximity.yaml` and
`openspec/specs/methodology-accountability/spec.md`.

#### Scenario: Perfect convergence
- **WHEN** a spec has:
  - 100% requirement implementation coverage
  - 100% litmus test coverage
  - All traces linked to Requirements
  - No dead traces
  - No stale requirements
- **THEN** convergence_score MUST be 100
- **AND** the tray MUST log `spec = "<name>", convergence_score = 100, status = "locked"`

#### Scenario: Partial convergence
- **WHEN** a spec has:
  - 80% requirement coverage
  - 60% litmus test coverage
  - 5 untraced implementations
- **THEN** convergence_score MUST be (0.8 * 0.4 + 0.95) / 2.5 ≈ 70 (weighted average)
- **AND** the tray MUST log `spec = "<name>", convergence_score = 70, status = "active"`

#### Scenario: Low convergence alert
- **WHEN** convergence_score < 50
- **THEN** the tray MUST emit a warning at startup:
  ```
  Warning: spec:forge-launch has low convergence (35%). Review requirements and traces.
  ```

### Requirement: Dashboard is a read-only projection
<!-- req-id: e3b24f77 -->

The CentiColon dashboard SHALL be a read-only projection of the signature log, rendered to `target/convergence/centicolon-dashboard.md` and `target/convergence/centicolon-dashboard.json` by default. It SHALL NOT be committed: `docs/convergence/centicolon-dashboard.*` is retired (operator ruling 2026-11-09, order 2066-obsv), and published release evidence is the observatorium site. Hand-edits SHALL be considered drift and SHALL be reverted on the next regeneration.

#### Scenario: Dashboard regenerated from signature log
- **WHEN** `scripts/lua/update-convergence-dashboard.lua` runs
- **THEN** both `.md` and `.json` artefacts SHALL be overwritten from `target/convergence/centicolon-signature.jsonl`
- **AND** the `.md` SHALL include the auto-generation header `<!-- THIS FILE IS AUTO-GENERATED ... DO NOT EDIT. -->`
- **AND** the `.json` SHALL include a `dashboard_contract` object describing signature format, refresh policy, alert thresholds, and the source-of-truth integration

#### Scenario: Dashboard is never committed
- **WHEN** `scripts/lua/update-convergence-dashboard.lua` runs with no `MD_OUT` or `JSON_OUT` set, from release preflight, local CI, or the post-commit refresh hook
- **THEN** it SHALL write only under `target/convergence/`
- **AND** no `docs/convergence/centicolon-dashboard.md` or `.json` SHALL exist in the repository

#### Scenario: Dashboard cites the source-of-truth spec
- **WHEN** the dashboard is rendered
- **THEN** the `.md` SHALL include a section pointing to `openspec/specs/knowledge-source-of-truth/spec.md`
- **AND** the `.json` SHALL include `dashboard_contract.integration.source_of_truth = "openspec/specs/knowledge-source-of-truth/spec.md"`

#### Scenario: Dashboard staleness
- **WHEN** a downstream consumer reads the dashboard
- **THEN** it MAY treat the snapshot as stale if `generated_at` is more than `dashboard_contract.refresh_policy.staleness_threshold_hours` (default 24h) older than the consumer's current time
- **AND** stale snapshots SHALL NOT be cited as authoritative evidence for spec convergence

### Requirement: Dashboard alert thresholds
<!-- req-id: bc48c303 -->

The dashboard SHALL classify the latest signature into one of three alert levels based on its `percent_closed` value. Thresholds SHALL match those declared in the renderer (default: red < 90%, yellow < 95%, green otherwise).

#### Scenario: Red alert
- **WHEN** the latest signature's `percent_closed` is less than the red threshold
- **THEN** the `.json` SHALL set `alert_level = "red"`
- **AND** the `.md` SHALL display the alert level under "Latest Signature"

#### Scenario: Yellow alert
- **WHEN** the latest signature's `percent_closed` is between the red and yellow thresholds
- **THEN** the `.json` SHALL set `alert_level = "yellow"`

#### Scenario: Green alert
- **WHEN** the latest signature's `percent_closed` is at or above the yellow threshold
- **THEN** the `.json` SHALL set `alert_level = "green"`

### Requirement: Dashboard trend metrics
<!-- req-id: 57ba57c0 -->

The dashboard `.json` SHALL include trend metrics over the most recent 7 signature records: a `pass_rate_7d_percent` (share of records whose `ci_result` is PASS) and a `coverage_avg_7d_percent` (mean `percent_closed`). These metrics enable downstream CI/CD systems to consume convergence trends without re-parsing the signature log.

#### Scenario: Trend metrics computed
- **WHEN** the dashboard is regenerated and at least one signature record exists
- **THEN** `.json` SHALL contain `trend_metrics.pass_rate_7d_percent` and `trend_metrics.coverage_avg_7d_percent` as numbers
- **AND** the values SHALL be computed over the last 7 records (or fewer if the log is shorter)

#### Scenario: Empty signature log
- **WHEN** the signature log is empty
- **THEN** `trend_metrics.pass_rate_7d_percent` and `trend_metrics.coverage_avg_7d_percent` MAY be `null`
- **AND** the `.md` SHALL display the "no signature records yet" hint

### Requirement: Litmus test — observability instrumentation
<!-- req-id: fbc0290c -->

The following critical verification paths MUST be reproducible against the tray and the dashboard renderer:

#### Test: Spec coverage computation
```bash
# Count requirements in a spec
REQ_COUNT=$(grep -c "^### Requirement:" openspec/specs/app-lifecycle/spec.md)

# Count traces for that spec
TRACE_COUNT=$(grep -r "@trace spec:app-lifecycle" crates/ --include="*.rs" | wc -l)

# Compute coverage
COVERAGE=$((TRACE_COUNT * 100 / REQ_COUNT))
echo "Coverage: $COVERAGE% ($TRACE_COUNT/$REQ_COUNT)"

# Verify tray reports same percentage
./tillandsias-tray --metrics 2>&1 | grep -i "app-lifecycle.*coverage"
# Expected: coverage_percent = $COVERAGE or similar
```

#### Test: Dead trace detection
```bash
# Create a trace to a spec that doesn't exist
sed -i 's/@trace spec:foo/@trace spec:nonexistent-spec/' crates/tillandsias-headless/src/main.rs

# Run coverage check
./tillandsias-tray --check-specs 2>&1
# Expected: "dead_trace = true, spec = nonexistent-spec, file = crates/tillandsias-headless/src/main.rs"

# Revert
git checkout crates/tillandsias-headless/src/main.rs
```

#### Test: Latency tracking
```bash
# Create new spec
cat > openspec/specs/test-latency/spec.md << 'EOF'
<!-- @trace spec:observability-convergence -->
# Test Latency Spec
## Requirements
### Requirement: Test requirement
<!-- req-id: 3b78404b -->
## Sources of Truth
EOF
git add openspec/specs/test-latency/spec.md
git commit -m "test: create latency spec"

# Record spec creation time
SPEC_DATE=$(git log -1 --format=%aI openspec/specs/test-latency/spec.md)

# Add implementation trace
echo "// @trace spec:observability-convergence" >> crates/tillandsias-headless/src/test.rs
git add crates/tillandsias-headless/src/test.rs
git commit -m "test: implement latency spec"

# Record implementation time
IMPL_DATE=$(git log -1 --format=%aI crates/tillandsias-headless/src/test.rs)

# Run latency check
./tillandsias-tray --metrics 2>&1 | grep -i "test-latency.*latency"
# Expected: latency_days = 0 (same commit), or latency_days = N if separate
```

#### Test: Convergence score
```bash
# Query convergence for multiple specs
./tillandsias-tray --metrics --format=json 2>&1 | jq '.specs[] | {name, convergence_score}'
# Expected: JSON array with convergence_score for each spec

# Verify 100% coverage specs show convergence_score = 100
./tillandsias-tray --metrics 2>&1 | grep -B1 "convergence_score = 100"
# Expected: spec names with perfect convergence
```

## Observability

Annotations referencing this spec can be found by:
```bash
grep -rn "@trace spec:observability-convergence" scripts/ crates/ images/ --include="*.rs" --include="*.sh"
```

Log events SHALL include:
- `spec = "observability-convergence"` on all convergence events
- `spec_name = "<name>"` identifying the spec being measured
- `coverage_percent = N` for requirement implementation coverage
- `litmus_coverage_percent = N` for test coverage
- `convergence_score = N` aggregate metric
- `latency_days = N` from spec creation to first implementation
- `spec_staleness = true` when last trace is > 30 days old
- `dead_trace = true` when trace references non-existent spec

## Litmus Tests

Bind to tests in `openspec/litmus-bindings.yaml`:
- `litmus:observability-convergence-shape`

Gating points:
- Dashboard scripts remain annotated with the convergence spec
- The convergence score section stays present in the spec source
- Falsifiable: missing trace annotations or score machinery fail the source-shape check

## Sources of Truth

- `cheatsheets/observability/cheatsheet-metrics.md` — metric definitions and aggregation patterns
- `cheatsheets/runtime/logging-levels.md` — structured logging for observability events
- `cheatsheets/runtime/cheatsheet-crdt-overrides.md` — CRDT and convergence patterns for spec↔code alignment
- `cheatsheets/runtime/cheatsheet-architecture-v2.md` — instrumentation hooks and telemetry architecture
- `docs/cheatsheets/centicolon-dashboard.md` — visual contract, tail compression, and anti-gaming rules for the dashboard
- `openspec/specs/knowledge-source-of-truth/spec.md` — upstream epistemology: authority hierarchy, CRDT semantics, evidence bundles
- `openspec/specs/methodology-accountability/spec.md` — CentiColon residual proximity boundary
