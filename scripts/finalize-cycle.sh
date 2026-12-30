#!/usr/bin/env bash
# finalize-cycle.sh — the whole Finalization sequence as ONE command.
#
# ORDER 997-pdgf, the first remedy the token-consciousness directive produced,
# and it is NOT one of the two the operator named. It came from a MEASUREMENT
# rather than an opinion: lenovinha-silverblue reported finalization as the
# expensive-by-repetition step — `record` refusing twice because the boundary
# was verified at the old HEAD, the guard's `verify` needing a STATE_DIR that
# lives behind a pointer file, and the real sequence running verify, record,
# commit, land, verify again, self. FOUR EXTRA EXCHANGES, all mechanical.
# macuahuitl corroborated it independently, having fumbled the STATE_DIR
# argument itself — passing the POINTER FILE instead of the directory it names,
# reading the resulting `boundary-state-missing` as the state being GONE, and
# nearly reporting that the cycle could not attest.
#
# IT COSTS EXCHANGES RATHER THAN SECONDS. That is the distinction
# context_cost_metrics.step_repetition exists to catch: the expensive step is
# rarely the slow one, it is the one paid many times — every cycle, every host.
#
# WHY THIS REMEDY AND NOT /compact OR /clear. This one is MECHANICAL and
# LOSSLESS: it removes exchanges without discarding anything a cycle might need.
# The context-discarding remedies remain candidates, unadopted, pending data and
# fleet agreement (methodology context_cost_metrics.candidate_remedies_NOT_ADOPTED).
#
# COMPOSES, NEVER REIMPLEMENTS. Every step below is the same command a host runs
# by hand today, in the same order, with the same verdicts. This script resolves
# the STATE_DIR — the one fumble that cost two hosts an exchange each — and
# refuses at the first failure. It weakens no proof: the marker is still emitted
# by `mo-full-attest.lua self`, which verifies remote convergence itself.
#
# usage: scripts/finalize-cycle.sh <branch> [commit-message-file]
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT" || { echo "MO-FULL: FAIL cannot cd to repo root" >&2; exit 1; }

case "${1:-}" in
    -h|--help|help)
        cat <<'USAGE'
usage: scripts/finalize-cycle.sh [branch] [commit-message-file]

The whole Finalization sequence as one command (997-pdgf): verify boundary,
record the attestation, commit the ledger, land (gate + push + prove), re-verify,
emit the terminal marker. Refuses at the first failure and never emits a marker
after one.

Run it only when the cycle's work is ALREADY COMMITTED — the first boundary
verify refuses an uncommitted tree, which is the exit contract, not a bug.
USAGE
        exit 0 ;;
esac

BRANCH="${1:-$(git symbolic-ref --short HEAD 2>/dev/null)}"
[ -n "$BRANCH" ] || { echo "MO-FULL: FAIL no branch" >&2; exit 1; }

# THE FUMBLE THIS SCRIPT EXISTS FOR. $GIT_DIR/boundary-state is a POINTER FILE
# containing the path of the state DIRECTORY — not the directory itself. Passing
# the pointer to the guard yields `blocked:boundary-state-missing:<the path it
# names>`, which reads as "the state is gone" and is not.
_state_dir() {
    local ptr; ptr="$(git rev-parse --git-dir 2>/dev/null)/boundary-state"
    [ -r "$ptr" ] || return 1
    local dir; dir="$(cat "$ptr" 2>/dev/null)"
    [ -n "$dir" ] && [ -d "$dir" ] || return 1
    printf '%s' "$dir"
}

# ORDER 1504-4tty (1247-amcu): every refused:finalize:* verdict says the rule
# that refused and what clears it, in the fleet's why/remedy shape.
_afford() { printf '  why: %s\n  remedy: %s\n' "$1" "$2" >&2; }
_step() { printf 'finalize: %s\n' "$1"; }
# 2779-h9hn: the attestation runs as Lua (scripts/lua/mo-full-attest.lua)
# through the one launcher. A runner that cannot run answers
# could-not-run:lua-host:... at rc 3, which every caller below already
# treats as a failure.
_mofull() { ( . scripts/plan-binary-probe.sh && plan_lua_run scripts/lua/mo-full-attest.lua -- "$@" ); }

# 2925-winj: the boundary guard is Lua too; a runner that cannot run is a failed verify.
_guard() { ( . scripts/plan-binary-probe.sh && plan_lua_run scripts/lua/worktree-boundary-guard.lua -- "$@" ); }

SD="$(_state_dir)" || {
    _afford "this cycle never took a startup boundary snapshot, so nothing records what the tree looked like before its work" "report this cycle as landed but unattested; next cycle run tillandsias-plan script run scripts/lua/worktree-boundary-guard.lua snapshot <dir> at Start Of Cycle, BEFORE any write"
    echo "refused:finalize:no-boundary-state — the cycle never snapshotted a startup boundary, so it cannot attest. Run the guard's snapshot at Start Of Cycle." >&2
    exit 2
}

