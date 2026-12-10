# Gate time, caching, skips and trains — triage at linux-next 0a3c1eb05

Scope: gate wall time, caching, skips, trains and the plan rows for those. Read-only
investigation on 2026-12-10 (about 20:10Z). Source read from
`/srv/fastbuild/triage-0a3c1eb05/src`; evidence from `lq-evidence/`, the checkout's
timing log (`~/claudia/tillandsias/.cache/metrics/tillandsias-timing.jsonl`, read only),
`git reflog` / `git log` of the live checkout, and one `sccache --show-stats` query.
Every number is tagged **[M]** measured or **[I]** inferred.

## 0. Conclusions

1. **The queue wastes more than the gate does.** In the window covered by runs 286-294
   (2026-12-09T16:55Z to 12-10T20:00Z, about 27 h) the queue spent about 57,500 s in
   gates and about 23,200 s of that (40%) landed nothing [M]. Four causes account for
   nearly all of it, and each is detectable in seconds before the gate starts.
2. **`daily-run-red` is a false red, and it is not the big saving.** Both red daily
   proofs (12-09 and 12-10) were produced by a gate whose checkout was switched to
   `work/2657-393q` 5-9 s after the daily run detached onto trunk [M, reflog]. Trunk
   `bd107590e` was never judged. But the scoped tier the proof unlocks saves only about
   0-35 s per gate today (median 642-750 s scoped against 670-756 s full, 12-05 to
   12-08) [M], because only 10 of 343 step files and 7 inline steps declare inputs.
   Fixing it is cheap and necessary; the saving comes later, from declarations.
3. **The gate is serial where it matters.** Of a 943 s full gate, 305 s is the pooled
   `gate-steps.d` block and about 640 s is `build.sh`'s inline body, which runs one
   step at a time [M]. About 280 s of that inline body is nine shell fixtures that
   could sit in the pool, and about 216 s is cargo that could run beside it. No skip
   is needed to reach roughly 500-550 s [I].
4. **Cargo caching works; the touch that protects it mostly defeats it.** sccache hits
   98.6% of cacheable compiles, but 88% of rustc calls are not cacheable [M]. The
   precise gate-touch (2162-bpqz) engaged on 6 of 24 gate logs; the other 18 touched
   every tracked file and recompiled all 56 workspace units (about 88 s of cargo
   against about 62 s) [M].
5. **Strictly non-code PRs are rare.** Of about 300 landed PRs since 11-27, about 18
   (6%) touch only specs, docs or skills; about 45% touch scripts or litmus without
   Rust or images [M]. A docs train is a small win; skipping cargo for the no-Rust
   class is the larger one.

## 1. Time budget

### 1.1 One full single-PR gate (run id `gate-1796930338834-950926`, #1175, 943 s) [M]

Banner-to-banner wall time from the timing log's `wall_ms`, summing to 942.7 s.

| Phase | Wall s | Parallel? |
|---|---|---|
| Preamble, sidecar staging, fmt, fast refusals | 10 | serial |
| clippy strict x3 | 38 | cargo-parallel inside, serial between |
| plan ledger integrity (1.3 s own work, 44 s span) | 44 | serial; span not attributed |
| inline fixtures before tests | 30 | serial |
| workspace tests (nextest 24 s + doctests + convert) | 70 | serial phase |
| feature-gated tests (tray, listen-vsock) | 43 | serial phase |
| cloud-usage fixture, guest feature tests | 31 | serial |
| cross-target workspace clippy | 46 | serial phase |
| every-litmus-file-bound (660-ryhn) | 39 | serial |
| other inline phases under 3 s each (176 of them) | 56 | serial |
| **`gate-steps.d` (343 files)** | **305** | pool of 4, then 7 lanes, then 19 exclusive |
| metrics writer/reader fixture (1455-d7hc) | 32 | serial |
| pre-push empty-ref-list fixture (877-mynm) | 61 | serial |
| keep-going fixture (2253-iher) | 20 | serial |
| gate-step-pool fail-fast fixture (2430-ffst) | 52 | serial |
| pre-push work-ref-lane fixture | 41 | serial |
| router decision-span fixture | 13 | serial |
| remaining tail | 12 | serial |

Inside the 305 s block, from the `gate-steps pool:` / `gate-steps lanes:` lines of four
green train logs [M]: pool 225-226 steps at jobs=4 in 117-175 s; lanes 97 steps in
127-137 s; 19 exclusive steps take the rest (about 40-50 s [I]).

