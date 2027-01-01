#!/usr/bin/env bash
# pre-push-local-gate.sh — enforce locally what GitHub Actions used to enforce.
# @trace spec:methodology-accountability, spec:versioning
#
# CONTEXT
#
# Until 2026-08-03 a push to linux-next fired a three-job CI matrix in the cloud.
# That workflow was removed on operator directive — cloud minutes are paid, our
# hardware is not, and only the release genuinely needs GitHub secrets. The
# validations were never the problem; where they ran was.
#
# This hook is where they run now. It is the trunk's only automated protection.
#
# WHAT IT DOES, AND WHY IT IS FAST
#
#   1. release-preflight.sh — version monotonicity, retired CLI flags, plan
#      ledger integrity, actions budget. All local, about a second.
#   2. gate-stamp.sh verify — proves `./build.sh --check` actually ran against
#      THIS tree. Running the full gate inside the hook would be more direct, but
#      a multi-minute hook gets bypassed on its second use and then protects
#      nothing. Hashing the diff costs milliseconds and gives the same guarantee.
#
# PLAN-ONLY FAST LANE (order 668-2xeh)
#
# Twice on 2026-08-10 an in-forge session whose ONLY changes were plan ledger
# fragments could not push them: the stamp requires `./build.sh --check` in the
# checkout, the session's build-free directive (667-se87: in-forge workspace
# builds were crashing rustc) forbade it, the agent correctly refused
# --no-verify, and its fragments died with the container — recovered only by
# journald archaeology. A diff that adds ONLY new fragment files under
# plan/index.d/ and plan/loop_status.d/ has a verifiable closure that needs no
# compiler: YAML parse, fragment schema (tillandsias-plan check), and the
# fragment-applicable forbidden-pattern checks. When the stamp is missing or
# stale, the gate therefore attempts that lane before refusing.
#
# FAIL CLOSED: any path outside those two directories, any modification or
# deletion of an EXISTING file (fragments are immutable by design), any
# nested/odd filename, any validation failure, or no ref list to scope the
# diff — all fall back to the full gate exactly as before. The lane can only
# ACCEPT a strictly smaller class of pushes; it can never weaken the normal
# path.
#
# ATTESTATION-LEDGER APPENDS (order 767-iukh): one carve-out to "new files
# only" — per-host ledgers under plan/mo-full-attestations.d/ grow by APPEND
# (mo-full-attest.lua record), so the Finalization bookkeeping commit arrives
# as a modification. It qualifies only when the pushed blob is a byte-exact
# append-only extension of the remote blob, every added line satisfies the
# attestation grammar with LOCAL_SHA == REMOTE_SHA, and
# scripts/lua/check-mo-full-attestations.lua accepts the whole ledger. Anything else
# (rewrites, truncations, README.md, nested paths) falls to the full gate.
#
# BYPASS
#
# `git push --no-verify` still works, deliberately — a hook that cannot be
# bypassed strands an operator in an emergency. But it is now an explicit,
# visible act rather than the silent default it was when nothing ran at all.
#
# Exit 0 to allow the push, non-zero to refuse.

set -uo pipefail

REPO_ROOT="$(git rev-parse --show-toplevel 2>/dev/null)" || exit 0
cd "$REPO_ROOT" || exit 0

# ORDER 2871-k7rd: the PUSH-side spec-index trigger. This gate runs last in the
# composed pre-push, so its exit 0 is the push going ahead; only then, and only
# on a host that opted into host experts (the same resolver the post-commit
# body is gated by), the spec-index section of the post-commit body runs in the
# background with --on-push. Never blocks or fails the push.
_si_on_push() {
    [ "$1" = 0 ] || return 0
    ( [ -f "$REPO_ROOT/scripts/dev-host-experts.sh" ] && . "$REPO_ROOT/scripts/dev-host-experts.sh"
      [ -n "${TILLANDSIAS_HOST_EXPERTS:-}" ] || exit 0
      bash "$REPO_ROOT/scripts/hooks/post-commit-expert-refresh.sh" --on-push ) </dev/null >/dev/null 2>&1 &
    return 0
}
trap '_si_on_push $?' EXIT

# ORDER 1592-idmu: freeze the diff-scoped guards' base before anything here can
# fetch. A fetch moves origin/linux-next for every worktree, and a guard that
# then diffs against it reads trunk's newer fixes as this push removing them.
# build.sh keeps a base it inherits, so the gate this hook may run agrees. An
# inherited base must be an ancestor of HEAD, as in build.sh: one frozen for
# another branch is refused by name, never silently replaced. One frozen for
# ANOTHER CHECKOUT (TILLANDSIAS_GATE_DIFF_BASE_ROOT, e.g. a gate whose fixture
# runs this hook in a scratch repo) does not apply here; this repo freezes its own.
if [ -n "${TILLANDSIAS_GATE_DIFF_BASE:-}" ] && [ -n "${TILLANDSIAS_GATE_DIFF_BASE_ROOT:-}" ] \
   && [ "$TILLANDSIAS_GATE_DIFF_BASE_ROOT" != "$REPO_ROOT" ]; then
    echo "note:gate-diff-base:other-checkout:$TILLANDSIAS_GATE_DIFF_BASE_ROOT (freezing $REPO_ROOT's own)" >&2
    unset TILLANDSIAS_GATE_DIFF_BASE TILLANDSIAS_GATE_DIFF_BASE_ROOT
fi
if [ -n "${TILLANDSIAS_GATE_DIFF_BASE:-}" ]; then
    if ! git merge-base --is-ancestor "$TILLANDSIAS_GATE_DIFF_BASE" HEAD 2>/dev/null; then
        echo "refused:gate-diff-base:inherited-not-ancestor:$TILLANDSIAS_GATE_DIFF_BASE" >&2
        echo "  why: TILLANDSIAS_GATE_DIFF_BASE came from the environment and is not an ancestor of HEAD (1592-idmu)" >&2
        echo "  remedy: unset TILLANDSIAS_GATE_DIFF_BASE and push again" >&2
        exit 1
    fi
else
    TILLANDSIAS_GATE_DIFF_BASE="$(git merge-base HEAD origin/linux-next 2>/dev/null)" || TILLANDSIAS_GATE_DIFF_BASE=""
    if [ -n "$TILLANDSIAS_GATE_DIFF_BASE" ]; then export TILLANDSIAS_GATE_DIFF_BASE TILLANDSIAS_GATE_DIFF_BASE_ROOT="$REPO_ROOT"; else unset TILLANDSIAS_GATE_DIFF_BASE; fi
fi

# Git supplies "<local ref> <local sha> <remote ref> <remote sha>" per pushed
# ref on stdin; the installed composed hook captures it once and replays it to
# every guard. Read it up front — the plan-only lane needs it to scope the
# outgoing diff. Guard against a terminal so a manual invocation cannot hang.
REFS=""
if [[ ! -t 0 ]]; then
    REFS="$(cat 2>/dev/null || true)"
fi



RED=$'\033[0;31m'; YLW=$'\033[0;33m'; GRN=$'\033[0;32m'; RST=$'\033[0m'
[[ -t 2 ]] || { RED=""; YLW=""; GRN=""; RST=""; }


# ── ORDER 877-mynm: AN EMPTY REF LIST MEANS GIT IS PUSHING NOTHING ──────────
#
# This guard used to fall through to the full gate whenever stdin carried no
# refs, printing "plan-only lane: not applicable — no ref list on stdin" and
# then, on a stale stamp, refusing with "the tree changed since ./build.sh
# --check last passed". Both lines are true and the conclusion was wrong,
# because nobody had decoded what an empty list MEANS.
#
# MEASURED, hermetically, against a scratch repo with a bare remote (the
# fixture is scripts/lua/test-pre-push-empty-ref-list.lua):
#
#   fast-forward push .................... 125 bytes, one ref
#   git push --dry-run origin HEAD ....... 108 bytes, one ref
#   already up to date ................... 0 bytes
#   non-fast-forward, remote-tracking ref
#     CURRENT (git already knows) ........ 0 bytes
#   non-fast-forward, remote-tracking ref
#     STALE (git does not know yet) ...... 125 bytes, then the REMOTE rejects
#
# The list is empty exactly when git has already decided to send nothing. Git
# still runs the hook — it always does — but there is no ref to gate. So the
# expensive path was being paid for a push that cannot happen, and the reader
# was sent to `./build.sh --check` when the actual remedy was `git pull
# --rebase`. Measured on pirria at ~90s per wasted gate, recurring by
# construction: the claim-before-work discipline races other hosts, and losing
# that race is precisely how the remote-tracking ref ends up current-and-ahead.
#
# THIS IS NOT A LICENCE TO ACCEPT AN UNSCOPED PUSH (877-mynm criterion 3).
# "No refs" and "refs I could not scope" are different facts. When a ref IS
# outgoing and its range cannot be determined, every refusal below stands
# exactly as written; the plan-only lane still falls back to the full gate, and
# the full gate still refuses a stale stamp. What changes is only the case where
# there is nothing to gate at all.
if [[ -z "${REFS//[[:space:]]/}" ]]; then
    echo "${GRN}✓ local gate: no refs on stdin — git is pushing nothing (already up to date, or a non-fast-forward it has already declined). Nothing to gate; if you expected a push, fetch and rebase.${RST}" >&2
    exit 0
fi
# ── ORDER 2239-rmun: A HOST THAT CANNOT REACH THE REMOTE STOPS, NAMED ────────
# Before any gating: a push that cannot land must not first spend minutes of
# gate (the user's direction 2026-11-22: stop work, do not retry with backoff).
# The probe only reads; it never runs gh auth login/refresh.
# TILLANDSIAS_SKIP_REMOTE_PROBE=1 is the fixture's (and an offline mirror's) way out.
if [ "${TILLANDSIAS_SKIP_REMOTE_PROBE:-0}" != 1 ] && [ -z "${CI:-}" ] && [ -z "${GITHUB_ACTIONS:-}" ] \
   && [ -f scripts/lua/probe-remote-reachable.lua ]; then
    _rr_bin="$(. scripts/plan-binary-probe.sh && resolve_plan_binary 2>/dev/null || true)"
    if [ -n "$_rr_bin" ]; then
        _rr_rc=0; ( . scripts/plan-binary-probe.sh && . scripts/remote-probe-judge.sh && remote_probe_judge "$_rr_bin" ) || _rr_rc=$?
        if [ "$_rr_rc" -ne 0 ] && [ "$_rr_rc" -ne 10 ]; then echo "could-not-run:remote-probe:judge-error:rc=$_rr_rc — the remote was not judged (2256-tt3v)" >&2; fi
        if [ "$_rr_rc" -eq 10 ]; then
            echo "${RED:-}✗ pre-push: refused:pre-push:remote-unreachable — this host cannot reach the remote (2239-rmun)${RST:-}" >&2
            echo "  why: a push that cannot land must not spend the gate first, and a loop must not retry it" >&2
            echo "  remedy: a human restores this host's access (the probe's remedy is above); SUSPEND work on this host until \`tillandsias-plan script run scripts/lua/probe-remote-reachable.lua\` answers ok" >&2
            exit 1
        fi
    fi
fi

# ORDER 1315-4a7j. THE AFFORDANCE, in one place so every refusal carries the
# COMPLETE preferred workflow rather than a fragment of it. A warning that names
# a better lane without saying how to use it leaves the reader exactly where the
# refusal did.
work_lane_affordance() {
    echo "  prefer work branches: git switch -c work/<order>; push there freely;" >&2
    echo "  open the PR with: gh pr create --base linux-next --head work/<order>" >&2
    echo "  the landing queue integrates it. See ./skills/join-the-fleet §3" >&2
}

# ORDER 1315-4a7j, operator direction 2026-09-20, PHASE 1: MIGRATION, NOT
# ENFORCEMENT. On a work/<order> push the deciders still RUN — their findings
# are the reason to run them — but nothing they find blocks. Each red one prints
# one `warn:pre-push:<decider>:` line with the affordance, and the hook exits 0.
#
# The deciders all funnel through refuse(), so this is one change rather than a
# per-decider edit; a decider added later inherits the behaviour without its
# author having to know this row exists.
WORK_REF_LANE="${WORK_REF_LANE:-0}"
# ORDER 1352-qbrd: every degraded refusal is COUNTED, so the trailer at the end
# of the hook can say what it saw instead of claiming a clean gate.
_PREPUSH_WARNED=0
_PREPUSH_WARNED_NAMES=""

# 2007-vy3p: a grep that FAILS (exit 2: a pattern this grep cannot compile, or
# a file it cannot read) must refuse, never pass. `if grep -q BAD file` reads
# exit 2 as "no bad line" and lets the push through: on macOS the
# attestation-grammar ERE '^(|...' was rejected by BSD grep and the lane
# admitted every line (2006-wahn). _grep_refuses is true on a match AND on an
# error, false only on a clean miss (exit 1), so a future bad pattern fails
# closed. Usage: if _grep_refuses <grep args...>; then refuse...; fi
_grep_refuses() {
    local _rc=0
    LC_ALL=C grep "$@" || _rc=$?
    if [[ "$_rc" -ge 2 ]]; then
        echo "plan-only lane: grep exited $_rc on its own check (unreadable input or a pattern this grep rejects); refusing rather than passing (2007-vy3p)" >&2
    fi
    [[ "$_rc" -ne 1 ]]
}

refuse() {
    if [[ "$WORK_REF_LANE" == "1" ]]; then
        local _d="${TILLANDSIAS_HOOK_DECIDER:-pre-push}"
        _PREPUSH_WARNED=$((_PREPUSH_WARNED + 1))
        case ",${_PREPUSH_WARNED_NAMES}," in *",${_d},"*) ;; *) _PREPUSH_WARNED_NAMES="${_PREPUSH_WARNED_NAMES:+$_PREPUSH_WARNED_NAMES,}${_d}" ;; esac
        echo "warn:pre-push:${_d}: $1" >&2
        shift
        for line in "$@"; do echo "  $line" >&2; done
        work_lane_affordance
        echo "" >&2
        return 0
    fi
    echo "" >&2
    echo "${RED}✗ pre-push refused: $1${RST}" >&2
    shift
    for line in "$@"; do echo "  $line" >&2; done
    echo "" >&2
    echo "  Push CI no longer exists. This hook is the trunk's only gate." >&2
    # ORDER 1177-k4jq — NAME THE SANCTIONED UNGATED LANE, because until now the
    # ONLY escape this refusal offered was the one the skill forbids.
    #
    # MEASURED on lenovinha 2026-09-14: two land attempts SIGKILLed for memory,
    # the coordinator directed a relay, and `git push origin
    # HEAD:refs/heads/work/1159-g96c` was refused for a stale stamp -- staled by
    # the back-merge that same coordinator had just instructed. So the host was
    # told to hand off, and the hand-off it was told to use demanded the very
    # gate it had just been killed running. The escape hatch was unreachable
    # from the state it exists for.
    #
    # THE LANE ALREADY EXISTED AND NOTHING POINTED AT IT. `salvage/` refs are
    # exempt from this hook BY DESIGN (872-c9nd, section 0 below), and
    # salvage-dirty-worktree.sh has covered the clean-but-stranded commit since
    # 1146-8j7i. What was missing was a sentence here. A tool whose name
    # describes its original case will not be found by someone in its extended
    # case.
    #
    # THIS IS NOT A BYPASS, and the distinction is the whole point: a salvage
    # ref moves nothing on trunk and is marked ungated by its own grammar, so
    # the relaying host gates it on arrival. The exemption moves WHERE the gate
    # runs, never WHETHER it runs. `--no-verify` would push an ungated tree to a
    # branch that IS trunk with nothing marking it ungated, which is what the
    # stamp exists to prevent -- so it stays last, and stays described as the
    # override it is.
    echo "  Cannot gate here at all (memory, credentials, a killed gate)? Hand the" >&2
    echo "  work off UNGATED instead of overriding:" >&2
    echo "    scripts/salvage-dirty-worktree.sh <slug>" >&2
    echo "  pushes the commit to salvage/<host>/<date>-<slug>, which this hook exempts" >&2
    echo "  by design (872-c9nd); the relaying host gates it there (1177-k4jq)." >&2
    echo "  The work/<order> lane is the GATED hand-off and demands the stamp." >&2
    echo "  To override anyway: git push --no-verify" >&2
    echo "" >&2
    exit 1
}

