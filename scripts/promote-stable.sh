#!/usr/bin/env bash
# @trace spec:ci-release
# promote-stable.sh — promote a vetted daily release to the STABLE channel.
# Plan order 305 (stable-release-channel).
#
# Dailies are published as PRE-releases (release.yml), so the README's
# /releases/latest/download/... install URLs resolve to the newest
# NON-prerelease — i.e. whatever this script last promoted. Promotion:
#   1. requires curl-install e2e PASS evidence for the tag in plan/
#      (the operator-owned gate; --force overrides with a loud record),
#   2. flips the release to prerelease=false and marks it "latest",
#   3. moves the annotated `stable` git tag to the release commit,
#   It does NOT deploy anything else. The observatorium used to follow the
#   channel through a deploy branch here (1798-khw6, step 4); operator ruling
#   2026-11-09 (order 2066-obsv): no auto-deploy anywhere. Publishing it is a
#   separate, manual act: observatorium/site/publish.mjs <tag>, a hand push and
#   `npm run deploy` by the operator.
# DEMOTING A MISTAKEN PROMOTION IS NOT ONE COMMAND, and this comment used to
# claim it was (`gh release edit <tag> --prerelease`). Measured false on
# 2026-08-23: that sets prerelease=true and /releases/latest GOES ON SERVING THE
# DEMOTED TAG, because GitHub's `make_latest` is sticky — it is not recomputed
# from "newest non-prerelease by date" just because the current holder became a
# prerelease. DEMOTION IS NOT THE INVERSE OF PROMOTION ON THE GITHUB API.
# Do not hand-run the steps: use the subcommand, which performs them in order
# and then VERIFIES by re-reading /releases/latest instead of assuming.
#   scripts/promote-stable.sh demote <mistaken-tag> --to <intended-tag>
# Order 864-mk2p.
#
# Output grammar (last line, falsifiable):
#   ^promoted:v[0-9][A-Za-z0-9.\-]*$              promotion happened
#   ^would-promote:v[0-9][A-Za-z0-9.\-]*$         --dry-run, gates all passed
#   ^demoted:<mistaken>:latest-now:<intended>$    demotion happened AND verified
#   ^would-demote:<mistaken>:latest-would-be:<intended>$   --dry-run
#   ^verified:stable-tag:<sha>$                   step 3 landed on origin (1061-zd83)
#   ^website-update:enqueued:<tag>:ns=<ns>$       step 5 enqueued (1846-dykd)
#   ^website-update:already-enqueued:<tag>$       step 5, this tag was enqueued before
#   ^website-update:deferred:<tag>:<why>$         step 5 could not enqueue; promotion stands
#                                                 (no line: no Website-Update trailer in range)
#   ^refused:stable-tag-push-refused:<sha>$       release flipped, tag push failed (1768-2k56)
#   ^refused:promote-gate:<tag>$                  a smoke record is missing, or the queue is busy
#   ^refused:(no-evidence|no-release|bad-tag|missing-target|demote-verify-failed
#            |promote-commit-unresolvable|stable-tag-not-moved|stable-tag-unverified):.*$
#   ^refused:promote-stable:attest-fetch-failed:fetch-rc<n>$
#                                                 origin exists but its attest refs could not be fetched
#                                                 (no origin at all: stderr `note: attest-fetch skipped: no origin`)
#                                                 refusal (exit 1)
#
# --dry-run RUNS EVERY GATE AND MUTATES NOTHING (order 864-8tqv). It exists
# because the only observable this script offered was its side effect, so the
# natural way to test a change to the evidence gate — run it and read the
# verdict — published a channel change to every user. That happened on
# 2026-08-23: piping this script to `head -4` promoted a release and then
# SIGPIPE-killed it between the `gh release edit` and the stable-tag push,
# leaving the GitHub release and the git tag disagreeing. A command whose effect
# is outward-facing should be ASKABLE.
#
# Usage:
#   scripts/promote-stable.sh vX.Y.YYMMDD.N [--force] [--dry-run] [--allow-unmeasured <platform>[,..] --approval <row>]
#   scripts/promote-stable.sh demote <mistaken-tag> --to <intended-tag> [--dry-run]

set -euo pipefail

