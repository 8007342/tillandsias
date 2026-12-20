# Proposal — lean-forge-toolchain

Order `2959-c7x8`. Research and measurements:
`research/lean-in-forges-2026-12-19.md` (operator's research store, measured on
macuahuitl 2026-12-18; method in its appendix A).

## Operator decision (recorded here, verbatim)

2026-12-19, coordinator session: "Yes, we want to add lean capabilities to the
forges. Please update forges and allowlists on networks and wherever needed to
give agents running in forges access to LEAN facilities."

This is the recorded operator decision that the pending
`formal-verification-lane` change requires before a runtime image may
reference Lean (its requirement "formal tools run on builders and never
ship"). Justification, as that requirement asks: the user asked for a proof
project; Lean reaches a forge only as an opt-in sibling image that is built
the first time a forge runs `lean`, `lake`, `elan` or `lean-mcp`, never in the
forge image or the init set. It extends ruling R1 of 2026-10-04 ("Not on our
user's runtime unless we justify its presence clearly").

The decision also covers the one Python component: `lean-lsp-mcp` (MIT) runs
inside the sibling. It is a third-party tool, not a Tillandsias script, so the
no-Python rule (`tlatoani_hard_no_python`) is not engaged.

## Why

Agents in forges cannot check a proof today: no Lean, no Lake, no Mathlib, and
none of their hosts are reachable through the proxy. A proof an agent cannot
check is a claim, not a result.

## What changes

- `images/lean/`: an opt-in sibling image (Debian bookworm-slim, pinned by
  index digest) holding elan 4.5.0, Lean 4.37.1 and lean-lsp-mcp 0.33.0, each
  pinned by version and sha256 (pip: by version). 3.83 GB measured. Mathlib is
  NOT baked in.
- Host (`toolchain_exec.rs`): `lean` joins `flutter` as a known toolchain.
  A lean session runs one of `lean`, `lake`, `elan`, `lean-lsp-mcp` (closed
  list) through the image's entry `tillandsias-lean`, with a memory ceiling
  of 16 GiB or three quarters of a smaller host, and no volume but the
  project's own. Toolchains and Mathlib's downloads stay per project (on the
  project cache): a shared one would let one project replace another's `lean`
  or plant a compiled Mathlib module another unpacks unchecked. lean-lsp-mcp's four remote
  search tools are disabled by environment.
- In the image, `lean-setup.lua` links the pinned toolchain into the project's
  own elan home (pruning links an image bump left dangling), redirects a project's `.lake` to the durable project cache
  (never the `~/src` tmpfs), trims the project's Mathlib download cache to its cap before
  a fetch and refuses a fetch with too little room
  (`refused:lean:disk:<free>MiB/<need>MiB`).
- Config: `[forge] lean_cache_cap_gb` (default 5, per project).
- Forge: one Lua front `cli/lean`, installed as `lean`, `lake`, `elan` and
  `lean-mcp`; the lane client (`flutter-lane`) now serves either toolchain.
  `lean-mcp` is registered as the `lean` MCP server for Claude, OpenCode,
  Copilot and Antigravity, and starts only in a project that has a
  `lean-toolchain` file, so registering it never builds the image for a user
  with no Lean project.
- Proxy (`registries` tier): the exact hosts `elan.lean-lang.org`,
  `release.lean-lang.org` (elan channels), `releases.lean-lang.org`,
  `reservoir.lean-lang.org` (Lake's package index,
  measured: `lake new <name> math` resolves Mathlib there), `cache.mathlib.org`,
  `mathlib4.lean-cache.cloud` and `lakecache.blob.core.windows.net` (Mathlib
  v4.15.0 to v4.31.0) (no leading dot, so
  `loogle.lean-lang.org` stays refused). GitHub hosts lake clones from are
  already in `vcs`.
- Cheatsheet `build/lean4.md`: starting a project, `lake build`,
  `lake exe cache get`, the `lean-toolchain` pin, the MCP tools, the verdict
  (`#print axioms`; `sorry` compiles), sizes and the cap.

## Out of scope

A prover model (later), conjectures.io (out), a verdict tool over
`lake check`/`lake comparator` (later), Codex registration of the MCP server
(its environment is stripped; a follow-up), local Loogle.
