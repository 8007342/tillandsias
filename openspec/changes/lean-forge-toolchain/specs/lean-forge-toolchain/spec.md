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

The image SHALL NOT contain Mathlib. NOTHING executable or trusted SHALL be
shared between projects (coordinator rulings on integrity grounds, reviews of
#2570): each project's elan home (the toolchains that run) AND its Mathlib
download cache SHALL live on that project's own durable cache, and a lean
session SHALL mount no volume but the project's own. Mathlib's `.ltar`
downloads are named by a hash of their inputs and trusted by name, so a
shared cache would let one project plant a compiled module that another
unpacks unchecked; a shared toolchain would let it replace the `lean` that
checks another project's proofs.
On start, a toolchain link whose target is gone (an image bump) SHALL be
removed and a default naming a missing toolchain reset. A project's `.lake`
SHALL be placed on the durable project cache, never on the `~/src` tmpfs,
before any `lake` command runs, whatever the command line's shape (a leading
`+<toolchain>`, options before or after the subcommand, `-d/--dir`, the
`math` and `math-lax` templates). Before a command that unpacks Mathlib into a
project that has none, that project's Mathlib download cache SHALL be
trimmed, oldest files first, to a configurable cap (`[forge]
lean_cache_cap_gb`, default 5 GB), and the command SHALL be refused with
`refused:lean:disk:<free>MiB/<need>MiB` when the project cache has less room
than one Mathlib project needs, or with `refused:lean:lake-on-tmpfs:` when
`.lake` is a directory on the tmpfs. The remedy SHALL name what frees the
space.

#### Scenario: the first lake in a project

- **WHEN** `lake` runs in a project directory under `~/src` that has a `lean-toolchain` file and no `.lake`
- **THEN** `.lake` is created as a link into the project cache and the build writes there

#### Scenario: Mathlib's documented form

- **WHEN** `lake +leanprover/lean4:v4.36.0 new proofs math` runs under `~/src`
- **THEN** `proofs/.lake` is a link into the project cache before lake starts, and the disk check runs

#### Scenario: an image bump

- **WHEN** the project's elan home links a toolchain the current image no longer carries
- **THEN** the link is removed at the next start, and a project pinned to that version downloads it into its own elan home

#### Scenario: two projects share nothing

- **WHEN** a lean session starts for any project
- **THEN** its only volumes are that project's source and cache, and `ELAN_HOME` and `MATHLIB_CACHE_DIR` are under the project cache

#### Scenario: a fetch without room

- **WHEN** `lake exe cache get` runs and the project cache has less than 8 GiB free
- **THEN** it exits 69 with `refused:lean:disk:` and the free and needed MiB

### Requirement: the agent's Lean MCP server keeps proof goals local

The forge SHALL register `lean-lsp-mcp` as the `lean` MCP server, run in the
sibling image, with `lean_leansearch`, `lean_loogle`, `lean_leanfinder` and
`lean_hammer_premise` disabled. In a project with no `lean-toolchain` file the
server SHALL answer as an MCP server with no tools whose instructions say how
to start a Lean project, and SHALL NOT build the image.

In a Lean project the server SHALL answer `initialize` and the list requests at
once, whether or not the image is ready, from the pinned server's own replies.
A tool call that comes before the real server is up SHALL be answered within a
bounded wait with the preparation progress or the reason it failed. Once the
real server is up, the same session SHALL use it.

#### Scenario: a project without Lean

- **WHEN** an agent harness starts `lean-mcp` in a project with no `lean-toolchain` file
- **THEN** it lists no tools, its instructions name `lake new <name> math`, and no image is built

#### Scenario: the first session of a Lean project

- **WHEN** an agent harness starts `lean-mcp` while the image is being built
- **THEN** `initialize` is answered in under 2 s, and a tool call gets the progress line and is not an error
- **AND** once the image is ready, the next tool call in that session is answered by `lean-lsp-mcp`

#### Scenario: the tool list

- **WHEN** the server answers `tools/list` in a Lean project
- **THEN** none of the four remote search tools is listed