# 1247-amcu: every refusal says why it refused and what would clear it, on
# stderr, so the verdict token on stdout stays what callers parse.
_afford() { printf '  why: %s\n  remedy: %s\n' "$1" "$2" >&2; }

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# Flags are order-independent. The old form took --force positionally as $2, so
# `<tag> --force` still parses; `<tag> --dry-run --force` now does too, which the
# positional form silently ignored.
MODE="promote"
TAG=""
TARGET=""
FORCE=""
DRY_RUN=0
ALLOW_UNMEASURED=""
APPROVAL=""
while [ $# -gt 0 ]; do
    case "$1" in
        demote)     MODE="demote" ;;
        --force)    FORCE="--force" ;;
        --dry-run)  DRY_RUN=1 ;;
        --allow-unmeasured) shift; ALLOW_UNMEASURED="${1:-}" ;;
        --approval) shift; APPROVAL="${1:-}" ;;
        --to)       shift; TARGET="${1:-}" ;;
        -*)         echo "usage: $0 vX.Y.YYMMDD.N [--force] [--dry-run]" >&2
                    _afford "this script takes a release tag and only --force, --dry-run, --allow-unmeasured, --approval and --to" "pass the daily tag to promote (vX.Y.YYMMDD.N), or demote <mistaken> --to <intended>, and drop the unknown flag"; echo "refused:bad-tag:$1"; exit 1 ;;
        *)          if [ -z "$TAG" ]; then TAG="$1"; else TARGET="$1"; fi ;;
    esac
    shift
done