# ── 0. Salvage refs are exempt, by definition (872-c9nd) ──────────────────────
# A `salvage/<host>/<yyyymmdd>-<slug>` ref is a COPY of a dirty worktree pushed
# so the work cannot be lost — it is expected to be half-edited, unbuildable,
# and to carry a tree no gate has ever seen. Requiring a green build stamp of it
# makes the mechanism unusable, which is exactly what happened: the ref grammar
# has been accepted by the pre-receive gate (and deliberately exempted from its
# YAML check) since before 872-c9nd, and nothing ever pushed one. Four hours of
# finished work were then deleted with a fresh clone.
#
# Exempt ONLY when every ref in this push is a salvage ref, so a salvage cannot
# be used to smuggle a normal branch past the gate. Nothing here can reach
# main/linux-next: the grammar has its own namespace and the pre-receive gate
# enforces it independently.
#
# THIS BLOCK MUST BE THE HOOK'S FIRST DECISION, and originally it was not.
# Placed after release-preflight and the cheatsheet-sync guard, a salvage from
# a dirty tree whose dirt included a cheatsheet edit was REFUSED by the sync
# guard before this exemption was ever consulted — measured live on macuahuitl
# 2026-08-24 (`fail:salvage:push:` with the sync guard's refusal behind it).
# yoga's destroyed dirt contained cheatsheets/concurrent-git/
# crdt-ledger-fragments.md, so the net would have failed the exact incident it
# was built for. Any guard that inspects WORKTREE STATE will, on some dirty
# tree, refuse the push that exists to preserve that dirty tree — so no such
# guard may run before this line. Origin held ZERO salvage refs when the
# 2026-08-24 retrospective checked; that is what "unusable safety net" looks
# like from the outside: nothing fails, nothing is saved.
_all_salvage=1
_all_marker=1
_all_work=1            # ORDER 1315-4a7j
_any_ref=0
_salvage_delete=""
while read -r _l _ls _remote_ref _rs; do
    [[ -z "${_remote_ref:-}" ]] && continue
    _any_ref=1
    case "$_remote_ref" in
        refs/tillandsias/*)
            # COORDINATION MARKER REFS (order 1176-9vqn). refs/tillandsias/* is
            # the namespace this fleet already uses for out-of-band signals the
            # credential mirror publishes, and now for the release-freeze
            # marker. They are not branches: no gate reads them, no release
            # ships them, and the freeze marker points at a commit the remote
            # already has, so setting one uploads nothing.
            #
            # THIS EXEMPTION IS LOad-BEARING, not a convenience. Without it the
            # freeze tool's own push is gated by this hook, so declaring a
            # freeze would require a green gate on the declaring host — which is
            # exactly the host in the middle of a cut, and exactly the state
            # where the stamp is busy. A freeze that cannot be declared without
            # passing the gate it exists to protect is not a mechanism.
            _all_salvage=0; _all_work=0
            ;;
        refs/attest/daily-full/*|refs/attest/daily-red/*)
            # ORDER 2209-dfix. The daily full-gate verdict that
            # `land-queue.sh --daily-full` publishes: a name for a trunk commit
            # the remote already has, minted AFTER a full gate of that commit
            # ran, so it uploads nothing and the local tree's stamp measures the
            # wrong subject. Without this the hook refused the first live run's
            # publish as "the tree changed since ./build.sh --check last passed"
            # (macuahuitl 2026-11-22). Only <epoch> leaves, only creation: a
            # deletion or a non-numeric name falls through to the gate.
            _e="${_remote_ref##*/}"
            if [[ "$_ls" =~ ^0+$ || -z "$_e" || "$_e" == *[!0-9]* ]]; then
                _all_marker=0
            fi
            _all_salvage=0; _all_work=0
            ;;
        refs/attest/native-lint/*)
            # NATIVE-LINT ATTESTATION REFS (order 2112-nlrf). Written by
            # scripts/lua/attest-native-lint.lua --ref after its clippy run passes: a
            # PARENTLESS commit whose tree IS the linted crate subtree, named for
            # that subtree's sha. It is not a branch and moves no branch, so the
            # tree stamp measures the wrong subject. Exempt ONLY when the pushed
            # object proves that shape; anything else under this name is gated.
            _att_name="${_remote_ref##*/}"
            _att_tree="$(git rev-parse --verify --quiet "$_ls^{tree}" 2>/dev/null)" || _att_tree=""
            _att_parents="$(git rev-list --parents -n 1 "$_ls" 2>/dev/null)" || _att_parents=""
            if [[ -n "$_att_tree" && "$_att_tree" == "$_att_name" && "$_att_parents" == "$_ls" ]]; then
                _all_salvage=0; _all_work=0
            else
                _all_salvage=0; _all_marker=0; _all_work=0
            fi
            ;;
        refs/attest/smoke/*)
            # SMOKE ATTESTATION REFS (order 2443-r9sm). Written by
            # scripts/lua/attest-smoke.lua --push after a published-release smoke:
            # a commit whose tree is DIGESTS ONLY (2299-atdg), read back from
            # origin by smoke-record.lua for check-promote-gate.lua. It moves no
            # branch, so the tree stamp measures the wrong subject, and until this
            # arm the hook refused every one: origin held zero on 2026-11-28 and no
            # tag could pass the promote gate. Exempt ONLY the proven shape:
            #   name   refs/attest/smoke/<darwin|msys|linux>/<40 hex>
            #   tree   exactly SHA256SUMS, regime.txt, verdict.txt, all blobs
            #   update a creation, or a fast-forward of what origin holds
            # Anything else under this name (a fourth file, a subtree, a deletion,
            # a rewrite) takes the gate like any branch.
            _sm_ok=1
            [[ "$_remote_ref" =~ ^refs/attest/smoke/(darwin|msys|linux)/[0-9a-f]{40}$ ]] || _sm_ok=0
            [[ "$_ls" =~ ^0+$ ]] && _sm_ok=0
            if [[ "$_sm_ok" -eq 1 ]]; then
                _sm_tree="$(git ls-tree "$_ls" 2>/dev/null | awk '{ print $2 " " $4 }' | LC_ALL=C sort | tr '\n' ';')"
                [[ "$_sm_tree" == "blob SHA256SUMS;blob regime.txt;blob verdict.txt;" ]] || _sm_ok=0
            fi
            if [[ "$_sm_ok" -eq 1 && ! "$_rs" =~ ^0+$ ]]; then
                git merge-base --is-ancestor "$_rs" "$_ls" 2>/dev/null || _sm_ok=0
            fi
            if [[ "$_sm_ok" -eq 1 ]]; then
                _all_salvage=0; _all_work=0
            else
                _all_salvage=0; _all_marker=0; _all_work=0
            fi
            ;;
        refs/heads/salvage/*)
            _all_marker=0; _all_work=0   # a salvage ref is not the work lane (1315-4a7j regression caught by litmus:salvage-net-roundtrip, 2026-09-21)
            # DELETION PROTECTION (874-w2gc). The exemption used to wave
            # deletions through with the same enthusiasm as rescues: during
            # 874-s8vf's bring-up a salvage ref was deleted with one command
            # and nothing so much as asked. A salvage ref is by definition the
            # ONLY copy of work that existed nowhere else — fine to reap for a
            # test artifact, terrifying for a real rescue, and the hook cannot
            # tell them apart. So deletion requires the explicit override; the
            # decision and its reasoning are recorded on 874-w2gc's ledger row.
            if [[ "$_ls" =~ ^0+$ ]]; then
                _salvage_delete="$_remote_ref"
            fi
            ;;
        refs/heads/work/*)
            # ORDER 1315-4a7j. The work lane. Not a salvage (that is a COPY of a
            # dirty tree with its own deletion protection); a work ref is a real
            # branch of real commits, and it is where a host works.
            _all_salvage=0; _all_marker=0
            ;;
        *) _all_salvage=0; _all_marker=0; _all_work=0 ;;
    esac
done < <(printf '%s\n' "$REFS")

# ORDER 1315-4a7j. EVERY ref in this push must be a work ref, so a work ref
# cannot smuggle a platform branch past the gate in the same push — the same
# reasoning the salvage exemption uses, and for the same reason.
if [[ "$_any_ref" -eq 1 && "$_all_work" -eq 1 ]]; then
    WORK_REF_LANE=1
fi
if [[ "$_any_ref" -eq 1 && "$_all_marker" -eq 1 ]]; then
    echo "${GRN}✓ local gate: coordination marker ref (refs/tillandsias/*, refs/attest/daily-*/<epoch>; 1176-9vqn, 2209-dfix) or self-verifying attestation (refs/attest/native-lint/, 2112-nlrf; refs/attest/smoke/, 2443-r9sm) — exempt by design; it is not a branch and moves none${RST}" >&2
    exit 0
fi
if [[ "$_any_ref" -eq 1 && "$_all_salvage" -eq 1 ]]; then
    if [[ -n "$_salvage_delete" && "${TILLANDSIAS_SALVAGE_DELETE_OK:-0}" != "1" ]]; then
        refuse "deleting salvage ref $_salvage_delete — a salvage ref may be the ONLY copy of rescued work (874-w2gc)" \
               "Confirm the rescued content is merged or consciously abandoned (check the" \
               "ledger line scripts/lua/sweep-salvage-refs.lua filed for it), then re-run with:" \
               "  TILLANDSIAS_SALVAGE_DELETE_OK=1 git push ..." \
               "Mixed pushes: delete salvage refs in their own push, separate from rescues."
    fi
    echo "${GRN}✓ local gate: salvage ref — exempt by design (872-c9nd); a dirty-tree copy is not expected to build${RST}" >&2
    exit 0
fi

