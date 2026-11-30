<!-- @trace spec:podman-container-spec -->
# podman-container-spec Specification

## Status

active

## Purpose

Define the typed Rust container-spec layer used by Tillandsias to build
Podman launch arguments without shell strings. This layer is the isolated,
unit-testable boundary between launch intent and runtime execution.

## Requirements

### Requirement: Launch specs are typed and directly serialized
<!-- req-id: 3483c87d -->

The runtime SHALL represent container launches as typed spec objects and SHALL
serialize them directly to Podman argv vectors. The spec layer MUST NOT require
shell interpolation.

#### Scenario: Spec serialization is direct
- **WHEN** a container spec is built for a forge or tray launch
- **THEN** the builder returns a deterministic argv vector
- **AND** the argv vector can be asserted in a unit test without launching Podman

### Requirement: Security defaults are immutable
<!-- req-id: c62bdef5 -->

The spec layer SHALL enable the Tillandsias baseline hardening defaults by
construction: `--init`, `--rm`, `--userns=keep-id`, `--cap-drop=ALL`,
`--security-opt=no-new-privileges`, and `--security-opt=label=disable`.

#### Scenario: Defaults remain present
- **WHEN** a new container spec is created
- **THEN** the hardening defaults are already present
- **AND** the builder does not expose a weakening path for those defaults

### Requirement: Spec layer supports launch-shape composition
<!-- req-id: 09304743 -->

The spec layer SHALL support detached mode, interactive mode, tty mode,
environment variables, bind mounts, volume mounts, Podman options, publish
flags, entrypoints, and trailing command arguments.

#### Scenario: Detached web profile is expressible
- **WHEN** a web-mode launch spec is created
- **THEN** it can express detached operation without `--rm`
- **AND** it still preserves the immutable hardening defaults

### Requirement: A pids-limited container pins every core-scaled thread pool
<!-- req-id: 2ac69030 -->

The pids cgroup counts threads, not processes. Every launch that sets a
finite `--pids-limit` SHALL pin, through its run arguments or its image
entrypoint, each runtime inside it whose thread or worker count defaults
to the host core count: Go (`GOMAXPROCS`), tokio (`TOKIO_WORKER_THREADS`),
actix/harmonia (`workers`), ollama and llama.cpp (`OLLAMA_NUM_THREAD` or
an explicit thread count), OpenMP/rayon (`OMP_NUM_THREADS`,
`RAYON_NUM_THREADS`). The limit SHALL be at least the steady thread peak
with those pins, plus the headroom of the largest fork or reload the
container performs (a `caddy reload` is a whole second Go process), so the
count is independent of the host's core count. A launch whose contents
cannot be pinned SHALL use `--pids-limit=-1` with a recorded reason
instead of a finite limit that holds only on small hosts.

(Incident 2026-11-30, host doris, 24 cores: the router at
`--pids-limit=64` held 56 threads, Caddy at 30 and the tokio sidecar at
25, and `caddy reload` failed with `newosproc errno=11`. Fixed for the
router by 2486-rpid; enforced for every launch by 2487-rlim.)

#### Scenario: A new pids-limited launch without the pins fails pre-build
- **WHEN** a run-argument builder sets a finite `--pids-limit` for an
  image that runs a Go, tokio, actix or llama.cpp runtime
- **AND** the builder or the image entrypoint does not set that runtime's
  pin
- **THEN** the pre-build litmus `litmus:pids-limit-pins-core-scaled-pools`
  fails and names the builder and the missing variable

#### Scenario: The count does not grow with the host
- **WHEN** the same container runs on a 24-core and a 64-core host
- **THEN** its steady thread count is the same on both
- **AND** it stays below its limit minus its reload headroom

## Litmus Chain

Agents iterating on the spec layer SHOULD start with the pure builder tests
before widening to the tray/runtime call sites:

1. `./scripts/run-litmus-test.sh podman-container-spec`
1. `./scripts/run-litmus-test.sh podman-container-handle`
1. `./scripts/run-litmus-test.sh podman-orchestration`
1. `./build.sh --ci --strict --filter podman-container-spec:podman-container-handle:podman-orchestration`
1. `./build.sh --ci-full --install --strict --filter podman-container-spec:podman-container-handle:podman-orchestration:security-privacy-isolation`
1. `tillandsias --init --debug`

## Sources of Truth

- `crates/tillandsias-podman/src/container_spec.rs`
- `crates/tillandsias-podman/src/launch.rs`
- `crates/tillandsias-headless/src/tray/mod.rs`
- `cheatsheets/runtime/podman.md`
- `cheatsheets/runtime/container-lifecycle.md`
- `cheatsheets/runtime/testing-best-practices.md`

## Litmus Tests

Bind to tests in `openspec/litmus-bindings.yaml`:
- `litmus-podman-container-spec-shape`

## Observability

Annotations referencing this spec can be found by:
```bash
grep -rn "@trace spec:podman-container-spec" crates/ openspec/ --include="*.rs" --include="*.md" --include="*.sh"
```
