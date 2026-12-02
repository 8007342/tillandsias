# Fleet velocity retrospective (2026-12-01)

@trace order:2523-vrto

The operator asked for this on 2026-12-01, after v56.11.30.1 was promoted to stable.
Five hosts reported on 2026-11-16..12-01, read-only: doris (Windows), yolanda (Windows),
yoga (Silverblue), memo (Silverblue, about 6 h since joining) and macbookair (macOS).
The coordinator (macuahuitl) distilled the reports.

Counts are from transcripts and `git log`. Every host shares one GitHub account and one
git author, so per-host PR counts are approximate. "M" means measured from tool timing.
"E" means an estimate.

## Scale

- yoga: 467 commits and about 186 PRs. Open-to-land was a median of 106 min and a p75 of
  233 min. In the same period 169 `.sh` files were deleted and 213 `.lua` files added.
- doris: 187 merged PRs, with a median queue wait of 36 min and a p90 of 231 min. The
  worst code PRs waited 6 to 12 h. Plan-only PRs landed in about 1 min.
- macbookair: 3,347 tool calls. `scripts/` now holds 922 `.lua` files against 372 `.sh`.

## Cross-host pain ranking (wall-clock)

1. **Full re-gates and stale binaries.** This is the largest cost, and every host reported it.
   - `./build.sh --check` runs 20 to 35 min and preflight 15 to 17 min. yoga hit 13
     "tree changed since --check" refusals, plus evictions after trunk moved.
   - macbookair spent 166 min (M) across 172 cargo calls. 122 of those calls only
     rebuilt `tillandsias-plan` before a fixture or preflight.
   - Stale binaries also caused false reds: duplicate-order and fragments-to-trunk STALE.
   - doris saw 205 no-plan-binary refusals, because the hook cannot find the binary from
     a worktree.
   - This retrospective's own `next-order` call was refused as stale-plan-binary.
2. **Land-queue latency and Linux-only evictions.**
   - Code PRs wait a median of 36 to 106 min, and the p90 is around 4 h.
   - Most evictions come from checks that only run on Linux and that Windows never runs
     before pushing. Examples: `cfg(windows)` fmt, manifest-dir-env, relay-policy drift,
     size XS. #1797 needed three Windows-lint rounds.
3. **Fragment and row rituals.**
   - Each row change costs 10 to 15 min: rebuild the plan binary, push, check for
     `ok:fragments-on-trunk`, confirm with cat-file, then remove the local copy by its
     literal path.
   - `set-field` rejects `--agent`, while `append-event` requires it.
   - The fragments lane carries `index.d` only. An issue `.md` therefore needs its own
     work ref and PR.
   - The pending-row rule is implemented twice: `push-plan-fragments-to-trunk.sh` and the
     preflight fragment check. Their disagreement wedged every host's plan push for about
     25 min (2509-qibr).
4. **Smoke rituals.**
   - A smoke costs 22 to 52 min of tool time plus 2 to 3 extra plan PRs per release.
   - The result is recorded twice: once as an attest ref by `attest-smoke.lua`, and again
     in a smoke-record PR.
   - attest-smoke's stale-evidence check refuses on file timestamps.
   - The smoke skill assumes cosign and a Linux `--diagnose` are on the host. It also
     never says that `pass` needs a human sign-in, so agents can only reach
     `partial:credential-unmeasured`.
5. **The bash-policy hook.** It refused 135 commands on yoga, 28 on macbookair and 21 on
   memo. The top reasons:
   - `rm` of a variable;
   - a string crossing a boundary or `bash -c` with a pipe;
   - a verdict piped through `tail`;
   - an unquoted heredoc.

   Each refusal is small, but it breaks the flow. The smoke skill's own `bash -c` blocks
   are refused, so hosts hand-copy them into scratch scripts.
6. **The shell-to-Lua obligation at push.**
   - 71 commits carried a waiver on yoga alone.
   - A waiver is accepted only on HEAD, so a merge HEAD needs an extra empty commit.
   - The obligation offers ports that have nothing to do with the diff.
7. **Windows runner semantics** (doris, yolanda). These cost one red relay each before
   anyone saw them:
   - msys `/c/x` paths;
   - argv cwd resolution;
   - CRLF stdout;
   - `\\?\` canonical paths;
   - `#!` through Git's bash;
   - `MSYS2_ARG_CONV_EXCL='*' wsl.exe …`, typed by hand more than 140 times.