# ORDER 1427-r2d2 — A DELETION TRANSFERS NO TREE. A push whose every ref is a
# deletion (local sha all zeros) uploads nothing, so the local tree's gate
# stamp measures the wrong subject: `git push origin --delete
# release/version-bump-56.9.27.1` was refused mid-cut because the working tree
# held an ungated relay merge that the push never carried. Such a push skips
# the tree checks below ONLY when no ref it deletes is protected. main,
# linux-next, windows-next and osx-next, tags, and salvage/* (874-w2gc, refused
# above when the push is all-salvage) fall through to the gate exactly as
# before, and a mixed push (any update) is never exempt.
_all_delete=1
_protected_delete=""
while read -r _l _ls _remote_ref _rs; do
    [[ -z "${_remote_ref:-}" ]] && continue
    if [[ ! "$_ls" =~ ^0+$ ]]; then
        _all_delete=0
        break
    fi
    case "$_remote_ref" in
        (refs/heads/main | refs/heads/linux-next | refs/heads/windows-next | refs/heads/osx-next \
            | refs/heads/salvage/* | refs/tags/*)
            _protected_delete="${_protected_delete:+$_protected_delete }$_remote_ref" ;;
    esac
done < <(printf '%s\n' "$REFS")
if [[ "$_any_ref" -eq 1 && "$_all_delete" -eq 1 && -z "$_protected_delete" ]]; then
    echo "${GRN}✓ local gate: deletion-only push of unprotected ref(s) — nothing is uploaded, so the tree stamp does not apply (1427-r2d2)${RST}" >&2
    exit 0
fi

# ── 1. Release preflight ───────────────────────────────────────────────────────
if [[ -f scripts/release-preflight.sh ]]; then
    verdict="$(bash scripts/release-preflight.sh 2>/dev/null | tail -1)"
    rc=$?
    if [[ $rc -ne 0 || "$verdict" != "ok:release-preflight" ]]; then
        # head -12, not -6 (order 800-vk2p): the preflight's own header plus a
        # branch-aware remedy runs longer than six lines, and this hook is where
        # a stuck pusher actually reads the refusal. A cap that truncates the
        # remedy hides the one line that unblocks them.
        detail="$(bash scripts/release-preflight.sh 2>&1 >/dev/null | head -12)"
        refuse "release preflight says ${verdict:-<no verdict>}" \
               "$detail" \
               "" \
               "Reproduce: scripts/release-preflight.sh --verbose"
    fi
fi

# ── 1b. Derived cheatsheet tree equals the authored tree ──────────────────────
# The tracked images/default/cheatsheets/ is embedded into the binary and is the
# ONLY cheatsheet source the end-user image build has, so a tracked copy that
# has fallen behind ships an INDEX advertising files the image does not contain
# — an expert citing what it cannot open. It is checked HERE, at push, because
# the divergence is most often introduced by an integration rather than an edit:
# a merge/rebase that brings a sibling's cheatsheet change desyncs the two trees
# with nobody having touched the derived copy (observed 2026-08-16, minutes
# after the check itself landed). ./build.sh --check does not run the
# cheatsheet-host-image-sync litmus, so without this the gate that guards every
# push could not see it.
# @trace spec:cheatsheet-tooling — methodology/cheatsheets.yaml storage_and_authority
if [[ -f scripts/stage-image-cheatsheets.sh ]]; then
    if ! cheat_out="$(bash scripts/stage-image-cheatsheets.sh --verify 2>&1)"; then
        refuse "derived cheatsheet tree is out of sync with cheatsheets/" \
               "$cheat_out" \
               "" \
               "Fix: scripts/stage-image-cheatsheets.sh --stage && git add -f images/default/cheatsheets"
    fi
fi

# ── 1c. A tag on a commit ALREADY ON MAIN uploads no new tree (1768-2k56) ────
# MEASURED (coordinator's gate review, 2026-10-17): promoting v56.10.16.2 cost
# a full ~21-min ./build.sh --check only to push refs/tags/stable. The stamp
# section below treats a tag like a branch: enforce_stamp_scope diffs old
# stable..new stable (three releases of change), so ANY scoped stamp refuses
# every promotion, and the tree the stamp hashes is this worktree, not the
# tag's. A commit already on main passed the gate that landed it there.
#
# Exempt ONLY when every ref is a tag UPDATE (a tag deletion keeps the gate:
# 1427-r2d2 protects tags) and every <sha>^{commit} is an ancestor of main as
# FRESHLY fetched from this push's remote. A failed fetch, a mixed push, or one
# tag off main falls through to the full gate. release-preflight (section 1,
# above) and pre-push-version-guard.sh (run before this hook) are NOT skipped:
# 898-zhf3's tag-before-back-merge check lives there.
#
# ORDER 1798-khw6: refs/heads/deploy/* rides the same exemption. Cloudflare
# builds the observatorium from refs/heads/deploy/observatorium, and only
# scripts/promote-stable.sh moves it, right after the stable tag. Its tip is
# either the release commit itself (on main), or a RESTORE commit
# (scripts/advance-deploy-ref.sh) whose tree is byte-identical to its first
# parent and whose first parent is on main. Both upload no tree the gate has
# not passed. Any other deploy-ref commit keeps the full gate.
_tag_remote="origin"
if [[ -n "${1:-}" ]] && git remote 2>/dev/null | grep -qxF -- "$1"; then
    _tag_remote="$1"
fi
_all_tag_on_main=0
_tag_off_main=""
if [[ "$_any_ref" -eq 1 ]]; then
    _all_tag_on_main=1
    while read -r _l _ls _remote_ref _rs; do
        [[ -z "${_remote_ref:-}" ]] && continue
        case "$_remote_ref" in
            refs/tags/*|refs/heads/deploy/?*) ;;
            *) _all_tag_on_main=0; break ;;
        esac
        if [[ "$_ls" =~ ^0+$ ]]; then _all_tag_on_main=0; break; fi
    done < <(printf '%s\n' "$REFS")
fi
if [[ "$_all_tag_on_main" -eq 1 ]]; then
    _tag_fetch_rc=0
    git fetch -q "$_tag_remote" "+refs/heads/main:refs/remotes/$_tag_remote/main" 2>/dev/null || _tag_fetch_rc=$?
    _tag_main="$(git rev-parse -q --verify "refs/remotes/$_tag_remote/main^{commit}" 2>/dev/null)" || _tag_main=""
    if [[ "$_tag_fetch_rc" -ne 0 || -z "$_tag_main" ]]; then
        echo "note:pre-push:tag-on-main:fetch-failed:rc=$_tag_fetch_rc — could not read $_tag_remote/main fresh, so the tag keeps the full gate" >&2
        _all_tag_on_main=0
    else
        while read -r _l _ls _remote_ref _rs; do
            [[ -z "${_remote_ref:-}" ]] && continue
            _tag_commit="$(git rev-parse -q --verify "$_ls^{commit}" 2>/dev/null)" || _tag_commit=""
            # A deploy ref's restore commit is judged by its first parent, and
            # only when the trees are identical (1798-khw6).
            if [[ "$_remote_ref" == refs/heads/deploy/* && -n "$_tag_commit" ]] \
                && ! git merge-base --is-ancestor "$_tag_commit" "$_tag_main" 2>/dev/null; then
                _tag_p1="$(git rev-parse -q --verify "$_tag_commit^1^{commit}" 2>/dev/null)" || _tag_p1=""
                if [[ -n "$_tag_p1" && "$(git rev-parse "$_tag_commit^{tree}")" == "$(git rev-parse "$_tag_p1^{tree}")" ]]; then
                    _tag_commit="$_tag_p1"
                fi
            fi
            _tag_anc_rc=1
            [[ -n "$_tag_commit" ]] && { git merge-base --is-ancestor "$_tag_commit" "$_tag_main" 2>/dev/null; _tag_anc_rc=$?; }
            if [[ "$_tag_anc_rc" -ne 0 ]]; then
                _all_tag_on_main=0
                _tag_off_main="$_remote_ref"
                break
            fi
        done < <(printf '%s\n' "$REFS")
    fi
fi
if [[ "$_all_tag_on_main" -eq 1 ]]; then
    echo "${GRN}✓ local gate: tag-on-main — every tag (or deploy ref, 1798-khw6) in this push names a commit already on $_tag_remote/main (fetched now), which passed the gate that landed it; the stamp does not apply (1768-2k56). release-preflight and the version guard still ran.${RST}" >&2
    exit 0
fi
if [[ -n "$_tag_off_main" ]]; then
    echo "note:pre-push:tag-on-main:not-on-main:$_tag_off_main — its commit is not on $_tag_remote/main, so it keeps the full gate" >&2
fi

# ── Plan-only fast lane (order 668-2xeh) ───────────────────────────────────────
# Attempted only when the stamp is missing/stale. Emits one line per validated
# file — "plan-only lane: validated <path>" — so the push record names exactly
# what was accepted without a build. Returns 0 to accept the push (marker lines
# already printed), 1 to fall back to the full gate (reason already printed).
LANE_NOTES=()

# ORDER 1056-5344. The paths THIS PUSH ITSELF changes, excluding what a
# mandated merge of trunk dragged in.
#
# THE COMPOSITION THAT BROKE THE LANE. methodology pull_merge_cadence.pre_push_gate
# requires merging origin/linux-next into a platform branch before EVERY push.
# That merge brings other hosts' non-plan files into the diff against the
# PLATFORM remote — they are new relative to windows-next even though they are
# old on trunk — and the lane judged that whole diff. So the two rules compose
# into "plan-only only if trunk has not moved", and the busier trunk is the less
# reachable the lane. esmeraldinha hit it 2026-09-05 with a one-fragment cycle
# on a night the fleet landed several times an hour.
#
# WHY --first-parent AND NOT --no-merges ALONE. "The paths this push's own
# non-merge commits touch" reads naturally as `git log --no-merges A..B`, and
# that is WRONG: a commit arriving through the merge is ITSELF a non-merge
# commit newly reachable on this ref, so it is included and the scoped set is
# identical to the unscoped one. Measured while designing this — that
# formulation returned the foreign README right alongside the ledger fragment,
# so the "fix" would have changed nothing while looking correct on any
# same-branch test.
#
# WHY THE ANCESTRY GATE IS NOT OPTIONAL. --first-parent alone is a BYPASS: a
# host can park code on a side branch, merge it with --no-ff and push, and the
# code arrives through the SECOND parent where a first-parent walk cannot see
# it. Measured: a sneaky.rs was invisible to the scoped view while the ledger
# fragments showed. That is not the un-gated union this order knowingly accepts
# (trunk's own content, gated when the coordinator merges into linux-next); it
# is arbitrary unreviewed code taking a lane meant for ledger appends. So the
# scoped view is used ONLY when every merge in the range brings trunk content:
# each merge's second parent must be an ancestor of origin/linux-next. Anything
# else falls back to the FULL net diff, which disqualifies as it always did.
#
# THE DECISION AND THE EMISSION ARE SEPARATE FUNCTIONS ON PURPOSE. The emitter
# is consumed through process substitution, which is a SUBSHELL: a
# LANE_UNION_UNGATED=1 set inside it is discarded, so the marker would silently
# never be written and the stamp would claim a gated union. The decision
# therefore runs in the caller's shell and the caller sets the flag.
_lane_can_scope() { # remote_sha local_sha -> 0 when the merge-scoped view applies
    local remote_sha="$1" local_sha="$2" m p2 merges=0

    while IFS= read -r m; do
        [[ -n "$m" ]] || continue
        merges=$((merges + 1))
        p2="$(git rev-parse --verify --quiet "${m}^2" 2>/dev/null)" || return 1
        [[ -n "$p2" ]] || return 1
        # A merge of anything but trunk content cannot be scoped away.
        git merge-base --is-ancestor "$p2" refs/remotes/origin/linux-next 2>/dev/null || return 1
    done < <(git log --merges --format=%H "${remote_sha}..${local_sha}" 2>/dev/null)

    # No merge, nothing to scope away: the net diff already IS this push's own
    # changes. Returning 1 keeps behaviour bit-identical to before this order
    # for every push that does not merge.
    [[ "$merges" -gt 0 ]]
}

_lane_scoped_diff() { # remote_sha local_sha -> "<status>\t<path>" lines
    local remote_sha="$1" local_sha="$2" c
    while IFS= read -r c; do
        [[ -n "$c" ]] || continue
        git diff --name-status --no-renames "${c}^" "$c" -- 2>/dev/null
    done < <(git log --first-parent --no-merges --format=%H "${remote_sha}..${local_sha}" 2>/dev/null) \
        | LC_ALL=C sort -u
}

# ── ORDER 1152-y3bv: THE VALIDATOR SURFACE, NOT THE WHOLE CRATE ─────────────
#
# 1129-4su6's staleness check (plan_binary_is_stale, scripts/plan-binary-probe.sh)
# compares the resolved plan binary's mtime against the WHOLE
# crates/tillandsias-plan tree AND Cargo.lock — the whole workspace lock file,
# fifteen sibling crates' dependency bumps included. esme measured 2026-09-14:
# ANY Cargo.lock change anywhere in the workspace re-arms it, three ~2m22s
# `cargo build --release -p tillandsias-plan` rebuilds in one cycle on a floor
# host, none of which touched a byte this lane's own validation reads.
#
# What this lane actually RUNS is validate-yaml, yaml-type and `check
# --strict-fragments` (plus the fragment checkers they shell out to). Their
# implementation is found LIVE, not hardcoded, so a future split of main.rs
# keeps naming the right file(s):
#   grep -ln 'validate-yaml\|strict-fragments\|declared-closures-check\|closure-evidence-check' crates/tillandsias-plan/src/*.rs
# Today that returns exactly crates/tillandsias-plan/src/main.rs.
# crates/tillandsias-plan/Cargo.toml is included beside it because a
# dependency version bump can change parsing/validation behaviour without
# moving a single .rs byte.
#
# CARGO.LOCK IS SCOPED, NOT INCLUDED WHOLE: only the [[package]] stanzas for
# this crate's DIRECT dependencies (read from crates/tillandsias-plan/Cargo.toml
# by a human on 2026-09-14, not derived at check time — deriving the name list
# from Cargo.toml would itself be a parse this bash gate would have to trust).
# Scoping the FULL transitive closure was considered and rejected as
# intractable here: it needs Cargo.lock's own dependency graph, which is the
# parser this lane does not have and the reason 1129-4su6 hashed the whole
# file in the first place. If Cargo.toml's [dependencies] table ever grows a
# new entry, this list goes stale in the SAFE direction (a dependency quietly
# not watched, same as today's total absence of lock-scoping) — never the
# unsafe one (an unrelated crate's bump cannot look like ours moved).
#
# WHY THIS IS A DUPLICATE, NOT A SHARED FUNCTION. 1152-y3bv's owned-files list
# is this file, scripts/check-plan-binary-current.sh and this packet's
# fixture — no shared library file is in scope, and plan-binary-probe.sh
# belongs to a different packet's concurrent edit. So the same computation is
# defined here (the READER, consulted at push time) and in
# scripts/check-plan-binary-current.sh (the WRITER, which mints the stamp
# once it has independently confirmed — via the OLD, broader mtime check —
# that the binary is current). scripts/lua/test-plan-only-lane-structural.lua pins
# that the two copies agree on the same input, so a drift between them fails
# loudly instead of silently mis-scoring one side.
_validator_surface_files() {
    grep -ln 'validate-yaml\|strict-fragments\|declared-closures-check\|closure-evidence-check' \
        crates/tillandsias-plan/src/*.rs 2>/dev/null
    if [[ -f crates/tillandsias-plan/Cargo.toml ]]; then
        echo crates/tillandsias-plan/Cargo.toml
    fi
}

# Direct-dependency stanzas of Cargo.lock, one crate's [[package]] block at a
# time — never the whole file. See the header comment above for why the list
# is a literal rather than derived.
_validator_surface_lock_stanzas() {
    [[ -f Cargo.lock ]] || return 0
    local _dep
    for _dep in serde serde_yaml serde_json tillandsias-podman mlua tokio chrono; do
        awk -v want="$_dep" '
            /^\[\[package\]\]/ {
                if (keep) printf "%s", blk
                blk = $0 "\n"; keep = 0
                next
            }
            { blk = blk $0 "\n" }
            $0 == "name = \"" want "\"" { keep = 1 }
            END { if (keep) printf "%s", blk }
        ' Cargo.lock 2>/dev/null
    done
}

# sha256sum (coreutils) or shasum -a 256 (stock macOS) — same portable
# dispatch as scripts/gate-stamp.sh:147-160, duplicated for the reason in the
# header comment above rather than sourced.
_validator_surface_hash() {
    local -a _sha_cmd=() _files=()
    local _f
    if command -v sha256sum >/dev/null 2>&1; then
        _sha_cmd=(sha256sum)
    elif command -v shasum >/dev/null 2>&1; then
        _sha_cmd=(shasum -a 256)
    else
        return 1
    fi
    while IFS= read -r _f; do
        [[ -n "$_f" ]] && _files+=("$_f")
    done < <(_validator_surface_files)
    [[ ${#_files[@]} -gt 0 ]] || return 1
    {
        for _f in ${_files[@]+"${_files[@]}"}; do
            printf '%s\n' "$_f"
            cat "$_f" 2>/dev/null
            printf '\000'
        done
        _validator_surface_lock_stanzas
    } | "${_sha_cmd[@]}" 2>/dev/null | cut -d' ' -f1
}

_validator_surface_stamp_path() { # $1 = binary path -> stamp file beside it
    printf '%s.validator-surface-sha256\n' "$1"
}

# 0 = fresh (recorded stamp matches current sources)
# 1 = stale (recorded stamp differs — the validator's own sources moved)
# 2 = unknown (no stamp minted yet, or the hash could not be computed here)
_validator_surface_verdict() { # $1 = binary path
    local _bin="$1" _stamp _cur _stored
    _stamp="$(_validator_surface_stamp_path "$_bin")"
    [[ -f "$_stamp" ]] || return 2
    _cur="$(_validator_surface_hash)" || return 2
    [[ -n "$_cur" ]] || return 2
    _stored="$(cat "$_stamp" 2>/dev/null)"
    [[ -n "$_stored" ]] || return 2
    [[ "$_stored" == "$_cur" ]] && return 0
    return 1
}

# Wraps the verdict above with the pre-1152-y3bv mtime fallback, in the SAME
# boolean sense plan_binary_is_stale uses (0 = stale, so this composes as
# `... && _lane_staleness_check "$plan_bin"; then` exactly where the old
# predicate sat). Sets _LANE_STALE_VIA so the refusal can say which path
# judged it, which is the whole point: a change elsewhere in the crate or
# workspace lock must reach the mtime fallback only when no surface stamp
# exists yet — never override an actual surface-hash verdict.
# ORDER 2705-s9pv: the REMEDY a host holding a STALE plan binary can run, when
# no fresher build exists. A bare cargo build fails on a Silverblue host with
# no linker (yoga), whose build path is the builder toolbox;
# scripts/lua/plan-rebuild-remedy.lua picks wsl, toolbox or cargo and names the
# binary to push with. The stale binary still runs a script; if it cannot, the
# two fixed lines below stand. Pinned by scripts/lua/test-plan-rebuild-remedy.lua,
# which runs THIS function body against a stale copy of the binary.
_lane_stale_remedy() { # $1 = the stale plan binary, $2 = the target dir it should come from
    local _rr
    _rr="$("$1" script run scripts/lua/plan-rebuild-remedy.lua -- --target "$2" 2>/dev/null | grep -E '^(REMEDY: |  then: )')"
    if [[ -n "$_rr" ]]; then
        printf '  %s\n' "${_rr//$'\n'/$'\n'  }" >&2
    elif [[ -f scripts/with-wsl2-builder.sh ]] && grep -qi microsoft /proc/version 2>/dev/null; then
        echo "  REMEDY: bash scripts/with-wsl2-builder.sh cargo build --release -p tillandsias-plan && bash scripts/check-plan-binary-current.sh" >&2
    else
        echo "  REMEDY: cargo build --release -p tillandsias-plan && bash scripts/check-plan-binary-current.sh" >&2
    fi
}

_lane_staleness_check() { # $1 = binary path
    local _bin="$1" _rc

    # ORDER 1287-h6qn — ASK THE BINARY, which knows what it was built from.
    #
    # build.rs embeds the validator surface's CONTENT hash, so `--check`
    # compares "what I was built from" against "what this checkout holds" and
    # needs no stamp file, no mtime and no operator who knew to run a checker
    # first. That retires the whole failure class the stamp had — absent,
    # lagging, or orphaned under a redirected CARGO_TARGET_DIR — and it fixes
    # the case that defeated every earlier mechanism: `git rebase` rewrites a
    # surface file with a fresh mtime and identical bytes, and a content hash
    # does not move (1172-dyvd: currency is a content probe, never an mtime).
    #
    # exit 0 = same, 3 = different, 4 = cannot ask. ONLY 0 and 3 are verdicts.
    # A 4, or a binary too old to have the subcommand, falls through to the
    # stamp-and-mtime ladder below, so a mid-upgrade fleet keeps the old
    # behaviour rather than being vouched for by a question nobody answered.
    # A ZERO EXIT IS NOT A VERDICT — REQUIRE THE ANSWER LINE. The first draft of
    # this block took `exit 0` as "current", and 851-cduu's fixture caught it in
    # the gate: its lane stub answers `exit 0` to EVERY argument, so a binary
    # that has never heard of this subcommand was vouched for and the lane
    # accepted a validator it had refused a moment before. That is cannot-ask
    # read as fresh, in the one direction that matters — it opens the lane rather
    # than closing it — and every old binary, wrapper or stub in the fleet has
    # exactly that shape. Only the literal `ok:validator-surface:<hash>` line is
    # a pass; anything else falls through to the ladder below.
    _rc="$("$_bin" validator-surface-hash --check 2>&1)"
    case "$_rc" in
        ok:validator-surface:*)
            _LANE_STALE_VIA="embedded validator-surface hash — this binary was built from these bytes (1287-h6qn)"
            return 1
            ;;
        stale:validator-surface*)
            _LANE_STALE_VIA="embedded validator-surface hash — ${_rc#stale:validator-surface } (1287-h6qn); a rebase that rewrote a file without changing it would NOT have triggered this"
            return 0
            ;;
    esac

    _validator_surface_verdict "$_bin"; _rc=$?
    case $_rc in
        0)
            _LANE_STALE_VIA="validator-surface hash — unchanged since this binary was built (1152-y3bv)"
            return 1
            ;;
        1)
            _LANE_STALE_VIA="validator-surface hash — validate-yaml/check --strict-fragments/the fragment checkers' own sources changed since this binary was built (1152-y3bv); a change elsewhere in the crate or in the workspace Cargo.lock would NOT have triggered this"
            return 0
            ;;
        *)
            if plan_binary_is_stale "$_bin"; then
                _LANE_STALE_VIA="mtime fallback — no validator-surface stamp recorded for this binary yet; run scripts/check-plan-binary-current.sh (or the full gate) once to mint one, and an unrelated crate/lock change stops re-arming this check (1152-y3bv)"
                return 0
            fi
            _LANE_STALE_VIA="mtime fallback (fresh) — no validator-surface stamp recorded for this binary yet (1152-y3bv)"
            return 1
            ;;
    esac
}

# ORDER 1261-bn7v / 2710-dr38. The plan lane's origin-fold drop guard, as a
# function so test-append-vs-origin-fold.lua can drive it alone. Same guard as
# the base64 check: an EMPTY plan_bin, or one that predates `script run`, is a
# named could-not-run with the full gate required, never `"" script run` (rc
# 127, "command not found") read as a drop (macuahuitl review of #2147).
# Usage: _append_fold_guard <plan_bin> <fragment>...   rc 0 = admitted
_append_fold_guard() {
    local _pb="$1" out _rc=0
    shift
    if [[ -z "$_pb" ]]; then
        echo "plan-only lane: validation COULD-NOT-RUN — check-append-vs-origin-fold: no tillandsias-plan with \`script run\` resolves (full gate required)" >&2
        return 1
    fi
    if ! grep -qx script <<<"$("$_pb" capabilities 2>/dev/null)"; then
        echo "plan-only lane: validation COULD-NOT-RUN — check-append-vs-origin-fold: $_pb predates \`script run\`, so the check was not asked (full gate required)" >&2
        echo "  remedy: cargo build --release -p tillandsias-plan (or scripts/cycle-preflight.sh), then push again" >&2
        return 1
    fi
    out="$("$_pb" script run scripts/lua/check-append-vs-origin-fold.lua -- --plan "$_pb" "$@" 2>&1)" || _rc=$?
    if [[ "$_rc" -eq 3 ]]; then
        echo "plan-only lane: validation COULD NOT RUN — the fold comparison outlived its deadline (1310-7apk); this is not a verdict on the push:" >&2
        echo "$out" | head -6 | sed 's/^/  /' >&2
        return 1
    elif [[ "$_rc" -ne 0 ]]; then
        echo "plan-only lane: validation FAILED — this push drops a line origin's fold carries (1261-bn7v):" >&2
        echo "$out" | head -12 | sed 's/^/  /' >&2
        return 1
    fi
    return 0
}

# ORDER 2715-4i3k: the plan-only lane's PATH SET is data, scripts/plan-lane-paths.txt
# (<dir> <suffix> <nest> per arm), the one land-queue.sh reads too (2712-eqbm). A
# path the file does not admit never reaches a plan arm below; the arms keep only
# their per-path STATUS rules. With NO file the lane admits nothing (2716-dqxz):
# a hook running without its set says so once and takes the full gate.
# Same predicate as land-queue.sh's; litmus:plan-lane-paths-shared drives both.
_plan_lane_path_admitted() {
    local p="$1" dir suf nest rest f="${PLAN_LANE_PATHS_FILE:-$REPO_ROOT/scripts/plan-lane-paths.txt}"
    if [ ! -f "$f" ]; then
        # 2716-dqxz: fail closed, named once per push
        [ -n "${_PLAN_LANE_ABSENT_NOTED:-}" ] || { echo "plan-only lane: not applicable — paths-file-absent: $f is missing, so no path is plan-only (full gate required)" >&2; _PLAN_LANE_ABSENT_NOTED=1; }
        return 1
    fi
    while read -r dir suf nest; do
        case "$dir" in ''|'#'*) continue ;; esac
        case "$p" in "$dir"*) ;; *) continue ;; esac
        rest="${p#"$dir"}"
        case "$rest" in *"$suf") ;; *) continue ;; esac
        [ "${rest##*/}" != "$suf" ] || continue
        case "$nest" in
            0) case "$rest" in */*) continue ;; esac ;;
            1) case "$rest" in */*/*) continue ;; esac ;;
            *) continue ;;
        esac
        return 0
    done < "$f"
    return 1
}

# ORDER 2790-nnae (stage 2 of the check-scorable-obligation-added port): the
# checker is Lua, run by the plan binary this host resolves. Sets _sc_out to
# the checker's combined output and returns its exit code. A host with no
# binary that knows `script run` cannot ask, and the check is a HARD refusal
# (977-448j), so it fails CLOSED when this push adds a plan fragment and is a
# no-op (skip:no-new-packets, the checker's own answer) when it adds none.
_scorable_obligation_run() {
    local _sc_pb=""
    _sc_pb="$( . scripts/plan-binary-probe.sh 2>/dev/null && resolve_plan_binary 2>/dev/null )" || _sc_pb=""
    if [[ -n "$_sc_pb" ]] && grep -qx script <<<"$("$_sc_pb" capabilities 2>/dev/null)"; then
        _sc_out="$("$_sc_pb" script run scripts/lua/check-scorable-obligation-added.lua 2>&1)" && return 0
        # 2791-hz3c: refused: means it judged nothing (no base, no git), so no packet is at fault.
        [[ "$_sc_out" == *"refused:scorable-obligation:"* ]] && return 3
        return 1
    fi
    if [[ -n "$(git diff --name-only --diff-filter=A "${TILLANDSIAS_GATE_DIFF_BASE:-origin/linux-next}...HEAD" -- plan/index.d/ 2>/dev/null)" ]]; then
        _sc_out="could-not-run:scorable-obligation:no-plan-binary-with-script-run — this push adds plan fragments and the checker is Lua; rebuild: cargo build --release -p tillandsias-plan"
        return 3
    fi
    _sc_out="skip:no-new-packets"
    return 0
}

attempt_plan_only_lane() {
    local -a files=() srcs=() bases=() issue_bases=()
    local att_seen=0
    LANE_NOTES=()
    LANE_UNION_UNGATED=0

    if [[ -z "$REFS" ]]; then
        echo "plan-only lane: not applicable — no ref list on stdin to scope the outgoing diff (full gate required)" >&2
        return 1
    fi

    # ── Qualification: EVERY outgoing path must be a NEW fragment file ────────
    local local_ref local_sha remote_ref remote_sha
    while read -r local_ref local_sha remote_ref remote_sha; do
        [[ -n "$local_ref" ]] || continue
        if [[ "$local_sha" =~ ^0+$ ]]; then
            echo "plan-only lane: not applicable — $remote_ref is being deleted (full gate required)" >&2
            return 1
        fi
        if [[ "$remote_sha" =~ ^0+$ ]]; then
            echo "plan-only lane: not applicable — $remote_ref is new on the remote; no base to diff against (full gate required)" >&2
            return 1
        fi
        if ! git cat-file -e "$remote_sha" 2>/dev/null; then
            echo "plan-only lane: not applicable — remote base $remote_sha is not present locally (full gate required)" >&2
            return 1
        fi

        # ORDER 1056-5344: decide HERE, in this shell, whether the merge-scoped
        # view applies — the emitter below runs in a subshell and cannot record it.
        local _scoped=0
        if _lane_can_scope "$remote_sha" "$local_sha"; then
            _scoped=1
            LANE_UNION_UNGATED=1
        fi
        _lane_can_scope_decided() { [[ "$_scoped" -eq 1 ]]; }

        # Net outgoing diff for this ref: what the remote will see change.
        # --no-renames keeps the status alphabet to A/M/D/T: a rename of a
        # fragment decomposes into D+A and the D disqualifies, as it must.
        local status path issue_base=""
        while IFS=$'\t' read -r status path; do
            [[ -n "$status" ]] || continue
            # 2715-4i3k: outside the shared path set, no plan arm is consulted.
            local _lane_arm_path="$path"
            _plan_lane_path_admitted "$path" || _lane_arm_path="outside-plan-lane:$path"
            case "$_lane_arm_path" in
                plan/mo-full-attestations.d/?*.md)
                    # Order 767-iukh: the Finalization bookkeeping commit
                    # (mo-full-attest.lua record) APPENDS to an existing
                    # per-host attestation ledger, so it arrives as status
                    # 'M' — the one modification with a build-free
                    # verifiable closure: append-only extension of the
                    # remote blob, marker grammar over the added lines, and
                    # check-mo-full-attestations.lua (all below). Before this
                    # branch, every full-mode cycle paid a full-gate re-run
                    # (~2.5 min measured) to push a 3-line bookkeeping
                    # commit whose content the dedicated checker already
                    # verifies.
                    if [[ "${path#plan/mo-full-attestations.d/}" == */* ]]; then
                        echo "plan-only lane: not applicable — '$path' is nested below plan/mo-full-attestations.d/ (full gate required)" >&2
                        return 1
                    fi
                    if [[ "$path" == "plan/mo-full-attestations.d/README.md" ]]; then
                        echo "plan-only lane: not applicable — '$path' is prose, not a per-host attestation ledger (full gate required)" >&2
                        return 1
                    fi
                    if [[ "$status" != "A" && "$status" != "M" ]]; then
                        echo "plan-only lane: not applicable — '$path' has status '$status' in the outgoing diff; only new or appended attestation ledgers qualify (full gate required)" >&2
                        return 1
                    fi
                    if [[ "$status" == "M" ]]; then
                        bases+=("$remote_sha")
                    else
                        bases+=("")
                    fi
                    att_seen=1
                    ;;
                plan/index.d/?*.yaml)
                    if [[ "$status" != "A" ]]; then
                        echo "plan-only lane: not applicable — '$path' has status '$status' in the outgoing diff; fragments are immutable, only NEW fragment files qualify (full gate required)" >&2
                        return 1
                    fi
                    if [[ "${path#plan/index.d/}" == */* ]]; then
                        echo "plan-only lane: not applicable — '$path' is nested below plan/index.d/ (full gate required)" >&2
                        return 1
                    fi
                    bases+=("")
                    ;;
                plan/loop_status.d/?*.md)
                    if [[ "$status" != "A" ]]; then
                        echo "plan-only lane: not applicable — '$path' has status '$status' in the outgoing diff; fragments are immutable, only NEW fragment files qualify (full gate required)" >&2
                        return 1
                    fi
                    if [[ "${path#plan/loop_status.d/}" == */* ]]; then
                        echo "plan-only lane: not applicable — '$path' is nested below plan/loop_status.d/ (full gate required)" >&2
                        return 1
                    fi
                    bases+=("")
                    ;;
                plan/deslop-sweeps.d/?*.md)
                    # ORDER 1141-f5nk (filed by pirria). THE SAME DEFECT AS THE
                    # plan/issues ARM BELOW, one directory over, and with the
                    # same perverse incentive. 829-dkuc makes recording a
                    # de-slop sweep a REQUIRED step — `check-deslop-due.lua
                    # record` refuses without its counts, and the sweep's kill
                    # rule counts only sweeps that examined new rows — but this
                    # lane never listed plan/deslop-sweeps.d/, so the mandatory
                    # record took the whole push onto the full gate. pirria lost
                    # three ~950s gates to it.
                    #
                    # THE INCENTIVE IS THE ARGUMENT, exactly as 889-twhe argued
                    # for plan/issues: when the cheap path excludes a mandatory
                    # record, the cheapest way to satisfy the loop is to skip the
                    # record — and skipping it DISARMS 829-dkuc's kill rule,
                    # because that rule reads this ledger. A lane that taxes the
                    # step it depends on erodes the thing it is measuring.
                    #
                    # SAFE BY THE SAME REASONING AS loop_status.d: one file per
                    # host (<host>.md), append-only, and the README states
                    # outright that nothing in ./build.sh consults it — it is a
                    # scheduler input, not a build gate. So a change here cannot
                    # alter what the gate would have proven about the tree.
                    #
                    # A OR M, because `record` APPENDS to an existing per-host
                    # file on every sweep after the first; A-only (the
                    # loop_status.d shape) would have qualified the first sweep
                    # on a host and taxed every one after it.
                    if [[ "$status" != "A" && "$status" != "M" ]]; then
                        echo "plan-only lane: not applicable — '$path' has status '$status' in the outgoing diff; sweep records qualify as new (A) or appended (M) only (full gate required)" >&2
                        return 1
                    fi
                    if [[ "${path#plan/deslop-sweeps.d/}" == */* ]]; then
                        echo "plan-only lane: not applicable — '$path' is nested below plan/deslop-sweeps.d/ (full gate required)" >&2
                        return 1
                    fi
                    # APPEND-ONLY ON M, the work-queue check's reasoning: a
                    # rewrite cannot be told apart from erasing sweep history,
                    # and the kill rule counts those entries.
                    if [[ "$status" == "M" ]]; then
                        _ds_removed="$(git diff "$remote_sha" "$local_sha" -- "$path" 2>/dev/null \
                            | grep '^-' | grep -v '^---' | head -3)"
                        if [[ -n "$_ds_removed" ]]; then
                            echo "plan-only lane: not applicable — '$path' is a sweep ledger and this edit REMOVES or REWRITES lines, which the lane cannot tell from erasing sweep history that 829-dkuc's kill rule counts (full gate required)" >&2
                            printf '%s\n' "$_ds_removed" | sed 's/^/    /' >&2
                            return 1
                        fi
                    fi
                    bases+=("")
                    ;;
                plan/inbox/?*.md)
                    # ORDER 1507-e693. plan/inbox/<host>.md (currently
                    # plan/inbox/codex.md only) is the STOPGAP mailbox for a
                    # plan_only_peer that cannot receive a direct message
                    # (Codex today; the message bus at 1506-3xu7 replaces it).
                    # This lane never listed plan/inbox/, so every message —
                    # the coordinator appending a new MSG section, or a peer
                    # appending a RECEIVED/ASK note to an existing row — took
                    # the whole push onto the full gate. MEASURED 2026-09-29 on
                    # macuahuitl: a push touching only plan/inbox/codex.md was
                    # refused with "outside plan/index.d/, ..., and
                    # plan/deslop-sweeps.d/ ... (full gate required)", and the
                    # message waited ~20 minutes for the next relay gate. A
                    # mailbox that needs a full gate per message defeats its
                    # purpose.
                    #
                    # SAME SHAPE AS plan/deslop-sweeps.d, the closest
                    # precedent this lane already carries: a flat per-mailbox
                    # .md file, no nesting, and the SAME A-OR-M-APPEND-ONLY
                    # reasoning as the sweep and work-queue arms — SEVERAL
                    # PARTIES WRITE THE SAME FILE (the coordinator posts
                    # messages; a peer appends a RECEIVED/ASK note to an
                    # EXISTING row), so the lane cannot tell a correction from
                    # erasing another party's row, and a rewrite still takes
                    # the full gate exactly as it does for a work-queue ledger
                    # or a sweep record.
                    if [[ "$status" != "A" && "$status" != "M" ]]; then
                        echo "plan-only lane: not applicable — '$path' has status '$status' in the outgoing diff; inbox mailboxes qualify as new (A) or appended (M) only (full gate required)" >&2
                        return 1
                    fi
                    if [[ "${path#plan/inbox/}" == */* ]]; then
                        echo "plan-only lane: not applicable — '$path' is nested below plan/inbox/ (full gate required)" >&2
                        return 1
                    fi
                    # APPEND-ONLY ON M, the sweep/work-queue reasoning above: a
                    # rewrite cannot be told apart from erasing another
                    # party's message or acknowledgement.
                    if [[ "$status" == "M" ]]; then
                        _ib_removed="$(git diff "$remote_sha" "$local_sha" -- "$path" 2>/dev/null \
                            | grep '^-' | grep -v '^---' | head -3)"
                        if [[ -n "$_ib_removed" ]]; then
                            echo "plan-only lane: not applicable — '$path' is an inbox mailbox and this edit REMOVES or REWRITES lines, which the lane cannot tell from erasing another party's message or RECEIVED/ASK note (full gate required)" >&2
                            printf '%s\n' "$_ib_removed" | sed 's/^/    /' >&2
                            return 1
                        fi
                    fi
                    bases+=("")
                    ;;
                plan/issues/?*.md)
                    # Order 889-twhe. The Reduction Engine makes filing a
                    # plan/issues capture a NON-NEGOTIABLE exit condition of
                    # every meta-orchestration cycle, and this lane excluded
                    # exactly that path — so the loop's own mandatory step
                    # forced every finding-bearing cycle onto the full gate, on
                    # every host, every cycle. Measured on calmecacpilli: 4.0
                    # gate re-runs for ONE landed commit carrying two captures,
                    # against 0 for the fragment-only pushes in the same
                    # session. That is a structural tax on precisely the cycles
                    # that produce the most value, and it quietly incentivises
                    # filing LESS. Ruled approved by the coordinator with the
                    # four conditions enforced here and in the validator below.
                    #
                    # A OR M, NEVER D OR T (order 1060-7mmm). This was A only,
                    # by analogy with the fragment arms — but the analogy does
                    # not hold, and the asymmetry it produced points the wrong
                    # way.
                    #
                    # FRAGMENTS ARE IMMUTABLE BY CONSTRUCTION: plan/index.d/
                    # entries are CRDT records whose whole contract is
                    # append-only, so an M there is a corrupted ledger. A
                    # plan/issues capture is PROSE. Nothing about it is
                    # append-only, and a correction to it is the ordinary way it
                    # improves.
                    #
                    # MEASURED on esmeraldinha 2026-09-05, in the same push,
                    # seconds apart, differing only in whether one correction was
                    # included:
                    #   refused: '...smoke-e2e-findings-v56.9.5.1...md' has status
                    #            'M'; only NEW issue captures qualify
                    #   accepted: outgoing diff adds only new plan fragment files
                    # The change was FOUR CHARACTERS — the report cited order
                    # 1029-5vwd, which has no referent; the real one is
                    # 1029-5wvd. The lane accepted the creation of that report
                    # unreviewed and refused the fix to it.
                    #
                    # WHY THIS IS WORTH RELAXING RATHER THAN LIVING WITH. A lane
                    # whose economics favour APPENDING a new record over
                    # CORRECTING an existing one selects for records that read as
                    # settled while carrying something wrong — the failure mode
                    # this fleet keeps finding. The cheap path should be the
                    # honest one. On the night this was filed the finding host
                    # made three corrections to landed or relayed records in one
                    # shift, and this rule taxed every one of them.
                    #
                    # THE BLAST RADIUS IS UNCHANGED, which is the whole argument.
                    # An M here is still validated per-file by
                    # check-issue-citation-convention.lua against the PUSHED bytes,
                    # the same gate the A path runs; the diff it reads is
                    # base..head, so a modification is checked exactly as an
                    # addition is. Prose under plan/issues/ cannot reach the
                    # build and cannot change what the gate validates. An M
                    # ANYWHERE ELSE still takes the full gate — that refusal is
                    # the escape hatch this lane exists to keep shut, and the
                    # fixture asserts it.
                    #
                    # D and T stay refused: a DELETION removes a record the lane
                    # cannot validate the absence of, and a type change is not a
                    # correction.
                    if [[ "$status" != "A" && "$status" != "M" ]]; then
                        echo "plan-only lane: not applicable — '$path' has status '$status' in the outgoing diff; issue captures qualify as new (A) or corrected (M) only (full gate required)" >&2
                        return 1
                    fi
                    # A WORK-QUEUE LEDGER IS A SHARED RECORD, NOT ONE HOST'S
                    # PROSE (order 1013-xm63). 1060-7mmm admits an M anywhere
                    # under plan/issues/ because correcting a report you wrote is
                    # the ordinary way it improves. A work-queue file is
                    # different in kind: several hosts append to the same
                    # document, and a rewrite there can silently drop a sibling's
                    # line — the lane cannot tell a correction from an erasure,
                    # and neither can a reader afterwards.
                    #
                    # So for these files only, the M must be an APPEND. That is
                    # the whole of pirria's case (2026-09-04, a cargo-less host
                    # that could work and report but not comply: the skill's
                    # §6.3 mandates a work-queue line, which is an M by
                    # construction, and the refusal sent it to a full gate it had
                    # no toolchain to run). An append is a record; a rewrite is
                    # not, and it keeps the full gate.
                    #
                    # `git diff` deletion lines, minus the `---` file header. A
                    # pure append has none.
                    case "${path##*/}" in
                        *work-queue*)
                            if [[ "$status" == "M" ]]; then
                                _wq_removed="$(git diff "$remote_sha" "$local_sha" -- "$path" 2>/dev/null \
                                    | grep '^-' | grep -v '^---' | head -3)"
                                if [[ -n "$_wq_removed" ]]; then
                                    echo "plan-only lane: not applicable — '$path' is a work-queue ledger and this edit REMOVES or REWRITES lines, which the lane cannot tell from erasing a sibling host's entry (full gate required)" >&2
                                    printf '%s\n' "$_wq_removed" | sed 's/^/    /' >&2
                                    return 1
                                fi
                            fi
                            ;;
                    esac
                    # DEPTH IS DECIDED EXPLICITLY, not left to a glob. The
                    # Reduction Engine names four classification directories;
                    # a capture lives at the top level or in exactly one of
                    # them. Anything deeper is something else and takes the
                    # full gate.
                    case "${path#plan/issues/}" in
                        */*/*)
                            echo "plan-only lane: not applicable — '$path' is nested more than one directory below plan/issues/ (full gate required)" >&2
                            return 1
                            ;;
                        research/*|exploration/*|enhancement/*|optimization/*)
                            ;;
                        */*)
                            echo "plan-only lane: not applicable — '$path' is not under a Reduction Engine class directory (research/, exploration/, enhancement/, optimization/); full gate required" >&2
                            return 1
                            ;;
                    esac
                    # Prose that is not a capture, mirroring the attestation
                    # arm's README refusal.
                    case "${path##*/}" in
                        README.md|TEMPLATE.md)
                            echo "plan-only lane: not applicable — '$path' is prose, not an issue capture (full gate required)" >&2
                            return 1
                            ;;
                    esac
                    issue_base="$remote_sha"
                    bases+=("")
                    ;;
                *)
                    # ORDER 1152-y3bv. A non-plan path is not automatically
                    # this push's problem: the mandated pre-push merge of
                    # origin/linux-next (methodology pull_merge_cadence) can
                    # leave a non-plan path in the scoped outgoing diff whose
                    # CONTENT is exactly what trunk already carries and gates.
                    # Measured on macneo 2026-09-13: a one-line ledger claim
                    # push was refused here purely because such a path showed
                    # up in the diff, with nothing in it for this host to
                    # vouch for that trunk had not already vouched for.
                    #
                    # So: a non-plan path whose PUSHED BLOB is byte-identical
                    # to origin/linux-next's blob for that same path is
                    # trunk's content, already gated there, and is DROPPED
                    # from this push's obligations rather than refused. A
                    # path that DIFFERS from trunk still refuses exactly as
                    # before; this narrows what counts against the lane, and
                    # never widens what the lane will accept once counted.
                    #
                    # THE CLAUSE "including one that does not exist on trunk at
                    # all" WAS WRONG AND IS CORRECTED HERE. It conflated two
                    # cases that are not alike: a path absent on trunk but
                    # PRESENT in the push is new content nothing has gated and
                    # must refuse, while a path absent on trunk AND absent in
                    # the push is the two sides agreeing and must not. The
                    # sentence as written described the bug as if it were the
                    # design.
                    #
                    # AN AGREEING DELETION IS ALSO "DIFFERS FROM NOTHING".
                    # The guard below originally required the path to EXIST on
                    # trunk, so a path absent on BOTH sides — deleted on trunk
                    # and deleted in this push, i.e. the two agree perfectly —
                    # left _1152_trunk_blob empty, skipped the whole block, and
                    # was refused. A tree byte-identical to trunk could not be
                    # pushed, which blocks every platform branch'"'"'s
                    # fast-forward.
                    # ABSENT-ON-BOTH IS AGREEMENT and is dropped. Absent on
                    # trunk but PRESENT in the push is NOT agreement and still
                    # refuses — that is new content nothing has gated, and the
                    # mutation arm in the test pins it.
                    _1152_trunk_blob=""
                    _1152_trunk_blob="$(git rev-parse --verify --quiet "refs/remotes/origin/linux-next:${path}" 2>/dev/null)" || true
                    _1152_push_blob=""
                    _1152_push_blob="$(git rev-parse --verify --quiet "${local_sha}:${path}" 2>/dev/null)" || true
                    if [[ -z "$_1152_trunk_blob" && -z "$_1152_push_blob" ]]; then
                        echo "plan-only lane: '$path' differs from nothing — absent on origin/linux-next AND absent in this push (an agreeing deletion); dropped from this push's obligations (1152-y3bv)" >&2
                        continue
                    fi
                    if [[ -n "$_1152_trunk_blob" ]]; then
                        if [[ -n "$_1152_push_blob" && "$_1152_trunk_blob" == "$_1152_push_blob" ]]; then
                            echo "plan-only lane: '$path' differs from nothing — byte-identical to origin/linux-next, already gated there; dropped from this push's obligations (1152-y3bv)" >&2
                            continue
                        fi
                    fi
                    echo "plan-only lane: not applicable — '$path' is outside plan/index.d/, plan/loop_status.d/, plan/issues/, plan/deslop-sweeps.d/, plan/inbox/, and plan/mo-full-attestations.d/, and differs from origin/linux-next (full gate required)" >&2
                    return 1
                    ;;
            esac
            files+=("$path")
            srcs+=("$local_sha")
            # Parallel to files/srcs/bases: empty for every non-issue path, so
            # the validator below can index it without drifting out of step.
            issue_bases+=("$issue_base")
            issue_base=""
        done < <(if _lane_can_scope_decided; then
                     _lane_scoped_diff "$remote_sha" "$local_sha"
                 else
                     git diff --name-status --no-renames "$remote_sha" "$local_sha" -- 2>/dev/null
                 fi)
    done <<< "$REFS"

    if [[ ${#files[@]} -eq 0 ]]; then
        echo "plan-only lane: not applicable — the outgoing diff is empty (full gate required)" >&2
        return 1
    fi

    # ── Validation closure ────────────────────────────────────────────────────
    # The lane may only accept what it can actually validate. yq parses each
    # pushed YAML blob; tillandsias-plan check validates fragment schema by
    # folding every fragment (so it also parses them — which is why yq-absent
    # may delegate to it, but BOTH absent is a refusal, never a pass).
    local have_yq=0 have_plan=0 plan_bin="" plan_why="" plan_not_runnable=""
    command -v yq >/dev/null 2>&1 && have_yq=1
    # Order 721-nyev: `-x` is a CLAIM; running the binary is evidence. On a
    # shared Windows/WSL checkout that test passes on a Linux ELF sitting
    # beside the runnable .exe, after which this lane reported on a validation
    # it never actually performed -- a gate vouching for evidence it did not
    # gather, which is the worst shape in this file.
    . "$(dirname "${BASH_SOURCE[0]}")/../plan-binary-probe.sh"
    plan_bin="$(resolve_plan_binary || true)"
    # ORDER 1060-6fx7: RESOLVED IS NOT THE SAME AS RUNNABLE, and conflating them
    # made this lane blame the DATA for a missing INSTRUMENT.
    #
    # resolve_plan_binary honours an explicit TILLANDSIAS_PLAN_BIN on EXISTENCE
    # alone — deliberately (704-zcgi), so a stub failing the way a STALE binary
    # fails stays distinguishable from an absent one. So `plan_bin` may name a
    # file that cannot execute, and every consumer below then read a non-zero
    # exit as a verdict about the ledger.
    #
    # MEASURED on yoga 2026-09-05: with the override pointed at a binary that
    # dies on exec, three arms of test-pre-push-issue-capture-lane.sh went red
    # with, verbatim:
    #   plan-only lane: validation FAILED — tillandsias-plan check refused the
    #   folded ledger (full gate required)
    # The ledger was sound. That is the 923-ws3r class — "the instrument is
    # missing, not the data" — surviving inside the lane's own validation, and a
    # refusal naming the wrong layer sends the reader to the ledger confidently
    # and they stop when they find nothing wrong there.
    #
    # ONE EXEC, HERE, rather than pattern-matching exit codes at each of the
    # three call sites below: a dynamic-link failure and a genuine refusal are
    # both non-zero, and only running the thing separates them. A binary that
    # cannot answer `capabilities` is not a validator, so the lane treats it as
    # ABSENT — which routes into the existing fail-closed path — and says which
    # of the two it was.
    if [[ -n "$plan_bin" ]]; then
        if plan_why="$("$plan_bin" capabilities 2>&1 >/dev/null)"; then
            have_plan=1
        else
            LANE_NOTES+=("$plan_bin resolved but does NOT run here, so it is not a validator: ${plan_why:-no output}")
            plan_not_runnable="$plan_bin"
            plan_bin=""
        fi
    fi
    # Order 889-twhe: fail closed only when this push actually carries YAML that
    # needs a YAML parser. Before, an issues-only or loop-status-only push was
    # refused for lacking a validator it had nothing to run — the fail-closed
    # rule is right, but it must be scoped to what is being validated, or it
    # refuses pushes on the absence of an irrelevant tool.
    local needs_yaml=0 f
    for f in "${files[@]}"; do
        case "$f" in plan/index.d/*) needs_yaml=1 ;; esac
    done
    # ── STALE VALIDATOR (order 1129-4su6) ────────────────────────────────────
    #
    # RESOLVED IS NOT THE SAME AS CURRENT, and this lane was the one consumer
    # that never asked. It calls resolve_plan_binary and nothing on this path
    # called plan_binary_is_stale — while SIX other consumers
    # (build.sh's fragment-events-land call site, check-mo-full-attestations.lua,
    # check-resumable-claim-dirt.sh, archive-plan-packets.sh and two fixtures)
    # call ensure_fresh_plan_binary. The lane standing in front of the trunk
    # skipped the freshness check that the scripts behind it all run.
    #
    # MEASURED on esmeraldinha 2026-09-12 by esme: an EIGHT-DAY-OLD ELF at
    # ./target/release/tillandsias-plan that RUNS, sitting before the .exe
    # rebuilt the previous day in the probe's candidate order — so in-distro it
    # wins, and it would have been this lane's fold validator. The concrete harm
    # is dated: macuahuitl changed the status-loss guard's understanding of a
    # reopen-after-falsification that same night (ac0ea1089), so a Sep 4
    # instrument answers a question whose correct answer had already moved.
    # The lane validates the bytes being pushed — validate-yaml and yaml-type
    # per blob, `check --strict-fragments` over the fold — so a stale binary
    # accepts shapes the current rules refuse.
    #
    # REFUSE, DO NOT REFRESH. ensure_fresh_plan_binary would rebuild, and a git
    # hook that silently starts a cargo build is a surprise on a floor host and
    # a push-time cost nobody budgeted. This lane's character is a fast path
    # that DECLINES when it cannot vouch — it already refuses rather than doing
    # work in four other places in this function. The remedy is one line the
    # operator types.
    #
    # SCOPED, like every other refusal here: only when the push actually
    # carries plan/index.d fragments. An issues-only push does not fold the
    # ledger, so the validator's age cannot affect what it vouches for.
    # THE REMEDY IS DERIVED, NOT HARDCODED — esme's ruling, and they are the host
    # that reproduces this. A single hardcoded `cargo build --release -p
    # tillandsias-plan` is WRONG on their host and would loop them: with
    # CARGO_TARGET_DIR redirected (with-wsl2-builder.sh:276) that command
    # rebuilds a copy that is already fresh and never touches
    # ./target/release/tillandsias-plan, so the operator does exactly what the
    # line says, pushes again, gets the identical refusal, and stops believing
    # the message. A remedy that is wrong for the host reading it is worse than
    # no remedy.
    #
    # SO NAME THE FRESHER BUILD IF ONE EXISTS. On a redirected host the stale
    # file is not lagging, it is ORPHANED: nothing writes it any more, so
    # "rebuild" can never fix it. The single most confusing fact available to
    # that operator is that the thing they rebuilt IS current and simply was not
    # the thing used, and a refusal that says "stale" while a fresh copy sits
    # two directories away unmentioned makes them doubt their own build.
    #
    # DO NOT AUTO-PREFER THE FRESHER COPY (esme, and it is right): silently
    # resolving somewhere other than where the operator thinks is exactly how
    # the .exe stayed stale forever in plan-binary-probe.sh's own comments.
    # Refuse and name.
    #
    # ORDER 1152-y3bv NARROWS THE QUESTION ABOVE, and _lane_staleness_check
    # (defined beside _validator_surface_* above) is where that narrowing
    # lives: it tries the validator-surface stamp first and falls back to
    # this exact plan_binary_is_stale predicate ONLY when no stamp has been
    # minted for this binary yet — so a host that has never run
    # scripts/check-plan-binary-current.sh sees no change here at all, and
    # one that has stops re-arming on an unrelated crate or Cargo.lock change.
    if [[ $needs_yaml -eq 1 && $have_plan -eq 1 ]] && _lane_staleness_check "$plan_bin"; then
        local _newer _fresher _ctd
        # ONE newer file, the newest — not a list. At 06:00 the unaffordable
        # thing is a question whose answer needs another tool, and a list is a
        # second question.
        # PORTABLE, and it matters here: `find -printf` is GNU-only, and on a BSD
        # find (macOS, which pushes osx-next through this same hook) it fails,
        # $_newer goes silently empty, and the refusal drops the "newer:" line —
        # the one esme asked to keep because it answers "stale relative to what"
        # without a second command. A silently thinner refusal on one platform is
        # the regime class this packet chain has hit seven times tonight.
        # `ls -t` is POSIX and picks the newest without any -printf.
        _newer="$(find crates/tillandsias-plan Cargo.lock -type f -newer "$plan_bin" -print 2>/dev/null \
                  | tr '\n' '\0' | xargs -0 ls -t 2>/dev/null | awk 'NR == 1')"
        # 1307-kic6: `awk 'NR == 1'`, not `head -1`. `head` exits at its first
        # line and SIGPIPEs `ls`/`xargs`, which under this file's `set -uo
        # pipefail` (:60) inverts the pipeline's status -- the same shape as
        # the mover enumeration below, and latent for the same reason (the
        # substitution's status is never tested). awk reads to EOF, so there
        # is no signal to invert. Output is identical.
        # A fresher build of the SAME binary anywhere the probe could have
        # looked. CARGO_TARGET_DIR first, because that is where a redirected
        # host's current copy actually lives.
        _ctd="${CARGO_TARGET_DIR:-}"
        # CARGO_TARGET_DIR IS USUALLY UNSET AT PUSH TIME, and that is the whole
        # difficulty. esme measured it: the redirect is exported by
        # scripts/with-wsl2-builder.sh for the duration of a wrapped BUILD, so
        # an interactive shell — and therefore a git hook — sees it unset. The
        # fresher copy exists and the lane has no variable pointing at it.
        #
        # So read the host's own DECLARATION rather than guess. :276 of that
        # script names the path it redirects to, and this derives the same one.
        # That is coupling to a constant another file declares, which is the
        # same move 1036-e5w9 made with core.fileMode — read the declaration
        # both sides already share, do not re-infer it. If the declaration ever
        # moves, this finds nothing and the refusal falls back to the rebuild
        # remedy: degraded, never wrong.
        if [[ -z "$_ctd" && -f scripts/with-wsl2-builder.sh ]]; then
            local _decl
            # 1129-4su6 READS scripts/with-wsl2-builder.sh:~276; KEEP THE SHAPE.
            # That line carries a marker comment pointing back here, and
            # scripts/test-plan-binary-freshness.sh asserts it still parses — so
            # a move reds a fixture rather than silently dropping this host back
            # to a rebuild remedy that cannot fix it.
            _decl="$(sed -n 's|.*export CARGO_TARGET_DIR=\\"\([^"]*\)\\".*|\1|p' scripts/with-wsl2-builder.sh | head -1)"
            if [[ -n "$_decl" && "$_decl" == *'$REPO_BASENAME'* ]]; then
                _decl="${_decl//\$REPO_BASENAME/$(basename "$(pwd)")}"
                [[ -d "$_decl" ]] && _ctd="$_decl"
            fi
        fi
        for _cand in \
            ${_ctd:+"$_ctd/release/tillandsias-plan"} \
            ${_ctd:+"$_ctd/debug/tillandsias-plan"} \
            ./target/release/tillandsias-plan ./target/debug/tillandsias-plan \
            ./target/release/tillandsias-plan.exe ./target/debug/tillandsias-plan.exe; do
            [[ -f "$_cand" ]] || continue
            [[ "$_cand" -ef "$plan_bin" ]] && continue
            [[ "$_cand" -nt "$plan_bin" ]] || continue
            # 1267-uafx: RUN it before naming it. On a shared Windows/WSL
            # checkout the WSL gate leaves a Linux ELF here that is newer than
            # the .exe and exits 126 on this side; an mtime alone recommended
            # it verbatim (704-zcgi's rule: an executable bit is a claim,
            # running the binary is evidence).
            target_binary_runs "$_cand" || continue
            _fresher="$_cand"; break
        done
        echo "plan-only lane: REFUSED — the resolved plan binary is STALE (full gate required)" >&2
        echo "  resolved: $plan_bin" >&2
        echo "  via:      ${_LANE_STALE_VIA:-mtime}" >&2
        [[ -n "$_newer" ]] && echo "  newer:    $_newer" >&2
        echo "  This lane validates the bytes you are pushing with the resolved binary, so a" >&2
        echo "  stale one can accept a fragment shape the current rules refuse (1129-4su6)." >&2
        if [[ -n "${_fresher:-}" ]]; then
            echo "  A FRESHER build of this binary exists but was not used:" >&2
            echo "            $_fresher" >&2
            echo "  REMEDY: TILLANDSIAS_PLAN_BIN=$_fresher git push ..." >&2
            # The one place tonight where removing an artifact is the right
            # advice — and only because it has been DIAGNOSED rather than
            # guessed. The reason travels with the verb, or it reads like the
            # rm-the-ledger advice this fleet refused twice today.
            # 2068-9789: only when the RESOLVED copy lies OUTSIDE the redirected
            # target dir. On yolanda both sat under $CARGO_TARGET_DIR, and the
            # hint called a copy orphaned that every build still writes.
            if [[ -n "$_ctd" && "${_fresher#$_ctd}" != "$_fresher" && "${plan_bin#$_ctd}" == "$plan_bin" ]]; then
                echo "  The resolved copy is ORPHANED: CARGO_TARGET_DIR is redirected to" >&2
                echo "  $_ctd, so no build writes $plan_bin any more and rebuilding cannot" >&2
                echo "  refresh it in place. Removing it is safe for that reason, not merely to" >&2
                echo "  quiet this message." >&2
            fi
        else
            _lane_stale_remedy "$plan_bin" "${_ctd:-./target}"
        fi
        # ORDER 1152-y3bv: the second command above is not decoration. It
        # rebuilds the ONE crate this lane needs and, being mtime-fresh right
        # after that build, re-mints the validator-surface stamp in the same
        # breath — so the NEXT plan-only push on this host does not pay a
        # cargo build for a change that never touched validate-yaml,
        # check --strict-fragments or the fragment checkers.
        return 1
    fi

    if [[ $needs_yaml -eq 1 && $have_yq -eq 0 && $have_plan -eq 0 ]]; then
        # NAME WHICH OF THE TWO IT WAS. "not available" reads as absent, and an
        # operator who can see the file sitting in target/release will not
        # believe it — then look for the wrong problem (1060-6fx7).
        if [[ -n "$plan_not_runnable" ]]; then
            echo "plan-only lane: not applicable — $plan_not_runnable exists but does NOT run here, and yq is absent, so no validator (fail closed; full gate required)" >&2
            echo "  ${plan_why:-}" >&2
        else
            echo "plan-only lane: not applicable — neither yq nor target/release/tillandsias-plan is available to validate fragments (fail closed; full gate required)" >&2
        fi
        return 1
    fi

    # Per-file validation runs against the PUSHED blob (git show <sha>:<path>),
    # not the worktree — the lane vouches for the bytes the remote receives.
    local tmp i blob added oldblob oldsz newsz _tag _disp _lsha _branch _rsha
    local -a wip_files=()
    tmp="$(mktemp -d)" || {
        echo "plan-only lane: not applicable — mktemp failed (full gate required)" >&2
        return 1
    }
    for i in "${!files[@]}"; do
        blob="$tmp/blob"
        if ! git show "${srcs[$i]}:${files[$i]}" > "$blob" 2>/dev/null; then
            echo "plan-only lane: validation FAILED — cannot read ${files[$i]} from the pushed commit (full gate required)" >&2
            rm -rf "$tmp"; return 1
        fi
        case "${files[$i]}" in
            plan/index.d/*)
                # ORDER 746-htj9. ONE reader, so the lane's STRICTNESS no longer
                # depends on which tools this host happens to have.
                #
                # What stood here ran both checks under yq and, when yq was
                # absent, delegated to `tillandsias-plan check` with a note. But
                # the delegation could not express the SECOND check, so the
                # map-shape assertion was enforced on hosts with yq and quietly
                # skipped on hosts without — including this Silverblue host,
                # where neither yq NOR ruby is installed. A gate that is stricter
                # on some machines than others is the packet's defect one level
                # up, in the trunk's only gate.
                #
                # `yaml-type` prints yq's own spelling (!!map), so the comparison
                # below is unchanged from the one it replaces.
                if [[ $have_plan -eq 1 ]]; then
                    if ! "$plan_bin" validate-yaml "$blob" >/dev/null 2>&1; then
                        echo "plan-only lane: validation FAILED — ${files[$i]} is not valid YAML (full gate required)" >&2
                        rm -rf "$tmp"; return 1
                    fi
                    if [[ "$("$plan_bin" yaml-type "$blob" 2>/dev/null)" != '!!map' ]]; then
                        echo "plan-only lane: validation FAILED — ${files[$i]} does not parse to a YAML mapping (full gate required)" >&2
                        rm -rf "$tmp"; return 1
                    fi
                    # 2806-gfdp: kept for the WIP check after the loop.
                    cp "$blob" "$tmp/wip-$i.yaml" && wip_files+=("$tmp/wip-$i.yaml")
                elif [[ $have_yq -eq 1 ]]; then
                    # Retained only as a transitional tier for a host that has yq
                    # but no built binary. It enforces the SAME two checks, so
                    # neither tier is weaker than the other any more.
                    if ! yq eval '.' "$blob" >/dev/null 2>&1; then
                        echo "plan-only lane: validation FAILED — ${files[$i]} is not valid YAML (full gate required)" >&2
                        rm -rf "$tmp"; return 1
                    fi
                    if [[ "$(yq eval 'type' "$blob" 2>/dev/null)" != '!!map' ]]; then
                        echo "plan-only lane: validation FAILED — ${files[$i]} does not parse to a YAML mapping (full gate required)" >&2
                        rm -rf "$tmp"; return 1
                    fi
                fi
                ;;
            plan/issues/*)
                # Order 889-twhe, coordinator condition (b): the lane may only
                # accept what it VALIDATES. plan/issues is not gate-free —
                # check-issue-citation-convention (881-29me; Lua since 2800-fxsm) is the one gate
                # that reads newly-added issue files, and it must run here and
                # pass, per file, the way fragments are parsed above.
                #
                # It is invoked against the PUSHED commit, not the worktree:
                # TILLANDSIAS_ISSUE_CITATION_HEAD (added by this order) makes it
                # diff base..head instead of base..worktree, so the lane vouches
                # for the bytes the remote receives. Scoped to the single file
                # via _DIR, so one document's violation names that document.
                #
                # ORDER 2800-fxsm (coordinator ruling (a), 2026-12-11): the check is
                # Lua now, so an issues-only push needs a runnable plan binary like
                # a fragment push does, and with none it FAILS CLOSED, naming the
                # remedy. No shell fallback: every host already needs the binary
                # for fragments, so a shell twin here would never be exercised.
                if [[ ! -r "$REPO_ROOT/scripts/lua/check-issue-citation-convention.lua" ]]; then
                    echo "plan-only lane: not applicable — scripts/lua/check-issue-citation-convention.lua is unavailable to validate ${files[$i]} (fail closed; full gate required)" >&2
                    rm -rf "$tmp"; return 1
                fi
                if [[ $have_plan -ne 1 ]]; then
                    echo "plan-only lane: not applicable — no runnable tillandsias-plan to run check-issue-citation-convention on ${files[$i]} (fail closed; full gate required). remedy: build it with scripts/cycle-preflight.sh" >&2
                    rm -rf "$tmp"; return 1
                fi
                if ! TILLANDSIAS_ISSUE_CITATION_DIR="${files[$i]}" \
                     TILLANDSIAS_ISSUE_CITATION_BASE="${issue_bases[$i]}" \
                     TILLANDSIAS_ISSUE_CITATION_HEAD="${srcs[$i]}" \
                     "$plan_bin" script run "$REPO_ROOT/scripts/lua/check-issue-citation-convention.lua" >/dev/null 2>&1; then
                    echo "plan-only lane: validation FAILED — ${files[$i]} does not pass check-issue-citation-convention (881-29me); full gate required" >&2
                    rm -rf "$tmp"; return 1
                fi
                ;;
            plan/loop_status.d/*)
                # Fragments carry ONLY '## Cycle' sections (plan/loop_status.d/
                # README.md): Direction and ACTIVE RELEASE are operator/
                # coordinator-writes-only LWW registers the lane must not admit.
                if ! grep -q '^## Cycle ' "$blob"; then
                    echo "plan-only lane: validation FAILED — ${files[$i]} has no '## Cycle' heading (full gate required)" >&2
                    rm -rf "$tmp"; return 1
                fi
                # 2007-vy3p: read the headings first, so an unreadable blob
                # refuses here instead of reading as "no other section".
                _hdr_rc=0
                _hdrs="$(LC_ALL=C grep -E '^## ' "$blob")" || _hdr_rc=$?
                if [[ "$_hdr_rc" -ge 2 ]] || printf '%s\n' "$_hdrs" | grep -v '^## Cycle ' | grep -q .; then
                    echo "plan-only lane: validation FAILED — ${files[$i]} carries a section other than '## Cycle' (loop-status fragments are Cycle-only; full gate required)" >&2
                    rm -rf "$tmp"; return 1
                fi
                ;;
            plan/mo-full-attestations.d/*)
                # Order 767-iukh: append-only + grammar closure. A modified
                # ledger must extend the remote blob byte-for-byte, and every
                # ADDED line must be blank, a '## <ISO-UTC> <host>' heading,
                # or a well-formed MO-FULL marker whose LOCAL_SHA equals
                # REMOTE_SHA (the record-time invariant). The dedicated
                # checker below re-validates the WHOLE ledger, including
                # own-host commit reachability.
                added="$tmp/added"
                if [[ -n "${bases[$i]}" ]]; then
                    oldblob="$tmp/oldblob"
                    if ! git show "${bases[$i]}:${files[$i]}" > "$oldblob" 2>/dev/null; then
                        echo "plan-only lane: validation FAILED — cannot read the remote base of ${files[$i]} (full gate required)" >&2
                        rm -rf "$tmp"; return 1
                    fi
                    oldsz="$(wc -c < "$oldblob")"
                    newsz="$(wc -c < "$blob")"
                    if [[ "$newsz" -le "$oldsz" ]] || ! head -c "$oldsz" "$blob" | cmp -s "$oldblob" -; then
                        echo "plan-only lane: validation FAILED — ${files[$i]} is not an append-only extension of the remote ledger (full gate required)" >&2
                        rm -rf "$tmp"; return 1
                    fi
                    tail -c +"$((oldsz + 1))" "$blob" > "$added"
                else
                    # Order 848-bx2q: a NEW per-host ledger begins with the
                    # fixed '# '-comment header mo-full-attest.lua record
                    # writes, and the grammar below has no comment form — so a
                    # joining host's FIRST attestation always failed here and
                    # paid a full gate for the tool's own output (measured on
                    # lenovinha's rejoin, 2026-08-22). Admit the header:
                    # LEADING comment lines only, then hold every line after
                    # it to the same grammar as an append. A '# ' line after
                    # content still refuses.
                    awk '!started && /^# / { next } { started=1; print }' "$blob" > "$added"
                fi
                # An OPTIONAL group, not an empty alternative: BSD grep (macOS)
                # rejects '(|' as an empty subexpression and exits 2, which this
                # `if` read as "no bad line" and let every line through
                # (2006-wahn).
                if _grep_refuses -qvE '^(## [0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z [A-Za-z0-9._-]+|MO-FULL: (COMPLETE|BLOCKED) [0-9a-f]{40} [A-Za-z0-9][A-Za-z0-9._/-]* [0-9a-f]{40})?$' "$added"; then
                    echo "plan-only lane: validation FAILED — ${files[$i]} added lines break the attestation-ledger grammar (full gate required)" >&2
                    rm -rf "$tmp"; return 1
                fi
                if ! grep -qE '^MO-FULL: ' "$added"; then
                    echo "plan-only lane: validation FAILED — ${files[$i]} adds no MO-FULL marker line (full gate required)" >&2
                    rm -rf "$tmp"; return 1
                fi
                while read -r _tag _disp _lsha _branch _rsha; do
                    if [[ "$_lsha" != "$_rsha" ]]; then
                        echo "plan-only lane: validation FAILED — ${files[$i]} added marker has LOCAL_SHA != REMOTE_SHA (full gate required)" >&2
                        rm -rf "$tmp"; return 1
                    fi
                done < <(grep -E '^MO-FULL: ' "$added")
                ;;
        esac
    done
    # ORDER 2806-gfdp: a row FILED at in_progress is a claim, so it meets the
    # same WIP limit set-field enforces (1367-2sbc). Measured on yoga
    # 2026-12-11: a fragment filed a sixth in_progress row past the limit of 5
    # and this lane accepted it. A could-not-run fails closed like the checks
    # above.
    if [[ ${#wip_files[@]} -gt 0 ]]; then
        local wip_out wip_rc=0
        wip_out="$("$plan_bin" wip-check-added "${wip_files[@]}" 2>&1)" || wip_rc=$?
        if [[ $wip_rc -ne 0 ]]; then
            printf '%s\n' "$wip_out" >&2
            echo "plan-only lane: validation FAILED — an added fragment files a claim past the WIP limit (2806-gfdp)" >&2
            rm -rf "$tmp"; return 1
        fi
    fi
    rm -rf "$tmp"

    # Fragment schema over the folded ledger, plus the fold-discard trap check.
    # Both need the tillandsias-plan binary; in-forge it exists. Absent, note
    # the skip honestly (yq already parsed every blob above).
    local out rc
    if [[ $have_plan -eq 1 ]]; then
        # A fragment `check` could not PARSE is skipped, and plain `check` still
        # exits ZERO on purpose (measured on windows 2026-08-15, order 753-*):
        # build.sh runs that command on every host, so a fleet-wide refusal
        # would make one host's typo every host's red build (699-dycj).
        #
        # This lane is different, and that is why it opts IN. Without yq it
        # DELEGATES its YAML parse to this command (see the LANE_NOTES above),
        # so a `packets: [unclosed` fragment sailed onto the trunk on the fast
        # lane while the lane printed "validated <path>" — this file's own
        # stated worst case, a gate vouching for evidence it did not gather.
        # --strict-fragments (796-4ydb) makes the skip the refusal the default
        # declines to make, and exit 3 distinguishes "corpus incomplete" from
        # exit 1's "ledger unsound" WITHOUT reading prose, which is what this
        # block used to do.
        # `&& rc=0 || rc=$?` rather than a bare assignment plus `rc=$?`: this
        # file is `set -uo pipefail` today, but a non-zero exit is now the
        # EXPECTED path here, and that shape stays correct if `-e` is ever added.
        out="$("$plan_bin" check --strict-fragments 2>&1)" && rc=0 || rc=$?
        if [[ $rc -eq 3 ]]; then
            echo "plan-only lane: validation FAILED — tillandsias-plan check could not PARSE a pushed fragment and skipped it (full gate required):" >&2
            printf '%s\n' "$out" | grep -E 'malformed:|does not parse and was SKIPPED' | head -6 | sed 's/^/  /' >&2
            return 1
        fi
        if [[ $rc -ne 0 ]]; then
            echo "plan-only lane: validation FAILED — tillandsias-plan check refused the folded ledger (full gate required):" >&2
            printf '%s\n' "$out" | head -6 | sed 's/^/  /' >&2
            return 1
        fi
        # LEGACY BACKSTOP, and it must stay until every host is past 796-4ydb.
        # A binary predating that order has no --strict-fragments; its `check`
        # arm ignores unknown trailing args entirely, so it exits 0 and the
        # typed refusal above never fires. Stale plan binaries on other hosts
        # are the normal case here (that is why order 569 exists), and silently
        # trading a working prose grep for a flag the local binary does not
        # implement would REMOVE this gate on exactly the hosts it was written
        # for. A current binary can never reach this line with a skipped
        # fragment, so this only ever catches an old one.
        if grep -q 'does not parse and was SKIPPED' <<<"$out"; then
            echo "plan-only lane: validation FAILED — tillandsias-plan check could not PARSE a pushed fragment and skipped it, and this binary predates --strict-fragments (full gate required):" >&2
            printf '%s' "$out" | grep 'does not parse and was SKIPPED' | head -6 | sed 's/^/  /' >&2
            return 1
        fi
        # ORDER 1313-w78k. A fragment written BY HAND may carry any timestamp:
        # append-event refuses a ts more than 900s from the host's clock, and
        # nothing on the hand-authored path asks. Measured here 2026-09-20, six
        # in one session, five in the FUTURE, the worst by 4h49m. `ts` is what
        # stalest-first sorts on, what claim expiry reads and what every recency
        # claim consumes, and the records are permanent.
        #
        # ASYMMETRIC BY RULING: an undeclared FUTURE ts is refused (no
        # clock-correct writer produces one, so it is never a backfill), while a
        # PAST ts is accepted and its skew printed — a delayed push is real and
        # common, and requiring a declaration for it would turn every relay fold
        # into a refusal or a ritual.
        if [[ -f scripts/lua/check-fragment-ts-skew.lua ]]; then
            # ORDER 2124-mwzr: the guard is Lua on `script run` (ported from the
            # .sh), asked of the plan_bin this lane already resolved, like
            # check-fragment-status-loss below: a binary with no `script run`
            # cannot run it, and a guard that cannot run refuses here, never skips.
            if ! grep -qx script <<<"$("$plan_bin" capabilities 2>/dev/null)"; then
                echo "plan-only lane: validation FAILED — $plan_bin has no \`script run\`, so check-fragment-ts-skew cannot run (rebuild: cargo build --release -p tillandsias-plan; full gate required)" >&2
                return 1
            fi
            if ! out="$("$plan_bin" script run scripts/lua/check-fragment-ts-skew.lua 2>&1)"; then
                echo "plan-only lane: validation FAILED — a fragment carries a FUTURE timestamp (1313-w78k):" >&2
                echo "$out" | head -12 | sed 's/^/  /' >&2
                return 1
            fi
            # The past-skew notes are information, not a verdict: print them.
            grep -E '^note:fragment-ts-past:' <<<"$out" >&2 || true
        else
            LANE_NOTES+=("scripts/lua/check-fragment-ts-skew.lua absent — skipped")
        fi

        if [[ -f scripts/lua/check-fragment-status-loss.lua ]]; then
            # ORDER 1570-mxcg: the guard is Lua on `script run`, asking the same
            # plan_bin this lane already resolved and ran above. A binary too
            # old to carry `script` cannot run it, and a guard that cannot run
            # is a refusal here, never a skip (787-f7dh).
            if ! grep -qx script <<<"$("$plan_bin" capabilities 2>/dev/null)"; then
                echo "plan-only lane: validation FAILED — $plan_bin has no \`script run\`, so check-fragment-status-loss cannot run (rebuild: cargo build --release -p tillandsias-plan; full gate required)" >&2
                return 1
            fi
            if ! out="$("$plan_bin" script run scripts/lua/check-fragment-status-loss.lua -- --plan "$plan_bin" 2>&1)"; then
                echo "plan-only lane: validation FAILED — check-fragment-status-loss refused (full gate required):" >&2
                echo "$out" | head -6 | sed 's/^/  /' >&2
                return 1
            fi
        else
            # 1124-7f3u CONSIDERED AND DELIBERATELY NOT CHANGED. The branch
            # below refuses when the plan BINARY is absent; the symmetric move
            # here would be to refuse when this CHECKER is absent, and it is
            # wrong for a reason worth writing down rather than rediscovering.
            #
            # The binary is a BUILD ARTIFACT — commonly absent, on a floor host
            # or a fresh checkout, which is exactly why its absence is a live
            # hole. This checker is TRACKED IN THE REPO, so its absence is not a
            # state a real checkout reaches; and if it ever did, build.sh:2597
            # runs it unconditionally and the full gate fails on the missing
            # file anyway. Refusing here would guard an unreachable state.
            #
            # It is not free, either: it would oblige every fixture that drives
            # this lane with a fragment-bearing push to provision this script in
            # its scratch tree. Measured — an earlier revision of this fix did
            # refuse here, and broke test-gate-stamp-scope.lua case 7, whose tree
            # legitimately provisions a minimal set. Scope kept to the binary,
            # which is what 1124-7f3u is about.
            LANE_NOTES+=("scripts/lua/check-fragment-status-loss.lua absent — skipped")
        fi
    else
        # ORDER 1124-7f3u: A SKIP HERE IS A REFUSAL, because yq cannot stand in
        # for what this block does.
        #
        # The fail-closed test at the top of this function (889-twhe) is
        # satisfied by yq ALONE. That is right for the per-blob validation
        # above, which asks "is this YAML, and is it a map" — yq answers that.
        # It is wrong here. The two checks below are the FOLD: `check
        # --strict-fragments` reads every fragment together, and
        # check-fragment-status-loss.lua asks whether a status transition a
        # fragment declares actually survives folding. Neither is a property of
        # any single blob, and no YAML parser can compute either. So a host with
        # yq and no plan binary passed the fail-closed test and then skipped the
        # only checks that needed the thing it was missing.
        #
        # MEASURED 2026-09-12: yoga's honest reopen of 1115-yvrq reached
        # origin/linux-next carrying a 'completed' event beside a status that
        # folds as in_progress. build.sh --check refuses that shape
        # (check-fragment-status-loss.lua exits 2 unbuilt, and build.sh runs it
        # through _run_lua_decider, which honours the rc) — but a fragment-only push never
        # runs build.sh, and a ledger reopen is EXACTLY a fragment-only push.
        # Every host that then obeyed the pre-push merge rule was refused at its
        # own gate for about an hour, for a shape this lane let through.
        #
        # "skipped" printed as a note beside a successful push reads as a pass
        # (order 531, one hook deep). The lane already knows how to say the
        # honest thing, and says it everywhere else in this function: full gate
        # required.
        if [[ $needs_yaml -eq 1 ]]; then
            if [[ -n "$plan_not_runnable" ]]; then
                echo "plan-only lane: not applicable — this push adds plan/index.d fragments and $plan_not_runnable exists but does NOT run here, so the fold and status-loss checks cannot run (fail closed; full gate required)" >&2
                echo "  ${plan_why:-}" >&2
            else
                echo "plan-only lane: not applicable — this push adds plan/index.d fragments and no runnable tillandsias-plan resolved, so the fold and status-loss checks cannot run (fail closed; full gate required)" >&2
                echo "  yq validates one blob's shape; it cannot fold the ledger, which is what these two checks read. 1124-7f3u." >&2
            fi
            return 1
        fi
        # No plan/index.d fragments in this push: there is no fold to check, so
        # the absence of the binary costs this lane nothing. Scoped exactly as
        # 889-twhe scoped the yq rule — refuse on a missing validator only when
        # the push carries what that validator reads.
        LANE_NOTES+=("no runnable tillandsias-plan resolved — fragment schema and status-loss checks not applicable (this push adds no plan/index.d fragments)")
    fi

    # The AUTHOR-SIDE fragment parse gate (order 698-7n6q). It was wired into
    # build.sh and nowhere else -- and this lane exists precisely to accept a
    # push WITHOUT build.sh. So the one gate written to stop a malformed
    # fragment at its author was bypassed by the only path that skips the build,
    # which is the path fragments actually take. Measured windows 2026-08-15:
    # `packets: [unclosed` pushed clean through this lane.
    # ORDER 2223-afpl: the gate is Lua on `script run`, on the plan_bin this
    # lane resolved above; its capability was checked before the status-loss
    # guard, and a guard that cannot run is a refusal (787-f7dh).
    if [[ -f scripts/lua/check-added-fragments-parse.lua ]]; then
        if ! out="$(TILLANDSIAS_REPO_ROOT="$REPO_ROOT" TILLANDSIAS_SCRIPT_RUNNER_BIN="$plan_bin" "$plan_bin" script run scripts/lua/check-added-fragments-parse.lua 2>&1)"; then
            echo "plan-only lane: validation FAILED — check-added-fragments-parse refused (full gate required):" >&2
            echo "$out" | head -6 | sed 's/^/  /' >&2
            return 1
        fi
    else
        LANE_NOTES+=("scripts/lua/check-added-fragments-parse.lua absent — skipped")
    fi

    # ORDER 1069-5sp4: THE SCORABLE-OBLIGATION GUARD CANNOT RUN
    # ANYWHERE ELSE FOR A PLAN-ONLY PUSH, and that is structural rather than an
    # authoring mistake.
    #
    # check-scorable-obligation-added.lua reads ONE input: newly added
    # plan/index.d/*.yaml. It lives in build.sh's fast-refusal block (line ~1699).
    # But gate-stamp.sh:343 deliberately EXCLUDES plan/index.d/*.yaml from the
    # stamp hash (930-i6x4, "append-only ledger traffic the plan fast lane
    # covers"). So a plan-only change never invalidates the stamp,
    # `./build.sh --check` answers ok:gate-fresh and runs NOTHING — including the
    # one guard whose only input is the thing that changed.
    #
    # A guard behind a memoisation that ignores the guard's own input can only
    # fire when something ELSE changed. MEASURED on tlatoanis-macbook-air
    # 2026-09-05: standalone the guard reports
    # violation:scorable-obligation-missing:2, while `./build.sh --check` on the
    # SAME TREE reports ok:gate-fresh and exits 0.
    #
    # And this lane — the one place a plan-only push is actually inspected —
    # validated the fragments' YAML and never asked the scorable question. So
    # three fragments (1059-yekz, 1067-24q6, 1068-cxmf) reached trunk unchecked
    # and redded the COORDINATOR's gate minutes later, where the guard finally
    # ran because that host had other changes. The authoring host, which could
    # have said so in under a second, stayed green every time.
    #
    # ABSENCE IS A NOTED SKIP, NOT A REFUSAL, and I got this wrong first.
    # I made it fail closed, reasoning that a missing guard silently readmits the
    # defect. Measured consequence: NINE fixtures build a scratch repo that
    # copies this hook without the checkers, so the lane refused in all of them
    # and the gate went red in five arms of test-pre-push-issue-capture-lane
    # alone. The branch fires ONLY in synthetic repos — a real checkout always
    # carries the file, and if it were deleted, build.sh's fast refusal invokes
    # it directly and the full gate fails there. So fail-closed bought nothing in
    # production and broke the instruments.
    #
    # test-gate-stamp-scope.lua's own case-7 note records this exact substitution
    # one dependency over: without yq on macOS that arm "stopped testing the
    # lane's stamp handling and started testing tool availability". A fixture
    # that fails for want of a copied script is measuring the fixture.
    #
    # The skip is NOTED, not silent: LANE_NOTES is printed in the push record
    # below, so "the guard did not run" is visible rather than absent — which is
    # the distinction this whole packet is about.
    if [[ -f scripts/lua/check-scorable-obligation-added.lua ]]; then
        _sc_rc=0; _scorable_obligation_run || _sc_rc=$?
        if [[ "$_sc_rc" -eq 3 ]]; then
            # The CHECKER could not run; the fragments were not judged. A heading about a
            # missing obligation here sent readers to edit a good fragment (doris, msys).
            echo "plan-only lane: the scorable-obligation check COULD NOT RUN — nothing in this push was judged:" >&2
            echo "$_sc_out" | head -8 | sed 's/^/  /' >&2
            echo "  Your fragments may be fine: do what the lines above say, then push again." >&2
            return 1
        fi
        if [[ "$_sc_rc" -ne 0 ]]; then
            echo "plan-only lane: validation FAILED — check-scorable-obligation-added refused (977-448j):" >&2
            echo "$_sc_out" | head -8 | sed 's/^/  /' >&2
            echo "  A new packet must name a litmus in verifiable_closure, or say 'unscoreable: <reason>'." >&2
            return 1
        fi
    else
        LANE_NOTES+=("scripts/lua/check-scorable-obligation-added.lua absent — scorable-obligation check skipped")
    fi

    # Order 767-iukh: when the push touches the attestation ledger, the
    # dedicated gate must vouch for it — it re-validates the WHOLE ledger
    # (grammar on every file, commit reachability for this host's own file),
    # exactly as ./build.sh --check would have. Fail closed when it is
    # absent; fragment-only pushes are unaffected.
    #
    # PORTED to Lua (2764-phiz/2764-sbrf): scripts/lua/check-mo-full-attestations.lua
    # through the one runner (`plan_bin`, resolved above). EVERY way the
    # checker cannot be asked refuses with its own named reason, never a
    # silent pass (coordinator ruling): the checker absent, no runner, a
    # runner that resolved but does not run here, and a runner that predates
    # `script run`. Pinned by scripts/lua/test-pre-push-mo-full-lane.lua.
    if [[ $att_seen -eq 1 ]]; then
        if [[ ! -f scripts/lua/check-mo-full-attestations.lua ]]; then
            echo "plan-only lane: not applicable — scripts/lua/check-mo-full-attestations.lua absent while the push touches plan/mo-full-attestations.d/ (fail closed; full gate required)" >&2
            return 1
        elif [[ -z "$plan_bin" && -n "$plan_not_runnable" ]]; then
            echo "plan-only lane: validation COULD-NOT-RUN — check-mo-full-attestations: $plan_not_runnable resolved but does not run here (full gate required)" >&2
            return 1
        elif [[ -z "$plan_bin" ]]; then
            echo "plan-only lane: validation COULD-NOT-RUN — check-mo-full-attestations: no tillandsias-plan resolves to run it (full gate required)" >&2
            echo "  remedy: cargo build --release -p tillandsias-plan (or scripts/cycle-preflight.sh), then push again" >&2
            return 1
        elif ! grep -qx script <<<"$("$plan_bin" capabilities 2>/dev/null)"; then
            echo "plan-only lane: validation COULD-NOT-RUN — check-mo-full-attestations: $plan_bin predates \`script run\`, so the check was not asked (full gate required)" >&2
            echo "  remedy: cargo build --release -p tillandsias-plan (or scripts/cycle-preflight.sh), then push again" >&2
            return 1
        elif ! out="$("$plan_bin" script run scripts/lua/check-mo-full-attestations.lua 2>&1)"; then
            echo "plan-only lane: validation FAILED — check-mo-full-attestations refused (full gate required):" >&2
            echo "$out" | head -6 | sed 's/^/  /' >&2
            return 1
        fi
    fi

    # Forbidden-pattern check that applies to any tracked text, fragments
    # included (methodology base64_script_injection_ban).
    # PORTED to Lua (1525-c6jm): scripts/lua/check-no-base64-script-injection.lua
    # through the one runner (`plan_bin`, resolved above). A missing plan
    # binary is a loud could-not-run — the lane denies the fast path rather
    # than silently skipping a security gate, unlike the "absent" skip below
    # (which is for the checker SOURCE being absent, not its runner).
    if [[ -f scripts/lua/check-no-base64-script-injection.lua ]]; then
        if [[ -n "$plan_bin" ]] && ! grep -qx script <<<"$("$plan_bin" capabilities 2>/dev/null)"; then
            echo "plan-only lane: validation COULD-NOT-RUN — check-no-base64-script-injection: $plan_bin predates \`script run\`, so the check was not asked (full gate required)" >&2
            echo "  remedy: cargo build --release -p tillandsias-plan (or scripts/cycle-preflight.sh), then push again" >&2
            return 1
        elif [[ -n "$plan_bin" ]]; then
            if ! out="$("$plan_bin" script run scripts/lua/check-no-base64-script-injection.lua 2>&1)"; then
                echo "plan-only lane: validation FAILED — check-no-base64-script-injection refused (full gate required):" >&2
                echo "$out" | head -6 | sed 's/^/  /' >&2
                return 1
            fi
        else
            echo "plan-only lane: validation FAILED — check-no-base64-script-injection could-not-run: no tillandsias-plan with \`script run\` resolves (full gate required)" >&2
            return 1
        fi
    else
        LANE_NOTES+=("scripts/lua/check-no-base64-script-injection.lua absent — skipped")
    fi

    # ORDER 1261-bn7v. A long-form field whose OUTGOING fold drops a line
    # ORIGIN's fold carries is a silent deletion of another host's writing.
    # set-field's own guard (1151-td46) cannot catch it: that guard compares
    # against the fold the WRITING HOST HOLDS, and a peer's append this host has
    # not fetched is invisible to it. The lane already fetches, so the lane is
    # where the comparison can be made.
    if [[ -f scripts/lua/check-append-vs-origin-fold.lua ]]; then
        # ORDER 1310-7apk: fold only the pairs THIS PUSH's fragments write. The
        # whole-corpus scope cost 116 s on pirria and ~2 min on yolanda for a
        # one-line push. A push with no index.d fragment has nothing to fold.
        local -a _afold=()
        local _af
        for _af in "${files[@]}"; do
            case "$_af" in plan/index.d/*.yaml) _afold+=("$_af") ;; esac
        done
        if [[ ${#_afold[@]} -gt 0 ]]; then
            _append_fold_guard "$plan_bin" "${_afold[@]}" || return 1
        fi
    else
        LANE_NOTES+=("scripts/lua/check-append-vs-origin-fold.lua absent — skipped")
    fi

    # ── Accept ────────────────────────────────────────────────────────────────
    echo "" >&2
    echo "plan-only lane: outgoing diff adds only new plan fragment files / append-only attestation-ledger records — accepting without the build stamp" >&2
    for i in "${!files[@]}"; do
        echo "plan-only lane: validated ${files[$i]}" >&2
    done
    # bash 3.2 (the project floor, and the macOS system bash) treats
    # "${arr[@]}" on an EMPTY array as an unbound variable under `set -u`;
    # bash 4.4 fixed it. LANE_NOTES is empty on the happy path — notes are only
    # appended when a checker was ABSENT and got skipped — so this loop aborted
    # the hook precisely when every check had run, and took the push with it.
    # Guard on the length, which is well-defined for an empty array everywhere.
    local note
    if [ "${#LANE_NOTES[@]}" -gt 0 ]; then
        for note in ${LANE_NOTES[@]+"${LANE_NOTES[@]}"}; do
            echo "plan-only lane: note: $note" >&2
        done
    fi
    # ORDER 1056-5344: RECORD THE GATE DEBT rather than imply the lane gated it.
    # When the lane was taken over a mandated merge, the pushed head is a UNION
    # of two sides that were each green separately and were never gated
    # TOGETHER — the 754-kptj shape. The lane validated this push's own
    # fragments; it did not build the union. Write that down where the
    # coordinator's land can read it, so the debt is a fact on disk instead of
    # an inference someone has to make from the branch topology.
    if [ "${LANE_UNION_UNGATED:-0}" -eq 1 ]; then
        local _um; _um="$(git rev-parse --absolute-git-dir 2>/dev/null)/tillandsias-union-ungated"
        printf '%s %s\n' "$(git rev-parse HEAD 2>/dev/null)" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
            >> "$_um" 2>/dev/null || true
        echo "plan-only lane: this head is an UN-GATED UNION (scoped past a merge of origin/linux-next);" >&2
        echo "plan-only lane: recorded in $_um — the coordinator's land gates it, this lane did not" >&2
    fi
    echo "${GRN}✓ local gate: plan-only lane clean (${#files[@]} fragment file(s) validated; build stamp not required for this push)${RST}" >&2
    return 0
}

# ── Stamp SCOPE enforcement (order 765-dt8h) ──────────────────────────────────
# A fresh stamp proves the gate ran against these bytes. It does NOT, on its
# own, prove the gate VALIDATED what is being pushed — `--check` and `--ci-full`
# validate materially different things, and once a scoped gate exists a stamp
# could cover a strict subset of the tree. So when the stamp declares a scope
# narrower than `full`, the outgoing diff's change classes must be a subset of
# it. Anything unclassifiable, unparseable, or unscopeable is STALE (fail
# closed) — the inverse of 634-39ik's fail-open polarity, which is correct only
# for a guard that ADDS enforcement. This one REMOVES coverage, so it refuses.
#
# `full` short-circuits before any diff work, so the overwhelmingly common path
# costs one extra subshell and nothing else.
enforce_stamp_scope() {
    local scope
    scope="$(bash scripts/gate-stamp.sh scope 2>/dev/null)"
    case "$scope" in
        full)
            return 0
            ;;
        stale:*|"")
            refuse "the gate stamp does not declare a usable scope (${scope:-<no verdict>})" \
                   "A stamp whose scope cannot be read cannot be trusted to cover this push." \
                   "Re-run the full gate:" \
                   "  ./build.sh --check"
            ;;
    esac

    # Scoped stamp: the outgoing diff must not reach outside it.
    if [[ -z "$REFS" ]]; then
        refuse "the gate stamp is scoped to '$scope' but there is no ref list to scope the outgoing diff against" \
               "A scoped stamp can only be honoured when the push can be classified." \
               "Re-run the full gate:" \
               "  ./build.sh --check"
    fi

    local -a paths=()
    local local_ref local_sha remote_ref remote_sha path
    while read -r local_ref local_sha remote_ref remote_sha; do
        [[ -n "$local_ref" ]] || continue
        if [[ "$local_sha" =~ ^0+$ ]]; then continue; fi
        if [[ "$remote_sha" =~ ^0+$ ]]; then
            refuse "the gate stamp is scoped to '$scope' but $remote_ref has no usable local base to diff against" \
                   "A scoped stamp can only be honoured when the push can be classified." \
                   "Re-run the full gate:" \
                   "  ./build.sh --check"
        fi
        # ORDER 1524-w8ys — A REMOTE THAT MOVED IS A RACE, NOT A GATE PROBLEM.
        # git hands this hook the remote's ADVERTISED tip, so a sha we do not
        # have means the branch moved since the last fetch. This used to share
        # the refusal above and tell the pusher to re-run the full gate, which
        # cost land120 a whole second gate on 2026-10-01 for one plan-only
        # commit; fetching and merging is enough, because the merged tree is
        # classified against the scope on the next push (Fable investigation,
        # plan/issues/gate-collisions-scoped-stamps-2026-10-01.md).
        if ! git cat-file -e "$remote_sha" 2>/dev/null; then
            refuse "refused:pre-push:remote-moved-since-fetch:$remote_ref — origin has $remote_sha, which this checkout has never fetched" \
                   "The branch moved on origin after your last fetch (another push landed). Nothing is wrong with your gate." \
                   "Fetch and merge, then push again; no new gate is needed unless the merge brings in a change class your stamp's scope ('$scope') does not cover:" \
                   "  git fetch origin && git merge origin/${remote_ref#refs/heads/}"
        fi
        while IFS= read -r path; do
            [[ -n "$path" ]] && paths+=("$path")
        done < <(git diff --name-only --no-renames "$remote_sha" "$local_sha" -- 2>/dev/null)
    done <<< "$REFS"

    if [[ ${#paths[@]} -eq 0 ]]; then
        return 0
    fi

    local -a diff_classes=()
    local cls covered
    while IFS= read -r cls; do
        [[ -n "$cls" ]] && diff_classes+=("$cls")
    done < <(printf '%s\n' "${paths[@]}" | bash scripts/gate-stamp.sh classify 2>/dev/null)

    if [[ ${#diff_classes[@]} -eq 0 ]]; then
        refuse "the outgoing diff could not be classified against the scoped stamp ('$scope')" \
               "Re-run the full gate:" \
               "  ./build.sh --check"
    fi

    local -a missing=()
    for cls in "${diff_classes[@]}"; do
        covered=0
        case ",$scope," in
            *",$cls,"*) covered=1 ;;
        esac
        [[ $covered -eq 1 ]] || missing+=("$cls")
    done

    if [[ ${#missing[@]} -gt 0 ]]; then
        # ORDER 1521-y72e — OFFER THE PLAN-ONLY LANE BEFORE REFUSING, as the
        # stale:* arms below do. The digest excludes plan fragments (930-i6x4),
        # so a stamp written by a SCOPED gate stays ok:gate-fresh when a fragment
        # lands on top, and this branch used to refuse that fragment's class
        # (plan-ledger) without asking the lane. MEASURED on land117: every
        # coordinator closure after a scoped land was refused here. The lane
        # validates the whole outgoing diff and declines anything that is not
        # plan-only, so a code class outside the scope still reaches the refusal
        # below (test-gate-stamp-scope.lua case 9).
        if attempt_plan_only_lane; then
            exit 0
        fi
        local missing_csv
        missing_csv="$(printf '%s,' "${missing[@]}")"; missing_csv="${missing_csv%,}"
        refuse "the gate stamp is scoped to '$scope' but this push also changes: $missing_csv" \
               "The gate that stamped this tree never validated those change classes." \
               "Re-run the full gate:" \
               "  ./build.sh --check"
    fi

    echo "${GRN}✓ local gate: scoped stamp '$scope' covers every outgoing change class${RST}" >&2
    return 0
}

# ── 2. The local gate must have run against this exact tree ────────────────────
if [[ -f scripts/gate-stamp.sh ]]; then
    stamp="$(bash scripts/gate-stamp.sh verify 2>/dev/null)"
    case "$stamp" in
        ok:gate-fresh)
            enforce_stamp_scope
            ;;
        stale:legacy-stamp-format)
            # Order 765-dt8h migration. The stamp predates scope recording, so
            # what it validated is unknowable from the file. The plan-only lane
            # still applies (it never consults the stamp's scope), and anything
            # else re-runs the gate once.
            if attempt_plan_only_lane; then
                exit 0
            fi
            refuse "the gate stamp predates scope recording (order 765-dt8h)" \
                   "Stamps now record WHICH change classes the gate validated, and this one" \
                   "cannot say. Re-run the gate once to write a scoped stamp:" \
                   "  ./build.sh --check"
            ;;
        stale:never-run|stale:tree-changed-since-gate)
            # Before refusing, offer the plan-only fast lane: a fragments-only
            # push has a build-free validation closure (668-2xeh). The lane
            # prints its own accept/decline reasons; a decline falls through to
            # the same refusal as before.
            if attempt_plan_only_lane; then
                exit 0
            fi
            if [[ "$stamp" == "stale:never-run" ]]; then
                refuse "./build.sh --check has never run in this checkout" \
                       "Run it once, then push:" \
                       "  ./build.sh --check"
            else
                # ORDER 864-q7dm — NAME WHAT CHANGED, because "re-run it" is
                # sometimes ACTIVELY WRONG ADVICE.
                #
                # This host is told to run long-horizon background work, and
                # the stamp assumes the tree holds still. Those instructions
                # conflict. Measured 2026-08-23: a band measurement appending a
                # TSV inside the checkout made every push fail here, and the
                # re-run the message recommends stamps a tree that changes
                # again before the push completes — so the advice cannot
                # terminate. The cycle could not push ANY work, including work
                # entirely unrelated to the job, for as long as the job ran.
                #
                # Untracked does not exempt a path: the stamp covers
                # `ls-files --cached --others`, so a file APPEARING or GROWING
                # invalidates it exactly as a tracked edit does.
                #
                # Naming the paths turns a puzzle into a decision. mtime
                # against the stamp file is the cheap signal — it needs no
                # per-path digests and it points straight at a live writer.
                _gs="$(git rev-parse --absolute-git-dir 2>/dev/null)/tillandsias-gate-stamp"
                _changed=""
                _changed_n=0
                if [[ -f "$_gs" ]]; then
                    # ORDER 1307-kic6 -- BATCHES, NOT ONE SHELL PER FILE. This
                    # was `xargs -0 -r -I{} sh -c '[ -f {} ] && [ {} -nt $_gs ]'`,
                    # which spawns a SHELL PER TRACKED FILE. Measured over the
                    # same 7073-file tree, same stamp, same mover list (141):
                    #
                    #   per-file spawn, yolanda (Windows 11, MSYS)  ~18 min
                    #                   (7070 x ~155 ms per spawn, extrapolated;
                    #                    five bounds of 120-240 s all killed it)
                    #   per-file spawn, macuahuitl (Fedora 44, NVMe)  3.9 s
                    #   THIS FORM,      yolanda                       2.3 s
                    #                   16 sh spawns for 7073 files
                    #
                    # So it cost Linux four seconds on EVERY push and Windows
                    # eighteen minutes -- long enough that a bounded caller kills
                    # a push that is working, and whether the ref had already
                    # moved depended only on how long the caller waited. That is
                    # how landed work came to be reported as unlanded.
                    #
                    # WHY `xargs ... sh -c '... "$@"'` AND NOT `-I{}`: without
                    # -I, xargs BATCHES -- 16 invocations here instead of 7073 --
                    # and `find` takes the paths as ARGUMENTS, so one find
                    # process stats a whole batch. The paths stay NUL-delimited
                    # end to end, so this is safe for paths containing newlines,
                    # which a `tr '\0' '\n'` form would not be.
                    #
                    # WHY NOT `find . -newer`: it walks the whole working tree,
                    # including target/ and everything else gitignored, which is
                    # both wrong (the stamp covers `ls-files --cached --others`,
                    # so an ignored file moving invalidates nothing) and slow --
                    # measured at 132 s here against this form's 2.3 s.
                    #
                    # WHY NOT `stat -c`: GNU-only.
                    # scripts/lua/check-portability-idioms.lua flags it, and this hook
                    # runs on every platform. `find -newer` is POSIX.
                    _movers="$(
                        git ls-files -z --cached --others --exclude-standard 2>/dev/null \
                            | xargs -0 -r sh -c 'find "$@" -maxdepth 0 -newer "$0" -type f -print' "$_gs" 2>/dev/null
                    )"
                    # TRUNCATE AFTER CAPTURE, never inside the pipeline. The old
                    # form ended in `head -12`, a truncating consumer, under this
                    # file's `set -uo pipefail` (:60): past twelve movers the
                    # producers take SIGPIPE and the pipeline's status is
                    # inverted BY ITS OWN SUCCESS. Latent only because the
                    # substitution's status is never tested -- one line from
                    # guards that do test statuses (795-imz3).
                    _changed_n="$(printf '%s' "$_movers" | awk 'NF {n++} END {print n+0}')"
                    _changed="$(printf '%s' "$_movers" | awk 'NF && NR <= 12')"
                fi
                # ORDER 970-7fqk — NAME THE CAUSE ON THE AXIS THE DECISION USES.
                # The staleness verdict is made on CONTENT (gate-stamp.sh
                # compute hashes path+kind+mode+bytes). The list above is MTIME.
                # They answer different questions, and both wrong directions
                # were observed on 2026-09-02: an identical rewrite named as the
                # cause, and a genuine digest-mover absent from the list. One
                # host spent ~25 minutes and three extra gates concluding the
                # CHECK was mtime-based, which it never was — the message taught
                # a false mechanism and they designed against it.
                _movers="$(bash "$REPO_ROOT/scripts/gate-stamp.sh" movers 2>/dev/null)"
                _movers_rc=$?
                if [[ "$_movers_rc" -eq 0 && -n "$_movers" ]]; then
                    _mn="$(printf '%s\n' "$_movers" | wc -l | tr -d ' ')"
                    _cause="CONTENT DIFFERS FROM THE STAMPED TREE (${_mn} path(s)) — THIS IS THE CAUSE:
$(printf '%s\n' "$_movers" | head -12 | sed 's/^/  /')"
                elif [[ "$_movers_rc" -eq 2 ]]; then
                    # UNAVAILABLE IS NOT CLEAN. A stamp written before this order
                    # carries no manifest, and saying nothing here would let the
                    # mtime list below read as the cause again.
                    _cause="CONTENT MOVERS COULD NOT BE COMPUTED: this stamp predates the
  per-path manifest (970-7fqk), so the paths below are an MTIME signal only and
  may name files that are not the cause. Re-running the gate writes a manifest."
                else
                    _cause="CONTENT DIFFERS FROM THE STAMPED TREE: no path's content differs,
  so the digest moved for a reason the manifest cannot show — a mode change, a
  symlink target, or a path set change. The mtime signal below is a hint only."
                fi
                if [[ -n "$_changed" ]]; then
                    _n="$(printf '%s\n' "$_changed" | wc -l | tr -d ' ')"
                    refuse "the tree changed since ./build.sh --check last passed" \
                           "The gate validated a different tree than the one you are pushing." \
                           "" \
                           "$_cause" \
                           "" \
                           "RECENTLY WRITTEN (${_n} path(s) by mtime) — A LIVE-WRITER HINT, NOT THE CAUSE:" \
                           "$(printf '  %s\n' $_changed)" \
                           "" \
                           "IF ONE OF THOSE IS A BACKGROUND JOB STILL WRITING, re-running the" \
                           "gate will not help — it stamps a tree that changes again before the" \
                           "push lands (864-q7dm). Move the in-progress output OUT of the" \
                           "checkout instead; a running redirect holds the file by inode, so" \
                           "\`mv\` is safe mid-run and the job keeps appending:" \
                           "  mv <path> target/   # target/ is gitignored" \
                           "" \
                           "Otherwise the change is yours and the gate is right:" \
                           "  ./build.sh --check"
                else
                    refuse "the tree changed since ./build.sh --check last passed" \
                           "The gate validated a different tree than the one you are pushing." \
                           "(No path is newer than the stamp — the change is a deletion, a mode" \
                           "change, or a same-mtime rewrite.)" \
                           "Re-run it:" \
                           "  ./build.sh --check"
                fi
            fi
            ;;
        *)
            # Unknown verdict: warn, do not block. A stamp bug must not strand a
            # push — the preflight above already ran, and blocking on a state we
            # cannot classify would be a worse failure than allowing it.
            echo "${YLW}⚠ gate-stamp returned '${stamp:-<empty>}' — not blocking on it${RST}" >&2
            ;;
    esac
fi

# ── 2b. A live freeze on the target branch holds CODE pushes (order 1176-9vqn) ─
#
# A release freeze used to be announced in ledger prose and enforced by NOTHING.
# MEASURED on yolanda during the v56.9.13.1 cut: a merge carrying a claim event
# that itself read "code held until the all-clear" was followed by a 2476 s gate
# and a push, and every check here passed, because none of them was about a
# freeze. That push was harmless only because it went to windows-next, a branch
# the release gate does not read. The same sequence aimed at linux-next would
# have pushed code into the frozen branch with every check green, and the only
# thing standing between those outcomes was which branch the host happened to be
# on. Nothing in the system knew either way — not the hook, not the land tool,
# not the person.
#
# THE WINDOW IS THE MECHANISM, which is why a discipline rule cannot cover this.
# `./build.sh --check` runs 41 minutes on yolanda and longer on the floor. A
# freeze declared at any point inside that window is invisible to a land that
# checked before it started, and the land pushes on completion without
# re-asking. So the check has to happen AT the push, against origin — a local
# file is only as fresh as the last fetch, which reintroduces the same window
# one layer down.
#
# PLAN-ONLY PUSHES ARE EXEMPT, DELIBERATELY: the plan lane is how coordination
# keeps moving during a cut, and every host used it under the last freeze. The
# exempt set below is the declared cut-freeze policy — hold crates/ and
# scripts/ landings; plan, docs and skills are exempt — not the plan-only
# lane's narrower path set.
#
# THE FETCH-FAILURE TRADE, decided here rather than inherited (the filing row
# left it open on purpose): THIS FAILS OPEN, loudly. The check queries the SAME
# remote the push is about to contact, seconds before it does, so if the query
# cannot reach origin the push will not reach it either — failing closed adds no
# protection in the case it exists to protect against, while making every
# genuinely offline push impossible. The residual exposure is the narrow window
# where ls-remote fails transiently but the push then succeeds; that is bounded
# and recoverable (the cut re-gates), and strictly smaller than stranding work
# on a host that cannot push at all, which is the failure that cost four hours
# in 872-c9nd. The warning names the check so a host that sees it knows the
# freeze was not consulted.
# _freeze_t and _freeze_path_is_exempt come from the ONE shared definition
# (1255-s4im): release-freeze.sh audit, release-preflight and land-queue read
# the same predicate, so the hook and the server-visible audit cannot disagree.
# A tree without the lib (a hermetic fixture copy of this hook) fails STRICT:
# every path is held, so a missing predicate can only tighten a freeze, never
# loosen one. Fixtures that never freeze are unaffected either way.
if [[ -f "$REPO_ROOT/scripts/lib-freeze-paths.sh" ]]; then
    # shellcheck source=../lib-freeze-paths.sh
    . "$REPO_ROOT/scripts/lib-freeze-paths.sh"
else
    _freeze_path_is_exempt() { return 1; }
    _freeze_t() { shift; "$@"; }
fi

enforce_release_freeze() {
    local remote="$1"
    local local_ref local_sha remote_ref remote_sha branch p carries_code rc markers ref rest who when now age
    [[ -n "$REFS" ]] || return 0
    while read -r local_ref local_sha remote_ref remote_sha; do
        [[ -n "$local_ref" ]] || continue
        [[ "$local_sha" =~ ^0+$ ]] && continue
        case "$remote_ref" in refs/heads/*) branch="${remote_ref#refs/heads/}" ;; *) continue ;; esac
        # Only trunk-shaped names can carry a marker; the ref name encodes
        # host and epoch after the branch, so a slash would be ambiguous.
        case "$branch" in */*) continue ;; esac

        # Does this ref carry anything the freeze holds? A push with no usable
        # base cannot be classified, and is treated as code — conservative, and
        # it only matters when the branch is frozen at all.
        carries_code=1
        if [[ ! "$remote_sha" =~ ^0+$ ]] && git cat-file -e "$remote_sha" 2>/dev/null; then
            carries_code=0
            while IFS= read -r p; do
                [[ -n "$p" ]] || continue
                if ! _freeze_path_is_exempt "$p"; then carries_code=1; break; fi
            done < <(git diff --name-only --no-renames "$remote_sha" "$local_sha" -- 2>/dev/null)
        fi
        [[ "$carries_code" -eq 1 ]] || continue

        rc=0
        markers="$(_freeze_t 10 git ls-remote "$remote" "refs/tillandsias/freeze/$branch/*" 2>/dev/null)" || rc=$?
        if [[ "$rc" -ne 0 ]]; then
            echo "${YLW}⚠ release-freeze check could not reach '$remote' (rc=$rc) — NOT blocking on it${RST}" >&2
            echo "  The push below talks to the same remote; if it succeeds, the freeze was never consulted (1176-9vqn)." >&2
            continue
        fi
        [[ -n "$markers" ]] || continue

        ref="$(printf '%s\n' "$markers" | head -1 | cut -f2)"
        rest="${ref#refs/tillandsias/freeze/$branch/}"
        who="${rest%%/*}"; when="${rest##*/}"
        now="$(date -u +%s)"
        case "$when" in ''|*[!0-9]*) age="unknown" ;; *) age="$((now - when))s" ;; esac
        refuse "'$branch' is FROZEN and this push carries code (order 1176-9vqn)" \
               "marker: $ref" \
               "  on:    $remote" \
               "  by:    $who" \
               "  since: $when (age ${age})" \
               "" \
               "A cut is in progress and the release gate reads this branch. Plan-only" \
               "pushes are exempt and still work — that is how coordination keeps moving" \
               "during a cut; split the ledger records out and push those now." \
               "" \
               "The freeze clears itself at the cut's back-merge push. To read it:" \
               "  scripts/release-freeze.sh status $branch" \
               "If you are the coordinator and the cut is done:" \
               "  scripts/release-freeze.sh clear $branch"
    done <<EOF