# A tag is well-formed or it is not; both paths need the same answer.
# [[ =~ ]] anchors ^ and $ to the WHOLE string (no REG_NEWLINE), so a tag with
# an embedded newline is malformed here; grep matched per line and passed it
# when its first line was a valid tag (coordinator, 2625-uxxf).
_valid_tag() { [[ ${1:-} =~ ^v[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; }

# owner/repo for the endpoints `gh release` does not cover. Derived, never
# hardcoded: this script is read by other forks of the runbook.
_nwo() { gh repo view --json nameWithOwner --jq .nameWithOwner 2>/dev/null; }

# ORDER 1846-dykd. Step 5: after the stable tag landed, a
# release whose range previous-stable..release carries `Website-Update:`
# trailers enqueues one website-update task (tag + reasons, nothing about
# hosts or the fleet) on the site project's coordinator namespace, through the
# 1826 client. Idempotent per tag: a marker under the state dir records an
# enqueue that succeeded. NEVER blocks promotion: no client, no token or an
# unreachable coordinator prints website-update:deferred:<tag>:<why>, and a
# later re-run enqueues (the marker is recomputable from git).
WEBSITE_NS="${TILLANDSIAS_WEBSITE_NS:-8007342/tillandsias.org}"
_enqueue_website_update() { # $1=previous stable commit (may be empty) $2=commit $3=tag
    local _reasons _plan _state _body _out _rc=0
    # The Lua marker runs on the REAL plan binary, never the TILLANDSIAS_PLAN_BIN
    # coordinator client below (a test stubs that), and in the caller's cwd, whose
    # git it reads, as the .sh did. Its last line is its verdict,
    # ok:website-marker:<n>-reasons; drop it. No runner: no reasons, never a block.
    local _runner
    _runner="$(cd "$REPO_ROOT" && unset TILLANDSIAS_PLAN_BIN && . scripts/plan-binary-probe.sh && resolve_plan_binary 2>/dev/null)" || _runner=""
    _reasons=""
    if [ -n "$_runner" ]; then
        _reasons="$("$_runner" script run "$REPO_ROOT/scripts/lua/release-website-marker.lua" -- "$1" "$2" 2>/dev/null)" || _reasons=""
        _reasons="$(printf '%s\n' "$_reasons" | grep -v '^ok:website-marker:' || true)"
    fi
    [ -n "$_reasons" ] || return 0
    _state="${XDG_STATE_HOME:-$HOME/.local/state}/tillandsias/website-update"
    if [ -e "$_state/$3" ]; then
        echo "website-update:already-enqueued:$3"
        return 0
    fi
    _plan="${TILLANDSIAS_PLAN_BIN:-$(command -v tillandsias-plan || true)}"
    if [ -z "$_plan" ] || [ ! -x "$_plan" ]; then
        echo "website-update:deferred:$3:no-coordinator-client"
        return 0
    fi
    # Each reason is ONE trailer line, so escaping \ " and tab makes it a JSON
    # string; the tag already passed _valid_tag. (No jq: 1375-tsfu ratchet.)
    local _arr
    _arr="$(printf '%s\n' "$_reasons" \
        | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' -e 's/\t/\\t/g' -e 's/.*/"&"/' | paste -sd, -)"
    _body="{\"kind\":\"website-update\",\"tag\":\"$3\",\"reasons\":[$_arr]}"
    _out="$("$_plan" coord send "$_body" --ttl 604800 --ns "$WEBSITE_NS" 2>&1)" || _rc=$?
    if [ "$_rc" -ne 0 ]; then
        echo "website-update:deferred:$3:client-exit-$_rc"
        printf '  client said: %s\n' "$(printf '%s' "$_out" | tail -1)" >&2
        return 0
    fi
    mkdir -p "$_state" 2>/dev/null && printf '%s\n' "$WEBSITE_NS" >"$_state/$3" 2>/dev/null || true
    echo "website-update:enqueued:$3:ns=$WEBSITE_NS"
}

if [ -z "$TAG" ] || ! _valid_tag "$TAG"; then
    echo "usage: $0 vX.Y.YYMMDD.N [--force] [--dry-run]" >&2
    _afford "promotion names exactly one daily release, as vX.Y.YYMMDD.N" "pass the tag from gh release list (the prerelease you vetted); scripts/promote-stable.sh --dry-run <tag> checks the gates without promoting"; echo "refused:bad-tag:${TAG:-<empty>}"
    exit 1
fi

if [ "$MODE" = "demote" ]; then
    # 864-mk2p. Demotion is NOT the inverse of promotion: GitHub's make_latest
    # is sticky, so flipping the mistaken release to prerelease leaves
    # /releases/latest still serving it. The intended release must be named and
    # explicitly re-marked, and then the RESULT must be read back — the whole
    # defect was a remediation step that reported success while the channel
    # stayed wrong.
    if [ -z "$TARGET" ] || ! _valid_tag "$TARGET"; then
        echo "demote needs the release that SHOULD be latest: $0 demote <mistaken> --to <intended>" >&2
        _afford "demotion must name the release that should become latest, because make_latest is sticky and nothing recomputes it" "run scripts/promote-stable.sh demote <mistaken> --to <intended>, with <intended> a published release tag"; echo "refused:missing-target:${TARGET:-<empty>}"
        exit 1
    fi
    for _t in "$TAG" "$TARGET"; do
        if ! gh release view "$_t" >/dev/null 2>&1; then
            _afford "one of the two tags has no GitHub release this gh can see" "check the tag with gh release view <tag> (and gh auth status for this remote); demote between two published releases only"; echo "refused:no-release:$_t"
            exit 1
        fi
    done

    NWO="$(_nwo)"
    if [ -z "$NWO" ]; then
        echo "cannot resolve owner/repo; is gh authenticated for this remote?" >&2
        _afford "the owner/repo of this checkout's remote could not be resolved, so no release can be read" "run gh auth status and gh repo view in this checkout; authenticate gh for this remote, then re-run"; echo "refused:no-release:$TAG"
        exit 1
    fi

    if [ "$DRY_RUN" -eq 1 ]; then
        echo "would demote $TAG, re-mark $TARGET as latest, and move the stable tag." >&2
        echo "would-demote:$TAG:latest-would-be:$TARGET"
        exit 0
    fi

    TARGET_ID="$(gh api "repos/$NWO/releases/tags/$TARGET" --jq .id 2>/dev/null)"
    if [ -z "$TARGET_ID" ]; then
        _afford "the intended release has no release id on the GitHub API, so it cannot be made latest" "check gh api repos/<owner>/<repo>/releases/tags/<intended>; demote only to a published release"; echo "refused:no-release:$TARGET"
        exit 1
    fi

    gh release edit "$TAG" --prerelease --latest=false
    gh api -X PATCH "repos/$NWO/releases/$TARGET_ID" -f make_latest=true >/dev/null

    TARGET_COMMIT="$(gh release view "$TARGET" --json targetCommitish --jq '.targetCommitish')"
    git -C "$REPO_ROOT" tag -f -a stable -m "Stable channel: demoted $TAG, restored $TARGET" "$TARGET_COMMIT"
    git -C "$REPO_ROOT" push origin refs/tags/stable --force

    # VERIFY, never assume. This read is the entire point of the packet: the
    # documented one-liner reported success with the channel still wrong.
    LATEST_NOW="$(gh api "repos/$NWO/releases/latest" --jq .tag_name 2>/dev/null)"
    if [ "$LATEST_NOW" != "$TARGET" ]; then
        echo "DEMOTION DID NOT TAKE: /releases/latest still resolves to ${LATEST_NOW:-<unknown>}, not $TARGET." >&2
        echo "make_latest is sticky; re-run or PATCH make_latest=true on $TARGET by hand, then re-verify." >&2
        # affordance-ok: the stderr lines right above this verdict say why it refused and what to do
        echo "refused:demote-verify-failed:$LATEST_NOW"
        exit 1
    fi
    echo "/releases/latest verified: now resolves to $TARGET." >&2

    echo "demoted:$TAG:latest-now:$TARGET"
    exit 0
fi

if ! gh release view "$TAG" >/dev/null 2>&1; then
    _afford "the tag has no GitHub release this gh can see, so there is nothing to promote" "check the tag with gh release view <tag> (and gh auth status for this remote); promote a published daily"; echo "refused:no-release:$TAG"
    exit 1
fi

# Evidence gate: a dated plan record of a curl-install (or local-build) e2e
# PASS naming this exact tag/version. Promotion is an explicit operator
# (Tlatoani) action; the gate makes "vetted" falsifiable rather than vibes.
VERSION_NO_V="${TAG#v}"
# Dots are regex wildcards: an unescaped 0.4.260817.1 also matches 0X4X260817X1.
# On a gate that decides releases, accidental permissiveness is the wrong
# direction to be sloppy in.
VERSION_RE="$(printf '%s' "$VERSION_NO_V" | sed 's/\./\\./g')"

# GREP IS LINE-SCOPED, AND THE EVIDENCE IS NOT ALL ON ONE LINE.
#
# The original pattern required "e2e" or "smoke" AND "PASS" AND the version to
# co-occur on a SINGLE line. The e2e skill does not write that line. What it
# writes is plan/issues/smoke-e2e-findings-v<version>-<date>.md containing
#   ## Run 2026-08-17T17:58Z→18:06Z — **PASS** (tag v0.4.260817.1, build …)
# The words "smoke" and "e2e" are in the FILENAME; the PASS and the version are
# on a heading that never repeats them. So a real, dated, unambiguous PASS for
# v0.4.260817.1 existed from 2026-08-17 and this gate reported "No e2e PASS
# evidence" for six days — which is why nothing was promoted, which is why
# hosts then deferred running the e2e ("no release newer than last tested
# evidence"), which is why nothing moved.
#
# The fix keeps the gate falsifiable and does NOT loosen what counts as
# evidence. A file still has to (a) identify itself as e2e/smoke evidence, and
# (b) contain a line asserting PASS for THIS EXACT version. The only change is
# that (a) may be satisfied by the file's name rather than by the same line as
# the verdict.
# ── PLATFORM-AWARE EVIDENCE (order 888-p3kt) ─────────────────────────────────
#
# TWO DEFECTS, both measured on 2026-08-25 against the live ledger.
#
# (1) PLATFORM-BLIND. The gate asked only "does SOME file under plan/ assert a
#     PASS for this version". Tillandsias ships three platforms and the
#     operator's acceptance criterion is that each one passed; one platform's
#     PASS satisfied the gate for all three. A release could be promoted on
#     Windows evidence alone with linux and macos never run.
#
# (2) IT WAS PASSING ON JUNK. For v0.4.260817.1 the two files that satisfied
#     branch 1 were plan/index.yaml — whose packet body DESCRIBES this gate's
#     own past defect, so the words "smoke", "PASS" and the version co-occur
#     while describing a bug — and a freshness-audit line in a loop_status
#     entry. The REAL report was reachable only through the filename fallback,
#     which never ran because branch 1 had already matched. The verdict was
#     accidentally right; the mechanism was not.
#
# LEDGERS ARE NOT REPORTS. The fix for (2) is to stop reading bookkeeping
# surfaces as evidence at all. plan/index.yaml, plan/index.d/, the loop-status
# ledgers, the attestation ledger and plan/archive/ are places where a version
# string and the word PASS co-occur constantly and mean nothing about a test
# run. Evidence lives in a REPORT — which is what /smoke-curl-install-and-test-e2e
# actually writes, and what a human would point at.
#
# PLATFORM DETECTION IS SCOPED, NOT WHOLE-FILE — and this is the subtle part.
# The genuine Windows report for v0.4.260817.1 contains the sentence "that lane
# is Linux/Podman per the skill's §0.1". A whole-file grep for "linux" marks it
# as linux evidence too, which reproduces defect (2) one level down: incidental
# co-occurrence, now deciding platform coverage instead of existence. So the
# platform is read ONLY from the filename and the file's first heading line —
# both of which are authored as identity, not prose. Verified against all four
# real reports in the ledger.
_ev_required="${TILLANDSIAS_REQUIRED_PLATFORMS:-linux macos windows}"
_ev_found=""
_ev_disclaimed=""
_ev_src=""

# Ledger surfaces: never evidence, however the words fall on a line.
_ev_is_ledger() {
    case "${1#"$REPO_ROOT/"}" in
        plan/index.yaml|plan/index.d/*|\
        plan/loop_status.md|plan/loop_status.d/*|\
        plan/mo-full-attestations.d/*|plan/archive/*) return 0 ;;
    esac
    return 1
}

# Platform tokens from the filename + the first heading line ONLY.
_ev_platforms_of() {
    local _f="$1" _hay _p=""
    _hay="$(basename "$_f")
$(grep -m1 -E '^#' "$_f" 2>/dev/null || true)"
    _hay="$(printf '%s' "$_hay" | tr 'A-Z' 'a-z')"
    case "$_hay" in *linux*|*silverblue*)          _p="$_p linux" ;; esac
    case "$_hay" in *macos*|*darwin*|*osx*|*mac\ os*) _p="$_p macos" ;; esac
    case "$_hay" in *windows*|*wsl*)               _p="$_p windows" ;; esac
    printf '%s' "$_p"
}

_ev_note_file() {
    local _f="$1" _p
    _p="$(_ev_platforms_of "$_f")"
    [ -n "$_p" ] || return 0
    _ev_found="$_ev_found$_p"
    for _q in $_p; do _ev_src="$_ev_src
  $_q	${_f#"$REPO_ROOT/"}"; done
    # A report may assert PASS while explicitly disclaiming promotion clearance
    # ("run-scoped; does NOT clear promotion"). The matcher still counts it —
    # reading intent out of prose is a rule that rots — but the operator must
    # SEE it, so it is surfaced loudly below rather than silently absorbed.
    if grep -qiE 'does not clear promotion|run-scoped' "$_f" 2>/dev/null; then
        _ev_disclaimed="$_ev_disclaimed ${_f#"$REPO_ROOT/"}"
    fi
}

# ONE RULE, not two. A file counts as evidence iff it (a) NAMES itself as an
# e2e/smoke/findings report, (b) asserts PASS for THIS EXACT version, and (c)
# has a detectable platform. The verdict line need not repeat "e2e"/"smoke" —
# that was the 2026-08-23 false-negative and it stays fixed.
#
# THE SECOND PASS THIS REPLACES WAS THE BUG. It accepted ANY file under plan/
# with "e2e|smoke" + "PASS" + the version on one line, which is how a packet
# body describing this gate's own defect became evidence. Worse, measured on
# plan/issues/windows-next-work-queue-2026-07.md: that pass accepted a line
# reading "run PASS end-to-end ... but promotion verdict for the tag UNCHANGED
# (morning FAIL)". A line that says the promotion verdict is FAIL was counting
# as promotion evidence. Requiring report identity makes the second pass a
# strict subset of this one, so there is now only one rule to reason about.
while IFS= read -r _f; do
    [ -n "$_f" ] || continue
    _ev_is_ledger "$_f" && continue
    grep -qE "(PASS|pass).*${VERSION_RE}|${VERSION_RE}.*(PASS|pass)" "$_f" 2>/dev/null || continue
    _ev_note_file "$_f"
done <<EOF
$(find "$REPO_ROOT/plan" -type f \( -iname "*e2e*" -o -iname "*smoke*" -o -iname "*findings*" \) 2>/dev/null)
EOF

# ATTESTATION REFS ARE EVIDENCE TOO (order 2802-uqt4, coordinator p1, 2026-12-11). The smoke skill now
# records each run as refs/attest/smoke/<darwin|msys|linux>/<commit> (attest-smoke.lua),
# and check-smoke-attested.lua is the decider over them: a platform counts only when its
# ref names that platform and that commit and says exactly `pass`, so a partial, a fail
# or a ref copied under another name never counts. v56.12.10.1 had a pass ref on all three
# platforms and was still refused here, because this gate read only report files. The
# decider is asked for the TAG'S commit; a platform it passes is covered, and the report
# scan above stays the fallback for a platform it does not.
# FETCH THE ATTEST REFS BEFORE JUDGING THEM (order 2876-kqhn, coordinator-reported
# 2026-12-15). check-smoke-attested.lua reads LOCAL refs/attest/smoke/*, so a peer's
# ref pushed after this clone's last fetch read as darwin=missing and promotion was
# refused until a hand fetch. The fetch lives HERE, not in the decider: the decider is
# also asked read-only by check-promote-gate.lua and by fixtures that build refs in
# scratch repos, and a decider that reaches the network is no longer a pure judge.
# It uses the origin remote exactly as configured (no credentials are added). A fetch
# that fails refuses by name: judging stale refs is the bug this replaces. It runs here,
# right before the attestation judgement, after the tag and release checks, so their
# named refusals keep precedence; a checkout with no origin skips it (noted on stderr).
_af_rc=0
_af_url="$(git -C "$REPO_ROOT" remote get-url origin 2>/dev/null)" || _af_rc=$?
if [ "$_af_rc" -ne 0 ] || [ -z "$_af_url" ]; then
    # No origin configured: nothing to fetch FROM, so this is not a failed fetch. Say so
    # and judge the local refs (a sandbox or an offline clone); the refusal is kept for an
    # origin that exists and cannot be read.
    echo "note: attest-fetch skipped: no origin" >&2
else
    _af_err="$(git -C "$REPO_ROOT" fetch -q --no-tags origin '+refs/attest/smoke/*:refs/attest/smoke/*' 2>&1)" || _af_rc=$?
    if [ "$_af_rc" -ne 0 ]; then
        _afford "git fetch of refs/attest/smoke/* from origin failed (rc $_af_rc): ${_af_err%%$'\n'*}" "check that origin is reachable (git ls-remote origin 'refs/attest/smoke/*'), then re-run"; echo "refused:promote-stable:attest-fetch-failed:fetch-rc$_af_rc"; exit 1
    fi
fi

_sa_plan="${TILLANDSIAS_PLAN_BIN:-$(command -v tillandsias-plan || true)}"
if [ -n "$_sa_plan" ] && [ -x "$_sa_plan" ]; then
    _sa_rc=0
    _sa_out="$(cd "$REPO_ROOT" && "$_sa_plan" script run scripts/lua/check-smoke-attested.lua -- --version "$TAG" 2>/dev/null)" || _sa_rc=$?
    _sa_last="${_sa_out##*$'\n'}"
    _sa_pass=""
    # Only the two JUDGED shapes count, each with its own exit code and a commit sha in the
    # third field: a usage or unknown-rc refusal (rc 2) names no platform and judged nothing.
    # A pattern match in the shell, not a verdict piped into grep (check-sigpipe-verdict-pipelines-added).
    _sa_ok_re='^ok:smoke-attested:[0-9a-f]{7,40}:[a-z,]*$'
    _sa_no_re='^refused:smoke-attested:[0-9a-f]{7,40}:'
    _sa_kind=""
    if [ "$_sa_rc" -eq 0 ] && [[ $_sa_last =~ $_sa_ok_re ]]; then _sa_kind=ok
    elif [ "$_sa_rc" -eq 1 ] && [[ $_sa_last =~ $_sa_no_re ]]; then _sa_kind=refused; fi
    case "$_sa_kind" in
        ok) _sa_pass="${_sa_last##*:}" ;;
        refused)
            # every platform asked for that the refusal does not list as missing or not-pass
            _sa_bad=" ${_sa_last#refused:smoke-attested:*:} "
            for _q in darwin msys linux; do
                case "$_sa_bad" in *" $_q="*) ;; *) _sa_pass="$_sa_pass,$_q" ;; esac
            done ;;
    esac
    for _q in $(printf '%s' "$_sa_pass" | tr ',' ' '); do
        case "$_q" in darwin) _q=macos ;; msys) _q=windows ;; linux) ;; *) continue ;; esac
        case " $_ev_found " in *" $_q "*) continue ;; esac
        _ev_found="$_ev_found $_q"
        _ev_src="$_ev_src
  $_q	attestation ref (check-smoke-attested.lua --version $TAG)"
    done
fi

_ev_missing=""
for _p in $_ev_required; do
    case " $_ev_found " in *" $_p "*) ;; *) _ev_missing="$_ev_missing,$_p" ;; esac
done
_ev_missing="${_ev_missing#,}"
_has_evidence=1
[ -n "$_ev_missing" ] && _has_evidence=0

# NAME THE EVIDENCE (coordinator request 2026-08-25).
#
# A PASS report proves the run COMPLETED. It does not, by itself, prove the
# run's preconditions held — a smoke that silently skips its destruction step
# still reports a clean-room result, because the report describes what the
# script did, not what the script established.
#
# NO CITATION HERE, DELIBERATELY. This originally cited 889-bx99, a macOS
# case-sensitivity defect. THAT PACKET WAS FALSIFIED AND WITHDRAWN on
# 2026-08-25: it was "verified" by typing a capital path on a case-INSENSITIVE
# volume and watching it resolve, which cannot fail and therefore measured
# nothing. Independently re-checked before this comment was rewritten — there is
# no `Application Support/Tillandsias` anywhere in the tree; every site is
# lowercase (status_item.rs:367, diagnose.rs:71,
# and the rest). The general caveat above stands on its own; a release gate must
# not cite a retracted finding as if it were evidence, which is the same
# category error as the junk-matching this gate was fixed for.
#
# This gate deliberately does NOT verify clean-room preconditions — that is a
# much larger packet, and a gate that half-verifies them would be worse than one
# that honestly does not. What it CAN do for free is stop being anonymous: print
# exactly which report is carrying each platform, so the operator can check them
# against whatever they know that the gate does not.
#
# Correlating evidence dates against known precondition defects was considered
# and REJECTED (coordinator concurred, and dropped the suggestion): it needs a
# hand-maintained registry of defect windows per platform, and a registry nobody
# updates goes quiet exactly when it matters — reading as "no known defects"
# when it means "nobody wrote one down". That is the failure shape this gate was
# just fixed for. Naming the evidence rots in no direction.
if [ "$_has_evidence" -eq 1 ]; then
    echo "Evidence satisfying this promotion (verify these are the runs you mean):" >&2
    printf '%s\n' "$_ev_src" | sed '/^$/d' >&2
    echo "  NOTE: a PASS proves the run completed, not that its preconditions held." >&2
fi

if [ -n "$_ev_disclaimed" ] && [ "$_has_evidence" -eq 1 ]; then
    echo "WARNING: evidence accepted, but a report asserts PASS while disclaiming" >&2
    echo "  promotion clearance (\"run-scoped\" / \"does not clear promotion\"):" >&2
    for _f in $_ev_disclaimed; do echo "    $_f" >&2; done
    echo "  The gate counts it — reading intent from prose is a rule that rots —" >&2
    echo "  but YOU are being told, because its author did not mean it to clear a" >&2
    echo "  promotion. Confirm before proceeding." >&2
fi
if [ "$_has_evidence" -eq 0 ]; then
    if [ "$FORCE" = "--force" ]; then
        echo "WARNING: promoting $TAG WITHOUT complete per-platform e2e PASS evidence (--force)." >&2
        echo "  missing platform(s): ${_ev_missing}" >&2
        echo "Record the override as a cycle entry via 'tillandsias-plan loop-status-append' (who/when/why; never rewrite plan/loop_status.md in place)." >&2
    else
        echo "Incomplete e2e PASS evidence for $VERSION_NO_V under plan/." >&2
        echo "  required platforms: ${_ev_required// /,}" >&2
        echo "  have:               ${_ev_found:-<none>}" >&2
        echo "  MISSING:            ${_ev_missing}" >&2
        echo "Run /smoke-curl-install-and-test-e2e on the missing platform(s), or pass --force (operator override)." >&2
        # affordance-ok: the stderr lines right above this verdict say why it refused and what to do
        echo "refused:no-evidence:$TAG:missing=${_ev_missing}"
        exit 1
    fi
fi

# ORDER 2296-pn45 (bundle landing phase 4). THE RECORD GATE, beside the report gate above:
# each of linux, darwin and windows has a smoke-record for THIS tag on the ledger row
# smoke-<tag>, and the land queue is idle. scripts/lua/check-promote-gate.lua decides; no
# plan binary, or a gate that could not run, refuses. --force overrides it as loudly.
_pg_plan="${TILLANDSIAS_PLAN_BIN:-$(command -v tillandsias-plan || true)}"
_pg_rc=3; _pg_out="could-not-run:promote-gate:no-plan-binary"
if [ -n "$_pg_plan" ] && [ -x "$_pg_plan" ]; then
    _pg_rc=0
    _pg_out="$(cd "$REPO_ROOT" && TILLANDSIAS_PLAN_BIN="$_pg_plan" "$_pg_plan" script run scripts/lua/check-promote-gate.lua -- \
        "$TAG" ${ALLOW_UNMEASURED:+--allow-unmeasured "$ALLOW_UNMEASURED"} ${APPROVAL:+--approval "$APPROVAL"} 2>&1)" || _pg_rc=$?
fi
printf '%s\n' "$_pg_out" >&2
_pg_last="${_pg_out##*$'\n'}"
if [ "$_pg_rc" -ne 0 ] || [[ "$_pg_last" != "ok:promote-gate:$TAG:"* ]]; then
    if [ "$FORCE" = "--force" ]; then
        echo "WARNING: promoting $TAG over the record gate (--force): $_pg_last" >&2
        echo "Record the override as a cycle entry via 'tillandsias-plan loop-status-append' (who/when/why)." >&2
    else
        _afford "the record gate did not pass: $_pg_last" "clear what it names (its header has the smoke-record grammar), or the operator passes --force"; echo "refused:promote-gate:$TAG"; exit 1
    fi
fi

# 864-8tqv. Every gate above has run; below this line the script mutates an
# outward-facing channel. --dry-run stops exactly here, which is what makes the
# gates testable without publishing anything.
if [ "$DRY_RUN" -eq 1 ]; then
    echo "would promote $TAG: flip prerelease=false + latest, move the stable tag." >&2
    echo "would-promote:$TAG"
    exit 0
fi

gh release edit "$TAG" --prerelease=false --latest

# Move the annotated stable tag to the release's commit.
#
# ORDER 1061-zd83. THE TAG IS A PUBLIC CLAIM AND NOTHING CHECKED IT. Found by
# the operator's tillandsias.org session 2026-09-05 while pinning the site's
# "stable" definition: refs/tags/stable peeled to 341ab0010 (v0.4.260826.1,
# tagged 2026-08-25) while the latest non-prerelease release was v56.9.2.1 at
# d6d3e3ed9. So either this step failed silently on that promotion or the
# promotion bypassed this script — and either way the script had already
# printed `promoted:` and no one was told.
#
# `targetCommitish` IS NOT A SHA for a release cut from a branch; GitHub returns
# the BRANCH NAME. `git tag -f -a stable <branch>` then resolves against the
# LOCAL branch ref, so the tag lands wherever this checkout's `main` happens to
# sit — which need not be the released commit at all. The release TAG's own
# commit is exact, so prefer it and keep targetCommitish only as a fallback.
COMMIT_RAW="$(gh release view "$TAG" --json targetCommitish --jq '.targetCommitish')"
git -C "$REPO_ROOT" fetch -q --force origin "refs/tags/$TAG:refs/tags/$TAG" 2>/dev/null || true
COMMIT="$(git -C "$REPO_ROOT" rev-parse --verify --quiet "refs/tags/$TAG^{commit}" || true)"
if [ -z "$COMMIT" ]; then
    COMMIT="$(git -C "$REPO_ROOT" rev-parse --verify --quiet "${COMMIT_RAW}^{commit}" || true)"
fi
if [ -z "$COMMIT" ]; then
    echo "The release's commit could not be resolved from '$TAG' or from" >&2
    echo "targetCommitish '${COMMIT_RAW:-<empty>}', so the stable tag would be" >&2
    echo "moved to an unknown place. Refusing (1061-zd83)." >&2
    # affordance-ok: the stderr lines right above this verdict say why it refused and what to do
    echo "refused:promote-commit-unresolvable:${COMMIT_RAW:-empty}"
    exit 1
fi
# 1846-dykd: the previous stable commit, read BEFORE step 3 moves the tag, is
# the start of the range step 5 reads Website-Update trailers from.
PREV_STABLE="$(git -C "$REPO_ROOT" rev-parse --verify --quiet 'refs/tags/stable^{commit}' || true)"
git -C "$REPO_ROOT" tag -f -a stable -m "Stable channel: promoted $TAG" "$COMMIT"
# ORDER 1768-2k56. Under `set -e` a refused tag push used to end the script
# HERE, silently, after `gh release edit` had already flipped the release: a
# half-promotion (measured 2026-10-17, a promotion during a land run). Say so,
# and say how to finish.
_stable_push_rc=0
git -C "$REPO_ROOT" push origin refs/tags/stable --force || _stable_push_rc=$?
if [ "$_stable_push_rc" -ne 0 ]; then
    echo "HALF-PROMOTED: $TAG is flipped to stable on GitHub, but the stable tag push failed (rc=$_stable_push_rc)," >&2
    echo "so the release and refs/tags/stable disagree (1061-zd83)." >&2
    echo "  why: the pre-push hook refused (its lines above name the guard) or origin was unreachable" >&2
    echo "  remedy: wait for an idle land queue, then finish with: git -C \"$REPO_ROOT\" push origin refs/tags/stable --force" >&2
    echo "          a tag on a commit already on origin/main needs no ./build.sh --check (1768-2k56)" >&2
    # affordance-ok: the why and remedy lines right above this verdict carry its affordance
    echo "refused:stable-tag-push-refused:$COMMIT"
    exit 1
fi

# VERIFY ON ORIGIN, not locally. The claim this script makes is about the ref
# other people fetch; a local tag that never reached origin is exactly the
# disagreement 1061-zd83 records. `^{}` asks for the PEELED object, because
# `stable` is annotated and its own sha is the tag object, not the commit.
STABLE_REMOTE="$(git -C "$REPO_ROOT" ls-remote origin 'refs/tags/stable^{}' 2>/dev/null | awk '{print $1}' | head -1)"
if [ -z "$STABLE_REMOTE" ]; then
    # Could not ASK is not the same as disagreed (923-ws3r). Say which.
    echo "The stable tag was pushed, but origin could not be read back to" >&2
    echo "confirm it. This is NOT a report that the tag is wrong — the check" >&2
    echo "could not run. Verify by hand:" >&2
    echo "  git ls-remote origin 'refs/tags/stable^{}'   # expect $COMMIT" >&2
    # affordance-ok: the stderr lines right above this verdict say why it refused and what to do
    echo "refused:stable-tag-unverified:$COMMIT"
    exit 1
fi
if [ "$STABLE_REMOTE" != "$COMMIT" ]; then
    echo "origin's stable tag does NOT point at the promoted release." >&2
    echo "  expected (release $TAG): $COMMIT" >&2
    echo "  origin refs/tags/stable: $STABLE_REMOTE" >&2
    echo "The GitHub release and the git tag now disagree, which is the state" >&2
    echo "1061-zd83 was filed for. Do not report this promotion as done." >&2
    # affordance-ok: the stderr lines right above this verdict say why it refused and what to do
    echo "refused:stable-tag-not-moved:$STABLE_REMOTE:expected:$COMMIT"
    exit 1
fi
echo "verified:stable-tag:$COMMIT"

# Step 5 (1846-dykd): a release whose range carries a Website-Update trailer
# enqueues ONE website-update task on the site project's coordinator namespace.
_enqueue_website_update "$PREV_STABLE" "$COMMIT" "$TAG"

echo "Stable channel now serves $TAG (README /releases/latest URLs resolve to it)." >&2
echo "NEXT: run a ONE-SHOT stable curl-install smoke to prove the promoted" >&2
echo "artifact installs — SMOKE_CHANNEL=stable /smoke-curl-install-and-test-e2e —" >&2
echo "then routine smoke goes back to the daily channel (default)." >&2
echo "The stable tag push needed no ./build.sh --check: a tag on a commit already on" >&2
echo "origin/main skips the gate stamp (1768-2k56). Promote only while the land queue is idle." >&2
echo "promoted:$TAG"
