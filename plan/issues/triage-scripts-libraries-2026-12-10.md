# Large-script triage: pitfalls, shared runtime, migration order

Source: export of linux-next at `0a3c1eb05` (`/srv/fastbuild/triage-0a3c1eb05/src`). Read-only; nothing was
built, gated or run except `grep`/`awk`/`python3 -c` over the export and the installed `tillandsias-plan`
reading the export's ledger. Scratch (counts, outlines, folded rows): `reports/scratch-scripts/`.

Legend: **[V]** verified by reading the code or by a count I ran; **[I]** inferred, not confirmed.
Counts are of NON-COMMENT lines matching a pattern, so they are *sites*, not confirmed defects, unless the
row says a site was read.

Scope note: gate caching, granular skips and train timing belong to the other agent. Caching openings that
live inside one script are listed in section 6 and not designed here.

---

## 0. The five conclusions

1. **The shell pitfalls did not stay in the shell.** 298 of 1,155 `scripts/lua` files run bash on stdin
   (`posix_shell(), "-s"`), 123 use `-c`; only 69 of the 298 set errexit/pipefail in the embedded body and
   only 61 guard stdin. 91 non-test Lua deciders call `proc.run` and never read `.status`/`.ok`, so a spawn
   failure, a timeout, a policy denial and a clipped capture are all read as "the command said no" — and
   in at least one gate decider that reads as `ok` (section 7, item 1). A port without a library is a
   translation of the pitfall, not a removal.
2. **The host is already rich; the Lua side is under-factored.** The plan binary gives typed process
   results, deadlines, process-group kill, detach, pipeline composition, atomic `fs.write`, a scratch door
   with `rm/rename/chmod/lock`, a verdict vocabulary with a closed exit map, and deterministic `pairs`.
   What is missing is almost entirely *Lua-level*: 16 modules in `lib/lua/common`, of which only
   `common.fixture` is widely used (694 files) and it is named and shaped for tests, so only 59 of 308
   non-test scripts require any `common.*` module.
3. **Duplication in Lua is by variation, not by copy.** `local function run` is defined in 242 files with
   211 distinct bodies; `git` in 118 files with 108 bodies; `has` 123/122; `sh` 62/58; `read` 53/49;
   `lines` 49/38. Each re-decides what a failed child means. That is worse than copy-paste: there is no
   single text to fix.
4. **There are three Lua runtimes, and a library written for one does not load on the others.**
   (a) `tillandsias-plan script run` (sandboxed; globals `proc fs text verdict env out log scratch json
   yaml hash path time`); (b) `tillandsias-plan lua <file>` (older CLI class, still used by
   `archive-plan-packets.sh` and `pre-push-main-branch-affordance.sh`); (c) the distro `lua5.4` +
   lfs + lpeg in the git, vault, proxy and inference images and behind `images/default/cli/*`
   (`#!/usr/bin/env lua`, `io.popen`). "A consistent Lua base" needs a decision for (c) before any
   git-image port (row R14).
5. **Most of the 25 largest scripts should not be ported whole.** Nine are bootstrap, hooks or
   entrypoints that keep a shell kernel; three are JSON/RPC or digest code that is Rust's job; the rest
   port along seams that are visible in the function outlines. The existing row `2535-cmlu` already asks
   for "common.planbin, verdict, scratch, git and host" but with an unscoreable exit criterion; rows
   R1-R5 below replace it with criteria that fail today.

---

## 1. Pitfalls that recur

Population: 334 `.sh`, 105,593 lines; 198 files set `pipefail`, 100 set errexit [V]. "Guard" = an existing
ratchet or library that already polices the class.