$REFS
EOF
}

_freeze_remote="origin"
if [[ -n "${1:-}" ]] && git remote 2>/dev/null | grep -qxF -- "$1"; then
    _freeze_remote="$1"
fi
enforce_release_freeze "$_freeze_remote"

# ORDER 1069-5sp4, SECOND HALF — A VALID STAMP CANNOT VOUCH FOR PLAN FRAGMENTS,
# BECAUSE IT DELIBERATELY DOES NOT HASH THEM.
#
# I put this guard in the plan-only lane first and watched my very next
# plan-only push bypass it. The lane is "attempted only when the stamp is
# missing/stale" (its own header), and a plan-only change NEVER staleness the
# stamp — gate-stamp.sh:343 excludes plan/index.d/*.yaml on purpose. So the
# common case is: stamp valid -> accepted here -> lane never consulted -> the
# guard never runs. MEASURED on this host: the push carrying 1070-qi2e and
# 1071-adhj printed one "local gate: preflight clean" line and ZERO
# "plan-only lane" lines.
#
# That is the same composition as the defect itself, one level down, and the
# first fix would have looked correct while firing only in the uncommon case.
#
# So ask here too. The checker is self-scoping — it prints skip:no-new-packets
# and exits 0 when the outgoing diff adds no packet-declaring fragment — so this
# costs a fork on every push and refuses only what it should. Absence is a NOTED
# skip, not a refusal, for the reason recorded in the lane: the branch fires only
# in synthetic repos, and build.sh's fast refusal invokes the checker directly.
if [[ -f scripts/lua/check-scorable-obligation-added.lua ]]; then
    _sc_rc=0; _scorable_obligation_run || _sc_rc=$?
    if [[ "$_sc_rc" -eq 3 ]]; then
        # The CHECKER could not run; the fragments were not judged (doris, msys 2026-12-11).
        echo "${RED}✗ the scorable-obligation check COULD NOT RUN — nothing in this push was judged${RST}" >&2
        echo "$_sc_out" | head -8 | sed 's/^/  /' >&2
        echo "  Your fragments may be fine: do what the lines above say, then push again." >&2
        exit 1
    fi
    if [[ "$_sc_rc" -ne 0 ]]; then
        echo "${RED}✗ a packet in this push has no scorable obligation (977-448j)${RST}" >&2
        echo "$_sc_out" | head -8 | sed 's/^/  /' >&2
        echo "  Name a litmus in verifiable_closure, or say 'unscoreable: <reason>'." >&2
        echo "  NOTE: a valid gate stamp does not cover this — the stamp excludes" >&2
        echo "  plan/index.d/*.yaml by design (930-i6x4), so it never re-ran the check." >&2
        exit 1
    fi