_step "verify boundary at the work head"
_guard verify "$SD" || {
    _afford "the tree no longer matches the startup boundary snapshot, so this cycle cannot prove it wrote only what it committed" "run git status: commit this cycle's own changes (or remove files it did not mean to write), then re-run scripts/finalize-cycle.sh. Never re-snapshot to pass: that compares the tree against itself"
    echo "refused:finalize:boundary-verify-failed — resolve by hand; do NOT re-snapshot to make this pass, which compares a tree against itself." >&2
    exit 3
}

# ── ORDER 1115-srfr: WHAT IS THIS HOST STILL HOLDING? ───────────────────────
#
# Claims are cycle-scoped — a host claims one session's slice, not the packet —
# so a claim still held by THIS host at ITS OWN finalization is unreleased by
# definition. There is nothing to adjudicate: the host either finishes it or
# releases it, and it is the only party that knows which.
#
# WHY THE EXISTING SWEEP DOES NOT COVER IT. check-stranded-in-progress.sh is a
# FLEET sweep for a COORDINATOR: `STRANDED_HOURS` defaults to 8 and it carries
# no host filter at all. Its advisory-never-a-gate discipline is right for what
# it does, because a packet legitimately in flight is indistinguishable from
# one abandoned an hour ago. This question is different and needs no judgement,
# and the aging is what makes the sweep unable to serve as the fix: both
# instances that produced this check (1071-adhj ~24h, 1063-nraf ~20h, the same
# host, one day) would have surfaced eight hours later on someone else's
# screen, when the exiting host could have resolved either in one command.
#
# ADVISORY ON PURPOSE, FOR NOW. This script runs on every host, and turning it
# into a new refusal is a fleet decision rather than this order's to take
# (1115-srfr criterion 3). If a host strands a claim again WITH this report in
# place, that is the evidence for escalating — and the escalation is a refusal
# naming the release command, since releasing at that point is always correct.
#
# ZERO HELD CLAIMS PRINTS AN AFFIRMATIVE LINE, never silence: silence is
# indistinguishable from the check not running, which is the failure mode this
# whole stretch of orders keeps meeting.
# PLACED BEFORE EVERY REFUSABLE STEP, AND THAT POSITION IS THE POINT. It first
# landed just above "derive the terminal marker", at the very end — and on its
# own first real run this script refused at `record` (a 1110-4v4h false
# negative) and the report never executed at all. A cycle that refuses is still
# a cycle that is ENDING, and it is exactly the cycle most likely to leave a
# claim behind, because its author is now debugging a refusal instead of
# finishing an exit. A check that only runs on the happy path cannot see the
# case it exists for.
_step "report claims this host still holds"
{ _rhc_plan="$(. scripts/plan-binary-probe.sh && resolve_plan_binary)" \
    && "$_rhc_plan" script run scripts/lua/report-held-claims.lua; } \
    || echo "skip:cycle-claims:could-not-run — no runnable tillandsias-plan, or the report itself failed"

# ORDER MATTERS AND I GOT IT WRONG THE FIRST TIME. `record` attests the WORK
# head and REFUSES unless that head is already durably on the remote — so the
# work must LAND BEFORE the record, not after. My first composition ran
# verify->record->commit->land and refused at `record` with "local HEAD ... is
# not durably on origin/<branch>". The refusal was correct and the script was
# wrong; it caught its own author on first use, which is why it was run against
# a real cycle before being trusted.
_step "land the work head (gate + push + prove)"
scripts/land-on-platform-branch.sh "$BRANCH" 4 || {
    _afford "the gate, push or remote proof for the work head failed, so the work is not durably on the remote and no marker may follow it" "read the land-on-platform-branch output above (a red gate, a rejected or diverged push, or a credential verdict), fix that cause, then re-run scripts/finalize-cycle.sh"
    echo "refused:finalize:work-land-failed — the marker is NOT emitted; a marker may never follow an unpushed commit." >&2
    exit 6
}

_step "re-verify boundary after landing"
_guard verify "$SD" || {
    _afford "landing changed the tree beyond the startup boundary, so the landed head cannot be attested" "run git status to see what landing wrote; commit it if it is this cycle's, then re-run scripts/finalize-cycle.sh"
    echo "refused:finalize:boundary-verify-failed-post-land" >&2; exit 3; }

