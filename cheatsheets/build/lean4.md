---
tags: [lean4, lake, mathlib, theorem-proving, lean-lsp-mcp, formal-verification]
languages: [lean]
since: 2026-12-19
last_verified: 2026-12-19
sources:
  - https://lean-lang.org/doc/reference/latest/Build-Tools-and-Distribution/Lake/
  - https://leanprover-community.github.io/install/project.html
  - https://raw.githubusercontent.com/leanprover-community/mathlib4/master/Cache/README.md
  - https://github.com/oOo0oOo/lean-lsp-mcp
authority: high
status: current
tier: pull-on-demand
summary_generated_by: hand-curated
bundled_into_image: false
committed_for_project: false
pull_recipe: see-section-pull-on-demand
---
# Lean 4, Lake and Mathlib in a forge

@trace spec:agent-cheatsheets, order:2959-c7x8

**Version baseline**: Lean 4.37.1 with elan 4.5.0 and lean-lsp-mcp 0.33.0, in the opt-in `tillandsias-lean` sibling image. Other toolchains install on first use.
**Use when**: proving theorems or checking proofs in Lean 4, with or without Mathlib.

## Quick reference

| Command (in the forge) | Effect |
|---|---|
| `lean --version` | The first call builds the `tillandsias-lean` image once (3.8 GB, a few minutes). It prints progress. |
| `lake new <name> math` | A new project that depends on Mathlib (`lake new <name>` for one without it) |
| `lake exe cache get` | Downloads Mathlib's prebuilt files, so Mathlib is never built from source |
| `lake build` | Builds the project. **A green build does not mean it is proved** (see below). |
| `lake env lean File.lean` | Checks one file |
| `lake update` | Moves the dependencies after you edit `lean-toolchain` or `lakefile` |
| `elan show` | The toolchain this project uses |
| `lean-mcp` | The agent's Lean MCP server (registered as `lean`). In a project without a `lean-toolchain` file it lists no tools; restart the agent after `lake new`. |

`lean`, `lake`, `elan` and `lean-mcp` run in the sibling image against this
project's files. Run them inside the project directory.

## Common patterns

### Start a Mathlib project

```bash
cd ~/src/$TILLANDSIAS_PROJECT
lake new proofs math   # writes the project AND fetches Mathlib's cache:
                       # 90 s measured (479 MB download, per project)
cd proofs
lake exe cache get     # again only after `lake update`; fast when nothing changed
lake build             # 36 s measured for one file importing Mathlib
```

`lean-toolchain` pins the Lean version (for example `leanprover/lean4:v4.37.1`);
`lake-manifest.json` pins every dependency by git revision. Commit both. To move
versions, edit `lean-toolchain`, then run `lake update` and `lake exe cache get`.

### Check that a theorem is proved

```lean
import Mathlib

theorem add_comm' (a b : ℕ) : a + b = b + a := by
  exact Nat.add_comm a b

#print axioms add_comm'
```

Accept a theorem only if `#print axioms` lists nothing beyond `propext`,
`Classical.choice` and `Quot.sound`. `sorryAx` means a `sorry` is still there.
A user `axiom` or `Lean.ofReduceBool` (from `native_decide`) means it is not a
proof you can trust.

### Use the MCP server (tool names from lean-lsp-mcp)

- `lean_goal` – the proof state at a line and column
- `lean_diagnostic_messages` – errors and warnings for a file
- `lean_multi_attempt` – try several tactics at one spot
- `lean_local_search` – find a lemma name in the project and Mathlib (ripgrep, offline)
- `lean_verify` – the axioms a theorem uses

The first `lean_goal` in a file that imports Mathlib took 16 s (measured); later
calls reuse the loaded file. If the server does not start, run `lean --version`
once: the first start waits for the image build.

The remote search tools (`lean_leansearch`, `lean_loogle`, `lean_leanfinder`,
`lean_hammer_premise`) are turned off. They would send your goals to outside
services.
Search Mathlib with the forge-plan MCP's `mathlib_search` instead (3073-mlsr): it
asks the project's own lean-search service, with its lean-finder layer, so nothing
leaves the forge. Start that service first if the answer says `not-running`.

## Long-lived services (`services.ensure`)

A project can declare a service, such as a lemma search, in `[[services]]` of
its committed `.tillandsias/config.toml`. The service runs in the Lean image,
not in the forge. The Lean image has an older glibc than the forge, so a binary
built in the forge can fail there with `GLIBC_2.39 not found`. Build the
service binary static, or build it inside the Lean image. For Rust:

```sh
RUSTFLAGS="-C target-feature=+crt-static" cargo build --release --target x86_64-unknown-linux-gnu
```

The binary is in `target/x86_64-unknown-linux-gnu/release/`. It is fully
static, so it runs in the Lean image and in Alpine. A static binary cannot look
up host names: bind and connect by IP, such as `127.0.0.1`. The service listens
on the forge's loopback, so it needs no names. To reach the rest of the
enclave, read these variables instead of using a name such as `inference`;
each is an IP URL the host looked up when the service started:

- `TILLANDSIAS_INFERENCE_URL`: the local model server, such as `http://10.0.42.28:13305`
- `TILLANDSIAS_PROXY_URL`: the web proxy, such as `http://10.0.42.5:3128`

A variable is missing when its container was not running at that moment.

The musl target is not available: Fedora's Rust has no musl standard library.

If the service exits before its port accepts, `services.ensure` answers
`not-ready` at once and gives its first stderr line in `first_error`.