**Why load average is about 2.5.** `_run_gate_steps` (build.sh) is the only parallel
region. Everything else in the `--check` body is a straight line of `_step` blocks. The
lanes phase is 7 concurrent lanes each running one step at a time, and the exclusive
phase is one step at a time. Cargo phases use all cores but total about 216 s and are
short bursts.

**Not instrumented.**
- Steps run in the pool or lanes write no timing row (the worker subshell loses
  `_PHASE_LOG`): the 943 s gate has 202 step rows, a serial gate has 524. The 305 s
  block is opaque per step, per lane and per critical path.
- The 44 s span under "plan ledger integrity" with 1.3 s of own work.
- Per-lane durations, and which lane sets the 135 s.
- Queue time between candidates (row 2431-lprf).

A serial gate (`gate-1796886597578-998167`, 1336 s, 12-10T07:32Z) does carry per-step
rows. Its largest `gate-steps.d` members [M]: pending-capability-row 77 s, archiver
ready-set 69 s, door stale-index-lock 46 s, land-queue arms 40-64 42 s, credential
fixtures 40 s, changed-intake 40 s, image-freshness 33 s, metrics writer/reader 31 s,
loop-status audit 23 s. The pool cannot go below its longest member (77 s).

### 1.2 Gate duration trend [M]

Median green `build-check` on the main checkout: 562 s (11-26), 647 s (11-28), 676 s
(12-05), 725 s (12-07), 774 s (12-08), 819 s (12-09), 916 s (12-10). Two serial runs
four days apart differ by only 65 s (1270 s to 1335 s), and step files grew 312 to 344,
so added work does not explain +63%. Cause not determined; contention on the host is
the likeliest [I]. Per-step rows in the pool would settle it.

### 1.3 What is cached today, and hit rates

| Cache | Key | Evidence | Hit rate |
|---|---|---|---|
| Whole-gate memo (`gate-stamp.sh memo-check`) | tree digest, scope full, toolchain, dispatch | `build-check-memoized` rows; second train try 30-32 s | 16 hits in 2 days [M] |
| Terminology memo | dictionary, locales, checker | `terminology-check-hit` | 115 of 115 [M] |
| Archiver ready-set memo | every ledger file, archiver, plan binary | `archiver-check-hit/miss` | 44 of 116 (38%); a miss costs 69 s [M] |
| Bound-litmus verdict cache | tree ids of yaml, named paths, selecting paths, runner, lib/lua, plan crate; green only; 24 h TTL | `bound-litmus:` lines | 0 of 15 then 15 of 15 on retry; 59 of 101 on a fresh train [M] |
| Plan-binary refresh | cargo dep-info blob ids, lock, toolchain, binary | `plan-refresh:skipped:inputs-unchanged` | every candidate in run294 [M] |
| Precise gate-touch | last gated tree snapshot | `note:gate-touch:` | 6 of 24 logs (25%) [M] |
| Class selector under daily proof | declared `STEP_INPUTS` | `Gate-Skipped:` trailers | 0 since 12-09T11:50Z; 5-10 steps per land before [M] |
| sccache | rustc inputs | `sccache --show-stats` | 69 of 70 cacheable; 499 of 569 calls not cacheable [M] |

### 1.4 Waste in the last ten runs [M]

Train gates, 12-09T16:55Z to 12-10T20:00Z (`trains.log`):

| Outcome | Trains | Members | Gate s |
|---|---|---|---|
| landed | 8 | 20 | 7,407 |
| green, push did not land | 6 | 22 | 4,084 |
| red, bound litmus (after a green gate) | 4 | 14 | 3,949 |
| red, unjudged `preflight-fixtures-default-target.sh` | 3 | 10 | 2,588 |
| red, culprit named | 1 | 2 | 480 |
| red, unjudged no step named | 3 | 8 | 396 |
| rc 137 / 143 / 101 (host state) | 3 | 9 | 475 |
| abandoned at native lint (no gate) | 2 | 6 | 0 |

