#!/usr/bin/env bash
# @trace spec:init-incremental-builds, spec:forge-staleness, spec:litmus-framework
# Verify the canonical shell image engine rebuilds only when source digest or
# explicit force requires it. Uses fake, stateful Podman; no containers needed.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
IMAGE_NAME="${1:-proxy}"
CONTAINERFILE="$ROOT/images/$IMAGE_NAME/Containerfile"
if [[ "$IMAGE_NAME" == "forge" ]]; then
    CONTAINERFILE="$ROOT/images/default/Containerfile"
fi

if [[ ! -f "$CONTAINERFILE" ]]; then
    echo "FAIL: unsupported convergence image: $IMAGE_NAME" >&2
    exit 1
fi

# This test mutates TRACKED files (VERSION and a Containerfile) because the
# behaviour under test is how build-image.sh reacts to them changing. A test
# that does that owns their restoration under EVERY exit, not just the clean one
# (order 677-33be).
#
# Live damage 2026-08-11: a pre-build litmus sweep was killed after exceeding 15
# minutes on a Windows host, leaving VERSION containing `0.0.0-test-retag`. The
# poisoned file then failed release-preflight monotonicity inside the pre-push
# hook and blocked EVERY push on that host with `blocked:version-not-monotonic`
# until a human connected the two events. The trap was `EXIT` only, and bash
# does not run an EXIT trap when the default SIGTERM disposition kills the
# shell — so the one exit path that actually occurred was the one not covered.
#
# Two layers, because neither is sufficient alone:
#   1. the trap now covers INT/TERM/HUP as well as EXIT, which handles every
#      signal that CAN be caught;
#   2. SIGKILL cannot be caught, so a STALE-SENTINEL check at start repairs a
#      previous run's damage before doing anything else. It restores from git
#      rather than from the backup copy, because a killed run's tmpdir is gone.
VERSION_TEST_SENTINEL="0.0.0-test-retag"

if [[ -f "$ROOT/VERSION" ]] && grep -qxF "$VERSION_TEST_SENTINEL" "$ROOT/VERSION"; then
    echo "notice: VERSION holds this test's sentinel from a killed run; restoring from git" >&2
    if ! git -C "$ROOT" checkout -- VERSION 2>/dev/null; then
        echo "FAIL: VERSION is poisoned with $VERSION_TEST_SENTINEL and git could not restore it" >&2
        echo "      restore it by hand before pushing; see order 677-33be" >&2
        exit 1
    fi
fi

tmp="$(mktemp -d)"

# ── NEVER WRITE INTO THE CHECKOUT THIS GATES (order 2733-qi9z) ────────────────
# The VERSION and Containerfile edits below, and the `git add` of the latter,
# used to land in $ROOT, the LIVE checkout, where a concurrent gate reading the
# tree or the index saw them (2732-54j8's race, which reddened the v56.12.9.1
# cut gate). Everything from here runs in a throwaway worktree of the same tree
# (HEAD plus the checkout's uncommitted tracked diff); the repairs above still
# act on the live tree, for damage an older run left there. The live tree is
# fingerprinted before and after, and the run fails if it changed.
LIVE_ROOT="$ROOT"
live_fingerprint() { # HEAD + the tracked diff + the untracked list, as one hash
    local f="$tmp/live-fp.$1"
    { git -C "$LIVE_ROOT" rev-parse HEAD; git -C "$LIVE_ROOT" diff HEAD --binary
      git -C "$LIVE_ROOT" ls-files --others --exclude-standard; } >"$f" 2>&1
    git hash-object "$f"
}
LIVE_FP_BEFORE="$(live_fingerprint before)"
WT="$tmp/wt"
if ! git -C "$LIVE_ROOT" worktree add -q --detach "$WT" HEAD >/dev/null 2>&1; then
    echo "FAIL: could not create the throwaway worktree; refusing to mutate the live checkout" >&2
    rm -rf "$tmp"; exit 1
fi
git -C "$LIVE_ROOT" diff HEAD --binary >"$tmp/live.diff"
if [[ -s "$tmp/live.diff" ]] && ! git -C "$WT" apply --whitespace=nowarn "$tmp/live.diff"; then
    echo "FAIL: could not carry the checkout's uncommitted diff into the worktree" >&2
    git -C "$LIVE_ROOT" worktree remove --force "$WT" >/dev/null 2>&1; rm -rf "$tmp"; exit 1
