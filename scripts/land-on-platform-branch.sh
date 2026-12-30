#!/usr/bin/env bash
# @trace order:859-4jny, spec:ci-release
#
# land-on-platform-branch.sh — rebase, gate, push, and PROVE the commit landed.
#
# WHY THIS EXISTS. On a slow host ./build.sh --check takes minutes, a rebase
# invalidates the gate stamp, and origin moves inside that window — so the
# pre-push hook refuses with "The gate validated a different tree than the one
# you are pushing" and the whole cycle must repeat. Measured on pirria (4 Alder
# Lake-N cores, order 855-wrr3): origin/linux-next moved TWICE between gate
# start and push in one session, and a later commit needed three attempts.
# Retrying is REQUIRED to land at all, so every slow host writes this loop.
#
# THE TWO BUGS THAT LOOP ACQUIRES, both hit for real before this file existed:
#
#   1. `if git push ... | tee LOG | tail -3; then` tests the exit status of
#      TAIL, not of git push. A pipeline's status is its LAST command, so a
#      rejected push reads as success.
#   2. Grepping the output for "<branch> -> <branch>" ALSO matches the
#      rejection line: `! [rejected]  linux-next -> linux-next (fetch first)`.
#
# Together they reported "LANDED" for a push that was refused, and the agent
# reported that onward. NEITHER a zero exit status NOR a ref-update line in the
# output is sufficient evidence that a commit landed; this script asks the
# REMOTE, with `git merge-base --is-ancestor` against a freshly fetched ref.
#
# Usage:
#   scripts/land-on-platform-branch.sh [branch] [max-attempts]
#   (no branch: the integration branch the seed names for this platform, or
#   the default branch in a project with no seed — never the current work ref)
#   scripts/land-on-platform-branch.sh linux-next 4
#
# Exit: 0 landed (verified against origin) | 1 dirty tree | 2 rebase conflict
#       3 gate failed | 4 attempts exhausted | 5 auth failed
#       6 push failed for a reason retrying cannot fix
#       8 gate-step prefix could not be allocated after the integrate (1162-qbrx:
#         no free slot before the next occupied prefix — renumber by hand)
#       9 a cfg-gated platform crate changed with no native-lint attestation (1235-rfub)
#       7 push emitted nothing and hit its bound (1131-iax2: blocked credential
#         helper — the push hangs forever and the log stays zero-byte)
#       9 the discipline probe refused the target before any fetch or gate
#         (1443-z3vb: refused:land:discipline:<reason>, the seed's remedy)
set -uo pipefail

# The target is decided by the discipline probe below (order 1443-z3vb): the
# named branch, else the platform's integration branch from the seed.
BRANCH="${1:-}"
TRUNK="${TILLANDSIAS_TRUNK_BRANCH:-linux-next}"
ATTEMPTS="${2:-4}"
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT" || exit 1

# ORDER 1247-lwek (1247-amcu slice 2). Every refused:land:* verdict below is
# followed by "  why: <the rule that refused>" and "  remedy: <what clears it>"
# on stderr. The verdict lines themselves are unchanged. Remedies name this
# run's own branch and trunk ($BRANCH/$TRUNK), never a hardcoded branch.
_afford() { printf '  why: %s\n  remedy: %s\n' "$1" "$2" >&2; }

if ! git diff --quiet || ! git diff --cached --quiet; then
    echo "refused:land:dirty-worktree — commit or stash first" >&2
    _afford "the working tree or index has uncommitted changes, and landing gates and pushes a committed tree only" \
        "commit or stash them (git status lists them), or hand an ungated tree off with scripts/salvage-dirty-worktree.sh <slug>; then re-run"
    exit 1
fi