Single gates, runs 285-294: 33 landed (26,887 s); 5 requeued after a refused push
(4,607 s, all PR #1175); 8 evicted gate-failed (2,871 s); 4 evicted on bound litmus
after a green gate (3,785 s).

Total about 57,500 s of gate; about 23,200 s landed nothing. Lands: 53 in about 29 h.

By cause:

- **PR #1175: 8,691 s (15% of all gate time).** Its head `20923e870` lacks
  `scripts/lua/test-summarize-pubspec.lua`, which trunk has and none of its own commits
  touched (merge `935c133fd` dropped it). `pre-push-no-stale-base-revert.sh` refuses the
  push every time, correctly. The queue requeues instead of evicting, so it gated alone
  in five runs (900-954 s each) and voided all 8 recent `green:push-did-not-land`
  trains. The refusal is a pure function of the merge commit and is computable before
  the gate.
- **Bound litmus runs after the gate: 7,734 s.** A red found in 0-370 s of litmus is
  discovered after 900+ s of gate, for singles and trains alike.
- **Unjudged train reds on a diff-scoped guard: 2,588 s** (5,481 s over 12 trains since
  11-22). Today's red names `scripts/lua/test-forge-teardown-leaves-nothing.lua`
  (rc 124, no answer in 300 s, no gate step runs it). `train_step_cmd` only re-runs
  `test-*`/`check-*`, so the train goes unjudged, though the refusal line names a path
  that exactly one member added.
- All-time `trains.log` (165 trains since 11-22): 73 landed (195 members, 58,556 s);
  92 did not land (43,055 s); 17 of those were green and lost at push (13,660 s).

## 2. `daily-run-red`: what it is and why it is stuck

`daily_proof` (scripts/land-queue.sh) lets a land gate skip steps only against a green,
unskipped gate of a trunk commit published as `refs/attest/daily-full/<epoch>`. If the
newest `refs/attest/daily-red/<epoch>` is newer than the newest green, `_daily_why` is
`daily-run-red:<sha>` and `gate_env_for` points the selector at a marker that does not
exist, so every step runs. Newest green: 12-08T11:50Z (`e1675a15d`). Reds: 12-09T12:57Z
(`8621fd64d`) and 12-10T13:32Z (`bd107590e`).

What happened on 12-10 [M, reflog and `daily-full-gate.log`]:

```
05:31:33 PST  checkout: moving from bd107590e to linux-next          (previous queue run's cleanup)
05:31:36      checkout: moving from linux-next to bd107590e          (daily_full_run detaches)
05:31:41      checkout: moving from bd107590e to work/2657-393q      (someone else)
```

The gate then ran on `work/2657-393q` (`82635c8a9`, dated 12-07), which predates
`scripts/lua/check-stack-ledger-scoped.lua` (added 12-08, `c60bd3c71`). The log ends:
`could-not-run:check-stack-ledger-scoped ... could not be read: No such file or
directory`; `build-check` lasted 7.9 s, exit 1. `daily_full_run` published it as
daily-red. The 12-09 reflog shows the same three moves at 04:56:35 / :37 / :46. Who
made the third move is not recorded; the pattern (a session returning to its own branch
seconds after a queue run ends) is consistent both days [I].

Why it stays red:

- `daily_auto_cut` refuses on `daily-run-red` ("that needs a person, not a retry") and
  is only called on an empty queue; 27 candidates are waiting.
- The `tillandsias-daily-full.timer` next fires 12-11 about 12:00Z, waits for the lock,
  and is exposed to the same switch.
- So scoped lands have been off since 12-09T11:50Z and stay off at least another 16 h.

Two defects in `daily_full_run`, both from reading the code [I, not observed as a false
green]:

- A could-not-run (decider exit 3, surfaced by build.sh as exit 1) is published as a
  **red** about trunk.
- Nothing compares HEAD to `_dsha` after the gate. A switch onto a tree that happens to
  be green would publish a **green proof for a commit never gated**. The same gap
  exists for trains: `try_batch` pushes commit `$c` built from the union tree while the
  gate and the stamp describe whatever the working tree became, and the pre-push hook's
  `verify` compares the stamp against the working tree, not the pushed commit.

Observed switches inside a gate body in six days: one (12-05T14:42Z, that gate was red).
The two daily cases fall in the gate's preamble.

## 3. Ranked savings

Per-day figures assume about 45 green gates a day (40 on 12-10, 63 on 12-09) [M].

### S1. Refuse a doomed push before the gate — about 7,700 s/day while such a PR exists [M basis]

- Mechanism: at `merge+door` for singles and at `train:accept` per member, run the
  stale-base-revert computation on the merge result (same guard the hook runs, about
  1 s). A refusal evicts with the named file; a second identical refusal at the same
  head holds the PR.
- Inputs/key: the commits `base..merge` and their trees. Nothing ambient.
- Contract: the guard is unchanged and runs earlier as well as at push. Stronger.
- Failure mode: a false positive now evicts before a gate instead of after; the verdict
  is the one the push would give.
- Test that fails today: a queue fixture with a PR whose merge deletes a file none of
  its commits touched must print `evict:` naming the file and no `timing:…:gate=` line.
  Today it prints `gate=…` then `requeue:…push-did-not-land`.
- Depends on 2764-vkum (train push output), which is in progress.

### S2. Bound litmus before the gate — about 6,900 s/day [M basis]

- Mechanism: run `check-bound-prebuild-litmus.lua` before `$GATE` for singles and
  trains. On a train red, run only the red test against each member's own merge (cached
  per test) to name the culprit, drop it, re-form.
