#!/usr/bin/env bash
# pre-push-version-guard.sh — Guard against invalid VERSION modifications
# @trace spec:versioning
#
# Purpose: Prevent pushes that modify VERSION file to non-main branches or
# warn users before pushing VERSION changes without spec-cheatsheet binding.
#
# This hook runs during `git push` and checks:
# 1. If VERSION was modified, only allow push to main branch
# 2. If VERSION was modified, emit advisory about spec-cheatsheet binding
#
# Philosophy: Loose guard. The hook can be bypassed with --no-verify, but
# emits warnings to guide users toward correct workflow.
#
# Usage:
#   Installed as .git/hooks/pre-push (via scripts/install-hooks.sh)
#   Or run manually: bash scripts/hooks/pre-push-version-guard.sh <remote> <url>

set -uo pipefail

# Git pre-push receives remote name and URL as arguments
# remote="${1:-}"
# url="${2:-}"

REPO_ROOT="$(git rev-parse --show-toplevel 2>/dev/null)" || exit 0
VERSION_FILE="$REPO_ROOT/VERSION"

# Determine push target branch
branch="$(git symbolic-ref --short HEAD 2>/dev/null)" || {
    # Detached HEAD — allow push (rare)
    exit 0
}

# DOES THIS PUSH MODIFY VERSION?
#
# The original test was `VERSION != main:VERSION`, which is not the same
# question and made the guard unusable. Between releases, linux-next legitimately
# carries a VERSION ahead of main — main only catches up when a release lands —
# so that test refused EVERY linux-next push. It went unnoticed for months only
# because .git/hooks/ was empty and the hook never ran; the day it was installed
# (2026-08-03) it blocked the first push it saw, on commits that never touched
# VERSION.
#
# That failure mode is worse than no guard: a check that must be bypassed on
# every push trains `--no-verify`, and `--no-verify` also skips the local gate
# that is now the trunk's only protection. A guard has to be right to be obeyed.
#
# The real question is whether the COMMITS BEING PUSHED change VERSION. Git hands
# the ref list on stdin as "<local ref> <local sha> <remote ref> <remote sha>";
# when stdin is unavailable we fall back to @{upstream}..HEAD, and if neither is
# available we allow rather than guess.
version_touched=false
ranges=""
target_versions=""
if [[ ! -t 0 ]]; then
    while read -r _lref lsha _rref rsha; do
        [[ -n "${lsha:-}" ]] || continue
        # deletion
        [[ "$lsha" =~ ^0+$ ]] && continue
        if [[ "${rsha:-}" =~ ^0+$ || -z "${rsha:-}" ]]; then
            # New remote branch: compare against its merge-base with origin/HEAD
            base="$(git merge-base "$lsha" origin/main 2>/dev/null)" || base=""
            [[ -n "$base" ]] && ranges+="$base..$lsha "
        else
            ranges+="$rsha..$lsha "
            _tv="$(git show "$rsha:VERSION" 2>/dev/null)" || _tv=""
            [[ -n "$_tv" ]] && target_versions+="$_tv "
        fi
    done
fi
if [[ -z "$ranges" ]]; then
    upstream="$(git rev-parse --abbrev-ref '@{upstream}' 2>/dev/null)" || upstream=""
    [[ -n "$upstream" ]] && ranges="$upstream..HEAD"
fi
# NEVER pipe a potentially large `git diff` into `grep -q` while `pipefail`
# is set (702-pwhc, measured 2026-08-13). `grep -q` exits the instant it
# matches; git is then killed by SIGPIPE and reports 141; `pipefail` promotes
# that to the PIPELINE's status, so the `if` reads FALSE precisely BECAUSE the
# match was found early. The guard then fails OPEN.
#
# It is a diff-SIZE race, not a policy: measured on this repo, range
# origin/osx-next..HEAD (64 files) -> rc=0, guard correctly refuses; range
# 1496e89f..HEAD (445 files) -> rc=141, guard silently allows. So the guard
# stopped working exactly where it matters most — the large, cross-branch
# merges that are the only way a foreign VERSION arrives in the first place.
# It let this host push a divergent VERSION to a new branch while refusing the
# identical content to osx-next minutes earlier.
#
# Fixed by removing the pipe from the decision entirely: capture the file list,
# then match it with shell pattern matching. No subprocess can be signalled,
# so the verdict cannot depend on how much git had written when grep returned.
for r in $ranges; do
    range_files="$(git diff --name-only "$r" 2>/dev/null)" || range_files=""
    case $'\n'"$range_files"$'\n' in
        *$'\n'VERSION$'\n'*)
            version_touched=true
            break
            ;;
    esac
done

