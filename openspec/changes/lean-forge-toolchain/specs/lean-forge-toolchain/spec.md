## ADDED Requirements

### Requirement: Lean reaches a forge only as an opt-in sibling image

Tillandsias SHALL provide Lean 4 to forge agents through the `tillandsias-lean`
sibling image, built the first time a forge runs `lean`, `lake`, `elan` or
`lean-mcp`, and never through the forge image or the init image set. A lean
session SHALL run only `lean`, `lake`, `elan` or `lean-lsp-mcp`; any other
program named by the request SHALL be refused before podman runs.

@trace spec:lean-forge-toolchain, order:2959-c7x8

#### Scenario: a lean session runs lake

- **WHEN** a forge runs `lake build` in its project
- **THEN** the host runs `tillandsias-lean lake build` in the `tillandsias-lean` image with the project volume and the project cache at the forge's paths, on the enclave network

#### Scenario: a request names another program

- **WHEN** a `tillandsias/exec` request for the lean toolchain names `bash` as argv[0]
- **THEN** it is refused with `invalid_argv:` and no container starts

### Requirement: Mathlib lives in caches, not the image or the RAM disk

The image SHALL NOT contain Mathlib. The compressed Mathlib cache and extra
toolchains SHALL live in the shared per-user volume `tillandsias-lean-cache`;
a project's `.lake` SHALL be placed on the durable project cache, never on
the `~/src` tmpfs. Before a Mathlib cache fetch the shared Mathlib cache SHALL
be trimmed, oldest files first, to a configurable cap (`[forge]
lean_cache_cap_gb`, default 20 GB), and the fetch SHALL be refused with
`refused:lean:disk:<free>MiB/<need>MiB` when the project cache has less room
than one Mathlib project needs.

#### Scenario: the first lake in a project

- **WHEN** `lake` runs in a project directory under `~/src` that has a `lean-toolchain` file and no `.lake`
- **THEN** `.lake` is created as a link into the project cache and the build writes there

#### Scenario: a fetch without room

- **WHEN** `lake exe cache get` runs and the project cache has less than 8 GiB free
- **THEN** it exits 69 with `refused:lean:disk:` and the free and needed MiB

### Requirement: the agent's Lean MCP server keeps proof goals local

The forge SHALL register `lean-lsp-mcp` as the `lean` MCP server, run in the
sibling image, with `lean_leansearch`, `lean_loogle`, `lean_leanfinder` and
`lean_hammer_premise` disabled. The server SHALL start only in a project that
has a `lean-toolchain` file, so that registering it never builds the image for
a project without Lean.

#### Scenario: a project without Lean

- **WHEN** an agent harness starts `lean-mcp` in a project with no `lean-toolchain` file
- **THEN** it exits 69 with `refused:lean:not-a-lean-project` and no image is built

#### Scenario: the tool list

- **WHEN** the server answers `tools/list` in a Lean project
- **THEN** none of the four remote search tools is listed