- Contract: same tests, same verdicts, different order. Nothing skipped.
- Failure mode: on a PR the gate would red anyway, up to the litmus budget (600 s,
  usually 0-160 s) is spent first.
- Test that fails today: fixture with a litmus-red candidate; the log must show the
  `bound-litmus:` line before `phase=gate`.
- Not checked: whether any bound litmus needs an artefact only the gate builds.

### S3. Name the member when a diff-scoped guard reds a train — about 2,300 s/day [M basis]

- Mechanism: in `train_diagnose`, when the last `red-script:` is a diff-scoped guard and
  its `refused:` line names a repo path, the culprit is the member whose
  `git diff --name-only base head` contains that path. Git only, no re-run.
- Contract: nobody is evicted by the train; the member leaves and its own gate judges it.
- Failure mode: two members touch the named path; then stay `unjudged` as today.
- Test that fails today: trains fixture arm where one member adds an ungated red
  fixture; expect `train:red:culprit=#n`. Today: `unjudged:scripts/preflight-fixtures-default-target.sh`.

### S4. Move the nine heavy inline fixtures into the pool — 150-220 s/gate, 7-10 ks/day [I]

- Candidates and measured cost: empty-ref-list 61, pool fail-fast 52, work-ref-lane 41,
  litmus bound-or-retired 39, metrics writer/reader 32, keep-going 20, router span 13,
  Lua source-agreement 12, cloud-usage 11. Total 281 s serial [M].
- Contract: every step still runs every gate. `_gs_pool` already refuses a gate that
  ran fewer step files than exist.
- Failure mode: a step that cannot share the host shows as a red that passes alone; the
  existing remedy is `STEP_SERIAL` plus a lane.
- Test: `check-gate-step-not-also-inline.lua` plus a timing criterion (R6 below).
- Belongs with the script-structure agent's work; listed here for the seconds.

### S5. Run the cargo chain beside the step pool — up to 150 s/gate [I]

- Clippy x4 (84 s) and three test phases (133 s) run while nothing else does [M]. Row
  2148-wwzk already describes compiling in the foreground and running test binaries
  beside the shell steps. Cargo-lane steps must wait for the chain.
- Peak RAM: `ok:gate-memory:52610MB available`, PSI 0.00 at gate start and end [M].
  Headroom exists for jobs 8 on this host; floor-tier hosts keep jobs low.
- Needs S7 first, or the result cannot be attributed.

### S6. Make the daily proof trustworthy and self-renewing — 0-35 s/gate today [M], precondition for S9/S10

- Mechanism: (a) record the expected commit and tree before any gate; after it, compare
  `git rev-parse HEAD` and the tree; a mismatch is `could-not-run:host:checkout-moved`
  — no ref, no eviction, no push. (b) exit 3 / `could-not-run:` in the daily log is not
  published as red. (c) with no valid proof and candidates waiting, the queue cuts the
  proof on the trunk tip before the first candidate; a red on sha A does not block a
  cut on sha B.
- Contract: stronger; closes a false-red and a possible false-green.
- Tests that fail today: `--daily-full` with a gate command that switches branch and
  exits 1 must exit 3 and push no `refs/attest/daily-red/*` (today it pushes one); the
  same with exit 0 must push no `refs/attest/daily-full/*` (today it would).

### S7. Per-step timing rows from pool and lane workers — 0 s, unlocks S4, S5, S8

- Each worker appends one row (run id, step file, lane, wall ms, rc) to the gate's
  private fallback log. Test: a pooled gate's run id has at least as many step rows as
  step files; today 0 of 343.

