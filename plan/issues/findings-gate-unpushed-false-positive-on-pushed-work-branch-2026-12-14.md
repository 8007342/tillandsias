# Findings-persistence gate reports `unpersisted:unpushed` for a fully-pushed work branch: upstream shadows the branch's own remote ref

- Host: macuahuitl (Linux forge, opencode lane). Project: tillandsias. Reported 2026-12-14.
- Found while running the forge's own persistence gate on branch `work/1542-qkc8` (order 1542-qkc8), after committing and pushing the finding file this branch had filed.
- Spec: none claimed. The verdict grammar is pinned by `litmus:forge-findings-persistence-shape` (`openspec/litmus-tests/litmus-forge-findings-persistence-shape.yaml`); this finding is about WHICH ref the gate resolves as the persistence target, not about the grammar.

## Evidence

On `work/1542-qkc8` at `4fb9c4177` (tree clean, `HEAD` == `refs/remotes/origin/work/1542-qkc8`):

```
git symbolic-ref --short HEAD                            → work/1542-qkc8
git rev-parse --symbolic-full-name @{upstream}           → refs/remotes/origin/linux-next
git config --get branch.work/1542-qkc8.merge             → refs/heads/linux-next
git rev-list --count refs/remotes/origin/linux-next..HEAD -- plan      → 2
git rev-list --count refs/remotes/origin/work/1542-qkc8..HEAD -- plan  → 0

tillandsias-plan script run scripts/lua/check-forge-findings-persisted.lua
  → unpersisted:unpushed   (rc=1)
TILLANDSIAS_FINDINGS_REMOTE_REF=refs/remotes/origin/work/1542-qkc8 \
  tillandsias-plan script run scripts/lua/check-forge-findings-persisted.lua
  → ok:no-findings         (rc=0)
```

The two counted plan commits (`bf6887785`, `4fb9c4177`) are this branch's own finding file plus its citation fix, and both are present on the branch's own remote ref (`git log --oneline refs/remotes/origin/work/1542-qkc8 -- plan/issues/build-check-fails-no-rustup-toolchain-pin-inert-2026-12-14.md` lists both). The work IS persisted; the gate says otherwise.

## Root cause

`scripts/lua/check-forge-findings-persisted.lua` resolves the persistence target in this order (`:112-120`):

1. `TILLANDSIAS_FINDINGS_REMOTE_REF` if set (`:112`);
2. otherwise `@{upstream}`, accepted only when it is a remote-tracking ref (`:113-116`: `if up:sub(1, 13) == "refs/remotes/" then remote_ref = up end`);
3. otherwise — and only otherwise — `refs/remotes/origin/<branch>`, existence-verified (`:117-119`).

Then (`:132-136`) it counts `git rev-list --count <remote_ref>..HEAD -- <finding paths>` and reports `unpersisted:unpushed` when that count is non-zero.

Git's `checkout -b work/<order> origin/linux-next` — the work-ref flow this repo's branch discipline (level 2, `work_ref: work/<order>`) mandates — auto-sets the upstream to the integration branch, so step 2 always fires on a work branch and step 3, the gate's own "the branch's own remote ref counts" fallback, never runs. The comparison ref is then `origin/linux-next`, which by construction lags every unmerged work branch: any work branch that files a finding under `plan/` and pushes it to its own remote ref is reported `unpersisted:unpushed` forever, until the PR merges.

The fallback at `:117-119` proves the intent that a branch's own remote ref is a valid persistence target. The fixture's poisoned-upstream scenario (`scripts/lua/test-forge-findings-persisted.lua:114-117`, step 10) only reaches `unpersisted:no-remote-tracking` because both resolutions fail there: the upstream it poisons is `decoy`, a LOCAL branch (`:116`), so `:116`'s `refs/remotes/` test rejects it, and the fallback's `refs/remotes/origin/never-pushed` does not exist because that branch was never pushed. Push the branch and the fallback resolves to it and passes — which is exactly the shape a `work/<order>` branch has after its first push, and exactly the shape the gate still calls `unpersisted:unpushed` when the upstream shadows it. The defect is purely resolution order: the less specific ref (the integration branch the work was cut from) shadows the more specific one (where this branch's commits actually live).

Coverage gap: the fixture's 14 steps (`scripts/lua/test-forge-findings-persisted.lua:13-24`) build every branch scenario on `linux-next` itself or on poisoned local upstreams; none constructs a work branch cut from `origin/linux-next` whose upstream is auto-set and whose own remote ref is pushed. The standard landing flow (claim → push `work/<order>` → PR `land:hold` → close after landing proves) is precisely the flow the gate has never been tested against, and it fails it.

Consequence: the gate that exists so a teardown cannot destroy a pushed finding (the 2026-08-15 incident, gate header `:1-30`) now cries wolf on the standard work flow, which trains agents to override it with `TILLANDSIAS_FINDINGS_REMOTE_REF` or to ignore red — the opposite of a fail-loud guard.

## Work (bounded follow-up)

1. Fix the resolution order in `scripts/lua/check-forge-findings-persisted.lua`: when both exist, prefer `refs/remotes/origin/<branch>` over `@{upstream}` — the branch's own remote ref is the more specific persistence target. (Alternative semantic: treat a finding as persisted when it is reachable from ANY remote-tracking ref. The choice belongs to the packet's owner; the verdict grammar — `ok:no-findings` / `ok:findings-persisted` / `unpersisted:<why>` / `skip:<reason>` with the same exit codes — does not need to change, so `litmus:forge-findings-persistence-shape` should stay green.)
2. Add the missing fixture scenario to `scripts/lua/test-forge-findings-persisted.lua`: `git checkout -b work/x origin/linux-next` (upstream auto-set), commit a finding, `git push origin work/x`, expect `ok:no-findings`; plus the negative control — same setup, finding commit NOT pushed to the branch's own remote ref — which must still fail loud `unpersisted:unpushed`.
3. Handle the parity arm: the fixture runs the Lua against the pre-port `.sh` recovered from git history (`scripts/lua/test-forge-findings-persisted.lua:38-45`), and the historical `.sh` carries the same defect, so the new scenario will diverge. Step 14 (`:131-136`) shows the fixture already tolerates a named difference; the new scenario must either be a named difference or parity must be retired for it, since the `.sh` is deleted from the worktree.
4. Re-run `litmus:forge-findings-persistence-shape` (expect 8/8) and the fixture after the change.

## What was deliberately NOT done

The gate was not modified on this branch: the fix moves pinned resolution behaviour behind a litmus and a parity fixture, which is outside 1542-qkc8's scope and exit criteria, and the branch is a warning-level work ref, not the integration branch. The workaround (`TILLANDSIAS_FINDINGS_REMOTE_REF=refs/remotes/origin/work/1542-qkc8` → `ok:no-findings`) was used to prove the findings persist, and is recorded here for anyone hitting the same false positive.