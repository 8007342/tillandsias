#!/usr/bin/env bash
# @trace order:2712-eqbm, order:2143-z5uj
#
# lib-plan-lane-paths.sh — the ONE definition of which paths the plan-only lane
# admits. Sourced by scripts/land-queue.sh (its lane=plan-only classifier) and
# pinned against scripts/hooks/pre-push-local-gate.sh's attempt_plan_only_lane
# case arms by scripts/lua/test-plan-lane-paths-shared.lua.
#
# WHY: the queue called every path under plan/ plan-only (gate-stamp.sh's
# plan-ledger class), while the hook's lane admits only the directories below.
# #2062 and #2098 carried plan/benchmarks/*: the queue skipped build-check, the
# hook said "not applicable … full gate required", no stamp existed, the push
# was refused and the PR requeued with push-did-not-land:rc=1 every run, for
# days (macuahuitl-fedora 2026-12-08). A path outside this set takes the full
# gate in the queue, which mints the stamp the hook then accepts.
#
# The per-arm STATUS rules (new-only fragments, append-only ledgers and
# mailboxes) stay in the hook; this is the path set only, and a path it admits
# can still be refused there for its status, which the queue reports.
#
# bash 3.2-safe, no toolchain, no plan binary.

# One line per arm: <directory> <suffix> <subdirectories allowed below it>.
# Keep in the hook's case order; the fixture compares the two sets.
PLAN_LANE_PATH_SET="plan/mo-full-attestations.d/ .md 0
plan/index.d/ .yaml 0
plan/loop_status.d/ .md 0
plan/deslop-sweeps.d/ .md 0
plan/inbox/ .md 0
plan/issues/ .md 1"

# <path> -> 0 when the plan-only lane admits the path (by path alone).
plan_lane_path_admitted() {
    local p="$1" dir suf nest rest base
    while read -r dir suf nest; do
        [ -n "$dir" ] || continue
        case "$p" in "$dir"*) ;; *) continue ;; esac
        rest="${p#"$dir"}"
        case "$rest" in *"$suf") ;; *) continue ;; esac
        base="${rest##*/}"
        [ "$base" != "$suf" ] || continue           # the arm's glob is ?*<suffix>
        case "$nest" in
            0) case "$rest" in */*) continue ;; esac ;;
            1) case "$rest" in */*/*) continue ;; esac ;;
        esac
        return 0
    done <<EOF
$PLAN_LANE_PATH_SET
EOF
    return 1
}