else
    echo "${YLW}note: scripts/lua/check-scorable-obligation-added.lua absent — scorable-obligation check skipped${RST}" >&2
fi


# THE TWO STREAMS ARE CAPTURED SEPARATELY, and that is not tidiness. The first
# version captured `2>&1` into one blob and then tested
# `[[ "$out" == warn:added-test-unreferenced:* ]]`. The guard writes its DETAIL
# to stderr and its VERDICT to stdout, so the blob began with
# "UNREFERENCED TEST ADDED: ..." and the prefix match never fired — the warn
# branch was unreachable and an unreferenced test printed under a GREEN CHECK.
# Observed as-wired on a dry-run push, 2026-09-21, not reasoned about: a
# warning rendered as a pass, in the hook half of the guard whose whole subject
# is a thing that cannot fail reading exactly like a thing that guards.
# A verdict channel is only a channel if nothing else is mixed into it.
# ORDER 2632-fmvu: the guard is Lua since its port, run by the plan binary
# this host resolves. It uses only runner APIs v56.11.30.1 stable carries
# (fs.read/list/exists, proc.run, env.get, log.raw, verdict.emit), so the
# stable binary runs it unchanged — test-added-test-is-referenced.lua's ten
# arms pass with TILLANDSIAS_ADDED_TEST_RUNNER pointed at it. A host with NO
# binary that knows `script run` gets a could-not-run NOTE, never a green
# check: the guard is advisory in its migration phase, so the note costs one
# advisory, and it names itself instead of passing silently.
if [[ -f scripts/lua/check-added-test-is-referenced.lua ]]; then
    _addedtest_plan="$( . scripts/plan-binary-probe.sh 2>/dev/null && resolve_plan_binary 2>/dev/null )" || _addedtest_plan=""
    if [[ -n "$_addedtest_plan" ]] && grep -qx script <<<"$("$_addedtest_plan" capabilities 2>/dev/null)"; then
        _addedtest_err="$(mktemp)"
        _addedtest_out="$(TILLANDSIAS_REPO_ROOT="$REPO_ROOT" "$_addedtest_plan" script run scripts/lua/check-added-test-is-referenced.lua 2>"$_addedtest_err")"
        _addedtest_rc=$?
        _addedtest_detail="$(cat "$_addedtest_err" 2>/dev/null)"
        rm -f "$_addedtest_err"
    else
        _addedtest_out="could-not-run:added-test-referenced:no-plan-binary-with-script-run"
        _addedtest_rc=3
        _addedtest_detail=""
    fi
    case "$_addedtest_rc:$_addedtest_out" in
        0:ok:added-test-referenced:*)
            echo "${GRN}✓ ${_addedtest_out}${RST}" >&2
            ;;
        0:advisory:added-test-unreferenced:*)
            echo "${YLW}⚠ this push adds a test nothing can fail because of (1325-ygq5)${RST}" >&2
            echo "${YLW}  ${_addedtest_out}${RST}" >&2
            printf '%s\n' "$_addedtest_detail" | head -8 | sed 's/^/  /' >&2
            echo "  Run it by hand and it will pass. That pass means nothing." >&2
            ;;
        1:refused:added-test-referenced:git-could-not-run)
            # 2768-ys8s: git did not run (missing, timed out, killed), so the
            # guard has NO answer. Before common.proc this printed ok.
            TILLANDSIAS_HOOK_DECIDER="added-test-is-referenced" \
            refuse "the added-test reference check could not run git, so it has no answer (2768-ys8s): ${_addedtest_out}" \
                   "$(printf '%s' "$_addedtest_detail" | head -6)" \
                   "Make git runnable for the hook (PATH, timeout), then push again."
            ;;
        3:could-not-run:*)
            echo "${YLW}note: ${_addedtest_out} — added-test reference check not asked (rebuild: cargo build --release -p tillandsias-plan)${RST}" >&2
            ;;
        *)
            TILLANDSIAS_HOOK_DECIDER="added-test-is-referenced" \
            refuse "this push adds a test nothing can fail because of (1325-ygq5): ${_addedtest_out:-<no verdict line>}" \
                   "$(printf '%s' "$_addedtest_detail" | head -6)" \
                   "Wire it, or declare it in scripts/unreferenced-grandfathered.txt with a reason."
            ;;
    esac