### S8. Precise gate-touch that survives the queue's own cargo runs — about 20 s/gate, 900 s/day [M basis]

- Today the snapshot is written only after a green gate and is voided by any
  `.fingerprint` newer than it. Bound litmus, the plan refresh, sidecar staging and
  every red gate write fingerprints, so the next gate touches everything (18 of 24).
- Mechanism: write the snapshot when the touch happens (the tree cargo is about to
  build), and accept it when the shared-target owner record has named only this
  checkout since. Within one checkout, git rewrites changed files with a new mtime, so
  cargo's own mtime test is sound; the hazard 1599-egzz names is another checkout
  building into the same target.
- Inputs the key must cover: checkout path, blob id per tracked path, dirty files by
  content, and proof that no other checkout or bare cargo built into this target.
- Failure that leaks if the proof is wrong: a green gate on another worktree's code.
  That is the original incident, so this row needs the full fixture: build from
  worktree B between two gates of A and assert the second gate of A falls back.
- Test that fails today: two consecutive gates of one checkout in one queue run both
  print `gate-touch:precise`.

### S9. Workspace tests and cross-target clippy join the generated cargo-input skip — up to 116 s/gate on about 45% of PRs [I]

- The three strict clippy passes and two feature-test steps already skip against
  `_CARGO_CLIPPY_INPUTS` / `_CARGO_FEATURE_TEST_INPUTS`, generated by
  `scan-cargo-test-repo-roots.lua` and checked by step 954. Workspace tests (70 s) and
  cross-target clippy (46 s) do not.
- Key: the generated list (crates, manifests, toolchain, `.cargo/**`, and every repo
  path a crate embeds or a test reads) against the candidate's diff plus ungated paths
  since the proof.
- Not covered by a path key: the rustc/clippy binaries (covered only by
  `rust-toolchain.toml`; a toolchain reinstalled under an unchanged pin is not),
  `RUSTFLAGS` and other env, tests that read live state (podman, clock, network). Tests
  in that last group must be excluded by name or the step stays unconditional.
- Failure that leaks: a test reads a repo path the scanner missed; a PR changes that
  path and the test is skipped until the next daily.
- Test: a scripts-only PR under a valid proof prints
  `skip:class-selector:cargo-workspace-tests`; adding an unlisted `include_str!` makes
  step 954 refuse.
- Depends on S6.

### S10. Verified `STEP_INPUTS` on pure fixtures — 100-300 s/gate when nothing they read changed [I]

- All 343 step files carry `STEP_READS` (recorded, never consulted). Only 10 carry
  `STEP_INPUTS`. The heavy pure fixtures (pending-capability-row 77 s, land-queue arms
  60 s, changed-intake 40 s, pool fail-fast 52 s, empty-ref-list 61 s) read a few
  scripts.
- A declaration is not a proof. Proposal: the daily full run executes each
  input-declaring step under a file-access tracer inside the builder toolbox and reds
  when observed repo reads are not a subset of declared plus implicit inputs.
  `gate-changed.sh` notes strace is absent from the toolbox; installing it there needs
  no sudo and no layering.
- A lint refuses `STEP_INPUTS` on any step with `STEP_HOST_STATE` or a lane of
  `podman`, `port`, `host` or `timing`: those read live state and cannot be
  content-keyed.
- Already covered by the selector: the step file, its script, `build.sh`,
  `change-class.sh`, `gate-stamp.sh`, and for plan-binary steps the plan crate,
  `Cargo.lock` and policy files (2178-luai). A mode-only change appears in
  `git diff --name-only`, so file modes are covered.
- Cached green is distinguishable: each skip prints `skip:class-selector:<id>`, the land
  carries `Gate-Skipped: N` and `Gate-Base: daily-proof`, and a gate that skipped
  anything cannot stamp scope full. The selector stores no verdicts, so a could-not-run
  cannot be cached as a pass.
- Failure that leaks: a read the tracer did not see (a path chosen by env or by date).
- Test: mutation — add a read of an undeclared file to a declared step; the daily run
  must red naming it. Today nothing notices.
- Depends on S6 and S7. Large.

### S11. Smaller items

- `fragments::compaction_on_the_real_ledger…` takes 22.8 s and sets the 24-30 s nextest
  wall (row 2439-8t6v): about 20 s/gate, no skip.