# ── ORDER 1443-z3vb: THE DISCIPLINE PROBE, before any fetch or gate ─────────
# The tool asks the runtime WHERE to land instead of learning it from the
# remote's GH006 after a fifteen-minute gate, and a host parked on a work ref
# no longer lands that work ref as if it were trunk. Local verbs first
# (seconds, no network):
#   1. the target: the named branch, else `discipline target` for this
#      platform — the seed's integration branch, or the default branch in a
#      project with no seed (operator ruling 6: per project, from the seed
#      only; level 0 lands on its default branch);
#   2. `discipline check-ref` on it, which reads the EFFECTIVE level (ruling
#      4: a seed ahead of reality WARNS, it does not refuse). A target outside
#      the seed's grammar is refused here even where a plain push only warns:
#      this tool lands on integration, default, work and salvage refs only.
# Then ONE bounded ls-remote compares the mirror's published seed digest
# (refs/tillandsias/discipline/…, 1443-uit6) to the checkout's. Refusals
# exit 9 and name the skill (ruling 7). With no plan binary that has the
# discipline verb the probe says so and the tool behaves as it did before:
# the mirror and the remote still enforce.
# New tokens only; every existing verdict line is unchanged.
_disc_refuse() { # _disc_refuse <reason> <why> <remedy>
    echo "refused:land:discipline:$1" >&2
    _afford "$2" "$3; use /project-discipline for instructions"
    exit 9
}
_disc_plan=""
if [ -f "$ROOT/scripts/plan-binary-probe.sh" ]; then
    _disc_plan="$(. "$ROOT/scripts/plan-binary-probe.sh" && resolve_plan_binary 2>/dev/null)" || _disc_plan=""
    case "$_disc_plan" in "" | /*) ;; *) _disc_plan="$ROOT/${_disc_plan#./}" ;; esac
fi
[ -n "$_disc_plan" ] || _disc_plan="$(command -v tillandsias-plan 2>/dev/null || true)"
_disc_caps=""
[ -n "$_disc_plan" ] && _disc_caps="$("$_disc_plan" capabilities 2>/dev/null)"
if ! grep -qx discipline <<<"$_disc_caps"; then
    [ -n "$BRANCH" ] || BRANCH="$(git rev-parse --abbrev-ref HEAD)"
    echo "warn:land:discipline:probe-unavailable — no tillandsias-plan with the discipline verb; landing on $BRANCH unprobed (the mirror and the remote still enforce)" >&2
else
    case "${TILLANDSIAS_HOST_KIND:-}" in
        forge) _disc_platform=forge ;;
        *)
            case "$(uname -s)" in
                Darwin) _disc_platform=macos ;;
                MINGW* | MSYS* | CYGWIN*) _disc_platform=windows ;;
                *) _disc_platform=linux ;;
            esac
            ;;
    esac
    _disc_jget() { "$_disc_plan" json get -r "$1" 2>/dev/null; }
    _disc_show="$("$_disc_plan" discipline show --json --root "$ROOT" 2>/dev/null)"
    _disc_level="$(_disc_jget '.level' <<<"$_disc_show")"
    _disc_digest="$(_disc_jget '.digest // empty' <<<"$_disc_show")"
    case "$(_disc_jget '.source' <<<"$_disc_show")" in
        seed) _disc_from=seed ;;
        *) _disc_from=default ;;
    esac
    if [ -z "$BRANCH" ]; then
        _disc_t="$("$_disc_plan" discipline target --platform "$_disc_platform" --root "$ROOT" 2>/dev/null)"
        BRANCH="${_disc_t%% *}"
        [ -n "$BRANCH" ] || _disc_refuse no-target \
            "the discipline verb named no landing branch for platform $_disc_platform" \
            "name the branch: scripts/land-on-platform-branch.sh <branch>"
    fi
    echo "land:target:$BRANCH:from=$_disc_from:level=${_disc_level:-0}"

    _disc_out="$("$_disc_plan" discipline check-ref "$BRANCH" --root "$ROOT" 2>&1)"
    _disc_verdict="$(head -n 1 <<<"$_disc_out")"
    _disc_why="$(sed -n 's/^why: //p' <<<"$_disc_out")"
    _disc_remedy="$(sed -n 's/^remedy: //p' <<<"$_disc_out")"
    case "$_disc_verdict" in
        ok:discipline:*) ;;
        warn:discipline:ref-outside-grammar*)
            _disc_refuse ref-outside-grammar "$_disc_why" \
                "land onto your platform's integration branch (run with no branch to let the seed name it), or push a work ref with plain git push"
            ;;
        # check-ref reads the EFFECTIVE level itself (seed checked against
        # `discipline derive`): a seed ahead of reality answers warn:…:
        # seed-ahead-of-reality, and its remedy names the missing qualifier.
        warn:discipline:*:seed-ahead-of-reality)
            echo "land:discipline:seed-ahead-of-reality — $_disc_verdict; proceeding with a warning" >&2
            echo "  missing: $_disc_remedy" >&2
            ;;
        warn:discipline:*) echo "$_disc_verdict" >&2 ;;
        refused:discipline:*)
            _disc_reason="${_disc_verdict#refused:discipline:}"
            _disc_refuse "${_disc_reason%%:*}" "$_disc_why" "$_disc_remedy"
            ;;
        *)
            echo "warn:land:discipline:probe-unreadable — check-ref answered [$_disc_verdict]; landing on $BRANCH unprobed" >&2
            ;;
    esac

    # The mirror's published seed digest (1443-uit6). A digest the checkout
    # does not carry is drift, unless THIS checkout is the one changing the
    # seed (a commit ahead of origin/$BRANCH touches it).
    _disc_bound=""
    command -v timeout >/dev/null 2>&1 && _disc_bound="timeout 20"
    _disc_ls_rc=0
    _disc_ls="$(GIT_TERMINAL_PROMPT=0 $_disc_bound git ls-remote origin 'refs/tillandsias/discipline/*' 2>/dev/null)" || _disc_ls_rc=$?
    if [ "$_disc_ls_rc" -ne 0 ]; then
        echo "land:discipline:mirror-unreachable — ls-remote rc=$_disc_ls_rc; continuing from the seed" >&2
    elif [ -z "$_disc_ls" ]; then
        echo "land:discipline:mirror-silent — origin publishes no discipline ref; continuing from the seed" >&2
    else
        _disc_mdigest="$(cut -f2 <<<"$_disc_ls" | tr '/' '\n' | grep -E '^[0-9a-f]{64}$' | head -n 1)"
        if [ "$_disc_mdigest" = "$_disc_digest" ]; then
            echo "land:discipline:mirror-agrees:${_disc_digest:-no-seed}"
        elif [ -n "$(git log --format=%h "origin/$BRANCH..HEAD" -- .tillandsias/branch-discipline.yaml 2>/dev/null)" ]; then
            echo "land:discipline:seed-change-in-flight:mirror=${_disc_mdigest:-none}:checkout=${_disc_digest:-none}" >&2
        else
            _disc_refuse "seed-drift:mirror=${_disc_mdigest:-none}:checkout=${_disc_digest:-none}" \
                "the mirror publishes a different branch-discipline seed than this checkout carries, so the probe above read a stale seed" \
                "git fetch origin $BRANCH && git merge origin/$BRANCH (it brings the published seed), then re-run"
        fi
    fi
fi

for attempt in $(seq 1 "$ATTEMPTS"); do
    echo "land: attempt $attempt/$ATTEMPTS — fetch + integrate onto origin/$BRANCH"
    git fetch -q origin "$BRANCH" || { echo "land:fetch-failed" >&2; exit 4; }

    # WHICH INTEGRATION (order 991-85bh, macbook 2026-09-03). methodology
    # integration_strategy case 1 sanctions REBASE for same-branch catch-up, and
    # that is right when your unpushed commits are ordinary ones. But
    # pull_merge_cadence.pre_push_gate REQUIRES merging origin/linux-next before
    # EVERY push of a non-linux-next branch, so a platform branch's unpushed set
    # routinely CONTAINS MERGE COMMITS by mandate. Rebasing those onto a moved
    # remote conflicts immediately: measured on osx-next diverged 35/3 with two
    # macOS hosts landing concurrently, `refused:land:rebase-conflict` every time,
    # while a plain merge landed first try. The two rules are each correct alone
    # and compose badly. So: merge when the unpushed set carries a merge commit,
    # rebase otherwise, and fall back to merge rather than refusing.
    _unpushed_merges="$(git rev-list --merges --count "origin/$BRANCH..HEAD" 2>/dev/null || echo 0)"
    _integrated=0
    if [ "${_unpushed_merges:-0}" -gt 0 ]; then
        echo "land: attempt $attempt — unpushed set has $_unpushed_merges merge commit(s); MERGING (rebase would replay them)"
        if git merge --no-edit "origin/$BRANCH" >/dev/null 2>&1; then
            _integrated=1
        else
            git merge --abort >/dev/null 2>&1
            echo "refused:land:merge-conflict — resolve by hand" >&2
            _afford "merging origin/$BRANCH into this HEAD conflicted, and the tool never resolves content for you (the merge was aborted; the tree is as it was)" \
                "git merge origin/$BRANCH, resolve the files git status names, commit, then re-run"
            exit 2
        fi
    else
        if git rebase "origin/$BRANCH" >/dev/null 2>&1; then
            _integrated=1
        else
            git rebase --abort >/dev/null 2>&1
            echo "land: attempt $attempt — rebase conflicted; retrying as a merge before refusing" >&2
            if git merge --no-edit "origin/$BRANCH" >/dev/null 2>&1; then
                _integrated=1
            else
                git merge --abort >/dev/null 2>&1
                echo "refused:land:rebase-and-merge-conflict — resolve by hand" >&2
                _afford "rebasing onto origin/$BRANCH conflicted and the merge fallback conflicted too (both were aborted)" \
                    "git merge origin/$BRANCH, resolve the files git status names, commit, then re-run"
                exit 2
            fi
        fi
    fi
    if [ "$_integrated" -ne 1 ]; then
        echo "refused:land:not-integrated" >&2
        _afford "neither rebase nor merge left this HEAD containing origin/$BRANCH" \
            "compare git log --oneline HEAD..origin/$BRANCH with origin/$BRANCH..HEAD, integrate by hand, then re-run"
        exit 2
    fi

    # ORDER 1064-r8fv: MERGE TRUNK TOO, or this tool cannot land on a platform
    # branch AT ALL.
    #
    # Everything above integrates onto origin/$BRANCH. The pre-push guard
    # (scripts/hooks/pre-push-linux-next-merged.sh) requires the branch to
    # contain origin/LINUX-NEXT's current head, which is a DIFFERENT ref on
    # every platform branch — so the loop could retry to exhaustion and never
    # satisfy it. The comment forty lines above already names
    # pull_merge_cadence.pre_push_gate as the reason the unpushed set carries
    # merge commits; the code read the rule and then integrated the wrong ref.
    #
    # MEASURED ON YOLANDA 2026-09-05: four consecutive refusals landing
    # 1055-6yp8 from windows-next, three of them
    # blocked:linux-next-not-merged, with the tool reporting
    # `refused:land:push-failed — not a lost race, so retrying cannot help`.
    # That verdict is TRUE and it is the wrong shape: the cause was fixable in
    # one command, and "retrying cannot help" reads as a dead end rather than
    # "merge trunk and come back".
    #
    # WHY IT WENT UNNOTICED: on linux-next itself $BRANCH and linux-next are the
    # same ref, so the merge above already satisfies the guard and the tool
    # works. It fails only where it was needed most — the slow platform hosts it
    # was written for.
    if [ "$BRANCH" != "$TRUNK" ]; then
        git fetch -q origin "$TRUNK" || { echo "land:fetch-failed:$TRUNK" >&2; exit 4; }
        if git merge-base --is-ancestor "origin/$TRUNK" HEAD 2>/dev/null; then
            echo "land: attempt $attempt — origin/$TRUNK already contained"
        else
            echo "land: attempt $attempt — merging origin/$TRUNK (mandated before every non-$TRUNK push)"
            if ! git merge --no-edit "origin/$TRUNK" >/dev/null 2>&1; then
                git merge --abort >/dev/null 2>&1
                echo "refused:land:trunk-merge-conflict — resolve origin/$TRUNK by hand" >&2
                _afford "the merge of origin/$TRUNK that every non-trunk push must carry (pull_merge_cadence.pre_push_gate) conflicted, and was aborted" \
                    "git merge origin/$TRUNK, resolve the files git status names, commit, then re-run"
                exit 2
            fi
        fi
    fi

    # ORDER 1162-qbrx: ALLOCATE GATE-STEP PREFIXES HERE — after the integrate,
    # before the gate — the only window that cannot race. A .step file's
    # numeric prefix is chosen at authoring time; the integrate above can
    # bring in another host's step with the same prefix, and the gate's own
    # fixture (test-gate-step-append-no-conflict.lua, arm 7) then refuses the
    # tree after the full gate has run. MEASURED 2026-09-13 (lenovinha): 215,
    # 255 and 280 collided, the last one after following the "pick it after
    # the integrate" advice exactly; each cost a full re-gate. The allocator
    # renames only steps THIS push adds, to a free slot between its prefix
    # and the next occupied one, and commits the rename so the gate sees the
    # final tree. On a platform branch the trunk merge above brings in
    # trunk's own steps, which read as "added" against origin/$BRANCH and
    # are PUBLISHED — --exclude keeps them out of the added set.
    if [ -f scripts/lua/allocate-gate-step-prefix.lua ]; then
        _alloc_rc=0
        _alloc_args=(--base "origin/$BRANCH")
        [ "$BRANCH" = "$TRUNK" ] || _alloc_args+=(--exclude "origin/$TRUNK")
        _alloc_plan="$(cd "$ROOT" && . scripts/plan-binary-probe.sh 2>/dev/null && resolve_plan_binary 2>/dev/null)" || _alloc_plan=""
        case "$_alloc_plan" in ""|/*) ;; *) _alloc_plan="$ROOT/${_alloc_plan#./}" ;; esac
        if [ -z "$_alloc_plan" ]; then
            _alloc_out="could-not-run:gate-step-prefix:no-plan-binary"; _alloc_rc=3
        else
            _alloc_out="$("$_alloc_plan" script run scripts/lua/allocate-gate-step-prefix.lua -- "${_alloc_args[@]}" --commit 2>&1)" || _alloc_rc=$?
        fi
        case "$_alloc_out" in
            ok:gate-step-prefix:no-collision) ;;
            *) printf '%s\n' "$_alloc_out" | sed "s/^/land: attempt $attempt — /" ;;
        esac
        if [ "$_alloc_rc" -ne 0 ]; then
            echo "refused:land:gate-step-prefix — $(grep -m1 -E '^(refused|could-not-run):' <<<"$_alloc_out" || tail -1 <<<"$_alloc_out")" >&2
            _afford "scripts/lua/allocate-gate-step-prefix.lua could not keep this push's new gate step at a free prefix" \
                "follow the remedy printed above; for a taken prefix, renumber the step by hand (scripts/gate-steps.d/README.md), commit, then re-run"
            exit 8
        fi
    fi

    # ORDER 1235-rfub: A CFG-GATED PLATFORM CRATE NEEDS A NATIVE LINT. This
    # gate compiles the macOS tray as STUBS and cannot lint it (measured: a
    # Linux clippy for aarch64-apple-darwin dies in ring's build script), so a
    # relayed useless_format reddened trunk for every Mac. The check requires
    # an attestation from scripts/lua/attest-native-lint.lua for the exact content
    # being landed, and its verdict says it was attested, not re-run here.
    if [ -f scripts/lua/check-native-lint-attested.lua ]; then
        _nl_rc=0
        # Lua since 2710-7mu4: no plan binary is a refusal (rc 3), never a pass.
        _nl_plan="$(cd "$ROOT" && . scripts/plan-binary-probe.sh 2>/dev/null && resolve_plan_binary 2>/dev/null)" || _nl_plan=""
        case "$_nl_plan" in ""|/*) ;; *) _nl_plan="$ROOT/${_nl_plan#./}" ;; esac
        if [ -z "$_nl_plan" ]; then
            _nl_out="could-not-run:native-lint:no-plan-binary"; _nl_rc=3
        else
            _nl_out="$("$_nl_plan" script run scripts/lua/check-native-lint-attested.lua -- --base "origin/$BRANCH" 2>&1)" || _nl_rc=$?
        fi
        printf '%s\n' "$_nl_out" | sed "s/^/land: attempt $attempt — /"
        if [ "$_nl_rc" -ne 0 ]; then
            _nl_verdict="$(grep -m1 -E '^(refused|could-not-run):' <<<"$_nl_out")" || _nl_verdict="$_nl_out"
            echo "refused:land:native-lint — ${_nl_verdict%%$'\n'*}" >&2
            _afford "this change touches a cfg-gated platform crate that this gate cannot lint, and no host attested a native lint of this content (1235-rfub)" \
                "on the crate's platform, run tillandsias-plan script run scripts/lua/attest-native-lint.lua on this ref, push it, then re-run; with no such host awake the land waits, or re-run with TILLANDSIAS_NATIVE_LINT_UNATTESTED=\"<reason>\" to land it as debt recorded on the landed history"
            exit 9
        fi
        # The named override: land, but write the debt into the landed history.
        if grep -q '^override:native-lint:' <<<"$_nl_out"; then
            _nl_trailers=()
            while IFS= read -r _l; do
                case "$_l" in override:native-lint:unattested:*)
                    _nl_trailers+=(--trailer "Native-Lint-Unattested: ${_l#override:native-lint:unattested:}") ;;
                esac
            done <<<"$_nl_out"
            if ! git commit -q --allow-empty -m "native-lint: landed UNATTESTED on a named override (1235-rfub)" "${_nl_trailers[@]}"; then
                echo "refused:land:native-lint-debt-unrecorded — the override's debt commit failed" >&2
                _afford "an override may land an unlinted gated crate only with its debt written into the landed history, and that commit failed" \
                    "fix what git commit reported (identity, hooks), then re-run with the same TILLANDSIAS_NATIVE_LINT_UNATTESTED"
                exit 9
            fi
            echo "land: attempt $attempt — native-lint DEBT recorded on the landed history: TILLANDSIAS_NATIVE_LINT_UNATTESTED=$TILLANDSIAS_NATIVE_LINT_UNATTESTED"
        fi
    fi

    # ORDER 1056-5344. The plan-only lane may accept a push whose head is a
    # UNION of two separately-green sides that were never gated together, and
    # it records that debt in .git/tillandsias-union-ungated. This gate is what
    # pays it. The gate below is therefore MANDATORY whenever that marker
    # exists — asserted rather than assumed, because the whole point of writing
    # the debt down is that a future "skip the gate when nothing changed"
    # shortcut must not silently inherit it.
    _um="$(git rev-parse --absolute-git-dir 2>/dev/null)/tillandsias-union-ungated"
    if [ -s "$_um" ]; then
        echo "land: head carries un-gated union debt ($(wc -l < "$_um" | tr -d ' ') record(s)); the gate below is mandatory (1056-5344)"
    fi

    # ORDER 1033-iycs: CAPTURE THE GATE, AND NAME WHAT FAILED.
    #
    # This line read `./build.sh --check >/dev/null 2>&1` and the refusal was
    # four words plus "run ./build.sh --check to see why" — no step, no reason,
    # no log. In THIS FILE, whose header (lines 14-24) records that discarding
    # the PUSH's output reported LANDED for a refused push. The lesson was
    # applied to the push call and not to the gate call two lines above it.
    #
    # WHY "RE-RUN IT" IS NOT A REMEDY. macbookair hit this landing 997-e4v2 on
    # osx-next: the standalone re-run on the same commit graph, no edits
    # between, returned GATE_EXIT=0 and the retry landed clean. So the remedy
    # text re-runs a DIFFERENT invocation against a tree this script's own
    # integrate step may have moved, and the one instance became irreproducible
    # by construction. Whether the gate is non-deterministic — 1022-y7kc cause 8,
    # 765-tkq2 memoisation — cannot be asked until a refusal carries its
    # evidence, and "re-run it" hides how often this happens.
    #
    # PER ATTEMPT, because the loop runs the gate up to $ATTEMPTS times against
    # different trees; one log overwritten each pass would answer the wrong
    # question. Under $GIT_DIR so it survives the worktree and is not something
    # a later `git clean` removes.
    _gate_log="$(git rev-parse --absolute-git-dir 2>/dev/null)/tillandsias-land-gate-attempt-${attempt}.log"
    echo "land: attempt $attempt — gate (./build.sh --check, log: $_gate_log)"
    # ── ORDER 1174-u5wp — ADOPT A STAMP THIS TREE ALREADY EARNED ───────────
    #
    # MEASURED on yolanda 2026-09-13: the harness killed the land for low
    # memory, `./build.sh --check` survived inside the WSL distro as an ORPHAN,
    # ran 2476 s to completion, exited 0 and recorded a stamp for the tree --
    # and the only process that would have read that exit code and pushed was
    # already dead. Attempt 2, on a tree that had not moved and for which a
    # valid stamp existed, started the same 41-minute gate from the top.
    #
    # THE REGIME IS THE MEMORY, which is why it compounds rather than merely
    # wastes: vmmemWSL held 6.5 GB while the orphan ran, WSL does not return
    # memory to Windows on its own, and the host was at 542 MB free of 15.9 GB
    # when the kill fired. The orphan is what keeps the host in the state that
    # caused the kill. On the four-core floor host that is a loop, not an
    # incident.
    #
    # ADOPTION, NOT "DIE WITH THE PARENT" (macuahuitl's ruling): killing the
    # orphan throws away a gate that finished GREEN. Adoption turns it into a
    # free landing on the very next attempt.
    #
    # THIS IS NOT A PUSH-SAFETY HOLE, and the three conditions are why. The
    # stamp is already exactly what the pre-push hook trusts, and it BINDS TO A
    # TREE DIGEST -- so adopting it grants precisely the authority the hook
    # would grant seconds later. A stamp older than the tree fails `verify`
    # with stale:tree-changed-since-gate, which is the load-bearing negative
    # control.
    #
    # AFTER THE INTEGRATE, NEVER BEFORE IT, and the row's "on entry" is the one
    # thing corrected here: the fetch-and-merge above CHANGES THE TREE, so a
    # stamp checked before it describes a tree this tool is about to replace.
    # Checked here, the integrate has already happened and a no-op integrate --
    # yolanda's case exactly -- leaves the stamp valid.
    #
    # THE UNION DEBT VETOES ADOPTION, and this file predicted this change: the
    # comment above says the gate is MANDATORY whenever the marker exists,
    # "because the whole point of writing the debt down is that a future 'skip
    # the gate when nothing changed' shortcut must not silently inherit it"
    # (1056-5344). This is that shortcut. It does not inherit it.
    #
    # SCOPE MUST BE `full`, because the hook enforces scope separately
    # (enforce_stamp_scope) and a narrower stamp could satisfy the hook for a
    # narrow push while saying nothing about the gate this tool owes.
    _adopted=""
    if [ ! -s "$_um" ]; then
        _sv="$(bash scripts/gate-stamp.sh verify 2>/dev/null)"
        if [ "$_sv" = "ok:gate-fresh" ]; then
            _ss="$(bash scripts/gate-stamp.sh scope 2>/dev/null)"
            # ORDER 1524-jnby — A SCOPED STAMP IS ADOPTED WHEN ITS SCOPE COVERS
            # EVERY CLASS THIS PUSH CARRIES. The 1174-u5wp worry above ("a narrower
            # stamp could satisfy the hook for a narrow push while saying nothing
            # about the gate this tool owes") is exactly the case where the scope
            # does NOT cover the push; when it does, the gate validated every
            # class being pushed, and the hook's enforce_stamp_scope re-checks the
            # same classes seconds later. Measured 2026-10-01: since 765-xpct the
            # selector writes scoped stamps on most gates, so a plan-only trunk
            # move during a gate cost a whole second gate (land120: 1183 s, then
            # again), although the merged tree's code was unchanged. The classes
            # come from gate-stamp.sh classify, the one taxonomy the hook uses.
            _scope_why=""
            if [ "$_ss" = "full" ]; then
                _scope_why="full-scope"
            else
                case "$_ss" in
                    ""|stale:*|*" "*) ;;
                    *)
                        _push_cls="$(git diff --name-only --no-renames "origin/$BRANCH" HEAD -- 2>/dev/null | bash scripts/gate-stamp.sh classify 2>/dev/null | sort -u | tr '\n' ' ')"
                        _uncov=""
                        for _c in $_push_cls; do
                            case ",$_ss," in *",$_c,"*) ;; *) _uncov="$_uncov $_c" ;; esac
                        done
                        if [ -n "${_push_cls// /}" ] && [ -z "$_uncov" ]; then
                            _scope_why="scope $_ss covers every class this push carries: ${_push_cls% }"
                        fi
                        ;;
                esac
            fi
            if [ -n "$_scope_why" ]; then
                # NAME THE STAMP, or a reader cannot tell a SKIPPED gate from a
                # gate that never ran -- the row's third criterion. gate-stamp.sh
                # exposes no field reader, so the `stamped` line is read from the
                # file it owns; an unreadable one degrades to a named token
                # rather than to silence.
                _adopted="$(sed -n 's/^stamped[[:space:]]\{1,\}//p' "$(git rev-parse --absolute-git-dir)/tillandsias-gate-stamp" 2>/dev/null | head -1)"
                echo "ok:land-adopts-valid-stamp:${_adopted:-stamped-time-unreadable} — this tree already holds a green gate stamp ($_scope_why); skipping the gate and going straight to the push (1174-u5wp, 1524-jnby)"
                echo "land: attempt $attempt — gate ADOPTED, not run. A gate that finished green is worth adopting; the pre-push hook re-verifies this same stamp against this same tree."
            fi
        fi
    fi

    _gate_rc=0
    if [ -z "$_adopted" ]; then
    ./build.sh --check > "$_gate_log" 2>&1 || _gate_rc=$?
    fi
    if [ -z "$_adopted" ] && [ "$_gate_rc" -ne 0 ]; then
        # The FIRST failing step, not the last line: build.sh prints its verdict
        # after the failure, so a tail shows the summary and not the cause. The
        # error line is what the reader needs and it is what a re-run would have
        # shown them minutes later.
        # ANCHORED, AND `ok` ROWS EXCLUDED. The first cut matched `violation:`
        # and `refused:` ANYWHERE in a line, and the gate is full of fixtures
        # whose EXPECTED output contains those tokens — the very first real
        # refusal this fix caught named
        # `ok   no evidence at all -> refused:no-evidence:...`, a passing arm,
        # as the cause. A marker inside an `ok` row is a fixture quoting the
        # verdict it asserts, not a failure.
        #
        # SEVERITY COMES FROM THE COLOUR, AND STRIPPING IT FIRST THREW THAT
        # AWAY. Second instance, macuahuitl 2026-09-05: this named
        # `[build] standing declared-closure debt: violation:...` — a `_warn`,
        # advisory by design under 885-92iu, whose own comment says it refuses
        # nothing. The real failure was ~60 lines further down (a fixture's
        # `FAIL: expected measured-clean`). The advisory clears both earlier
        # defences: it is anchored at column zero once ANSI is stripped, and it
        # is not an `ok` row. It contains `violation:` because it is CORRECTLY
        # REPORTING A VIOLATION COUNT THAT IS NOT A GATE FAILURE.
        #
        # Anchoring and the `ok` exclusion were both attempts to rebuild, by
        # pattern, information deleted one line earlier: build.sh's `_error` is
        # RED (0;31) and `_warn` is YELLOW (0;33), so the log already says which
        # lines are failures. Match `[build]` lines on SEVERITY and the whole
        # class disappears rather than being enumerated.
        #
        # Fixture output (`FAIL:`, bare `violation:`) is NOT coloured by
        # build.sh — it is the fixture's own stdout — so the text heuristic
        # still owns those lines. Two rules for two sources, not one rule
        # stretched over both.
        _fallback_note=""
        if grep -qa "$(printf '\033\[')" "$_gate_log" 2>/dev/null; then
            _first_fail="$(awk '
                # A [build] line is a failure only if _error painted it red.
                # Strip the escapes for DISPLAY once severity has been read off
                # them — the reader wants the sentence, not the colour bytes.
                /^\033\[0;31m\[build\]/ {
                    line = $0
                    gsub(/\033\[[0-9;]*m/, "", line)
                    print line
                    exit
                }
                /^\033\[0;3[23]m\[build\]/ { next }   # _warn / _info: advisory
                {
                    line = $0
                    gsub(/\033\[[0-9;]*m/, "", line)
                    if (line ~ /^ok[: \t]/) next
                    if (line ~ /^(FAIL[: ]|violation:|refused:)/) { print line; exit }
                }
            ' "$_gate_log" 2>/dev/null | cut -c1-200)"
        else
            # NO COLOUR IN THE LOG (piped through a stripper, TERM=dumb, NO_COLOR,
            # a CI that filters escapes). Severity is genuinely unavailable, so
            # fall back to the text heuristic — and SAY SO, because an unnamed
            # fallback that silently answers a weaker question is the
            # could-not-run-reported-as-clean shape of 1024-c3h3.
            _fallback_note="  (log carries no colour, so severity was unavailable; matched by text — an advisory line quoting a violation count can appear here)"
            _first_fail="$(grep -m1 -E '^(FAIL[: ]|violation:|refused:|\[build\] .*(refused|failed|violation))' \
                "$_gate_log" 2>/dev/null | cut -c1-200)"
        fi
        echo "refused:land:gate-failed — the gate refused; its output is at $_gate_log" >&2
        _afford "./build.sh --check refused this tree; the first failing line follows and the full log is at $_gate_log" \
            "fix what that line names on this tree, commit, then re-run the land (re-running an unchanged tree fails the same way)"
        if [ -n "$_first_fail" ]; then
            echo "  first failing line: $_first_fail" >&2
            [ -n "$_fallback_note" ] && echo "$_fallback_note" >&2
        else
            # ORDER 1176-fn2p — "DIED" AND "REFUSED" ARE DIFFERENT FACTS, so ask
            # the kernel rather than leaving the reader with the ambiguity this
            # very sentence names. Measured on lenovinha 2026-09-14: two land
            # attempts SIGKILLed in clippy, the gate log ending mid-line with no
            # verdict, and nothing anywhere saying why. A hang and an OOM need
            # opposite responses (wait longer versus stop and hand off).
            #
            # ONLY REACHED WHEN NO FAILING LINE MATCHED, so a gate that refused
            # for an ordinary reason never consults this at all — the verdict
            # cannot launder a real failure, which is 1176-fn2p's second
            # negative control, enforced by POSITION here and by the kernel
            # record itself inside the probe.
            # PORTED to Lua (1526-gv3t): scripts/lua/check-oom-postmortem.lua,
            # run through the one runner; no runner is a could-not-run (the
            # Lua port's own `*` case below), never a silent pass.
            _oom_bin="$(cd "$ROOT" && . scripts/plan-binary-probe.sh 2>/dev/null && resolve_plan_binary 2>/dev/null)" || _oom_bin=""
            case "$_oom_bin" in ./*) _oom_bin="$ROOT/${_oom_bin#./}" ;; esac
            if [ -n "$_oom_bin" ] && grep -qx script <<<"$("$_oom_bin" capabilities 2>/dev/null)"; then
                _oom_out="$("$_oom_bin" script run "$ROOT/scripts/lua/check-oom-postmortem.lua" -- --since -60min 2>&1)"; _oom_rc=$?
            else
                _oom_out="could-not-run:oom-postmortem:no-script-runner — no tillandsias-plan with \`script run\` resolves; rebuild it (cargo build --release -p tillandsias-plan)"
                _oom_rc=3
            fi
            case "$_oom_rc" in
                1) echo "refused:land:gate-oom-killed — the gate produced no verdict (exit $_gate_rc) and the kernel records an OOM kill (1176-fn2p)" >&2
                   _afford "the kernel killed the gate for memory, so it never reached a verdict on this tree" \
                       "free memory or lower build parallelism and re-run, or push the work to work/<order> for a larger host to gate"
                   printf '%s\n' "$_oom_out" | sed 's/^/  /' >&2
                   echo "  This host did not fail the gate; it could not run it. Free memory or hand the work off — re-running will cost another attempt for the same reason." >&2 ;;
                0) echo "  (no violation/refusal line matched, and the kernel records NO OOM kill: the gate died for some other reason — read the log)" >&2 ;;
                *) echo "  (no violation/refusal line matched; the OOM record could not be read, so died-versus-refused is UNDETERMINED here, not cleared)" >&2
                   printf '%s\n' "$_oom_out" | sed 's/^/  /' >&2 ;;
            esac
        fi
        echo "  Do NOT re-run ./build.sh --check to diagnose this: it is a DIFFERENT" >&2
        echo "  invocation against a tree this script's integrate step may have moved," >&2
        echo "  which is how the 997-e4v2 instance became irreproducible (1033-iycs)." >&2
        exit 3
    fi
    # The gate just built this exact tree, union included, so the debt is paid.
    if [ -s "$_um" ]; then rm -f "$_um"; fi

    # ORDER 1194-davi: name the arms this change touches that THIS HOST'S GATE
    # CANNOT RUN, because they are scoped to another platform. ADVISORY — it
    # exits 0 on every finding, and `|| true` is deliberate belt-and-braces:
    # refusing a linux land over an unrunnable macos arm would trade a
    # visibility gap for a worse one, which the row names as a negative control.
    #
    # IT LIVES HERE AND NOT IN build.sh ON PURPOSE. A land that finds a valid
    # full-scope stamp SKIPS THE GATE ENTIRELY (1174-u5wp, the adoption path
    # above). An advisory inside the gate is silent on exactly those lands, and
    # adoption is the common case for a plan-only or re-attempted land. Before
    # the push is the one point every land passes through.
    # ORDER 2118-9mk4: the advisory is scripts/lua/check-unrunnable-platform-arms.lua.
    _ura_bin="$(cd "$ROOT" && . scripts/plan-binary-probe.sh 2>/dev/null && resolve_plan_binary 2>/dev/null)" || _ura_bin=""
    case "$_ura_bin" in ./*) _ura_bin="$ROOT/${_ura_bin#./}" ;; esac
    if [ -n "$_ura_bin" ]; then
        (cd "$ROOT" && "$_ura_bin" script run scripts/lua/check-unrunnable-platform-arms.lua -- --base "origin/$BRANCH") || true
    else
        echo "skipped:unrunnable-platform-arms:no-plan-binary" >&2
    fi

    # ORDER 1201-9it2 — and this is the SIBLING of the block above, not a
    # duplicate of it. They answer different questions and a change can trip
    # either without the other:
    #   1194-davi (above) — arms this host's gate CANNOT run, because they are
    #                       scoped to another platform.
    #   1201-9it2 (here)  — arms this gate DID NOT run, because ./build.sh
    #                       --check executes NO litmus at all.
    #
    # The second is deliberate: build.sh:2508 (748-tkjx) says the suite is
    # minutes and "a gate that slow gets bypassed with --no-verify". So a green
    # gate is silent about every litmus arm asserting on the files just changed,
    # and that silence has let a red ride a green gate to trunk THREE times:
    # images/default/lib-common.sh leaving startup-context-addendum-shape red on
    # 2026-08-15; 921-vtf4 finding three tests red back to af745f3fd on
    # 2026-08-28; and 4fc7be930 bumping WIRE_VERSION 3 -> 4 against a pin of 3 on
    # 2026-09-15, found three hours later by 890-27mv's cadence, not by the gate.
    #
    # ADVISORY BY CONSTRUCTION, for the reason the block above gives and one
    # more: closing a VISIBILITY gap by slowing the gate trades it for a bypass
    # problem, which is unmeasurable once it starts because the evidence of a
    # bypass is the absence of a run.
    #
    # NO NEW MACHINERY: scripts/lua/litmus-covering-specs.lua is 748-tkjx's own
    # reverse map, built for exactly this question. Only the asking was missing.
    # Counterfactual against real history rather than a chosen input: for
    # 4fc7be930's changed paths it names litmus:guest-container-metrics-wire-shape,
    # the arm that was actually red.
    _lcs_bin="$(cd "$ROOT" && . scripts/plan-binary-probe.sh 2>/dev/null && resolve_plan_binary 2>/dev/null)" || _lcs_bin=""
    if [ -n "$_lcs_bin" ] && [ -f "$ROOT/scripts/lua/litmus-covering-specs.lua" ]; then
        _lcs_changed="$(git diff --name-only "origin/$BRANCH...HEAD" 2>/dev/null)"
        if [ -n "$_lcs_changed" ]; then
            _lcs_out="$(printf '%s\n' "$_lcs_changed" | xargs -r "$_lcs_bin" script run "$ROOT/scripts/lua/litmus-covering-specs.lua" -- 2>/dev/null)" || true
            _lcs_specs="$(printf '%s\n' "$_lcs_out" | awk -F'\t' '$2 ~ /^spec:/ {print $2}' | sort -u | grep -c . || true)"
            if [ "${_lcs_specs:-0}" -gt 0 ]; then
                echo "land: NOTICE — ${_lcs_specs} litmus spec(s) assert on the files you are pushing, and ./build.sh --check ran NONE of them (748-tkjx, 1201-9it2):"
                printf '%s\n' "$_lcs_out" | awk -F'\t' '$2 ~ /^spec:/ {print "         " $2 "  " $3 "  " $5}' | sort -u | head -20
                echo "         Advisory, refusing nothing. To run them: scripts/run-litmus-test.sh <spec> --phase pre-build"
                echo "         The release tier runs them; this gate does not, and that is deliberate."
            fi
        fi
    fi

    echo "land: attempt $attempt — push"
    # No pipeline: the exit status must be git push's own. KEEP THE OUTPUT — an
    # earlier version discarded it, so a push that failed for a NON-RETRYABLE
    # reason left no diagnostic and this loop retried it to exhaustion, burning a
    # full gate run each time. Measured 2026-08-23: an expired GitHub token cost
    # four gate cycles and reported "origin moved" for all of them.
    _plog="${TMPDIR:-/tmp}/land-push.$$.log"
    # ORDER 1366-d5v2. PUSH HEAD, NAMED, and remember where origin stood. This
    # loop integrates and gates HEAD; it used to push the LOCAL branch of the
    # target's name, so a run from a work branch gated one tree and pushed
    # another (measured on yoga 2026-09-23: a stale local linux-next, refused
    # non-fast-forward four times, each reported as "origin moved" while
    # origin sat still). The before-sha is what makes "origin moved" a
    # measurement rather than a guess.
    _origin_before="$(git rev-parse -q --verify "origin/$BRANCH" 2>/dev/null || true)"
    # ORDER 1131-iax2: BOUND THE PUSH. `git push` has no timeout of its own, and a
    # credential helper that blocks makes it hang FOREVER — the outer land
    # timeout is the only thing that ends it, and what it produces is a
    # zero-byte push log, no verdict, and (because this script's own header
    # documents a pipeline-ending-in-tail bug elsewhere) a SUCCESS-SHAPED exit.
    # A reader sees "push", silence, and exit 0.
    #
    # MEASURED on macneo 2026-09-11, twice: 2362s and 2360s, both killed by the
    # outer bound rather than ending on their own. The helper was
    # `osxkeychain`, configured in /opt/homebrew/etc/gitconfig (NOT ~/.gitconfig
    # — someone looking there will not find it), blocked inside
    # SecKeychainItemCopyContent.
    #
    # THE CAUSE IS NOT A LOCKED KEYCHAIN, and the first version of this comment
    # said it was. Four probes on that host: show-keychain-info, list-keychains
    # and the item's METADATA all read fine, securityd responsive — only the
    # DECRYPT hung, with nothing on stdin (fd 0 was /dev/null). The keychain was
    # already unlocked, which leaves the stored item's own access policy.
    #
    # WHAT IS MEASURED AND WHAT IS NOT, kept separate on purpose. Measured: the
    # metadata/decrypt asymmetry, and that `timeout` DOES kill a blocked helper
    # (rc=124 at exactly the bound, no orphan, no zombie — so SIGTERM lands and
    # no -k is needed for the leaf process). NOT measured: that the fix is
    # approving the item from a GUI session. Nobody has executed that; it is
    # inference from how keychain ACLs normally behave. Note also that the
    # credential is an INTERNET password (srvr=github.com), so the
    # set-generic-password-partition-list recipe people reach for is probably
    # not even the right tool. So this names the CAUSE and points at the probes,
    # and declines to prescribe a cure it cannot stand behind.
    #
    # THE TREE PROPAGATES, measured on macneo against the genuinely ACL-blocked
    # helper — not a fake:
    #     GIT_TERMINAL_PROMPT=0 timeout 30 git push origin osx-next \
    #         > /tmp/treetest.log 2>&1 < /dev/null
    #     -> rc=124 at 31s, log 0 bytes, and afterwards NOTHING matching
    #        osxkeychain|remote-https|git push|git-credential survives.
    # So the bound reaches git push -> git-remote-https ->
    # git-credential-osxkeychain, all three die, and no `timeout -k` is needed.
    # Had the tree NOT propagated this guard would have been unfixable by
    # wording alone: it would return a verdict while a helper kept running.
    #
    # THE BOUND IS GENEROUS ON PURPOSE. A healthy push on that host took ~5s
    # (one derived data point, small plan/ commits, normal link) — 300s is 60x
    # that and still caught both stalls in a twentieth of the time. But 5s is
    # one measurement on one host and NOT a distribution, and refusing a
    # slow-but-healthy push would be worse than the hang it replaces, so the
    # bound is overridable: a big pack or a slow link raises it without patching
    # this script.
    _push_timeout="${TILLANDSIAS_PUSH_TIMEOUT:-300}"
    _t0=$(date +%s)
    # RESOLVE THE BOUNDER, AND ACCEPT gtimeout. macOS ships NO `timeout` in the
    # base system: on tlatoanis-macbook-neo it exists only via Homebrew
    # coreutils, and `env -i PATH=/usr/bin:/bin:/usr/sbin:/sbin sh -c 'command
    # -v timeout'` finds nothing. So a bare `command -v timeout` answers about
    # the CALLER'S PATH, not the host — and a land invoked from a stripped
    # environment (the LaunchServices regime, 980-xcaf) would silently fall
    # through to the unbounded path on a host that has the tool installed.
    # check-host-tools.sh:199-201 already declares `timeout -> gtimeout` as an
    # accepted alternate on macOS; take either, and look in the Homebrew
    # prefixes a stripped PATH omits.
    _bounder=""
    for _cand in timeout gtimeout; do
        if command -v "$_cand" >/dev/null 2>&1; then _bounder="$_cand"; break; fi
    done
    if [ -z "$_bounder" ]; then
        for _pfx in /opt/homebrew/bin /usr/local/bin /home/linuxbrew/.linuxbrew/bin; do
            for _cand in timeout gtimeout; do
                [ -x "$_pfx/$_cand" ] && { _bounder="$_pfx/$_cand"; break 2; }
            done
        done
    fi
    # ORDER 1164-cftu: ONE retry on the auth signature, after a pause. Measured
    # on lenovinha 2026-09-13: the credential went dead, alive, dead and alive
    # within an hour with no operator action, and a land refused on a dead
    # moment that cleared seconds later — a whole gated cycle for a blip. A
    # real expiry fails twice and refuses exactly as before; the retry never
    # runs a gh auth command (1025-a896). The delay is overridable so the
    # fixture (scripts/lua/test-land-auth-retry.lua) does not wait.
    _auth_retried=0
    # LANGUAGE=en (2281-amjg): the verdicts below match git's English. Not LC_ALL=C:
    # the push runs the hooks, and their character handling must not change.
    while :; do
    if [ -n "$_bounder" ]; then
        LANGUAGE=en "$_bounder" "$_push_timeout" git push origin "HEAD:refs/heads/$BRANCH" > "$_plog" 2>&1
        rc=$?
    else
        # No coreutils timeout (some macOS hosts without gnu-coreutils): do not
        # pretend to bound it. Say so, so an unbounded push is a KNOWN state
        # rather than a silent one.
        # NAME IT rather than silently degrading. On a Mac without Homebrew
        # coreutils there is neither timeout nor gtimeout, so this defect stays
        # exactly as it was on the hosts most likely to hit it — the macOS lane
        # is where the keychain hang was measured. An honest message is much
        # better than silence, but it is not a fix, and the packet says so.
        echo "land: warn — no 'timeout' or 'gtimeout' found; push is UNBOUNDED on this host (1131-iax2)" >&2
        echo "land:        install GNU coreutils to bound it: brew install coreutils" >&2
        LANGUAGE=en git push origin "HEAD:refs/heads/$BRANCH" > "$_plog" 2>&1
        rc=$?
    fi
    if [ "$rc" -ne 0 ] && [ "$_auth_retried" -eq 0 ] \
        && grep -qiE "authentication failed|invalid username or token|could not read Username|Permission denied \(publickey\)" "$_plog"; then
        _auth_retried=1
        echo "land: auth-failed once, retrying after ${TILLANDSIAS_LAND_AUTH_RETRY_DELAY:-30}s (1164-cftu)"
        sleep "${TILLANDSIAS_LAND_AUTH_RETRY_DELAY:-30}"
        continue
    fi
    break
    done
    _elapsed=$(( $(date +%s) - _t0 ))

    # THE HANG, NAMED. Distinguish it from a fast empty log: only a push that
    # BOTH produced nothing AND consumed the bound is this defect. A push that
    # returned quickly with an empty log is something else and must not borrow
    # this remedy.
    if [ ! -s "$_plog" ] && [ "$_elapsed" -ge "$_push_timeout" ]; then
        # THE VERDICT NAMES THE BOUND, NOT THE MEASURED ELAPSED. Measured on
        # macneo: a 30s bound returned at 31s, because timeout signals at the
        # bound and the shell's teardown lands in the next tick. A verdict
        # string that reads 300 on one host and 301 on another is one a fixture
        # cannot pin and a reader would file a bug about. The elapsed is still
        # reported, on the line below, where varying is harmless.
        echo "refused:land:push-emitted-nothing:$_push_timeout" >&2
        _afford "git push printed nothing within the ${_push_timeout}s bound, most often a credential helper waiting on a prompt nobody sees" \
            "run the credential-helper checks listed below, fix the helper, then re-run; the commit is safe locally"
        {
            echo "  git push produced NO output and hit the ${_push_timeout}s bound (elapsed ${_elapsed}s)."
            echo "  Nothing was pushed. The commit is safe locally; nothing was lost."
            echo "  FIRST SUSPECT: a blocked credential helper. It is the only part"
            echo "  of a push that can wait forever without printing anything."
            echo "    git config --get credential.helper"
            echo "    git config --show-origin --get credential.helper   # may be a"
            echo "      system gitconfig, not ~/.gitconfig"
            echo "  Probe it directly — this returns instantly when healthy:"
            echo "    printf 'protocol=https\nhost=github.com\n\n' | timeout 20 git credential-<helper> get"
            echo "  rc=124 there confirms it."
            echo "  ON macOS, DO NOT REACH FOR THE KEYCHAIN LOCK. Measured on a"
            echo "  host in this state: show-keychain-info, list-keychains and"
            echo "  the item METADATA all read fine and securityd was responsive;"
            echo "  only the DECRYPT hung. The keychain was already unlocked, so"
            echo "  unlocking it changes nothing."
            echo "  WHAT THAT LEAVES is the stored credential item's own access"
            echo "  policy: the decrypt is waiting for a confirmation that the"
            echo "  session running the land has no way to present or answer."
            echo "  CONFIRM IT ON YOUR OWN HOST before acting — run those four"
            echo "  probes; if metadata reads and decrypt hangs, this is it."
            echo "  THE FIX must come from a session that CAN answer that prompt,"
            echo "  and it is the machine owner's call to make: approving a"
            echo "  credential's access policy is not something a land should do"
            echo "  on someone's behalf. Then RE-RUN the land; it does not"
            echo "  self-recover and retrying headless hangs again."
            echo "  NOTE: 'git fetch works' proves nothing here. Anonymous read"
            echo "  never consults the helper, so fetch stays healthy while every"
            echo "  push hangs."
            echo "  If this host legitimately needs longer than ${_push_timeout}s:"
            echo "    TILLANDSIAS_PUSH_TIMEOUT=<seconds> $0 $BRANCH"
        } >&2
        rm -f "$_plog"; exit 7
    fi
    # END ORDER 1131-iax2 push bound — this marker is load-bearing: the mutation
    # control in test-land-push-bounded.lua strips from the ORDER banner to here
    # to rebuild the pre-fix (unbounded) push. If it moves, that arm refuses to
    # prove anything rather than passing vacuously.
    if [ "$rc" -ne 0 ]; then
        # Retrying only helps a LOST RACE. Anything else must refuse at once and
        # carry its remedy: an error read mid-incident should say what to do.
        if grep -qiE "authentication failed|invalid username or token|could not read Username|Permission denied \(publickey\)" "$_plog"; then
            echo "refused:land:auth-failed — git cannot authenticate to origin." >&2
            _afford "origin rejected git's credential for this push" \
                "run scripts/check-credential-channel.sh and follow its remedy (the operator seeds tokens; never re-auth on their behalf), then re-run"
            sed -n '1,3p' "$_plog" >&2
            # ORDER 1366-d5v2. A store helper with a RELATIVE --file= resolves
            # against the working directory, and in a linked worktree .git is a
            # FILE, so the helper cannot open its store and the push reads as
            # an auth failure on a host whose credential is fine. Name it: the
            # remedy is different (land from the main checkout, or make the
            # path absolute) and no re-auth is involved.
            _helper_rel="$(git config --get-all credential.helper 2>/dev/null | sed -n 's/.*--file=\([^/~][^ ]*\).*/\1/p' | head -n 1)"
            if [ -n "$_helper_rel" ] && [ -f "$(git rev-parse --show-toplevel 2>/dev/null)/.git" ]; then
                echo "  cause:land:relative-credential-store-in-linked-worktree:$_helper_rel" >&2
                echo "  The credential helper reads '$_helper_rel', a RELATIVE path, and this is a" >&2
                echo "  linked worktree, whose .git is a file. Land from the main checkout, or set the" >&2
                echo "  helper's --file to an absolute path under \$(git rev-parse --git-common-dir)." >&2
            fi
            echo "  The commit is safe locally; nothing was lost. STOP HERE and report the" >&2
            echo "  blocker: do NOT run 'gh auth login' or 'gh auth refresh' — a re-auth on one" >&2
            echo "  host evicts the operator's token on the others (1025-a896). The operator" >&2
            echo "  re-provisions the credential; then re-run:" >&2
            echo "    scripts/land-on-platform-branch.sh $BRANCH" >&2
            rm -f "$_plog"; exit 5
        fi
        # RETRYING ONLY HELPS A LOST RACE, and "rejected" alone does not mean
        # one. ORDER 1064-r8fv: this pattern used to carry a bare `rejected`,
        # which also matches `! [remote rejected] ... (pre-receive hook
        # declined)` — a server-side REFUSAL that will be refused identically
        # forever. Found by this order's own fixture, whose arm 3 rejects a push
        # with a pre-receive hook and got exit 4 (attempts exhausted) where the
        # honest answer is exit 6: the loop burned a full gate run per attempt
        # on a push that could never succeed. That is the same shape the header
        # of this file warns about — matching a substring that appears in the
        # rejection line too — one layer down.
        #
        # A lost race says so specifically: non-fast-forward, fetch first,
        # stale info, or CANNOT LOCK REF.
        #
        # THE FOURTH PHRASING WAS MISSING AND IT IS THE ONE A BUSY TRUNK
        # PRODUCES. Measured on macuahuitl 2026-09-06, twice consecutively:
        #   ! [remote rejected] linux-next -> linux-next (cannot lock ref
        #     'refs/heads/linux-next': is at 405cae043 but expected 82cef6251)
        # That is a lost race stated as precisely as any of the three above —
        # the remote moved between the negotiation and the ref update — and
        # retrying is exactly what fixes it. Instead the loop refused as
        # non-retryable and told a coordinator to relay its own trunk work to a
        # work/ ref, which needs a trunk host to merge: self-defeating on the
        # one host that IS the trunk host.
        #
        # 1064-r8fv correctly NARROWED a bare `rejected` that also matched
        # pre-receive refusals, and then enumerated three race phrasings as
        # though they were all of them. Narrowing a pattern is not the same as
        # enumerating what it must still cover.
        # ORDER 1524-7gn7 — ANCESTRY DECIDES A RACE, NOT THE WORDING. The four
        # phrasings below are git's; a PRE-PUSH HOOK that refuses because the
        # branch moved under it says so in its own words, which match none of
        # them. On land120 (2026-10-01) one plan-only push from another host
        # landed mid-gate, the hook refused, and this branch printed "not a
        # lost race" and exited 6. So before believing the text, ask git: if
        # origin/$BRANCH now holds commits this HEAD lacks, the push lost a race
        # whatever it said, and the verdict below re-integrates and retries.
        _race_by_ancestry=0
        if ! grep -qiE "non-fast-forward|fetch first|stale info|cannot lock ref" "$_plog"; then # sigpipe-ok: safe pipeline
            git fetch -q origin "$BRANCH" 2>/dev/null
            if git rev-parse -q --verify "origin/$BRANCH" >/dev/null 2>&1 \
               && ! git merge-base --is-ancestor "origin/$BRANCH" HEAD 2>/dev/null; then
                _race_by_ancestry=1
                echo "land: the push was refused in words that name no race, but origin/$BRANCH moved (it holds commits this HEAD lacks) — a lost race; re-integrating"
            fi
        fi
        if [ "$_race_by_ancestry" = 0 ] && ! grep -qiE "non-fast-forward|fetch first|stale info|cannot lock ref" "$_plog"; then # sigpipe-ok: safe pipeline
            # 1064-r8fv named the LANE but left the sentence absolute. MEASURED
            # on macbookair 2026-09-15: "retrying cannot help" is true of
            # retrying THIS PUSH and false of re-running this script, whose
            # attempt loop merges trunk at attempt start and re-gates — which is
            # exactly the remedy for the mandated-merge refusal it fires on. A
            # tired reader takes the sentence at face value and hand-merges;
            # that host did, twice, before measuring the race. Say which
            # retrying is futile, and name the step the tool already performs.
            echo "refused:land:push-failed — retrying THIS PUSH cannot help (not a lost race); merge trunk and re-gate:" >&2
            _afford "origin refused the push for a reason a retry cannot change: it was not a lost race" \
                "merge the ref the refusal below names (for a mandated merge that is origin/$TRUNK), re-gate, then re-run"
            sed -n '1,6p' "$_plog" >&2
            # MEASURE THE REF THE REFUSAL NAMES, NOT THE BRANCH BEING PUSHED
            # (macneo-macos, 2026-09-16). This block used to print
            # `origin/$BRANCH` as the thing to measure. For a mandated-merge
            # refusal that is the WRONG REF: the refusal reads "osx-next does
            # not contain origin/linux-next", so the ref that moved is trunk,
            # not the branch being pushed. macneo measured both — osx-next had
            # 0 commits that hour while origin/linux-next had 19, about 3
            # minutes apart, against a ~17 minute macOS gate. Following the old
            # text literally answered "quiet, spend the gate" about the one ref
            # that was not racing them. The advice was sound and pointed at the
            # wrong subject, which is worse than no advice.
            echo "  Re-running this script does that for you: each attempt merges origin/$BRANCH" >&2
            echo "  first, then re-gates. That is worth one more gate ONLY if your gate is" >&2
            echo "  shorter than the inter-commit interval of THE REF NAMED IN THE REFUSAL" >&2
            echo "  ABOVE — which is often NOT origin/$BRANCH. A mandated-merge refusal names" >&2
            echo "  the ref your branch must CONTAIN (origin/linux-next), and that is the ref" >&2
            echo "  that moved under you. MEASURED on macneo 2026-09-16: osx-next was quiet" >&2
            echo "  for the hour (0 commits) while origin/linux-next ran 19 commits ~3 min" >&2
            echo "  apart, against a ~17 min gate — so the race was unwinnable by arithmetic," >&2
            echo "  and measuring the branch being pushed said 'quiet, spend the gate'." >&2
            echo "      git log --since=1.hours --oneline <the-ref-named-above> | wc -l" >&2
            echo "  If that count times your gate length exceeds one interval, stop at two" >&2
            echo "  attempts and take the relay ref below; more gates lose more slowly." >&2
            # ORDER 1064-r8fv. NAME THE LANE, DO NOT TAKE IT. A refusal that
            # says only "retrying cannot help" reads as a dead end; four
            # consecutive refusals on yolanda ended in a hand-rolled loop
            # because the message named no way forward. It is deliberately a
            # HINT and not an action: this tool must never retarget a push on
            # its own — work landed on a ref the author did not look at is the
            # failure mode this fleet spends its time removing, and the choice
            # of lane belongs to whoever is watching.
            echo "  If this is a gate or merge policy your host cannot satisfy, push the" >&2
            echo "  GATED tree to a relay ref and ask a trunk host to merge it:" >&2
            echo "      git push origin HEAD:refs/heads/work/<order>" >&2
            echo "  That ref matches no platform pattern, so the mandated-merge guard" >&2
            echo "  does not apply; the local gate stamp still does." >&2
            rm -f "$_plog"; exit 6
        fi
    fi
    # _plog is kept until the verdict below: a push that failed with origin
    # unmoved prints it (1366-d5v2).

    # The only proof that counts: ask the remote.
    git fetch -q origin "$BRANCH" 2>/dev/null
    if git merge-base --is-ancestor HEAD "origin/$BRANCH" 2>/dev/null; then
        rm -f "$_plog"
        echo "ok:land:$(git rev-parse --short HEAD):attempt-$attempt"
        exit 0
    fi
    # ORDER 1366-d5v2. "origin moved" is now MEASURED: compare origin's head
    # after the failed push with the head recorded before it. If origin did
    # not move, this was not a lost race, retrying cannot help, and the push's
    # own words are the diagnosis.
    _origin_after="$(git rev-parse -q --verify "origin/$BRANCH" 2>/dev/null || true)"
    # CLASSIFY BY ANCESTRY, NOT BY A BEFORE/AFTER COMPARE (2026-09-23). The
    # gate itself fetches, so a "before" read at push time already contains
    # any push that landed DURING the gate, and comparing against it called a
    # genuine lost race "unmoved" (macuahuitl's relay land, rc 6, while four
    # plan-lane pushes had landed mid-gate). The question that decides retry
    # is whether origin holds commits this HEAD never integrated. If it does,
    # the race was lost and the loop re-integrates. If origin is already
    # contained in HEAD and the push still failed, nothing moved that
    # matters, and the push's own words are the diagnosis.
    if [ -n "$_origin_after" ] && git merge-base --is-ancestor "origin/$BRANCH" HEAD 2>/dev/null; then
        echo "refused:land:push-failed-origin-unmoved:${_origin_after:0:9} — the push did not land (rc=$rc) and origin/$BRANCH holds nothing this HEAD lacks, so this was not a lost race" >&2
        _afford "the push did not land and origin/$BRANCH did not move, so this was not a race and retrying will not help" \
            "read the push output that follows for the refusal, fix what it names, then re-run"
        [ -s "$_plog" ] && sed -n '1,8p' "$_plog" >&2
        rm -f "$_plog"; exit 6
    fi
    rm -f "$_plog"
    echo "land: push did not land (rc=$rc); origin moved ${_origin_before:0:9} -> ${_origin_after:0:9} — retrying"
done

echo "refused:land:attempts-exhausted:$ATTEMPTS — origin is moving faster than this host gates" >&2
_afford "origin/$BRANCH moved during every one of $ATTEMPTS attempts, so each gate validated a base that was already stale" \
    "stop racing: push the work to work/<order> and let the landing queue integrate it (see the lane printed below)"
# ORDER 1315-4a7j. THE AFFORDANCE, because this refusal is the one a host hits
# when it has done nothing wrong. Measured on yoga 2026-09-20: ten gate cycles
# across two slices, FIVE lost purely to re-gating an UNCHANGED tree after
# another host pushed first. The reader of this line has a green slice and no
# way in; telling them only that origin is fast leaves them to retry, which is
# what produced those five. Name the lane that does not race, and the whole
# workflow rather than a fragment of it.
echo "" >&2
echo "  prefer work branches: git switch -c work/<order>; push there freely;" >&2
echo "  open the PR with: gh pr create --base linux-next --head work/<order>" >&2
echo "  the landing queue integrates it. See ./skills/join-the-fleet §3" >&2
exit 4