## Common pitfalls

- <!-- DRAFT 3084-rmab: wording awaits the operator --> **Exit 69 means Lean never ran.** `lean`, `lake` and `elan` exit 69 with a `refused:lean:<reason>` line when the host could not run them: busy (`runtime_busy`, `host-busy`), no room, or the toolchain image not ready. Retry later; it is not a rejection. A proof Lean rejects exits 1 with Lean's own errors.
- **`sorry` compiles.** `lake build` succeeds with a warning. Always check with `#print axioms`.
- **Do not build Mathlib from source.** It takes about an hour and ~20 GB. If `lake build` starts compiling Mathlib files, stop it and run `lake exe cache get`. The proxy lists the cache hosts of Mathlib tags from v4.15.0 on (read from their sources); older tags are not checked. If no cache exists for your revision, move to a tagged release.
- **Disk.** Plan about 12 GB for the first Mathlib project and about 8.2 GB for each further one: the image 3.8 GB once, then per project ~0.48 GB of compressed Mathlib downloads per revision and 7.7 GB unpacked (measured).
- **`.lake` is moved off the RAM disk.** `~/src` is a tmpfs that is lost with the forge. The first `lake` in a project makes `.lake` a link to `~/.cache/tillandsias-project/lean/lake/<project>`. This also holds for `lake +<toolchain> new …` and `lake -d <dir> …`. If an older `.lake` directory is already there, the tool prints the command to move it and refuses to unpack Mathlib into it (`refused:lean:lake-on-tmpfs:`).
- **A cache fetch needs room.** Unpacking Mathlib into a project that has none yet (`lake new … math`, `lake exe cache get`, `lake update`, `lake build`) is refused with `refused:lean:disk:<free>MiB/<need>MiB` when the project cache has less than 8 GiB free. To free space, delete builds of projects you no longer use under `~/.cache/tillandsias-project/lean/lake/` (about 7.7 GB each), or free space on the host.
- **Each project's Mathlib download cache has a cap.** Before each fetch, the oldest files are deleted until the cache is under its cap (5 GB by default; set `lean_cache_cap_gb` under `[forge]` in the Tillandsias `config.toml`).
- **Memory.** A parallel Mathlib build peaked near 14 GB (page cache included). Each Lean session is limited to 16 GiB, or three quarters of a smaller computer's memory.
- **Two projects, two toolchains.** Each project's `lean-toolchain` decides its version. A version other than the built-in one is downloaded into this project's own cache (`~/.cache/tillandsias-project/lean/elan`, ~3 GB). Toolchains are never shared between projects, so no project can change the `lean` that checks another's proofs. Mathlib's downloads are not shared either: each project fetches its own, because a downloaded file is trusted by its name. Nothing Lean is shared between projects.

## Provenance

- <https://lean-lang.org/doc/reference/latest/Build-Tools-and-Distribution/Lake/> (Lake reference: `lake new`, `lake build`, `lake env`, `lean-toolchain`, `lake-manifest.json`)
- <https://leanprover-community.github.io/install/project.html> (Mathlib project setup and `lake update`)
- <https://raw.githubusercontent.com/leanprover-community/mathlib4/master/Cache/README.md> (`lake exe cache get`, `MATHLIB_CACHE_DIR`, cache.mathlib.org)
- <https://github.com/oOo0oOo/lean-lsp-mcp> (tool names, `LEAN_MCP_DISABLED_TOOLS`; MIT)
- Sizes and timings: measured on macuahuitl 2026-12-18 and in the sibling image 2026-12-19 (order 2959-c7x8 evidence). Project measurement, not upstream.

## Pull on Demand

> This cheatsheet's sources are NOT bundled into the forge image.
> See `cheatsheets/license-allowlist.toml` for the per-domain authority.

### Source

- **Upstream URL(s):**
  - `https://lean-lang.org/doc/reference/latest/Build-Tools-and-Distribution/Lake/`
- **Archive type:** `single-html`
- **Expected size:** `~1 MB extracted`
- **Cache target:** `~/.cache/tillandsias/cheatsheets-pulled/$PROJECT/lean-lang.org/doc/reference/latest/Build-Tools-and-Distribution/Lake`
- **License:** see-license-allowlist
- **License URL:** https://lean-lang.org/doc/reference/latest/

### Materialize recipe (agent runs this)

```bash
set -euo pipefail
TARGET="$HOME/.cache/tillandsias/cheatsheets-pulled/$PROJECT/lean-lang.org/doc/reference/latest/Build-Tools-and-Distribution/Lake"
mkdir -p "$(dirname "$TARGET")"
curl --fail --silent --show-error \
  "https://lean-lang.org/doc/reference/latest/Build-Tools-and-Distribution/Lake/" \
  -o "$TARGET"
```

The proxy reaches `releases.lean-lang.org` and `elan.lean-lang.org` only, so
this fetch goes through enclave-fetch research, or ask the operator.

### Generation guidelines (after pull)

1. Read the pulled page for the Lake commands your project uses.
2. If the project leans on Lean heavily, write a project cheatsheet at
   `<project>/.tillandsias/cheatsheets/build/lean4.md` from `cheatsheets/TEMPLATE.md`.
3. Its frontmatter sets `tier: pull-on-demand`,
   `summary_generated_by: agent-generated-at-runtime`, `committed_for_project: true`.
4. Cite the pulled source under `## Provenance` with `local: <cache target above>`.

## See also

- `build/flutter.md` – the other opt-in toolchain sibling, same lane