- Archiver memo: 69 s per miss, 62% miss. In the pool, so the wall effect is bounded by
  the pool's critical path. Rekeying away from the fragments (1437-cxt9) would skip a
  check whose verdict does depend on them; do not do it without a per-fragment proof.
  Making the check itself faster is the safe route.
- Pool jobs 4 to 8: at most 40-80 s, bounded by the 77 s step. Decide after S7.
- Batch K 4 to 6-8: gate cost per PR falls linearly, but only 8 of 26 recent trains
  landed. Raise K after S1-S3.

## 4. Non-code changes

**Lanes today.**

- Plan-only lane (`delta_plan_only`, `scripts/plan-lane-paths.txt`): six path arms under
  `plan/` (`index.d/*.yaml`, `issues/*.md` one level, `inbox`, `loop_status.d`,
  `deslop-sweeps.d`, `mo-full-attestations.d`). Gate is `"$PLAN" check`, about 4 s.
  Row 1183-2s7a (open) says the lane runs none of the plan-semantic checks; row 947-w9kx
  (open) says a merge touching only `plan/` falls out of the lane.
- Everything else — docs, cheatsheets, skills, openspec, methodology — takes the full
  gate. With a valid daily proof it would skip three clippy passes, two feature-test
  steps and a handful of steps (about 100 s); today nothing.
- `gate-changed.sh --intake` exists as a light gate for bundle members; row 2256-mvmy
  (blocked) says it reds landed-green changes.

**How many PRs.** About 300 landed PRs since 11-27 by path kind [M]: specs/docs/skills
only about 18; scripts and/or litmus without Rust or images about 135; Rust about 75;
images about 40. (166 further `land(` commits are plan-only adoption merges.)

**Files that look non-code but are read by code or image builds** [M, from the
generated `_CARGO_FEATURE_TEST_INPUTS` in build.sh and the crates' `include_*!` /
`rerun-if-changed` lines]:

- `skills/**` (embedded SKILL.md files), `research/**`, `locales/**`, `assets/**`,
  `observatorium/**`, `cloud/**`, `tools/**`, `images/**`, `VERSION`
- `.claude/CLAUDE.md`, `.gemini/GEMINI.md`, `.codex/**`, `.config/**`, `.tillandsias/**`
- `docs/cheatsheets/github-credential-tools.md`, `licences/acknowledgements/*.yaml`
- `openspec/groundtruth/local-experts/*.jsonl`, one file under `openspec/changes/`
- `plan/fleet/…` (one `include_str!`)
- `openspec/litmus-tests/*.yaml` are executed by the litmus runner: code.
- `methodology/*.yaml`, `methodology.yaml` are read by the plan binary and by
  `check-carried-obligations.lua`.
- `cheatsheets/**` are copied into the forge image.
- `docs/credits/stack.v1.json` is checked by the gate.

So a directory-named "docs lane" is unsafe. The safe granular path is the one that
exists: the class selector against a daily proof, keyed on generated and verified input
lists (S9, S10). A text-only train is then an ordinary train whose gate skips cargo and
most fixtures; with S6 + S9 a text-only union would save about 216 s of cargo [I].

## 5. Cargo, nextest, sccache, images

- **Shared target** works: `shared-target: on CARGO_TARGET_DIR=…/target (locked, owner …)`
  in every gate log [M]. `target/` is 82 GB; `target-debug: 53776MB>20480MB`.
- **sccache** works for what it can cache [M, one snapshot of the running server]: 569
  requests, 70 cacheable, 69 hits (98.6%), 499 not cacheable (299 multiple input files,
  183 crate-type). Cache is at its limit: 20 GiB of 20 GiB, so it is evicting. `Base
  directories (none)`: paths are not normalised, so a second worktree at another path
  cannot hit; the operator's ruling (one canonical target path) is the only thing
  providing cross-worktree hits today. Queue gates set `TILLANDSIAS_CARGO_INCREMENTAL=0`
  (1844-92bz), which is what makes workspace rlibs cacheable.
- **nextest** is in use [M]: `Summary [24.2s] 4005 tests run: 4005 passed, 34 skipped`
  and `Summary [6.9s] 607 tests run`. Row 2243-urcy is done. `.config/nextest.toml`:
  retries 0, fail-fast false.
- **Cargo cost per gate** [M]: 9-10 builds, about 86-92 s with the full touch
  (56 `Compiling` lines), about 60-65 s with the precise touch (5-8 lines).
