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
| volume `tillandsias-lean-cache` (per user) | `elan/` extra toolchains (~3 GB each), `mathlib/` compressed cache (~0.45 GB per revision), capped | grows |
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
make every user pay. `lean-mcp` therefore refuses
(`refused:lean:not-a-lean-project`) unless the project has a `lean-toolchain`
file within three levels. In a Lean project, the first start may wait for the
image build; the cheatsheet tells the agent to run `lean --version` first.

## Remote search

lean-lsp-mcp's `lean_leansearch`, `lean_loogle`, `lean_leanfinder` and
`lean_hammer_premise` send proof goals to third-party services. They are
disabled twice: `LEAN_MCP_DISABLED_TOOLS` in the image and in the host's
session environment, and the proxy lists exact Lean hosts only, so those
services are not reachable either.

## Cache cap

Before `lake exe cache get` or `lake update`, files in `MATHLIB_CACHE_DIR`
are removed oldest-first until the total is under the cap
(`[forge] lean_cache_cap_gb`, default 20 GB, about 40 Mathlib revisions).
Mathlib's cache is content-addressed per file, so a removed file is fetched
again if a project needs it.