else
    echo "${YLW}note: scripts/lua/check-added-test-is-referenced.lua absent — added-test reference check skipped${RST}" >&2
fi

# ORDER 1434-vm7g. Native clippy -D warnings on the Windows tray. It lives HERE
# because this hook is the one gate git runs natively on a Windows host:
# ./build.sh re-execs inside the WSL2 builder, where the crate compiles its
# Linux stubs, so a build.sh step would skip forever there. The checker skips
# by name off Windows and when the change does not touch the crate. A
# could-not-run (no cargo) is noted, not refused: a host without a toolchain
# cannot have built the change it is pushing either.
if [[ -f scripts/lua/check-windows-tray-clippy.lua ]]; then
    # ORDER 2203-wclp: the checker is the Lua port, run by the plan binary. No
    # runnable plan binary is a could-not-run (rc 3), noted like a missing cargo.
    _wtc_plan="$( . scripts/plan-binary-probe.sh 2>/dev/null && resolve_plan_binary 2>/dev/null )" || _wtc_plan=""
    if [[ -n "$_wtc_plan" ]]; then
        _wtc_out="$("$_wtc_plan" script run scripts/lua/check-windows-tray-clippy.lua 2>&1)"
        _wtc_rc=$?
    else
        _wtc_out="could-not-run:windows-tray-clippy:no-plan-binary"
        _wtc_rc=3
    fi
    _wtc_verdict="$(printf '%s\n' "$_wtc_out" | tail -1)"
    case "$_wtc_rc:$_wtc_verdict" in
        0:ok:*) echo "${GRN}✓ ${_wtc_verdict}${RST}" >&2 ;;
        0:skip:*) ;;
        3:*) echo "${YLW}note: ${_wtc_verdict}${RST}" >&2 ;;
        *)
            TILLANDSIAS_HOOK_DECIDER="windows-tray-clippy" \
            refuse "native clippy -D warnings refuses the Windows tray (1434-vm7g): ${_wtc_verdict:-<no verdict line>}" \
                   "$(printf '%s\n' "$_wtc_out" | head -8)" \
                   "Fix each site; cargo clippy -p tillandsias-windows-tray --all-targets -- -D warnings reproduces it."
            ;;
    esac