- **Image-layer caching: not measurable.** `build-image.sh` reuses podman layers and
  keeps a hash per image; `--check` does not build images. The telemetry file
  (`~/.cache/tillandsias/telemetry/build-metrics.jsonl`, 93 rows) records
  `cache_hits: 0, steps: 0, bytes_downloaded: 0` in every row, so the instrument
  records nothing.
- **Disk.** `~/.cache/tillandsias/metrics/command-policy-audit.jsonl.1` is 18 GB and the
  checkout's `.cache/metrics/command-policy-audit.jsonl.1` is 8.8 GB (22 GB and 13 GB
  per directory). Three trains were abandoned at the host door for `disk-low` since
  11-22. `/srv/fastbuild` is 82% full.

## 6. Plan triage

Folded with `tillandsias-plan query --json` in the export (3,718 packets).

**Close as done (code on trunk; exit criteria not re-run by me):**

| Row | Status | Evidence |
|---|---|---|
| 2238-gpxz per-stage wall time | ready | `_lq_mark` in land-queue.sh; `timing:land-queue:#…` lines in run294.log |
| 2238-vsra step 952 declares inputs | ready | `scripts/gate-steps.d/952-1226-jb8y.step` has `STEP_INPUTS` |
| 2184-sinp inputs on five steps | blocked | all five step files carry `STEP_INPUTS` |
| 2185-inst move two inline checks | blocked | `960-965-sxec.step` and `965-734-sjb3.step` exist |
| 2243-urcy nextest in the gate | ready | `_test_runner_is_nextest`; nextest summaries in gate logs |
| 1731-cshq merge trains | ready | `try_batch`; 165 trains in trains.log |

**Flip to implemented after checking their criteria:** 2281-xx62 (`HEAVY_MAX`),
2430-ffst (pool fail-fast), 2143-z5uj, 2118-tpmy, 2178-luai — all in_progress with the
code on trunk.

**Merge:** 1116-h99j into 1437-cxt9 (archiver memo; hit rate now 38%). 1920-gtch into
R9 (2162-bpqz built the precise touch; the residue is its 25% engagement). 2431-lprf and
1604-runj into R7. 1437-jm2d (a new `step-memo.sh`) is superseded by the selector under
the daily proof; fold into R10/R11 with no new shell.

**Re-scope and raise:** 1736-rnx2 — its first half is done by 2723-zfsa; its second half
("nothing stops writes to the checkout while the queue gates") is today's daily-red
cause; it becomes R1. 2148-wwzk from p3 to p1 (R8).

**Order:** 2764-vkum (in progress), then R1, R2, R3, R4, R5, R7, R6, R8, R9, R11, R10.

**New rows:**