fi
# The throwaway worktree has no target/, so build-image.sh's plan-binary
# resolve would find nothing there and print a skip: line (#2188 eviction,
# preflight-fixtures-default-target). Resolve it in the live checkout, made
# absolute, and hand it down.
if [[ -z "${TILLANDSIAS_PLAN_BIN:-}" ]]; then
    _live_plan="$(cd "$LIVE_ROOT" && . scripts/plan-binary-probe.sh && resolve_plan_binary 2>/dev/null)" || _live_plan=""
    case "$_live_plan" in ./*) _live_plan="$LIVE_ROOT/${_live_plan#./}" ;; esac
    [[ -n "$_live_plan" ]] && export TILLANDSIAS_PLAN_BIN="$_live_plan"
fi
ROOT="$WT"
CONTAINERFILE="$ROOT/${CONTAINERFILE#"$LIVE_ROOT/"}"
original_version="$tmp/VERSION.orig"
original_containerfile="$tmp/Containerfile.orig"
cp "$ROOT/VERSION" "$original_version"
cp "$CONTAINERFILE" "$original_containerfile"

# ORDER 921-vtf4 / 776-cm74. The context-change case must STAGE its edit, so
# this fixture now mutates the INDEX as well as the working tree — and index
# mutation owes the same restoration discipline as the tracked VERSION file
# (677-33be): under every exit, including the SIGKILL it cannot catch, which the
# next run repairs.
CONTAINERFILE_REL="${CONTAINERFILE#"$ROOT/"}"

restore_containerfile_from_head() {
    git -C "$ROOT" restore --staged --worktree -- "$CONTAINERFILE_REL" 2>/dev/null ||
        git -C "$ROOT" checkout HEAD -- "$CONTAINERFILE_REL" 2>/dev/null
}

# REFUSE rather than repair when the operator has their own work here. This
# fixture returns the file to HEAD, which would silently destroy an uncommitted
# edit — a failure mode worse than the test not running.
if ! git -C "$ROOT" diff --quiet -- "$CONTAINERFILE_REL" 2>/dev/null ||
   ! git -C "$ROOT" diff --cached --quiet -- "$CONTAINERFILE_REL" 2>/dev/null; then
    if grep -qF 'litmus-context-change' "$CONTAINERFILE" 2>/dev/null; then
        echo "notice: $CONTAINERFILE_REL carries this test's marker from a killed run; restoring from HEAD" >&2
        restore_containerfile_from_head
    else
        echo "FAIL: $CONTAINERFILE_REL has uncommitted changes that are not this test's." >&2
        echo "      This fixture restores it from HEAD and would destroy them. Commit or" >&2
        echo "      stash them first (order 921-vtf4)." >&2
        exit 1
    fi
fi

cleanup() {
    local rc=$?
    cp "$original_containerfile" "$CONTAINERFILE"
    cp "$original_version" "$ROOT/VERSION"
    # The index too: the context-change case stages its edit, and an unstaged
    # copy would leave the blob staged while the working tree looked clean.
    restore_containerfile_from_head
    git -C "$LIVE_ROOT" worktree remove --force "$WT" >/dev/null 2>&1
    git -C "$LIVE_ROOT" worktree prune >/dev/null 2>&1
    rm -rf "$tmp"
    trap - EXIT INT TERM HUP
    exit "$rc"
}
trap cleanup EXIT INT TERM HUP

export HOME="$tmp/home"
export LITMUS_PODMAN_MODE=fake
export LITMUS_PODMAN_STATEFUL_IMAGES=1
export LITMUS_PODMAN_STATE_DIR="$tmp/podman-state"
export LITMUS_PODMAN_CALLS_FILE="$tmp/podman-calls.log"
export TILLANDSIAS_BUILD_VERBOSE=0
mkdir -p "$HOME" "$(dirname "$LITMUS_PODMAN_CALLS_FILE")"
: >"$LITMUS_PODMAN_CALLS_FILE"

# 611-kqpf: the documented command for this fixture is
#   LITMUS_PODMAN_MODE=fake scripts/test-image-build-convergence.sh proxy
# and it must be hermetic in a PLAIN shell, not only under the runner's PATH
# shim. The guard installs a fixture-owned shim (exec podman-mock.sh) when no
# recognized shim is present; the shim dir lives inside $tmp so this
# fixture's own trap removes it on every exit path.
export LITMUS_FAKE_PODMAN_BIN_DIR="$tmp/fake-podman"
# shellcheck source=scripts/test-support/litmus-fake-podman-guard.sh
source "$ROOT/scripts/test-support/litmus-fake-podman-guard.sh"

build_count() {
    grep -c 'podman build --format' "$LITMUS_PODMAN_CALLS_FILE" || true
}

assert_build_count() {
    local expected="$1"
    local label="$2"
    local actual
    actual="$(build_count)"
    if [[ "$actual" != "$expected" ]]; then
        echo "FAIL: $label expected $expected podman builds, saw $actual" >&2
        cat "$LITMUS_PODMAN_CALLS_FILE" >&2
        exit 1
    fi
}

assert_squash_policy() {
    local line
    local token
    local squash_count
    local -a tokens
    while IFS= read -r line; do
        squash_count=0
        read -r -a tokens <<<"$line"
        for token in "${tokens[@]}"; do
            case "$token" in
                --squash) squash_count=$((squash_count + 1)) ;;
                --squash-all | --squash-all=*)
                    echo "FAIL: Containerfile build flattened an inherited shared base" >&2
                    echo "$line" >&2
                    exit 1
                    ;;
            esac
        done
        if [[ "$squash_count" -ne 1 ]]; then
            echo "FAIL: Containerfile build expected exactly one standalone --squash token, saw $squash_count" >&2
            echo "$line" >&2
            exit 1
        fi
        case " $line " in
            *" --label io.tillandsias.image.layer-policy=squash-new "*) ;;
            *)
                echo "FAIL: Containerfile build omitted the squash-new OCI label" >&2
                echo "$line" >&2
                exit 1
                ;;
        esac
    done < <(grep 'podman build --format' "$LITMUS_PODMAN_CALLS_FILE" || true)
}

latest_hash() {
    find "$HOME" -path "*/build-hashes/.last-build-${IMAGE_NAME}.sha256" -print -quit |
        xargs cat
}