current_version="$(cat "$VERSION_FILE" 2>/dev/null)" || exit 0
main_version="$(git show origin/main:VERSION 2>/dev/null || git show main:VERSION 2>/dev/null)" || main_version=""

# TWO LEGITIMATE VERSION CHANGES OFF main. Both were discovered by this guard
# deadlocking the v0.4.260804.1 release on 2026-08-04, and both must be allowed
# or the only way to release is `--no-verify` — which also disables the local
# gate that replaced push CI.
#
#   1. SYNC-FORWARD. After a release, main carries the new VERSION and the
#      integration branch does not. scripts/release-preflight.sh then refuses
#      that branch for monotonicity ("VERSION is LESS than latest release"), so
#      merging main back is REQUIRED, not optional. The resulting VERSION equals
#      main's — it is a catch-up, not a divergent bump.
#
#   2. THE RELEASE BUMP BRANCH itself. main is PR-only, so the bump lands on a
#      short-lived branch first. There VERSION deliberately differs from main,
#      because proposing the new value is the branch's entire purpose.
#
# What stays refused is the case the guard was written for: an ordinary work
# branch quietly carrying a VERSION different from main's.
#   3. INTEGRATION-BRANCH CATCH-UP (order 643-64bx, 2026-08-13). The topology is
#      three tiers, not two: platform branches (windows-next/osx-next) merge
#      origin/linux-next, and methodology `pull_merge_cadence.pre_push_gate`
#      REQUIRES that merge before every non-linux-next push. Between releases
#      linux-next legitimately runs ahead of main — the very case documented
#      above — so a platform branch inherits a VERSION that is neither main's
#      nor its own decision, and the guard refused it. The required merge could
#      therefore make a branch permanently unpushable, which is how this fired
#      on windows-next on 2026-08-13.
#      Equality with the integration branch is a catch-up for exactly the reason
#      equality with main is: the branch is ACCEPTING a value decided elsewhere,
#      not proposing one. Operator ruling the same day: a platform host does not
#      own the release; the linux host does. So this exception permits only
#      EQUALITY — a platform branch carrying a VERSION of its own, ahead of both
#      main and linux-next, stays refused, because that is a release decision
#      taken by a host that does not own it.
version_sync_forward=false
if [[ -n "$main_version" && "$current_version" == "$main_version" ]]; then
    version_sync_forward=true
fi
integration_version="$(git show origin/linux-next:VERSION 2>/dev/null || git show linux-next:VERSION 2>/dev/null)" || integration_version=""
if [[ -n "$integration_version" && "$current_version" == "$integration_version" ]]; then
    version_sync_forward=true
fi
#   4. RELEASE-TAG CATCH-UP (2026-08-31, daily-channel day one). A daily/
#      prerelease release is cut from a release/version-bump-* branch, so the
#      TAG carries the new VERSION while main does not — and preflight's
#      monotonicity then REQUIRES the integration branch to catch up to the
#      tag it carries, while exceptions 1-3 only recognize catch-ups to main
#      or linux-next. The two guards deadlocked every host that fetched the
#      daily tag (lenovinha, then macuahuitl, within the hour). Equality with
#      the version of a PUBLISHED tag reachable from HEAD is a catch-up for
#      exactly the reason equality with main is: the value was decided by the
#      release that published the tag, not proposed by this push. A VERSION
#      ahead of every tag the branch carries stays refused.
release_tag_version=""
latest_reachable_tag="$(git tag -l 'v*' --merged HEAD --sort=-version:refname 2>/dev/null | head -1)" || latest_reachable_tag=""
[[ -n "$latest_reachable_tag" ]] && release_tag_version="${latest_reachable_tag#v}"
if [[ -n "$release_tag_version" && "$current_version" == "$release_tag_version" ]]; then
    version_sync_forward=true
fi