| # | Pitfall | Sites / files [V count] | Examples read (file :: function, order) | Existing guard |
|---|---|---|---|---|
| 1 | Verdict pipeline under `pipefail` (`… \| grep -q`): SIGPIPE inverts the answer | 81 sites / 44 files; 61 sites in 35 pipefail files | `build.sh` :: `--check` block near the 795-imz3 comment (`if ! <pipeline>` inverts); `scripts/gate-stamp.sh` :: stamp verify ("CAPTURE BEFORE MATCHING", 792-ksr8); `scripts/lib-sigpipe-verdict.sh` (whole file, 1076-kft9: EPIPE is a race, measured on four loci); live unannotated: `scripts/select-work-batch.sh` `printf "$scored" \| cut -f2 \| grep -qxF` (3 sites) | `check-sigpipe-verdict-pipelines-added.lua`, `scripts/portability/pipe-site-floor.txt` (454 lines), rows 2123-ivi5, 2118-2hda |
| 2 | Pipeline status is the LAST command (`cmd \| tee \| tail`) | `\| tail -1` 98 sites / 35 files; `PIPESTATUS` handled in 7 files | `scripts/land-on-platform-branch.sh` header: `if git push … \| tee LOG \| tail -3` tested `tail` and reported LANDED for a refused push (859-4jny); `build.sh` 899-6pwv (`tee\|head` truncates evidence); `scripts/configure-ollama.sh` `script run … 2>&1 \| tail -1` (live) | none for `tail -1` |
| 3 | errexit / options and command substitution | `x="$(…)"` 3,729 sites / 282 files; `local x="$(…)"` (masks status) 21 sites / 10 files, 7 in `scripts/run-litmus-test.sh` | `scripts/local-ci.sh` "RE-ASSERT THIS SCRIPT'S DECLARED OPTIONS" (731-pc5r: a sourced file changed the sourcer's options); `scripts/with-wsl2-builder.sh` same class; `scripts/test-check-credential-channel.sh` 2244-crgd: trap resumed after a kill, `D="$(…)"` was empty, `git -C ""` then rewrote the REAL checkout's origin | `check-bash-composition-hazards.lua` |
| 4 | Output to `/dev/null`, `\|\| true` hiding a refusal | `2>/dev/null` 2,865 / 250 files; `>/dev/null 2>&1` 844 / 189; `\|\| true` 1,059 / 188 (189 in `images/default/lib-common.sh`) | `scripts/check-mcp-expert-health.sh` header, 914-ahsy: wrong lib path, `\|\| true` swallowed the miss, tool silently fell back; `build.sh` lines sourcing `timing-log.sh` and `change-class.sh` with `2>/dev/null \|\| true` (live); `scripts/local-ci.sh` dead-env advisory (section 7, item 2) | none |
| 5 | Could-not-run read as pass (or as a refusal of the tree) | 157 comment lines / 53 files naming the class; 99 distinct orders | `scripts/check-credential-channel.sh` :: `_ccc_timeout` (order 988: no `timeout` on macOS, rc 127 fell through to a confident wrong verdict); `build.sh` :: `_run_lua_decider` (1384-ddua: stale binary must be exit 3, never a pass); `scripts/run-litmus-test.sh` :: `step_could_not_run` (2730-zzzk); `scripts/archive-plan-packets.sh` :: `_require_ruby` (965-sxec, 1132-r4mt) | `script_run.rs` :: `classify` + `LEGACY_VERDICT_WORDS`; nothing on the Lua side (see section 2) |
| 6 | Enumerating through `head` / truncated capture | `\| head` 221 sites / 80 files | `scripts/land-queue.sh` header 1959-tdn5 (a capture that long is refused as possibly truncated); `build.sh` :: `_gs_one` 2238-3skn (three reads of a live log); `scripts/hooks/pre-push-local-gate.sh`: 22 sites read, 19 are display caps, 3 pick a value (`head -1`, `head -3`) | none; Lua analogue: `r.truncated` read by 2 files only |
| 7 | `while read` loop whose child eats stdin | 328 loops / 104 files; 88 of those files have no `</dev/null` anywhere | `scripts/relay-preflight.sh` :: `_item`/`_cap` 1520-zjmk (a fixture drained the heredoc list; measured "fixtures=6" on land115) | none |
| 8 | Temp files and traps | `mktemp` 186 sites / 105 files; 77 sites in 47 files with no `trap` at all; fixed `/tmp/<name>` writes 62 sites, 27 in `scripts/local-ci.sh`, 19 in `images/default/lib-common.sh` | `scripts/test-check-credential-channel.sh` 2244-crgd (cleanup-only trap lets bash resume); `build.sh` 936-kdev (SIGTERM killed the gate silently); `scripts/select-work-batch.sh` 5 trapless `mktemp` | `check-bare-mktemp.lua` + `bare-mktemp-floor.txt` |
| 9 | Process-tree kill | group kill 11 sites / 6 files; any `kill` 160 / 49 | `build.sh` :: `_pf_run_guard` (1141-vf9w, 1352-vmbc: `setsid` absent on macOS took 110 guards down); `scripts/check-credential-channel.sh` :: `_ccc_keyring_bounded` (1903-djsq: a keyring client must be ABANDONED, killing it crashes gnome-keyring) | host: `proc.run{group=,detach=}`, `tillandsias-exec` `killpg` |
| 10 | Timeouts | `timeout`/`gtimeout` 59 sites / 32 files; 4 hand-rolled wrappers | `scripts/build-image.sh` :: `_resolve_timeout_bin`, `_timeout_podman_build`; `scripts/check-credential-channel.sh` :: `_ccc_timeout`; `scripts/preflight-fixtures-default-target.sh` :: `_bounded`; `build.sh` :: `_pf_budget` (1636-6k6k, 1631-6w8z per-regime deadlines) | host: `timeout_ms` (default 300 s), `script run --timeout` |
| 11 | Locking | `flock` 22 sites / 8 files; `mkdir`-locks 17 / 8; at least 6 separate implementations | `scripts/cycle-checkout-lock.sh` :: `dir_lock_live`, `driver_flock_held`; `scripts/build-image.sh` :: `_acquire_build_lock`; `scripts/land-queue.sh` :: `_lock_holder`; `scripts/tillandsias-cycle-driver.sh` :: `_flock_holders` (2471-kdkr: a leaked fd-9 holder reads like a busy one); `images/default/lib-common.sh` :: `claude_run_locked_refresh` | host: `scratch.lock`, `tillandsias-plan lock run` (2115-jkdv, child never holds the fd) |
| 12 | Atomic writes | `mv "$tmp"` 31 sites / 24 files | `scripts/delegate-outcome.sh` :: `cmd_sweep` (1135-z8gn); `images/default/lib-common.sh` (5 sites) | host: `fs.write` is tmp + rename [V, `lua_predicate.rs` :: `register_fs_write_verbs`] |
| 13 | BSD/GNU, bash 3.2 | 550 comment lines / 132 files; `stat -c` 11 + `stat -f` 11; `date -d` 11; `readlink -f`/`realpath` 25; `sha256sum\|shasum` 104 / 39; `xargs -r` 7; `sort -V` 3 | `scripts/delegate-outcome.sh` (1135-z8gn: `sed -i` on BSD silently does nothing); `build.sh` 761-g36m (bash-4 construct blocked every macOS push); `build.sh` :: `_pf_now` (1614-5x7m); row 2731-pe98 (a `printf '%(%s)T'` "optimisation" in `lib-common.sh` broke every darwin preflight) | `check-bash-dialect.lua`, `idiom-parity-corpus.txt` |
| 14 | Git plumbing under a moving trunk / inherited repo location | `git` 1,164 sites / 120 files; `rev-parse` 230 / 79; `fetch` 54 / 24; `merge-base` 44 / 18; 104 in `scripts/land-queue.sh` | `build.sh` top-level `unset GIT_DIR …` (2224-gdir: a hook-launched fixture followed `GIT_DIR` and set `credential.helper=manager` on the real repo); `scripts/land-on-platform-branch.sh` header (grep for `branch -> branch` also matches the rejection line); `build.sh` 1024-c3h3 (a SHA captured before a rewrite names a ref that never reaches origin) | `check-fixture-scratch-git-added.lua`; row 2128-9q5a |
| 15 | Podman | 257 sites / 46 files | `build-forge.sh` (798-rvqb: remote mode inferred from a socket file existing); `images/default/config-overlay/mcp/forge-plan.sh` (1003-v3dc: "not permitted" is not "absent"); `build.sh` :: `_ensure_litmus_podman_cli` (1270-5mz8) | `crates/tillandsias-podman`, `tillandsias-podman-cli`, `scripts/test-support/podman-mock.sh` |
| 16 | `eval` of configured command strings | 54 sites / 13 files; 18 in `scripts/land-queue.sh`, 8 in `scripts/run-litmus-test.sh`, 11 in `scripts/litmus-stdlib.sh` | `scripts/land-queue.sh` `BOUND_LITMUS` default is a quoted command string (2723-zfsa) | none |
| 17 | Missing-runner handled per call site | 175 `script run` sites in 53 `.sh` files, 83 distinct (file, function) launch points | `build.sh` :: `_run_lua_decider`; `scripts/relay-preflight.sh` :: `_lua_runner`, `_run_decider`; `scripts/run-litmus-test.sh` :: `_litmus_require_plan_binary`; nine `images/default/lib-*.sh` each with its own "beside this file or `/usr/local/lib/tillandsias/lua`" loop | none |

Not individually audited: the 328 read loops, the 2,865 `2>/dev/null` sites and the 1,059 `|| true`
sites. The counts say where to look, not what is wrong.

---

## 2. What already exists in Lua, and what is duplicated or under-used

### 2.1 Host primitives (plan binary) [V, read in `crates/tillandsias-plan/src`]

| Table | Functions | Source |
|---|---|---|
| `proc` | `run{argv,cwd,env,env_unset,stdin,timeout_ms,group,detach,capture_bytes}` → `{status = exited\|signaled\|timed_out\|spawn_failed\|policy_*, code, ok, stdout, stderr, truncated, dropped, wall_ms, run_id, rule_id, why, remedy}`; `spawn` (+ `on_line`, `on_exit`); `chain`, `all`, `select` | `lua_predicate.rs` :: `proc_run`, `proc_result_to_lua`; `lua_process.rs` |
| `fs` (repo-rooted) | `read`, `write` (atomic), `mkdir`, `list`, `exists`, `walk`, `listen_unix`, `connect_unix` | `lua_predicate.rs` :: `register_fs_write_verbs`; `script_run.rs` :: `register` |
| `scratch` (one declared root under `$TMPDIR`, `<repo>/target` or `$CARGO_TARGET_DIR`) | `declare`, `root`, `mkdir`, `write`, `read`, `list`, `exists`, `rm`, `rename`, `chmod`, `lock{shared,timeout_ms}` | `scratch_root.rs` |
| `verdict` | `ok`, `skip`, `advisory`, `refused` (1), `blocked` (2), `could_not_run` (3), `emit(line, code)`, `classify`; a script with no verdict exits 1 `refused:no-verdict:<name>` | `script_run.rs` :: `register`, `classify`, `LEGACY_VERDICT_WORDS` |
| `text` | `lines`, `split`, `trim`, `starts_with`, `contains`, `escape`, `count_lines`, `first_match`, `is_match`, `captures_all`, `find`, `strip_line_comments` | `script_run.rs` |
| `json`, `yaml`, `hash`, `path`, `time` | `parse/encode/query`, `parse`, `sha256`, `join/basename/dirname/normalize`, `now_ms/iso_utc` | `lua_std.rs` :: `register` |
| `env`, `stdin`, `out`, `log`, `require` | `env.get` refuses a name not in the `-- @env` header; `require` resolves `lib/lua` | `script_run.rs` :: `parse_header`, `install_require` |
| determinism | sorted `pairs`, `table.keys`, `table.is_empty`; `next` and `os.setlocale` withheld | `lua_std.rs` :: `determinism` |
| CLI verbs | `run` (argv door), `lock run`, `script run [--helper] [--timeout]`, `script classify`, `json`, `yaml-get`, `hash`, `time` | `run_verb.rs`, `lock_run.rs`, `script_run.rs` :: `cli_run` |
| Embedded Lua | five hook templates and four expert modules via `include_str!` | `discipline_hooks.rs`, `lua_runtime.rs` |

Not in the host: no `git` table, no `podman` table, no absolute-path read outside the repo and the scratch
root, no `fs.remove/rename/stat/is_dir/chmod` (deliberate: `scratch_root.rs` says the scratch door exists
"without widening `fs.*`"), no time parsing, no "who am I" (runner path, repo root, OS) accessor.

### 2.2 Lua libraries (`lib/lua/common`, 16 files, 1,690 lines) [V]

| Module | Users (files) | Note |
|---|---|---|
| `common.fixture` | 694 | test kit **and** the only home of host helpers: `repo_root`, `posix_shell`, `which`, `native_path`, `plain_path`, `is_abs`, `plan_binary`, `gate_inherit` |
| `common.listed_read` | 28 | read every listed file or block (2417-jzhh) |
| `common.verdict` | 7 direct (via fixture otherwise) | four house lines |
| `privatebus` 9, `land_queue_fixture` 9, `gitimage` 6, `cargotest` 6, `cargosites` 6, `agent_seed_world` 6, `trace_coverage` 3, `studio_lane` 3, `forge_image` 3, `embed_http` 3, `argv_batch` 3, `preflight_judge` 2, `policybin` 2 | | domain-specific |

Image side: `images/default/lua/` (14 modules, run with `script run --helper`), `images/default/cli/*`
(distro Lua, 3,090 lines, with its own `q` ×5, `sh` ×3, `env` ×3, `die` ×3 helpers).

### 2.3 Duplication and under-use [V counts over `scripts/lua`, 847 tests + 308 others]

| What | Count | Why it matters |
|---|---|---|
| `local function run(` | 242 files, **211 distinct bodies** | return shape varies: result table, `(code, out)`, `(out, code)`, `ok` |
| `local function git(` | 118 files, 108 bodies | failure is `nil`, `false`, `""` or a table depending on the file |
| `local function has(` | 123 files | `text.contains` exists (1,556 uses) |
| `local function sh(` | 62 files, 58 bodies | one uses `io.popen(cmd .. " 2>/dev/null")` (`bench-small-models-engine.lua`) |
| `local function read(` / `rd(` / `cat(` | 53 / 23 / 9 files | three spawn `cat`; several return `""` on failure |
| `local function lines(` / `lines_of(` | 49 / 12 files, 38 + 11 bodies | disagree on trailing and empty lines; `text.lines` exists (714 uses) |
| `local function arm(` in tests | 177 files, 77 of which also require `common.fixture` | `T:arm` exists |
| `local function cleanup(` | 52 files, 52 bodies | all spawn `rm -rf` |
| `git rev-parse --show-toplevel` spawned | 263 files (413 others use `fixture.repo_root()`, 3 do both) | the runner already resolved the root (`lua_predicate.rs` :: `script_repo_root`) |
| own plan-binary resolution | 130 files source `plan-binary-probe.sh` through bash; 289 call `fixture.plan_binary()`, which also spawns bash on the 513-line probe | deciders already receive `TILLANDSIAS_SCRIPT_RUNNER_BIN` from `build.sh` :: `_run_lua_decider` (1570-mxcg) |
| coreutils spawned for file work | `rm -r` in 257 files, `test -f/-e/-d` in 106, `cat` in 59, `mktemp` in 19, `tee` (as write) in 15, `uname` in 50 | `scratch.rm` has 8 users |
| embedded bash | `-s` in 298 files (44 non-test), `-c` in 123 | pitfalls 1-7 carried into the port |
| result checks | `.code == 0` 589 sites; `status == "exited" and code == 0` 107; `.ok` 44; `.truncated` in **2 files** | 91 non-test deciders never read `.status` or `.ok` |
| tests that require the kit and still call `proc.run` raw | 302 of 635 | bypasses `T:run`'s policy-refusal check (2392-2gm8) |

Shell side, for comparison: 85 function names are defined in two or more `.sh` files; `_afford` in 24
(byte-identical one-liner), `cleanup` 16, `usage` 14, `die` 9. Verified byte-identical across files:
`_tillandsias_spec_index_paths` (`forge-plan.sh`, `spec-index-ensure.sh`, `lib-expert-capability.sh`) and
`resolve_plan_index` (`forge-plan.sh`, `project-info.sh`). Verified diverged (25 diff lines):
`resolve_plan_bin` in the same two MCP servers. Two copies of the plan-lane predicate, kept in step by a
litmus: `scripts/land-queue.sh` :: `plan_lane_path_admitted` and
`scripts/hooks/pre-push-local-gate.sh` :: `_plan_lane_path_admitted`. Two copies of the validator-surface
hash: `pre-push-local-gate.sh` :: `_validator_surface_hash` and
`check-plan-binary-current.sh` :: `_vs_surface_hash`, beside the binary's own `validator-surface-hash`.

---

## 3. Proposed shared runtime

Seven libraries and three small host additions. Nothing here adds a `.sh`, a `.py` or a `jq` site.

### L1 `common.proc` (Lua) — a child's outcome is typed once

```
proc.checked(spec)            -> r                    -- r as proc.run, plus r.kind
    r.kind = "ok" | "failed" | "could_not_run" | "timed_out" | "denied" | "truncated"
proc.must(name, spec)         -> stdout               -- kind ~= "ok" ends the script:
                                                      --   failed        -> caller's handler or refused:<name>
                                                      --   anything else -> could-not-run:<name>:<kind>:<argv0>, exit 3
proc.answer(name, spec, map)  -> value                -- map = { [0] = v0, [1] = v1 }: exit codes that ARE answers
                                                      -- (git diff --quiet, grep, merge-base --is-ancestor); any other
                                                      -- outcome is could-not-run
proc.lines(name, spec)        -> { line, ... }        -- must + split, refuses a truncated capture
```

Makes impossible: could-not-run read as pass or as a refusal (pitfall 5); judging a clipped capture
(pitfall 6); a policy denial read as "tool absent" (row 2255-pith is the same defect).
Replaces: 242 local `run`, `T:run`'s inline policy check, the 91 status-blind deciders.

### L2 `common.git` (Lua on L1) — plumbing with one failure meaning

```
git.root()                         -> abs path        -- host.repo_root(), no spawn
git.rev(ref [, cwd])               -> sha | nil       -- nil only for "no such ref" (exit 1 of rev-parse --verify --quiet)
git.is_ancestor(a, b [, cwd])      -> bool            -- exit 0/1 are answers; 128 is could-not-run
git.merge_base(a, b)               -> sha | nil
git.changed(base, head, {filter=}) -> { path, ... }   -- -z, NUL-split, truncation refused
git.ls(patterns, {others=})        -> { path, ... }
git.show(ref, path)                -> bytes | nil
git.fetch(remote, refspecs, {timeout_ms=}) -> ok, kind
git.push(remote, refspec, {timeout_ms=})   -> { landed = bool, remote_sha =, rejected = reason }
                                   -- landed is proven by ls-remote equality, never by grepping push output
git.run(args, {cwd=, name=})       -> r               -- escape hatch, still typed
```

Every call runs with `GIT_DIR`, `GIT_WORK_TREE`, `GIT_INDEX_FILE`, `GIT_COMMON_DIR`, `GIT_PREFIX` unset and
`GIT_TERMINAL_PROMPT=0`.
Makes impossible: 2224-gdir (inherited repo location), the two `land-on-platform-branch.sh` header bugs,
"git failed" read as "no changes" (section 7, item 1).
Replaces: 118 local `git`, 263 `show-toplevel` spawns, the push/verify loops in
`land-on-platform-branch.sh`, `mo-full-attest.sh` :: `remote_head`/`remote_contains`/`converge_remote`.

### L3 `common.host` (Lua) + host table `host` (Rust)

```
-- Rust, in script_run.rs :: register (no spawn, no probe):
host.runner()      -> abs path of the plan binary running this script
host.repo_root()   -> the root the runner already resolved
host.os()          -> "linux" | "darwin" | "windows"      host.arch() -> "x86_64" | "aarch64"
-- Lua, moved out of common.fixture and re-exported from it unchanged:
host.posix_shell([default])   host.which(tool [, path])   host.native_path(p)
host.plain_path(p)            host.is_abs(p)              host.in_forge() / host.in_wsl()
```

Makes impossible: a second plan-binary resolution that disagrees with the runner (704-zcgi class);
a `pwd -P` root on MSYS.
Replaces: 130 bash-sourced probes, the bash spawn inside `fixture.plan_binary()` (289 files, no edits
needed), 50 `uname` spawns.
Open question, not answered here: some fixtures want the CHECKOUT's binary, not the runner's. Keep
`fixture.plan_binary()` as the probing form for those and make `host.runner()` the default for deciders.

### L4 `common.shell` (Lua on L1) — the one way to run embedded POSIX shell

```
shell.run(name, body, {args=, cwd=, env=, stdin=, timeout_ms=, strict=true}) -> r (typed as L1)
shell.must(name, body, opts) -> stdout
```

The body is written to the scratch root and run as a FILE (`<posix_shell> <file> args…`), never on stdin;
the child's stdin is `/dev/null` unless `stdin=` is given; `strict` prepends `set -euo pipefail`.
Makes impossible: a child inside the body eating the rest of the script (the 1520-zjmk class, documented
once in `test-wsl-exec-channel-carries-exit-status.lua`); an embedded pipeline with no pipefail.
Replaces: 62 local `sh`, the 298 `-s` sites as they are touched. A ratchet counts raw
`posix_shell(), "-s"` and `"-c"` sites so the number only falls.

### L5 `common.strings` (Lua, pure) — aliases, and a lint

`lines(s)`, `nonempty_lines(s)`, `first_line(s)`, `has(s, lit)`, `starts(s, p)`, `nonempty(v)`,
`getenv(k)` (env.get with `""` → nil). All one-liners over `text.*`. The value is the lint: an ADDED
`scripts/lua` file that defines `local function run|git|sh|lines|lines_of|has|read|rd|cat|first_line|
nonempty|getenv|trim|arm` is refused with the module to require (advisory first, per the
backlog-by-carried-obligations rule). Pure Lua, so it also loads under the distro `lua5.4`.

### L6 `common.lock` (Lua on `scratch.lock`) — one lock with a named holder

```
lock.with(name, {shared=, timeout_ms=}, fn) -> fn's results | nil, "timeout", holder
lock.holder(name) -> { pid=, cmd=, since= } | nil
```

Makes impossible: a leaked holder reading as a busy one (2471-kdkr); a child inheriting the lock fd
(order 283; `lock_run.rs` already opens with `O_CLOEXEC`).
Replaces, as their owners port: `cycle-checkout-lock.sh`, `build-image.sh` :: `_acquire_build_lock`,
`land-queue.sh` :: `_lock_holder`, `spec-index-ensure.sh` lock dir.

### L7 The launcher (shell side, in an EXISTING file) + helper lookup (Rust)

`scripts/plan-binary-probe.sh` gains one function (the file is already sourced by 473 files):

```
plan_lua_run <script.lua> [--helper] [--timeout D] [-- args…]
   could-not-run:lua-host:<script>:no-plan-binary       exit 3
   could-not-run:lua-host:<script>:no-script-runner     exit 3   (binary predates `script`)
   could-not-run:lua-host:<script>:stale-plan-binary    exit 3   (plan_binary_is_stale)
   otherwise the script's own verdict and exit code, untouched
```

and resolves the binary ONCE per shell (`_PBP_RESOLVED`), which is the caching opening in section 6.
Rust: `script run --helper-module <name>` resolves `<name>.lua` beside the caller's lib dir or under
`/usr/local/lib/tillandsias/lua`, and names a missing module
(`could-not-run:lua-helper:<name>:module-missing`) instead of returning empty.
Makes impossible: a missing or stale host passing silently (section 7, items 2 and 4).
Replaces: 83 launch points; the nine per-lib lookup loops in `images/default/lib-*.sh`.

### What each regime can run

| Regime | Runtime available | Class |
|---|---|---|
| Dev host after first build; gate; land queue | plan binary, `script run` | Lua + all libraries |
| Before the first compile (`build.sh` top, `with-*-builder.sh`, `ensure_toolbox.sh`, `setup-podman-registries.sh`, installers, `verify.sh`) | bash 3.2+ only | allowlisted shell; logic that grows belongs in the binary (Rust) and is called after the build |
| Git hooks | git execs `sh`; the binary may be absent or stale | allowlisted shell stub that proves the binary current, then `plan_lua_run`; hook templates are already EMBEDDED Lua (`discipline_hooks.rs`) |
| Forge image | static musl plan binary, required at image build (`images/default/Containerfile`, 2690-3msj) | Lua helpers via `script run --helper`; `export_*` functions stay shell because they mutate the caller's environment |
| git, vault, proxy, inference images | distro `lua5.4` + lfs + lpeg (2413-thcz, runtime only); no plan binary; ruby in the git image | pure-Lua modules only (L5); policy decisions are Rust's job (`tillandsias-policy`, not shipped in the git image today [V: absent from `images/git/Containerfile`]); needs ruling R14 |
| Release workflow, Linux job | nix-built `result-plan/bin/tillandsias-plan` after the build step (`release.yml`) | Lua after that step; `check-release-asset-integrity.sh` also runs in the macOS and Windows jobs, where no plan binary exists: stays shell or becomes a Rust subcommand of a shipped binary |
| WSL2 builder guest | guest plan binary can be stale (row 1555-f6wy); row 2420-rd7x | shell until 2420-rd7x |

---

## 4. The 25 largest scripts

All 25 have live callers [V: reference census in `scratch-scripts/callers.json`]. "c%" = share of comment
lines. Targets: **Lua**, **Rust**, **stay** (shell kernel remains).

| # | Script (lines, c%) | What it does | Seams | Target | Blocked by | Risk if wrong | Needs first |
|---|---|---|---|---|---|---|---|
| 1 | `build.sh` (8,012, 43%) | every dev mode; the gate | (a) bootstrap: lines 1-360, re-exec, cargo, install: stay. (b) preflight door `_pf_*` (~840 lines). (c) step scheduler `_gs_*` (~600). (d) the `--check` block, 3,419 lines: 179 `_step`, 183 `_run_lua_decider`, 40 `.sh` invocations, 1,678 comment lines; it is a roster written as code | stay (launcher); (b) Lua; (d) becomes `gate-steps.d` data | 1520-z95v waits on 1384-aixy, which looks delivered (section 5.3) | a step dropped while moving is a guard removed | L7, L1 |
| 2 | `images/default/lib-common.sh` (6,091, 38%) | sourced by every forge entrypoint; 138 functions | mirror clone 780-1,400; experts 1,559-2,480; harness install and Claude refresh 2,529-4,480 (~1,950 lines); overlays and seeds 4,521-4,840 (in flight: 2719-rjry, 2720-b9aj); startup context 5,018-6,000 (Lua already: `startup-context.lua`); env exports 5,151-5,380: stay | Lua helpers per seam; a shell kernel of exports | 2080-zadh (ready); darwin fixtures run these functions under bash 3.2 (2731-pe98) | every user's forge launch | L7 helper lookup, L1 |
| 3 | `scripts/run-litmus-test.sh` (3,602, 38%) | litmus runner | selection and filters (`get_*`, `size_matches_filter`, diff scope: ~500 lines, hand YAML parser `yaml_get`, `_yaml_jq`); `run_litmus_test_file` is ONE 824-line function; summary and JSON (`print_summary` 241) | Lua; steps stay shell strings run through L4 | litmus `command:` values are bash (8 `eval`); `litmus-run-one.lua` (126) and `litmus-decide.lua` (483) already exist | release tier reads its verdict | L4, L1 |
| 4 | `scripts/hooks/pre-push-local-gate.sh` (2,573, 49%) | trunk's only automated protection | `attempt_plan_only_lane` is ONE 1,112-line function; `enforce_stamp_scope`; `enforce_release_freeze`; validator-surface staleness judge | stay: shell kernel (resolve, staleness, refuse by name) + Lua for the lanes | the staleness judge cannot run on the binary it judges | a weakened hook lands red trees | L7, L2 |
| 5 | `scripts/land-queue.sh` (2,171, 32%) | serialized lander | queue read (`read_queue`, gh); gate env (`gate_env_for`, `_gate_clean_env`); trains and bundles (`try_batch` 209 lines, `train_*`); status publishing (`_lq_*`); daily (`daily_full_run`, `daily_auto_cut`) | Lua, in slices, after #15 | 104 git sites; 18 `eval`; gh on a locked keyring; cannot be edited while it runs | lands the wrong tree | L2, L6, L1 |
| 6 | `scripts/local-ci.sh` (1,974, 26%) | release-tier suite | check catalog; "recently landed guards" (copy-pasted blocks); `write_convergence_artifacts` (296); rust tests | Lua (slices already filed: 2215-beb5, 2223-bzsn, 2224-x32n, 2231-zmzd) | 2215-beb5 (explicit env pass-through) | release gate | L7 |
| 7 | `images/default/config-overlay/mcp/forge-plan.sh` (1,938, 37%) | MCP stdio server; every tool calls the plan binary | envelope builders; JSON-RPC loop (1,018 top-level lines); 67 `jq` sites | **Rust** (an MCP mode of the binary it already wraps) | none found | every agent's read path | none |
| 8 | `scripts/cycle-metrics.sh` (1,720, 53%) | end-of-cycle report | straight-line, 2 functions; sections by metric | Lua | none | advisory only | L1, L5 |
| 9 | `scripts/check-credential-channel.sh` (1,552, 54%) | credential guard | `credential_channel_verdict` is ONE 738-line function; `forge_upstream_auth_verdict` (209); bounded/abandoned keyring calls | Lua, LAST | needs "abandon, never kill" proven on `proc.run{detach}`; 755-line fixture | hung pushes; wrong credential verdict | L1 |
| 10 | `images/default/config-overlay/mcp/project-info.sh` (1,506, 32%) | MCP stdio server | same shape as #7; 66 `jq`; duplicates `resolve_plan_index`, `resolve_plan_bin` | **Rust**, with #7 | none found | as #7 | none |
| 11 | `scripts/select-work-batch.sh` (1,380, 50%) | picks a cycle's batch | scoring (`_score_epics`), 28 `awk`; cohesion; budget | Lua over `select-rows` | none | wrong work, not wrong code | L1, L5 |
| 12 | `scripts/gate-stamp.sh` (1,133, 61%) | stamp compute/verify | `compute` (298 lines) | **Rust** [I]; other agent's call | runs from the hook (stale-binary regime) | stamp accepts an ungated tree | — |
| 13 | `images/inference/entrypoint.sh` (1,033, 45%) | PID 1 of the inference image | CA injection (duplicated across entrypoints), engine choice, pull + failure classification, supervise | stay | distro Lua only; row 1135-u6nq (no signal trap) | engine does not start | R14 |
| 14 | `scripts/spec-index-ensure.sh` (1,031, 54%) | embeds chunks into vectors | paths (duplicated ×3), lock, POST loop, publish | **Rust** [I] (`spec-index --embed`; chunker, retriever and `tillandsias-embed` are already Rust) | none found | experts refuse | — |
| 15 | `scripts/land-on-platform-branch.sh` (999, 50%) | rebase, gate, push, prove | 962 top-level lines, 52 git sites | Lua (1443-u66u, ready) | wants L2 first | false "LANDED" | L2 |
| 16 | `images/git/entrypoint.sh` (980, 42%) | PID 1 of the mirror | vault agent, sshd, daemon, reconciler, shutdown | stay | distro Lua only | mirror down | R14 |
| 17 | `scripts/build-image.sh` (956, 21%) | podman build with source-hash cache | staleness, lock, build + timeout, tags, telemetry | **Rust** [I] (unify with `tillandsias-core` `image_builder.rs`; row 1344-q6uc says the two paths build one tag differently) | none found | stale image shipped | — |
| 18 | `scripts/check-capability-row.sh` (927, 50%) | is this host in the matrix | `check` (175); `fixture` (416 lines, 45% of the file, reached by `fixture` argument) | Lua; fixture becomes `test-*.lua` | none | host silently unscheduled | L1, L3 |
| 19 | `scripts/gate-changed.sh` (899, 28%) | `--changed` fast loop | input map; runner (`_fx_*`) | Lua; other agent owns semantics | — | developer loop only | L1, L2 |
| 20 | `scripts/relay-preflight.sh` (851, 25%) | one-command relay preflight | fetch/merge; `_run_decider` (14 launches); crates; litmus | Lua | coordinator lands on its verdict; 538-line fixture | red tree relayed | L7, L2 |
| 21 | `scripts/check-mcp-expert-health.sh` (806, 36%) | MCP liveness probe | `probe_*`; `fixture` (231 lines) | Lua | needs `proc.spawn` request/response | outage unseen | L1 |
| 22 | `images/git/pre-receive-hook.sh` (794, 29%) | mirror policy + upstream relay (`#!/bin/sh`) | YAML validation; discipline (`discipline_*`); workflow allow-list; stale-base revert; relay | **Rust** for policy (`tillandsias-policy`); relay stays | the binary is not in the image; validator falls back to ruby | a push accepted that upstream refused | R14 |
| 23 | `scripts/test-check-credential-channel.sh` (755, 33%) | fixture for #9 | — | Lua, with #9 | #9 | — | L1, L2 |
| 24 | `scripts/mo-full-attest.sh` (745, 39%) | full-mode attestation | `remote_head`, `remote_contains`, `converge_remote`; `check_log`; `record_attest`; `fixture` (237 lines) | Lua (pilot for L2) | none | false attestation | L2 |
| 25 | `scripts/with-tillandsias-builder.sh` (692, 53%) | Silverblue toolbox re-exec, sourced first by `build.sh` | toolbox ensure; host-escape shims; nextest ensure | stay | runs before any binary | every Silverblue build | — |

### Dead code and scripts without a live caller

- No uncalled function was found in the eleven largest scripts by a crude definition-versus-use probe
  (not exhaustive: dynamic dispatch through variables is invisible to it).
- **README family, no code caller [V]:** `scripts/regenerate-readme.sh` (164),
  `scripts/install-readme-pre-push-hook.sh` (71), `scripts/summarize-{cargo,go-mod,nix,package-json,
  pubspec,pyproject}.sh`. Evidence: no `.sh`, `.rs`, `Containerfile`, `.nix`, `.lua` or `.toml` outside
  the family names them except `scripts/lua/test-summarize-pubspec.lua`; no image copies them. They are
  named by a cheatsheet, a spec and `images/default/config-overlay/opencode/agent/bootstrap-readme.md`,
  which tells the in-forge agent to run `regenerate-readme.sh` — a script the image does not ship.
- **`scripts/research-warp-sidecar-rootless.sh` (314):** only an unticked openspec task names it. Row
  2534-dlsh looked at it on 2026-12-05 and kept it on purpose.
- **Live by non-code callers only:** `scripts/forge-diagnostics-annex.sh` (a skill),
  `scripts/release-preflight-local.sh` (docs: an operator entry point),
  `scripts/tillandsias-host-push-cert.sh` (a skill), `scripts/install-chromium.sh`,
  `scripts/test-git-mirror-vault-agent-auto-auth.sh`, `scripts/test-mirror-agent-relogin-cap.sh`,
  `scripts/litmus-codex-e2e-launch.sh` (litmus `command:` lines).
- `images/default/locales/*.sh` have no literal caller: they are sourced by a computed path [I].

---

## 5. Migration order

### 5.1 Rows ready to file

Sizes: S under a day, M 1-3 days, L about a week. Every exit criterion is written to FAIL on
`0a3c1eb05`; the reason it fails today is in brackets.

**R1 — `common.proc`: a child's outcome is typed once** (M; deps: none; regimes: linux, darwin, native Windows)
Why: 91 non-test deciders read spawn failure, timeout, policy denial and truncation as an exit code;
one gate decider answers `ok` (section 7, item 1). Row 2255-pith is the same defect in fixtures.
Scope: `lib/lua/common/proc.lua`; `common.fixture` `T:run` built on it; ports of
`check-added-test-is-referenced.lua`, `loop-status-metrics-audit.lua`, `check-context-budget.lua`,
`gate-tree-hygiene.lua`, `probe-silverblue-update-skew.lua`; a ratchet
`scripts/lua/check-lua-proc-outcome-read.lua` with a floor file.
Exit: (1) `scripts/lua/test-common-proc.lua` passes six arms, one per `kind`, including an absent
program answering `could-not-run:<name>:could_not_run:<argv0>` exit 3 [fails: no such module];
(2) `check-added-test-is-referenced.lua` run with a `git` stub that exits 127 prints a
`could-not-run:` line and exits 3 [fails: prints `ok:added-test-referenced:0 checked`, exit 0];
(3) the ratchet prints `ok:lua-proc-outcome-read:<n>` with n ≤ 86 [fails: decider absent; today's count is 91].

**R2 — `host` table and `common.host`: no script re-derives who it is** (M; deps: 2225-prrt decided first; regimes: all three + forge)
Why: 263 files spawn `git rev-parse --show-toplevel`; 130 source the 513-line probe through bash;
289 more do it through `fixture.plan_binary()`.
Scope: `host.runner/repo_root/os/arch` in `script_run.rs` :: `register`; move the host helpers out of
`common.fixture` (re-exported, no caller edits); `fixture.repo_root()` uses `host.repo_root()`.
Exit: (1) a script calling `host.runner()` prints the path of the binary running it, on all three
platforms [fails: `host` is nil]; (2) `test-common-host.lua` run under `strace -f -e execve` (linux arm)
shows zero `execve` for `fixture.repo_root()` [fails: one `git` exec]; (3) a floor on
`"--show-toplevel"` sites in `scripts/lua` set at 263 and lowered by the pilot.

**R3 — `common.git`, proven by porting `mo-full-attest.sh`** (L; deps: R1, R2, 2128-9q5a; regimes: linux, darwin, MSYS)
Why: 118 local `git` helpers with 108 bodies; the two `land-on-platform-branch.sh` header bugs are a
library's job.
Scope: `lib/lua/common/git.lua`; `scripts/lua/mo-full-attest.lua` with every verdict string and exit
code of the `.sh`; its 237-line embedded `fixture` becomes `scripts/lua/test-mo-full-attest.lua`; the
`.sh` becomes a `plan_lua_run` stub until the next stable.
Exit: (1) `test-common-git.lua`: with `GIT_DIR` exported to a decoy repo, `git.rev("HEAD", scratch)`
answers the SCRATCH repo's head [fails: no module]; (2) `git.push` against a remote whose hook rejects
returns `landed = false` although the output contains `main -> main` [fails: no module];
(3) the new fixture's arms equal the old `fixture` arm list one for one, and a side-by-side run of
`.sh` and `.lua` over the fixture corpus gives identical stdout and exit codes
[fails: no `.lua`].

**R4 — `common.shell`: embedded shell runs as a file, strict, with no stdin** (M; deps: R1; regimes: linux, darwin, native Windows)
Why: 298 files pipe bash on stdin; 69 are strict; 61 guard stdin.
Scope: `lib/lua/common/shell.lua`; ports of five non-test embedders; a ratchet on raw
`"-s"` / `"-c"` sites (floors 298 and 123).
Exit: (1) `test-common-shell.lua` arm "child reads stdin": a two-line body (`cat >/dev/null`, then `echo reached`) prints
`reached` [fails today when written as `posix_shell(), "-s"`: `cat` consumes the rest of the script and
`reached` never prints — the arm keeps that raw form as its negative control]; (2) arm "failing
producer": `false | true` makes `shell.run` report `failed` [fails: no module]; (3) ratchet prints
n ≤ 293 [fails: decider absent].

**R5 — one launcher: `plan_lua_run`, and helper lookup in the host** (M; deps: none; regimes: linux, darwin, WSL, forge image)
Why: 83 launch points each handle a missing or stale host their own way; two pass silently today.
Scope: `plan_lua_run` in `scripts/plan-binary-probe.sh` with a per-shell resolution cache;
`script run --helper-module`; convert `scripts/local-ci.sh` (22 sites) and the nine
`images/default/lib-*.sh` lookups; `local-ci.sh` logs move from fixed `/tmp/<name>.log` to its run
directory.
Exit: (1) `local-ci.sh`'s dead-env check, run with `TILLANDSIAS_PLAN_BIN` pointing at a stub without
`script`, archives `could-not-run`, not `pass` [fails: archives `pass`, "treated as advisory-clean"];
(2) `lane_socket_state` with the module removed prints a `could-not-run:lua-helper:lane:module-missing`
line on stderr [fails: prints `unknown` and nothing else]; (3) no non-comment line of
`scripts/local-ci.sh` writes `/tmp/[a-z-]+\.log` [fails: 27 sites]; (4) a floor on distinct launch
points set at 83, lowered to ≤ 55.

**R6 — `common.strings` and the local-helper lint** (S; deps: R1-R4 landed; regimes: any one)
Why: 211 bodies of `run` exist because nothing says there is one.
Scope: `lib/lua/common/strings.lua` (pure Lua); `scripts/lua/check-lua-local-helper-added.lua`,
advisory, then gentle under the carried-obligations rule.
Exit: (1) a scratch commit adding a `scripts/lua` file with `local function git(` gets
`advisory:lua-local-helper:git:require common.git` [fails: decider absent]; (2) its fixture's
negative control (a file that requires `common.git` and defines nothing) is clean.

**R7 — `cycle-metrics.sh` to Lua** (L; deps: R1, R6; regimes: linux, darwin)
Why: 1,705 top-level lines of data shaping, advisory only: the cheapest proof that a 1,700-line script
ports without embedded shell.
Scope: `scripts/lua/cycle-metrics.lua`; the `.sh` becomes a stub.
Exit: (1) over a recorded metrics directory (fixture data), `.sh` and `.lua` outputs are byte-identical
[fails: no `.lua`]; (2) the port has zero raw `"-s"`/`"-c"` sites and zero `jq`/`awk` spawns, checked by
the R4 ratchet [fails: no file]; (3) `jq-callsite-floor.txt` drops the script's entry.

**R8 — `check-capability-row.sh` to Lua, fixture split out** (M; deps: R1, R2; regimes: linux, darwin, forge)
Why: 45% of the file is an embedded fixture; `iso_to_epoch` is a BSD/GNU `date` fork.
Scope: decider + `scripts/lua/test-check-capability-row.lua`; verdict words (`due:`, `unavailable:`,
`stale:`) already in `LEGACY_VERDICT_WORDS`.
Exit: (1) every arm of the old `fixture` has a same-named arm that passes [fails: no file];
(2) a mutant that makes `iso_to_epoch` return 0 turns at least one arm red (the control proves the
fixture reaches the function); (3) row 1046-c9it's case (a thirteen-day-old row answers `ok:`) is an
arm that is RED before the port's freshness fix and green after.

**R9 — `select-work-batch.sh` to Lua** (L; deps: R1, R6; regimes: linux, darwin, MSYS)
Scope: scoring and cohesion over `tillandsias-plan select-rows`; 28 `awk` sites go.
Exit: (1) for 20 recorded ledgers, the selected batch (packet ids, order) is identical between `.sh`
and `.lua` [fails: no `.lua`]; (2) 5 trapless `mktemp` sites become 0 in `bare-mktemp-floor.txt`.

**R10 — `build.sh --check` roster becomes data** (L; deps: R5, 2630-n2mm; coordinate with the gate agent; regimes: linux, darwin, WSL)
Why: 183 inline `_run_lua_decider` blocks are 3,419 lines of code that is really a list; each inline
call re-sources the probe.
Scope: move inline Lua steps to `scripts/gate-steps.d/*.step` in bundles of 20-30, verdict and
`_error` text unchanged; no step is dropped, re-ordered across a dependency, or made skippable.
Exit: (1) `scripts/lua/check-gate-roster-parity.lua` compares the set of deciders the gate runs
before and after each bundle from a recorded roster and refuses any difference
[fails: decider absent]; (2) `grep -c '_run_lua_decider "scripts/lua/' build.sh` ≤ 150 after the first
bundle [fails: 183]; (3) the preflight door's roster (source 5 in `_preflight_roster`) still lists
every moved decider.

**R11 — `lib-common.sh` by seam** (L per seam; deps: R5; regimes: forge image on linux, darwin fixtures)
Scope, in order: harness install and Claude refresh (lines 2,529-4,480) → `images/default/lua/`;
experts; mirror clone last. `export_*` stay shell.
Exit per seam: (1) `wc -l images/default/lib-common.sh` falls by at least the seam's size
[fails: 6,091]; (2) the seam's litmus and Lua fixtures are green on darwin (bash 3.2 host) and linux;
(3) `|| true` sites in the file fall (today 189) and none is added.

**R12 — MCP servers as a mode of the plan binary** (L; deps: none; regimes: forge image, dev host)
Why: `forge-plan.sh` and `project-info.sh` are 3,444 lines and 133 `jq` sites wrapping one binary, with
diverged copies of `resolve_plan_bin`.
Scope: Rust; tool names, envelopes and refusal strings unchanged; the `.sh` files become exec stubs.
Exit: (1) a recorded JSON-RPC transcript (initialize, tools/list, one call per tool) replays
byte-identically against the new mode [fails: no such subcommand]; (2) `jq-callsite-floor.txt` loses
133 sites; (3) with the binary absent the stub prints the existing `binary_missing_error` text.

**R13 — the bootstrap allowlist names what `build.sh` sources** (S; deps: none; regimes: any)
Why: `scripts/portability/bootstrap-shell-allowlist.txt` omits eight files `build.sh` sources before
any binary exists, so carried obligations offer them as ports.
Scope: add `scripts/with-tillandsias-builder.sh`, `with-wsl2-builder.sh`, `with-nix-builder.sh`,
`common.sh`, `timing-log.sh`, `change-class.sh`, `shared-target.sh`, `plan-binary-probe.sh`, each with
its reason; a decider derives the set from `build.sh`'s `source` lines.
Exit: `scripts/lua/check-bootstrap-sourced-allowlisted.lua` prints `ok:` [fails: decider absent; run by
hand it would name eight paths].

**R14 — ruling needed: which runtime the git, vault, proxy and inference images use for ports** (S, operator)
Plain ask: "Ports of the git mirror's scripts need process control the distro Lua does not have. Ship
the static plan binary in the git image (+10.9 MB), or keep those scripts shell and move only the
push policy into the Rust `tillandsias-policy` binary?"
Exit: the ruling recorded; `images/git/Containerfile`'s comment and row 2374-wy4f updated to match.

Suggested order: R13, R1, R5 (independent, small) → R2 → R3, R4 → R6 → pilots R7, R8 → R9, R10, R11,
R12 in parallel by host → existing rows 1443-u66u, land-queue slices, local-ci slices. R14 any time.

### 5.2 Host regimes

Every library row needs linux + darwin + native Windows (MSYS) runs: `common.fixture` carries at least six
order ids for Windows path and shell differences alone. R5 and R11 need a forge image run. R3 needs a
run where the pre-push hook exports `GIT_DIR`. A green on one regime belongs to that regime.

### 5.3 Existing rows this touches

| Row (status) | Relation | Suggested action |
|---|---|---|
| 2535-cmlu (ready) common.planbin/verdict/scratch/git/host | **duplicate**; exit criterion is `unscoreable` | close as superseded by R1-R5, or make it their umbrella |
| 2255-pith (ready) fixture reads policy-denied as tool-absent | same defect as R1 | fold into R1 |
| 1375-amye (ready) run verb for timeout/setsid/flock | looks **delivered** [I]: `run_verb.rs` (1443-8pur), `lock_run.rs` (2115-jkdv), `proc.run{group,detach,timeout_ms}` exist and `run_verb.rs` names 1375-amye | re-verify, then close or narrow to what is left |
| 1384-aixy (blocked) proc.run/spawn | `proc.spawn`, `on_line`, `on_exit`, `chain`, `all`, `select` are registered in `lua_process.rs` [V]; the blocker may be stale [I] | re-read; it blocks 1520-z95v (preflight door to Lua) |
| 1384-j3cv (ready) build.sh becomes a launcher | R10 is its first scoreable slice | add R10 as a child |
| 1443-u66u (ready) land-on-platform-branch to Lua | wants `common.git` | add depends_on R3 |
| 2211-etx9 (blocked), land-queue slices | `lib/lua/common/land_queue_fixture.lua` exists, so part is done [I] | re-read; order after 1443-u66u |
| 2215-beb5, 2223-bzsn, 2224-x32n, 2231-zmzd (blocked) local-ci slices | R5 converts the launch sites these slices need | re-order after R5 |
| 2080-zadh (ready, shown "blocked-on-parked" behind 2048-wu3h implemented) | R11 gives it seams | keep; add depends_on R5 |
| forge-lua-helpers `tasks.md` | task 0.1 (`--helper`) is unticked though nine libs use it [V] | tick, or say what is left |
| 2721-dr8r, 2726-g4dr, 2728-sj4h, 2738-x9yj, 2742-wqdc, 2747-uhab, 2751-de95 (in progress) lib-common forks → bash builtins | **conflict**: they polish shell that 2080-zadh/2719/2720 port, and 2731-pe98 is one of them breaking every darwin preflight | finish what is in flight, file no more; spend the effort on R11 seams |
| 2123-ivi5, 2118-2hda sigpipe here-string conversions | right for stays-shell files; wasted on module-bound files that will port | restrict to the allowlist + image set |
| 2524-mbnd (ready) module-bound obligation | compatible | add "a port uses common.* where a module exists" |
| 2128-9q5a (ready) door passes four `GIT_*` identity vars | prerequisite of R3 | do first |
| 2225-prrt (blocked) script run roots at inherited PROJECT_ROOT | decides what `host.repo_root()` returns | decide before R2 |
| 2630-n2mm (ready) step loader runs a `.lua` STEP_SCRIPT with bash | prerequisite of R10 | do first |
| 1917-host (ready) Lua host into its own crate | R2 and R5 add to `script_run.rs` | either order works; say which |
| 2374-wy4f (blocked "until the runtime ruling") | the ruling was made 2026-11-26 and 2413-jprz is implemented | unblock or re-state under R14 |
| 2113-nlpt (ready) native-lint scripts to Lua "once land-queue can call a Lua decider" | `land-queue.sh` already runs `check-native-lint-attested.lua` [V] | re-read; likely half done |
| 2420-rd7x (ready) WSL2 guest Lua runtime | regime prerequisite for guest-side ports | keep |
| 2080-iseg (ready), 2080-y8h7 (blocked, operator) line floors | compatible | keep |
| 1920-pcdr (ready) one plan cache dir | touches the same launch sites as R5 | bundle with R5 |

---

## 6. Caching openings inside single scripts (handed to the gate agent, not designed here)

1. `build.sh` :: `_run_lua_decider` sources `plan-binary-probe.sh` and runs `<bin> capabilities` on
   EVERY call: 183 inline calls per `--check` [V by reading; cost not measured]. `_nextest_transcript`
   re-sources the probe too. One resolution per gate is enough; `TILLANDSIAS_SCRIPT_RUNNER_BIN` already exists.
2. `scripts/local-ci.sh` resolves the binary inline per check
   (`"$(. scripts/plan-binary-probe.sh && resolve_plan_binary)" script run …`, at least 4 sites plus
   `_ss_plan`, `_cc_plan`, `_cli_plan`, `_dead_plan`, `_rrt_plan`) [V].
3. 289 Lua fixtures call `fixture.plan_binary()`: a bash spawn that sources the probe, which probes
   candidates by executing them [V structure; cost not measured].
4. 263 Lua files spawn `git rev-parse --show-toplevel`; 423 call `posix_shell()`, which spawns
   `git --exec-path` once per process [V].
5. `forge-plan.sh` and `project-info.sh` fork `jq` on every request path (67 and 66 sites) [V count].
6. `resolve_plan_binary` itself has no memo within a shell [I: no cache variable found in
   `scripts/plan-binary-probe.sh`].

---

## 7. Found broken today

1. **A gate decider answers `ok` when git could not run [V].**
   `scripts/lua/check-added-test-is-referenced.lua`: `git()` returns `r.code == 0`; `collect()` does
   `if not ok then return end`. A `git diff` that times out (120 s), fails to spawn, or is refused by
   policy yields zero candidates and the script prints `ok:added-test-referenced:0 checked` exit 0.
   The first check also reads "could not run `git rev-parse`" as "base ref unavailable" → `ok`.
   It is advisory by default (`TILLANDSIAS_ADDED_TEST_REFERENCE_ENFORCE`), so today it loses a warning,
   not a refusal.
2. **Same file: its population can no longer grow [V].** `SPECS = { "scripts/test-*.sh",
   "openspec/litmus-tests/*.yaml" }`. New fixtures are `scripts/lua/test-*.lua`, which are not
   candidates. Whether another guard covers an unreferenced added Lua fixture was not chased
   (`audit-guard-activation.lua` covers `check|audit|verify-*.lua` by its own header).
3. **`scripts/local-ci.sh` archives a could-not-run as `pass` [V].** The dead-env-branch advisory:
   with no plan binary, or a failing run (`2>/dev/null || true`), there is no verdict line, the log
   says "treated as advisory-clean", and `archive_check_log "dead-env-branches-advisory" "pass"` runs.
4. **Missing Lua module is silent in two image libs [V].** `images/default/lib-lane.sh` ::
   `lane_socket_state` prints `unknown` and `images/default/lib-provider-limit.sh` ::
   `_provider_limit_clock` returns 1 with no message when the `.lua` is absent (the missing BINARY is
   named; the missing MODULE is not). Fail-safe, but not "refuse by name".
5. **`scripts/local-ci.sh` evidence can be another run's [V structure, I consequence].** 27 fixed
   `/tmp/<name>.log` paths (for example `/tmp/binding-check.log`) are written and then archived by
   `archive_check_log`; two runs on one host share them.
6. **The bootstrap allowlist is short by eight files [V]** (row R13).
7. **An in-forge agent prompt names a script the image does not ship [V]:**
   `images/default/config-overlay/opencode/agent/bootstrap-readme.md` → `regenerate-readme.sh`.
8. **Two plan-binary resolvers in the MCP servers have diverged [V]:** `resolve_plan_bin` in
   `forge-plan.sh` and `project-info.sh` differ in 25 diff lines; which is right was not judged.
9. **`build.sh` sources two libraries with `2>/dev/null || true` [V]** (`timing-log.sh`,
   `change-class.sh`): the 914-ahsy shape. For `timing-log.sh` the comment says this is deliberate
   (682-emvg, telemetry must not change the exit code); `change-class.sh` feeds the change-class
   selector, and what a silent miss does there was not traced.

---

## 8. Not checked

- Nothing was run: no gate, build, fixture, container or timing. Every "cost" is a count of spawns, not
  a measurement.
- The 25 scripts were read by header, function outline and targeted passages, not line by line. The
  seams come from outlines; line ranges are approximate.
- Pitfall counts are regex matches on non-comment lines; heredoc bodies and strings are included. Only
  the sites named in the tables were read.
- Whether the three "Rust" targets marked [I] (gate-stamp, spec-index-ensure, build-image) fit the
  crates they would join was not examined.
- Open PRs were not read (no `gh`); a row above may already be in flight on a work ref.
- Rows were matched by title keywords over the folded ledger (1,798 open rows); a relevant row with an
  unrelated title would be missed. "Looks delivered" and "may be stale" are from reading code, not
  from the row's own events.
- The `tillandsias-plan lua` CLI class (runtime b) and `images/default/cli/*` were only sampled.
- macOS and Windows behaviour is taken from the comments' recorded measurements, not observed.