fi
# ORDER 1577-g96z — A WORK PUSH IS TOLD WHAT IT OWES. On a work/<order> push,
# a change that is DUE to a carried obligation (methodology/convergence.yaml
# carried_obligations) and neither pays an item nor carries a Carried-Waiver
# trailer is REFUSED here (2194-cspr; it was one warn line until 2026-11-22), naming the offered
# item and the waiver line, because the land queue refuses the same silence at
# landing an hour later. Outside the work lane it is not run at all.
if [[ "$WORK_REF_LANE" == "1" && -f scripts/lua/check-carried-obligations.lua ]]; then
    _co_plan="$( . scripts/plan-binary-probe.sh 2>/dev/null && resolve_plan_binary 2>/dev/null )" || _co_plan=""
    if [[ -n "$_co_plan" ]] && grep -qx script <<<"$("$_co_plan" capabilities 2>/dev/null)"; then
        _co_out="$("$_co_plan" script run scripts/lua/check-carried-obligations.lua 2>"${TMPDIR:-/tmp}/carried-obligations.$$.err")" || true
        _co_err="$(cat "${TMPDIR:-/tmp}/carried-obligations.$$.err" 2>/dev/null)"; rm -f "${TMPDIR:-/tmp}/carried-obligations.$$.err"
        while IFS= read -r _co_line; do
            case "$_co_line" in
                carried:*:due:*)
                    # ORDER 2194-cspr (coordinator 2026-11-22): REFUSED HERE, not
                    # warned. `refuse` degrades to a warning on the work lane, so a
                    # carried-silent change was pushed, queued, and evicted by the
                    # land queue's --landing check an hour later: about 8 gate
                    # slots in one day. The remedy costs one commit, so the author
                    # gets it now. `due:` is printed only when the change neither
                    # pays an item nor carries a waiver git can read.
                    echo "" >&2
                    echo "${RED}✗ pre-push refused: ${_co_line} — this change touches the backlog's area and neither pays an item nor waives (1577-g96z, 2194-cspr)${RST}" >&2
                    grep -E '^    |^Carried-Waiver:' <<<"$_co_err" | sed 's/^/  /' >&2
                    echo "  why: the land queue evicts a carried-silent change at --landing, after it has waited its turn" >&2
                    echo "  remedy: port the offered item, or add the Carried-Waiver line above to the LAST paragraph of a commit message (git reads trailers only there), then push again" >&2
                    echo "" >&2
                    exit 1 ;;
            esac
        done <<<"$_co_out"
    fi