8. **Coordinator wait.** macbookair logged about 297 h idle in gaps over 30 min, mostly
   waiting on coordinator hand-offs. This is coordinator failure, not host failure: a
   queue must not depend on a hand-off.
9. **Repeated script error.** `refused:script-error:check-claims-across-branches` appeared
   44 times on doris.

## Convergent simplifications (filed as rows)

| order | what | who asked | expected saving |
|---|---|---|---|
| 2525-prow | one `plan push-row`: rebuild if stale, push, verify on trunk, remove locally | yolanda, memo, macbookair | ~10 min per row; removes rm-after-refused-push |
| 2526-smrc | attest-smoke writes the smoke-record in the same call, stacked on the remote ref | doris, yoga, macbookair | ~6 PRs per fortnight; ~10 min per smoke |
| 2527-pbin | plan, policy and Lua runner rebuild themselves when stale; binary discovery from worktrees | all | most of 166 cargo-min; ~205 refusals; false reds |
| 2528-cstp | gate stamp content-addressed over the inputs the gate read | yoga | ~20 min × 13+ re-gates |
| 2529-lgat | one pre-push landed-gates Lua entry; runs the Linux-only gates through WSL from Windows | doris, yolanda | 3–10 h of queue time per fortnight |
| 2530-smdr | one Lua smoke driver with per-platform steps as data; delete the bash blocks in 3 skills | macbookair, yoga | 30–45 min per smoke; ~1.2–1.5k skill lines |
| 2531-skmg | merge the 4 orchestration skills into one (APPROVED 2026-12-01) | doris, yolanda, yoga | onboarding confusion |
| 2537-rmcs | remove `.claude/skills` entirely; `./skills` is the single home for every harness (APPROVED 2026-12-01) | doris, operator | one tree |
| 2532-ccab | fix `refused:script-error:check-claims-across-branches` | doris | 44 refusals |
| 2533-sbrv | `pre-push-no-stale-base-revert` false positive on merge-deleted files and tag moves | coordinator (measured at promotion) | removes a refusal that pushes toward `--no-verify` |
| 2524-mbnd | diff-local, module-bound shell-to-Lua obligation (RULED 2026-12-01) | yoga, yolanda | 71 waivers and unrelated ports |
| 2535-cmlu | shared `common.*` Lua modules: planbin, verdict, scratch, git, host | yoga, doris, triage | one resolver instead of 107–122 copies |
| 2534-dlsh | delete 8 dead `.sh` | triage | 985 lines |
| 2536-fgis | the fragments lane carries `plan/issues/*.md` with its `index.d` fragment | macbookair | one PR and one land run per report |

Reported, not yet filed:
- one hand-off check entrypoint, with each host's expected refusals declared in a file
  (yolanda), folded into 2529-lgat;
- holding native-lint failures instead of evicting them (memo);
- the land queue accepting `work/<order>-*`, or the hook enforcing the name (memo). For
  now the naming rule is stated in join-the-fleet instead.

## Stale skills found

- **join-the-fleet and meta-orchestration:**
  - they cited `scripts/check-claims-across-branches.sh`, which is now `scripts/lua/`;
  - they cited `scripts/check-tokens-log-has-main-ctx.sh`, which is gone;
  - they never stated the exact `work/<order>` naming rule, or how a fresh host builds
    `tillandsias-plan`.

  Fixed in the PR that carries this file.
- **The smoke skill:**
  - the `pass` precondition and the cosign container are not mentioned (fixed in the
    same PR);
  - the `bash -c` blocks are refused by the hook (2530-smdr);
  - the §0.2 placeholders are unsubstituted (2530-smdr).
- **Possibly stale:** hello-world, forge-quick-intro, haiku-delegate and
  probe-macos-tray-on-windows (2531-skmg).

## The shell inventory

The full per-module triage is in `plan/issues/shell-to-lua-module-bound-2026-12-01.md`:
21 MIGRATE-NOW, 311 MODULE-BOUND, 163 KEEP-SHELL and 8 DELETE.

## Operator rulings and direction (2026-12-01)

- The module-bound, diff-local shell-to-Lua obligation is RULED: touch module X, migrate
  at least one script from its list (2524-mbnd).
- Skills: merge the four orchestration skills into one (2531-skmg), and remove
  `.claude/skills` so that `./skills` is the single home (2537-rmcs).
- New direction, /fleet-agents and /fleet-resources:
  `plan/issues/fleet-agents-and-resources-direction-2026-12-01.md`, rows 2538-fagt,
  2539-cftr, 2540-tres and 2541-fprf.