#   5. MONOTONIC LOCAL BUILD BUMP (order 643-64bx; operator ruling 2026-09-17:
#      "YEAR_FROM_EPOCH.MONTH.DAY.LOCAL_BUILD_NUMBER … +1 whichever is the
#      largest, monotonic increments always"). A local build's counter bump is
#      a CRDT-style monotonic counter, not a release decision, so it may travel
#      on any branch — but ONLY when all three hold, and each is checked:
#        - WELL-FORMED: four numeric fields, month 1-12, day 1-31, build >= 1;
#        - STRICTLY GREATER than every reference this push can see: the target
#          ref's previous VERSION, origin/linux-next, origin/main, and the newest
#          release tag reachable from HEAD (a lower or equal value is a
#          regression or a replay, and stays refused);
#        - ISOLATED (702-eusw): every NON-MERGE commit in the pushed range that
#          changes VERSION changes only VERSION and its Cargo companions.
#      This supersedes the 2026-08-13 reading that a platform branch's own bump
#      must be refused; the release identity is still main's, and main still
#      moves only by PR.
_vg_wellformed() { # well-formed epoch-CalVer?
    [[ "$1" =~ ^([0-9]+)\.([0-9]+)\.([0-9]+)\.([0-9]+)$ ]] || return 1
    local m=$((10#${BASH_REMATCH[2]})) d=$((10#${BASH_REMATCH[3]})) b=$((10#${BASH_REMATCH[4]}))
    (( m >= 1 && m <= 12 && d >= 1 && d <= 31 && b >= 1 ))
}
_vg_greater() { # $1 > $2, numerically field by field (both well-formed)
    local IFS=. a b i
    read -r -a a <<<"$1"; read -r -a b <<<"$2"
    for i in 0 1 2 3; do
        (( 10#${a[i]} > 10#${b[i]} )) && return 0
        (( 10#${a[i]} < 10#${b[i]} )) && return 1
    done
    return 1
}
monotonic_bump=false
monotonic_why=""
if [[ "$version_touched" == true && "$version_sync_forward" == false ]]; then
    if ! _vg_wellformed "$current_version"; then
        monotonic_why="VERSION '$current_version' is not a well-formed YEAR_FROM_EPOCH.MONTH.DAY.BUILD"
    else
        monotonic_bump=true
        for _ref in $target_versions "$integration_version" "$main_version" "$release_tag_version"; do
            [[ -n "$_ref" ]] || continue
            _vg_wellformed "$_ref" || continue   # a legacy-shaped reference cannot order against this one
            if ! _vg_greater "$current_version" "$_ref"; then
                monotonic_bump=false
                monotonic_why="VERSION $current_version is not strictly greater than $_ref"
                break
            fi
        done
        if [[ "$monotonic_bump" == true ]]; then
            for r in $ranges; do
                for _c in $(git rev-list --no-merges "$r" -- VERSION 2>/dev/null); do
                    _cf="$(git diff-tree --no-commit-id --name-only -r "$_c" 2>/dev/null)"
                    while IFS= read -r _f; do
                        case "$_f" in
                            ''|VERSION|Cargo.lock|Cargo.toml|crates/*/Cargo.toml) ;;
                            *) monotonic_bump=false
                               monotonic_why="commit ${_c:0:12} changes VERSION alongside $_f (702-eusw: a bump lands alone)"
                               break 3 ;;
                        esac
                    done <<<"$_cf"
                done
            done
        fi
    fi
fi
[[ "$monotonic_bump" == true ]] && version_sync_forward=true

version_bump_branch=false
case "$branch" in
    release/version-bump-*) version_bump_branch=true ;;
esac

if [[ "$version_touched" == true && "$version_sync_forward" == false \
      && "$version_bump_branch" == false ]]; then
    # Check if we're pushing to main
    if [[ "$branch" != "main" ]]; then
        echo "" >&2
        echo "⚠ Pre-push guard: VERSION modified on non-main branch '$branch'" >&2
        echo "" >&2
        echo "  Current VERSION: $current_version" >&2
        echo "  Main VERSION:    $main_version" >&2
        [[ -n "$monotonic_why" ]] && echo "  Not a monotonic build bump: $monotonic_why" >&2
        echo "" >&2
        echo "  The commits being pushed CHANGE VERSION. That belongs on main," >&2
        echo "  which is where a release bump lands." >&2
        echo "  A local build bump pushes when it is well-formed, strictly greater than" >&2
        echo "  every reference (target, linux-next, main, newest tag), and committed" >&2
        echo "  ALONE (VERSION + Cargo files). Otherwise drop the VERSION change from" >&2
        echo "  these commits. Do not reach for --no-verify: it also skips the gate." >&2
        echo "" >&2
        exit 1
    fi

    # We're pushing to main with VERSION change — emit advisory
    echo "" >&2
    echo "ℹ Pre-push notice: VERSION was modified on main branch" >&2
    echo "  Before releasing, ensure:" >&2
    echo "    1. All specs have @trace annotations in code" >&2
    echo "    2. All specs reference cheatsheets via 'Sources of Truth'" >&2
    echo "    3. Run: tillandsias-plan script run scripts/lua/validate-spec-cheatsheet-binding.lua" >&2
    echo "" >&2
fi

# No "have you run local CI?" reminder here any more. Asking the operator whether
# they ran the checks IS the prompt-dependent enforcement this project ruled out,
# and it was never load-bearing — a reminder cannot fail a push. That question is
# now ANSWERED, not asked, by pre-push-local-gate.sh, which verifies the gate
# stamp and refuses when ./build.sh --check has not run against this tree.

exit 0