"$ROOT/scripts/build-image.sh" "$IMAGE_NAME" >/dev/null
assert_build_count 1 "first source digest builds once"
assert_squash_policy

"$ROOT/scripts/build-image.sh" "$IMAGE_NAME" >/dev/null
assert_build_count 1 "second invocation skips"

printf '0.0.0-test-retag\n' >"$ROOT/VERSION"
"$ROOT/scripts/build-image.sh" "$IMAGE_NAME" >/dev/null
assert_build_count 1 "VERSION-only change retags without build"

# ORDER 776-cm74 CHANGED WHAT "A SOURCE CHANGE" MEANS, and this case was never
# updated — which is why it stood red from 32192d5bb (2026-08-26) until
# 921-vtf4. hash-image-sources.sh hashes the git-normalized content of TRACKED
# entries (`git ls-files -s` object ids), deliberately, so the cache key stops
# depending on where a checkout lives or how autocrlf materialised it. Under
# that definition a working-tree-only edit is NOT a source change, and the
# builder was RIGHT to skip: the test was asserting the pre-776-cm74 rule.
#
# So stage the edit. `git add` is not ceremony here — it is the operation that
# makes this a source change under the cache key the project actually uses, and
# the untracked-file alternative is closed by design (hash-image-sources.sh
# REFUSES untracked image sources outright).
cp "$original_containerfile" "$CONTAINERFILE"
printf '\n# litmus-context-change\n' >>"$CONTAINERFILE"
git -C "$ROOT" add -- "$CONTAINERFILE_REL"
"$ROOT/scripts/build-image.sh" "$IMAGE_NAME" >/dev/null
assert_build_count 2 "context change builds once"
changed_hash="$(latest_hash)"

podman rmi "tillandsias-${IMAGE_NAME}:latest" >/dev/null
"$ROOT/scripts/build-image.sh" "$IMAGE_NAME" >/dev/null
assert_build_count 2 "missing latest alias retags"

podman rmi "tillandsias-${IMAGE_NAME}:${changed_hash}" >/dev/null
"$ROOT/scripts/build-image.sh" "$IMAGE_NAME" >/dev/null
assert_build_count 2 "missing canonical image retags from alias"

"$ROOT/scripts/build-image.sh" "$IMAGE_NAME" --force >/dev/null
assert_build_count 3 "force rebuild is explicit"
assert_squash_policy

# 2733-qi9z: every write above landed in the throwaway worktree.
if [[ "$(live_fingerprint after)" != "$LIVE_FP_BEFORE" || "$ROOT" == "$LIVE_ROOT" ]]; then
    echo "FAIL: the live checkout changed during the fixture, or it ran in the live checkout (ROOT=$ROOT)" >&2
    exit 1
fi
echo "ok: live checkout byte-identical (the fixture ran in a throwaway worktree)"
echo "ok: image build convergence sequence"
