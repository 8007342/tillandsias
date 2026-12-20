## 1. Decision and specs (2959-c7x8)
- [x] 1.1 Record the operator decision of 2026-12-19 (proposal; formal-model-verification delta)
- [x] 1.2 Proxy delta: exact Lean hosts in `registries`

## 2. Sibling image
- [x] 2.1 images/lean/Containerfile + egress.yaml, pinned elan/Lean/lean-lsp-mcp
- [x] 2.2 lean-setup.lua: shared elan home, .lake off the tmpfs, cache cap, disk refusal

## 3. Host wiring
- [x] 3.1 toolchain_exec: `lean` toolchain, closed program list, shared volume, env, memory ceiling
- [x] 3.2 runtime_assets / main / egress / image_build_scope / toolchain.prepare schema
- [x] 3.3 `[forge] lean_cache_cap_gb`

## 4. Forge surface
- [x] 4.1 cli/lean front (lean, lake, elan, lean-mcp); lane client serves either toolchain
- [x] 4.2 `lean` MCP server in claude/opencode/copilot/antigravity overlays
- [x] 4.3 Cheatsheet build/lean4.md with provenance

## 5. Proof
- [x] 5.1 Unit tests that fail on the pre-change code
- [x] 5.2 Live: project + Mathlib cache get + build using a Mathlib lemma + lean-lsp-mcp goal query (evidence in the PR)

## 6. Review of #2570 (doris; coordinator ruling on toolchains)
- [x] 6.1 One prepare slot per toolchain (test fails on the shared slot)
- [x] 6.2 Lake command lines parsed like lake; link before new/init; disk check only when Mathlib is not unpacked; refuse a tmpfs .lake
- [x] 6.3 Prune dangling toolchain links and a stale default on start
- [x] 6.4 Proxy: release.lean-lang.org, mathlib4.lean-cache.cloud, lakecache.blob.core.windows.net
- [x] 6.5 Toolchains per project; only the Mathlib download cache shared
- [x] 6.6 Disk remedy names what frees the space; memory sized to the host; idle MCP server; pinned Python deps; licence register

## 7. Second review of #2570 (doris; coordinator ruling on Mathlib downloads)
- [x] 7.1 Mathlib download cache per project; the shared volume removed (test fails on the shared mount)
- [x] 7.2 Cap is per project (default 5 GB); trim message names this project's cache
- [x] 7.3 Live: lake new math + cache get + lake build with per-project elan and Mathlib homes

## 8. The first agent session (2998-pend)
- [x] 8.1 `lean-mcp` answers while the image is prepared, then hands over in the same session (12 arms, red without the snapshot)
- [ ] 8.2 Live: a forge whose lean image is not built yet, with each harness