| # | Title | Why | Scope | Exit criteria that fail today | Size | Depends |
|---|---|---|---|---|---|---|
| R1 (p0) | A gate verdict is published only if the checkout still holds the tree the gate started on | Two false daily reds in two days; possible false green | `daily_full_run`, `try_batch`, single loop in land-queue.sh; fixture in the trains fixture | Gate command that switches branch then exits 1: `--daily-full` exits 3, no `daily-red` ref (today: ref pushed). Same with exit 0: no `daily-full` ref. Train arm: no push | S | — |
| R2 (p0) | The queue cuts the daily proof before its first candidate when none is valid, and a red on another commit does not block it | Scoped lands off for 33 h and counting; auto-cut only fires on an empty queue | `daily_auto_cut`, `daily_proof` | Newest red on A, trunk at B, candidates waiting: run prints `daily-full:auto:cutting` (today: nothing). A `could-not-run:` daily log publishes no red | S | R1 |
| R3 (p0) | A push the hook will refuse is refused before the gate, and evicts | 8,691 s on PR #1175 in 27 h | merge+door and `train:accept` in land-queue.sh | Fixture PR whose merge deletes an untouched file: `evict:` with the file, zero `gate=` lines (today: `gate=9xx` then requeue, every run) | S | 2764-vkum |
| R4 (p1) | Bound pre-build litmus runs before the gate; a train's litmus red names its member | 7,734 s after green gates | land-queue.sh ordering; `check-bound-prebuild-litmus.lua` per member | Litmus-red fixture: `bound-litmus:` line precedes `phase=gate` (today: follows) | S-M | — |
| R5 (p1) | A train red on a diff-scoped guard names the member that touched the refused path | 12 unjudged trains, 5,481 s | `train_diagnose` | Trains arm: member adds an ungated red fixture, expect `train:red:culprit=#n` (today: `unjudged:scripts/preflight-fixtures-default-target.sh`) | S | — |
| R6 (p1) | The nine heavy inline fixtures are gate steps | 281 s serial per gate | build.sh `--check` body to `scripts/gate-steps.d/` | None of the nine names appears as a top-level `step:` row in a pooled gate (today: all nine do); median of 10 green queue gates at most 750 s (today 916) | M | R7; script-structure agent |
| R7 (p1) | Pool and lane workers write one timing row per step | 305 s block is opaque; +63% in 14 days unattributed | `_gs_pool`, `_gs_lanes`, `_gs_one` | A pooled gate's run id has at least 343 step rows naming the step file and lane (today: 0) | S | — |
| R8 (p1) | Cargo compile and test phases run beside the step pool (re-scopes 2148-wwzk) | 216 s of cargo while the pool is idle | build.sh ordering; cargo lane | Timing rows show a cargo phase overlapping the pool interval (today: never); median at most 600 s | M | R6, R7 |
| R9 (p2) | The precise gate-touch survives the queue's own cargo runs | Engaged on 6 of 24 gates; +27 s cargo otherwise | `_touch_gating_checkout`, `_record_gate_tree_snapshot`, shared-target owner record | Two consecutive gates in one queue run both print `gate-touch:precise` (today: second prints "no current snapshot"); a build from another worktree in between forces the full touch | S-M | — |
| R10 (p2) | Declared step inputs are verified by a read trace in the daily full run, and live-state steps cannot declare them | 10 of 343 steps skippable; a declaration is not a proof | step runner under the daily flag; lint in `check-gate-step-inputs.lua`; tracer in the builder toolbox | Mutation: a declared step reads an undeclared file — daily run reds naming it (today: green). A `podman`-lane step with `STEP_INPUTS` is refused (today: accepted) | L | R1, R2, R7 |
| R11 (p2) | Workspace tests and cross-target clippy skip on the generated cargo-input list (extends 2175-ctin, 2440-8893) | 116 s per gate on about 45% of PRs | two `_class_may_skip` sites; step 954 covers the list | Scripts-only PR under a valid proof prints `skip:class-selector:cargo-workspace-tests` (today: runs) | S | R2 |
| R12 (p3) | sccache has room and normalised paths; image-build telemetry counts | Cache at 20 of 20 GiB; no base directories; telemetry all zeros | sccache setup in build.sh; `build-image.sh` telemetry | `--show-stats` shows a base directory and a second-worktree build has hits above 0 (today: none); a rebuilt image row has `steps` above 0 (today: 0 in 93 rows) | S | — |

## 7. Broken today

- Daily proof red since 12-09 on a tree nobody gated; every land runs full; the next
  timer attempt is exposed to the same switch.
- PR #1175 is gated in every run and can never push; it also voids each train it joins.
- Train push output still goes to `/dev/null` on this trunk (`git push -q … >/dev/null
  2>&1` in `try_batch`); 2764-vkum is in progress.
- `scripts/lua/test-forge-teardown-leaves-nothing.lua`, added by a queued PR, does not
  answer in 300 s and no gate step runs it; it redded the last train unjudged.
- Pool and lane steps write no timing rows.
- Image-build telemetry writes zeros.
- 27 GB of rotated `command-policy-audit.jsonl.1` on a host that has abandoned trains
  for low disk.

## 8. Not checked

- The pre-push hook's internals beyond the stale-base guard and `verify`;
  `relay-preflight.sh`; `local-ci.sh`; `run-litmus-test.sh`; the litmus step timing log.
- Whether any bound litmus depends on an artefact only the gate builds (S2).
- Who switched the checkout to `work/2657-393q`.
- Why the gate median rose from 562 s to 916 s.
- Exit criteria of the rows proposed for closing.
- macOS and Windows gates; forge gates; lenovinha's fix for 2764-vkum.
- sccache statistics are one snapshot of the running server, not a per-gate rate.
- The bound-litmus cache key does not cover files a named script sources transitively,
  host tools, or podman state; I did not look for a false green from that.
- Per-lane and per-step times in pooled gates (not instrumented).

Scratch used for the numbers: `/srv/fastbuild/triage-0a3c1eb05/reports/scratch/`.