fi
# ORDER 1352-qbrd — THE TRAILER STATES WHAT THE HOOK SAW. It used to be an
# UNCONDITIONAL "preflight clean, ./build.sh --check current for this tree",
# reached on a work ref after every red decider had degraded to a warn and
# returned — so the tail of a push log, the one line most likely to be read
# alone, asserted exactly the state it had just denied (macneo 2026-09-22: a
# `warn:pre-push:… tree changed since ./build.sh --check last passed` on line
# 5, the green claim on the last line, and a report one step from saying the
# push was clean). The claim is now made only when it is true — no decider
# warned AND gate-stamp.sh verify answered ok:gate-fresh — and otherwise the
# trailer names the warned deciders and the stamp verdict it read, the same
# words `bash scripts/gate-stamp.sh verify` prints (the two must not disagree).
_trailer_stamp="${stamp:-unknown:gate-stamp-not-read}"
if [[ "$_PREPUSH_WARNED" -gt 0 ]]; then
    echo "${YLW}⚠ work-ref lane: ${_PREPUSH_WARNED} decider(s) warned (${_PREPUSH_WARNED_NAMES}), gate-stamp ${_trailer_stamp} — NOT a clean gate; the landing queue gates this on arrival${RST}" >&2
elif [[ "$_trailer_stamp" != "ok:gate-fresh" ]]; then
    echo "${YLW}⚠ local gate: no decider refused, gate-stamp ${_trailer_stamp} — ./build.sh --check is NOT confirmed current for this tree${RST}" >&2
else
    echo "${GRN}✓ local gate: preflight clean, gate-stamp ok:gate-fresh — ./build.sh --check current for this tree${RST}" >&2
fi
exit 0
