# Design — lean-forge-toolchain

## Shape: the Flutter sibling, again

`images/flutter` already solved "a multi-GB toolchain only some users want":
a sibling image built on first use by `toolchain_prepare`, commands streamed
over the lane socket by `tillandsias/exec`, the project volume and the
project cache mounted at the forge's own paths. Lean reuses that path end to
end; the only new host concepts are the closed program list, the shared
volume and the environment.

## Where the bytes live (measured 2026-12-18 / 2026-12-19)

| Where | What | Size |
|---|---|---|
| image `tillandsias-lean` | elan, Lean 4.37.1, lean-lsp-mcp, git, curl, ripgrep, Lua | 3.83 GB |
| project cache `lean/mathlib` | that project's Mathlib compressed downloads (~0.48 GB per revision), capped | per project |
| project cache `lean/elan` | that project's toolchains (the image's linked, others ~3 GB each) | per project |
| project cache `lean/lake/<project-path>` | the project's `.lake` (Mathlib unpacked ~7.3 GB) | ~8 GB per project |

`.lake` defaults to the project directory, which in a forge is the `~/src`
tmpfs. `lean-setup.lua` makes it a symlink into the project cache before the
first `lake`; the forge mounts that cache at the same path, so the link
resolves in both containers.

## Why an entry script

Podman delivers signals to PID 1. A Lua process as PID 1 that runs the
program as a child would swallow Ctrl-C. The entry is a two-line shell
written by the Containerfile: Lua prepares, then `exec "$@"`.

## The MCP server and the image build

Registering an MCP server that triggers a 3 GB build in every forge would
make every user pay. `lean-mcp` therefore starts nothing unless the project has
a `lean-toolchain` file within three levels.

In a Lean project the first start builds the image, which takes minutes, and a
harness drops an MCP server that does not answer within about 30 s. So
`lean-mcp-front.lua` answers first (2998-pend): `initialize` and the tool list
come from `lean-mcp-snapshot.jsonl`, the pinned server's own replies, and a tool
call gets the lane client's progress line. The lane client runs behind it. When
the real server has answered its own `initialize`, every line goes through
unread. A bump of lean-lsp-mcp needs a new snapshot; the fixture compares the
two versions.

## Remote search

lean-lsp-mcp's `lean_leansearch`, `lean_loogle`, `lean_leanfinder` and
`lean_hammer_premise` send proof goals to third-party services. They are
disabled twice: `LEAN_MCP_DISABLED_TOOLS` in the image and in the host's
session environment, and the proxy lists exact Lean hosts only, so those
services are not reachable either.

## Cache cap

Before `lake exe cache get` or `lake update`, files in `MATHLIB_CACHE_DIR`
are removed oldest-first until the total is under the cap
(`[forge] lean_cache_cap_gb`, default 5 GB, about ten Mathlib revisions).
The cache is the project's own, so the cap bounds one project; a removed file
is fetched again if the project needs it.

## Review of #2570 (doris), and the coordinator's ruling

- **Toolchains are not shared (ruling, integrity).** Any project's lakefile
  runs code in its session, so a shared, writable elan home would let one
  project replace the `lean` that checks another project's proofs, and a
  proof check would mean nothing. Each project's elan home is
  `~/.cache/tillandsias-project/lean/elan` on its own cache.
- **Mathlib downloads are not shared either (second ruling, integrity).**
  doris read Mathlib's cache tool: an `.ltar` is named by a hash of its
  inputs (`Cache/Hashing.lean`), and a file already on disk is taken as good
  by its name (`filterExists` in `Cache/IO.lean` checks only that it exists).
  A shared writable cache would let one project plant a compiled module that
  another unpacks, and Lean does not re-check proofs in an imported compiled
  module. So `MATHLIB_CACHE_DIR` is `~/.cache/tillandsias-project/lean/mathlib`
  and the `tillandsias-lean-cache` volume is gone: a lean session mounts only
  the project's own source and cache. The cost is one ~0.48 GB download per
  project, beside the ~7.7 GB each project unpacks anyway.
- **Image bumps.** The project's elan home links the image's toolchain; a
  new image drops the old version, the link dangles, and elan counts a
  dangling link as installed. `lean-setup.lua` removes such links at start and
  resets a default that names a missing toolchain.
- **Command lines.** The `.lake` link and the disk check now follow lake's
  own grammar (leading `+<toolchain>`, options anywhere, `-d/--dir`, the
  `math`/`math-lax` templates with a suffix), and `lake new`/`lake init` get
  the link whatever template. The disk check runs only when the project uses
  Mathlib and has none unpacked; it refuses a `.lake` that is a real
  directory on the tmpfs.
- **One build slot per toolchain** in `toolchain_prepare`.
- **Memory**: 16 GiB, or three quarters of a smaller host.
- **`lean-mcp` without Lean** is an MCP server with no tools, not a failed
  server, so harnesses show nothing broken in forges without Lean.
- **Confinement**: `LEAN_PROGRAMS` names the image's front doors only;
  `lake env` runs anything. The container is the boundary.