_step "record the attestation (attests the now-landed WORK head)"
rec="$(_mofull record 2>&1)"; rc=$?
printf '%s\n' "$rec"
# ACCEPT BOTH DISPOSITIONS. This tested `^MO-FULL: COMPLETE` only, so a BLOCKED
# cycle — a documented, first-class terminal disposition (meta-orchestration
# SKILL.md:115, and mo-full-attest.lua:258 validates it explicitly) — was reported
# as `record-failed` AFTER `record` had already appended a perfectly good ledger
# line. MEASURED on macuahuitl 2026-09-06T06:44:49Z: rc=0, the line written, and
# finalize refused anyway, leaving the ledger DIRTY with an unrecorded
# attestation. The operator's next move is to re-run `record` by hand, which
# appends a DUPLICATE line for the same head — which is exactly what happened.
#
# So a blocked cycle could never complete its exit contract through this script,
# and the failure mode punished the honest disposition: a cycle willing to say it
# was blocked could not attest, while a cycle claiming COMPLETE sailed through.
[ "$rc" -eq 0 ] && grep -qE <<<"$rec" '^MO-FULL: (COMPLETE|BLOCKED)' || {
    _afford "mo-full-attest.lua record did not report MO-FULL: COMPLETE or BLOCKED, so no attestation line is proven written" "read the record output printed above. Before any re-run, check git status plan/mo-full-attestations.d: if a line for this head is already there, commit it instead of recording again (a second record appends a duplicate)"
    echo "refused:finalize:record-failed — the ledger line was not written; do NOT emit a marker." >&2
    exit 4
}

# `git diff` CANNOT SEE AN UNTRACKED FILE, and a host's FIRST attestation is
# always untracked. MEASURED on macneo 2026-09-06, its first ever MO-FULL:
#
#   git ls-files --error-unmatch <this host>.md  ->  1 (not tracked)
#   git diff --name-only -- plan/mo-full-attestations.d  ->  0 lines, BLIND
#   git status --porcelain -- plan/mo-full-attestations.d ->  1 line, sees it
#   lenovinha.md, tracked, positive control              ->  0 (tracked)
#
# So the record was WRITTEN, `git diff --quiet` reported nothing to commit, the
# commit was skipped, and this script's own post-record boundary verify then
# refused on the file this script had just written:
#   cmp: EOF on <boundary>/startup/status.z
#   refused:finalize:boundary-verify-failed-post-record
#
# Every EXISTING host is invisible to this — their file is already tracked, so
# `git diff` sees the append and commits it. Only a host attesting for the
# FIRST time is affected, which is why it survived this long. It is order
# 1080-4deb's shape exactly: the write landed in a real place, the reader
# consulted a different place, and the answer looked correct.
#
# `git status --porcelain` sees tracked modifications AND untracked files.
if [ -n "$(git status --porcelain -- plan/mo-full-attestations.d 2>/dev/null)" ]; then
    _step "commit the ledger record"
    if [ -n "${2:-}" ] && [ -r "${2}" ]; then
        git add plan/mo-full-attestations.d && git commit -q -F "$2" || {
            _afford "git could not commit the attestation record, so it cannot be landed" "run git status and git commit by hand to see git's error (a hook refusal or missing identity), fix it, then re-run scripts/finalize-cycle.sh"
            echo "refused:finalize:commit-failed" >&2; exit 5; }
    else
        git add plan/mo-full-attestations.d && git commit -q -m "record(mo-full): attest ${BRANCH} cycle" || {
            _afford "git could not commit the attestation record, so it cannot be landed" "run git status and git commit by hand to see git's error (a hook refusal or missing identity), fix it, then re-run scripts/finalize-cycle.sh"
            echo "refused:finalize:commit-failed" >&2; exit 5; }
    fi
fi

_step "land the ledger record"
scripts/land-on-platform-branch.sh "$BRANCH" 4 || {
    _afford "the attestation record is committed but its push failed, so it is not on the remote and no marker may follow" "read the land-on-platform-branch output above, fix that cause, then re-run scripts/finalize-cycle.sh; it is safe to re-run"
    echo "refused:finalize:ledger-land-failed — the record is committed but unpushed; do NOT emit a marker." >&2
    exit 6
}

_step "re-verify boundary at the head containing the record"
_guard verify "$SD" || {
    _afford "committing the record left the tree differing from the startup boundary" "run git status: something beyond the attestation file changed; commit or remove it, then re-run scripts/finalize-cycle.sh"
    echo "refused:finalize:boundary-verify-failed-post-record" >&2; exit 3; }

# ORDER 829-dkuc: the context-proxy emit (997-pdgf) that used to sit here read
# TILLANDSIAS_TRANSCRIPT, which nothing anywhere ever assigned or documented —
# the "collects itself rather than depending on anyone remembering" intent was
# never wired to a setter, so this block was a permanent no-op. Removed rather
# than left as dead ceremony; `tillandsias-plan metrics-emit context` (was cycle-metrics.sh --emit-context, 2804-rvnj) is still
# available for a caller that has an actual transcript path to pass it.

_step "derive the terminal marker"
# The stdout contract is the .sh's: stdout carries ONLY the MO-FULL line (the
# marker, or `MO-FULL: FAIL ...`), which the cycle emits verbatim as its final
# line. The Lua writes that line to stderr and its verdict to stdout, so the
# streams are re-sorted here: MO-FULL lines to stdout, everything else
# (notes, the verdict) to stderr. Exit code is self's own (0, 1, 2, or 3).
self_out="$(_mofull self 2>&1)"; self_rc=$?
while IFS= read -r line; do
    case "$line" in
        "MO-FULL: "*) printf '%s\n' "$line" ;;
        *) printf '%s\n' "$line" >&2 ;;
    esac
done <<<"$self_out"
exit "$self_rc"
