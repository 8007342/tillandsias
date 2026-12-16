#!/usr/bin/env bash
# relay-preflight.sh — ONE command relay preflight (order 1437-664a, T2 of
# plan/issues/efficiency-trims-design-2026-09-27.md).
# @trace order:1437-664a, spec:ci-release
#
# WHY THIS EXISTS. The relay lane hand-typed ~15 commands per pass: fetch,
# merge, cycle-preflight, ~10 deciders judged by exit code, cargo fmt --check,
# the touched fixtures and crates, and litmus-covering-specs.lua --run over
# every covering spec. The hand-typed set omitted
# check-issue-citation-convention.sh on 2026-09-21 and cost a 20-minute gate.
# This script is that sequence, once, with ONE stdout verdict line so the
# coordinator lands on a single answer rather than a transcript of ~15 runs.
#
# GATE-INTEGRITY SENSITIVE (packet notes): the coordinator lands on this
# verdict. A phase that silently skips lets a red tree land — every phase
# below either runs for real, or is stubbed LOUDLY (an `item:` line naming
# `skip:stub`) under TILLANDSIAS_RELAY_PREFLIGHT_STUB, never silently.
#
# USAGE
#   scripts/relay-preflight.sh <ref>... [--base <ref>] [--plan]
#                              [--all-covering] [--keep-going]
#
# GRAMMAR
#   stdout, exactly one line:
#     ok:relay-preflight:<sha>:refs=<n> deciders=<n> fmt=<ok|skip>
#         fixtures=<n> crates=<n> litmus=<run>/<deferred>
#     ok:relay-preflight:plan:refs=<n> deciders=<n> fixtures=<n> crates=<n>
#         litmus=<run>/<deferred>                          (--plan mode)
#     refused:relay-preflight:<phase>:<item>                on the first red
#   stderr: one line per item, `item: <name> <verdict> <ms>`, plus a
#   why:/remedy: affordance under every refusal (check-refusal-affordance-added).
#
#   Exit 0 on ok. Exit 2 on a merge conflict. Exit 1 on any other refusal.
#
# PHASES, fail-fast in this order (the first red phase refuses and no later
# phase runs, unless --keep-going):
#   1. dirty-worktree refusal (BEFORE any fetch) -> fetch -> merge each ref
#      --no-ff onto a scratch relay/<utc> branch cut from --base, in the
#      order given. A conflict aborts the merge and restores the original
#      branch before refusing.
#   2. IF the merged diff touches crates/tillandsias-plan: scripts/cycle-
#      preflight.sh, then scripts/check-plan-binary-current.sh — a stale
#      binary makes next-order and the plan lane refuse.
#   3. The deciders, judged by exit code only, diff-scoped ones against
#      --base through their existing env seams (never re-implemented):
#      check-bash-dialect, check-sigpipe-verdict-pipelines-added,
#      check-plan-binary-probe-usage, check-litmus-pin-claims,
#      check-script-exec-bits, check-added-fragments-parse,
#      check-scorable-obligation-added, check-gate-step-regimes,
#      check-added-test-is-referenced, check-refusal-affordance-added,
#      check-rust-source-pin-added, check-no-python-scripts,
#      check-jq-callsite-ratchet, preflight-fixtures-default-target,
#      check-issue-citation-convention, trace-coverage.lua --gate,
#      check-carried-obligations.lua --landing (1577-568c: a change due to a
#      carried-obligation backlog that neither pays nor waives), plus
#      `tillandsias-plan check --strict-fragments` and `tillandsias-policy
#      plan-orders` when the diff adds plan/index.d fragments.
#   3b. every scripts/**/check-* decider gate-changed.sh --checks selects for
#      the diff (2282-asxn), derived from build.sh and gate-steps.d.
#   4. `cargo fmt --check` when the diff touches *.rs.
#   5. Touched fixtures: every scripts/test-*.sh in the diff, plus every
#      scripts/test-*.sh (excluding scripts/test-support/*) whose bytes name
#      a touched scripts/*.sh path — sorted, deduplicated, LISTED before any
#      of them runs.
#   6. Crate tests: `cargo test -p <crate>` for each crate with a touched
#      file (nearest Cargo.toml above the path), plus the tray,listen-vsock
#      serial pass when the diff touches crates/tillandsias-headless/src/,
#      tests/ or Cargo.toml (2065-skdk: the tray tests count tools other
#      modules register, so src/tray/ alone missed them).
#   7. Covering litmus: scripts/lua/litmus-covering-specs.lua --relay-scope <base>
#      (--all-covering to lift the cap) for the run/deferred partition, then
#      scripts/run-litmus-test.sh <spec> --phase pre-build --size <size>
#      --compact per RUN spec.
#   8. One verdict line, via timing_emit relay-preflight relay <t0> <rc>.
#
# TILLANDSIAS_RELAY_PREFLIGHT_STUB=1 replaces the CARGO and LITMUS-EXECUTION
# sub-steps (cycle-preflight's rebuild, check-plan-binary-current, cargo fmt,
# cargo test -p, and each run-litmus-test.sh invocation) with an instant
# `skip:stub` verdict — never silently: the item line still prints. The
# SELECTION logic (which deciders/fixtures/crates/specs apply) always runs
# for real, stub or not, because that logic is exactly what the six-arm
# fixture pins.
#
# --plan prints phases 3-7's selected items without running them, and two
# --plan runs on the same inputs print byte-identical item lists.
#
# NEVER PUSHES, and leaves the caller's checkout as it found it (2252-2mnf): the
# branch (or detached SHA) on entry is checked out again on EVERY exit, INT and
# TERM included (a SIGKILL runs nothing). It used to stay on relay/<utc> after a
# green run, and the next commit landed there. After a green run relay/<utc>
# still EXISTS, named on stderr; check it out to land it with
# scripts/land-on-platform-branch.sh. `.claude/worktrees/` is agent
# worktree scratch, out of scope for the dirty-worktree check and any scan.

set -uo pipefail

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SELF_DIR/.." && pwd)"
cd "$ROOT" || exit 2

# ORDER 2110-ghw2: on an immutable host (Silverblue) run inside the
# tillandsias-builder toolbox, exactly as build.sh does. The host is bare: its
# cargo has no linker and it has no perl, so every cargo-backed decider,
# crate test and litmus step failed for a HOST reason (yoga, trunk f3a546f74:
# ci-release 8 red, 83x podman-cli rebuild-failed-before-test). Podman still
# reaches the host through the wrapper's host-escape shim. Mutable Linux,
# macOS, Windows and forges pass through with zero overhead. At the ENTRY
# point, not inside run-litmus-test.sh: fixtures run the runner with injected
# fake tools (a fake podman on PATH), and a re-exec there escaped them.
[[ -f "$SELF_DIR/with-tillandsias-builder.sh" ]] && source "$SELF_DIR/with-tillandsias-builder.sh"

# ORDER 1522-ey4h — RUN THE MERGED COPY OF THIS TOOL, NOT THE PRE-MERGE ONE.
# The merge below rewrites scripts/relay-preflight.sh on disk, but git replaces
# the file (a new inode), so this process keeps executing the PRE-merge text:
# a ref that ports or deletes a decider was refused for a script the merged
# tree no longer has (land118: check-bash-dialect.sh). Snapshot what is
# running now; after the merge, if the merged copy differs, exec it with the
# same arguments. The marker makes the merged copy skip fetch/merge (it is
# already on the relay branch) and carry the restore point.
RP_ORIG_ARGS=("$@")
RP_SNAPSHOT="$(mktemp "${TMPDIR:-/tmp}/relay-preflight-self.XXXXXX")" || RP_SNAPSHOT=""
[ -n "$RP_SNAPSHOT" ] && cat "${BASH_SOURCE[0]}" > "$RP_SNAPSHOT" 2>/dev/null
RP_REEXEC="${TILLANDSIAS_RELAY_PREFLIGHT_REEXEC:-}"
RP_REEXEC_ORIG_REF="${TILLANDSIAS_RELAY_PREFLIGHT_ORIG_REF:-}"
# Consumed, never inherited: every fixture and decider below is a child, and
# a relay-preflight a fixture runs (test-relay-preflight.lua) that inherits the
# marker skips its own fetch/merge and judges the bare base. Measured
# 2026-10-10 relaying 1577-568c: 5 of that fixture's 10 arms red under relay,
# 10/10 standalone.
unset TILLANDSIAS_RELAY_PREFLIGHT_REEXEC TILLANDSIAS_RELAY_PREFLIGHT_ORIG_REF

# ── affordance + timing, best-effort, never disturb the wrapped rc ─────────
_afford() { printf '  why: %s\n  remedy: %s\n' "$1" "$2" >&2; }

. "$SELF_DIR/timing-log.sh" 2>/dev/null || true
command -v timing_emit >/dev/null 2>&1 || { timing_now_ms() { echo 0; }; timing_emit() { return 0; }; }
. "$SELF_DIR/plan-binary-probe.sh" 2>/dev/null || true

T0="$(timing_now_ms)"

_item() { # name verdict t0 — t0=0 (or absent) means "no instrument", print 0
    local _dur=0
    case "${3:-}" in '' | 0 | *[!0-9]*) ;; *) _dur=$(( $(timing_now_ms) - $3 )); [ "$_dur" -ge 0 ] 2>/dev/null || _dur=0 ;; esac
    echo "item: $1 $2 $_dur" >&2
}

# Run "$@", captured (stdout+stderr) into $_CAP_OUT, return its exit code.
# Command substitution, not a temp file: no /tmp path, no PID-reuse race,
# and nothing survives this process to clean up.
# ORDER 1520-zjmk: every child gets /dev/null for stdin. The fixture, crate and
# litmus phases run children INSIDE `while read … done <<heredoc` loops, so a
# child that reads stdin (test-preflight-front-door did) drains the list and
# the loop ends early with nothing refused — measured on land115: fixtures=6,
# two ran, verdict ok.
_cap() { _CAP_OUT="$("$@" 2>&1 </dev/null)"; return $?; }

STUB=0
[ "${TILLANDSIAS_RELAY_PREFLIGHT_STUB:-0}" = 1 ] && STUB=1

# ── args ─────────────────────────────────────────────────────────────────────
BASE="origin/linux-next"
PLAN_MODE=0
ALL_COVERING=0
KEEP_GOING=0
refs=()
while [ $# -gt 0 ]; do
    case "$1" in
        --base) BASE="${2:-}"; shift 2 ;;
        --plan) PLAN_MODE=1; shift ;;
        --all-covering) ALL_COVERING=1; shift ;;
        --keep-going) KEEP_GOING=1; shift ;;
        --) shift; while [ $# -gt 0 ]; do refs+=("$1"); shift; done ;;
        -*)
            echo "refused:relay-preflight:usage:unknown-argument"
            _afford "relay-preflight.sh does not recognise '$1'" \
                "scripts/relay-preflight.sh <ref>... [--base <ref>] [--plan] [--all-covering] [--keep-going]"
            exit 2 ;;
        *) refs+=("$1"); shift ;;
    esac
done

if [ ${#refs[@]} -eq 0 ]; then
    echo "refused:relay-preflight:usage:no-refs"
    _afford "relay-preflight merges one or more refs onto a scratch branch and nothing was named" \
        "scripts/relay-preflight.sh <ref>... [--base origin/linux-next] [--plan]"
    exit 2
fi

# ── arm 6: dirty worktree, refused BEFORE any fetch ─────────────────────────
# .claude/worktrees/ is agent worktree scratch and out of scope: it is
# .gitignore'd already, but a defensive filter keeps this true even if that
# ever lapses (rule: the script must treat it as out of scope).
_dirty="$(git status --porcelain 2>/dev/null | grep -v '^?? \.claude/worktrees/' || true)"
if [ -n "$_dirty" ]; then
    echo "refused:relay-preflight:dirty-worktree"
    _afford "the working tree or index carries uncommitted changes, and a relay preflight merges and gates a committed tree only" \
        "commit, stash (scripts/salvage-dirty-worktree.sh for an ungated tree), or discard, then re-run"
    timing_emit relay-preflight relay "$T0" 1
    exit 1
fi

if [ -n "$RP_REEXEC" ]; then
    # Re-executed by the pre-merge copy (1522-ey4h): already merged, on the
    # relay branch. Take the restore point from it; do not fetch or merge again.
    RELAY_BRANCH="$RP_REEXEC"
    ORIG_REF="$RP_REEXEC_ORIG_REF"
    [ -n "$ORIG_REF" ] || ORIG_REF="$(git rev-parse HEAD)"
    _item reexec:merged-copy ok 0
fi

_restore_clean() {
    git merge --abort >/dev/null 2>&1 || true
    git checkout -q "$ORIG_REF" >/dev/null 2>&1 || true
    git branch -D "$RELAY_BRANCH" >/dev/null 2>&1 || true
}

# ORDER 2252-2mnf: the one restore, on every exit. A no-op unless this checkout
# still stands on the relay branch. `exec` (the re-exec below) runs no EXIT trap;
# the merged copy sets its own.
_restore_caller() {
    [ -n "${RELAY_BRANCH:-}" ] && [ -n "${ORIG_REF:-}" ] || return 0
    [ "$(git symbolic-ref --short -q HEAD)" = "$RELAY_BRANCH" ] || return 0
    git merge --abort >/dev/null 2>&1 || true
    if git checkout -q "$ORIG_REF" >/dev/null 2>&1; then
        echo "note:relay-preflight:restored:$ORIG_REF — the merged tree is on $RELAY_BRANCH" >&2
    else
        echo "warn:relay-preflight:not-restored — this checkout is still on $RELAY_BRANCH" >&2
        echo "  why: git could not check $ORIG_REF out (a run may have left files modified: git status)" >&2
        echo "  remedy: clear what git status names, then git checkout $ORIG_REF, before committing anything" >&2
    fi
}
trap _restore_caller EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

if [ -z "$RP_REEXEC" ]; then
ORIG_REF="$(git symbolic-ref --short -q HEAD || true)"
[ -n "$ORIG_REF" ] || ORIG_REF="$(git rev-parse HEAD)"

# ── phase 1: fetch, cut relay/<utc> from --base, merge each ref in order ───
_t="$(timing_now_ms)"
if ! _cap git fetch -q origin; then
    _item fetch red "$_t"
    printf '%s\n' "$_CAP_OUT" | sed 's/^/  /' >&2
    echo "refused:relay-preflight:merge:fetch-failed"
    _afford "origin could not be fetched, so --base cannot be trusted current" \
        "check network/remote access (git fetch -q origin) and re-run"
    timing_emit relay-preflight relay "$T0" 1
    exit 1
fi
_item fetch ok "$_t"

if ! git rev-parse --verify -q "$BASE^{commit}" >/dev/null 2>&1; then
    echo "refused:relay-preflight:merge:base-unresolved:$BASE"
    _afford "the named base '$BASE' does not resolve to a commit here" \
        "pass a base this checkout has (git rev-parse --verify $BASE), or fetch it first"
    timing_emit relay-preflight relay "$T0" 1
    exit 1
fi

UTC="$(date -u +%Y%m%dt%H%M%Sz)"
RELAY_BRANCH="relay/$UTC"
if ! git checkout -q -B "$RELAY_BRANCH" "$BASE" >/dev/null 2>&1; then
    echo "refused:relay-preflight:merge:scratch-branch-failed:$RELAY_BRANCH"
    _afford "git could not create the scratch branch $RELAY_BRANCH from $BASE" \
        "check for a ref name collision or a detached/locked HEAD, then re-run"
    timing_emit relay-preflight relay "$T0" 1
    exit 1
fi


for ref in ${refs[@]+"${refs[@]}"}; do
    if ! git rev-parse --verify -q "$ref^{commit}" >/dev/null 2>&1; then
        _restore_clean
        echo "refused:relay-preflight:merge:ref-unresolved:$ref"
        _afford "the ref '$ref' does not resolve to a commit here" \
            "fetch or name a ref this checkout has, then re-run"
        timing_emit relay-preflight relay "$T0" 1
        exit 1
    fi
    _t="$(timing_now_ms)"
    # ORDER 2110-ghw2: the scratch merge commit is never pushed, but git still
    # needs a committer. Inside the builder toolbox the hostname is `toolbx`
    # with no domain, so git's auto-detected address is `<user>@toolbx.(none)`
    # and it REFUSES ("Committer identity unknown"), which this tool reported
    # as merge-conflict (yoga, 2026-11-20). Only when git has no identity of
    # its own; a configured one is used as before.
    _ident=()
    git var GIT_COMMITTER_IDENT >/dev/null 2>&1 \
        || _ident=(-c user.name=relay-preflight -c user.email=relay-preflight@invalid)
    if ! _cap git ${_ident[@]+"${_ident[@]}"} merge --no-ff --no-edit "$ref"; then
        _item "merge:$ref" red "$_t"
        printf '%s\n' "$_CAP_OUT" | sed 's/^/  /' >&2
        _restore_clean
        echo "refused:relay-preflight:merge:merge-conflict:$ref"
        _afford "merging $ref onto $RELAY_BRANCH (from $BASE) conflicted" \
            "resolve the conflict locally on a work ref, push, and let relay-preflight try again"
        timing_emit relay-preflight relay "$T0" 2
        exit 2
    fi
    _item "merge:$ref" ok "$_t"
done

# 1522-ey4h: the merged tree carries a different copy of this tool. Run THAT.
if [ -n "$RP_SNAPSHOT" ] && [ -f "$ROOT/scripts/relay-preflight.sh" ] \
   && ! cmp -s "$RP_SNAPSHOT" "$ROOT/scripts/relay-preflight.sh"; then
    rm -f "$RP_SNAPSHOT"
    export TILLANDSIAS_RELAY_PREFLIGHT_REEXEC="$RELAY_BRANCH" TILLANDSIAS_RELAY_PREFLIGHT_ORIG_REF="$ORIG_REF"
    exec bash "$ROOT/scripts/relay-preflight.sh" ${RP_ORIG_ARGS[@]+"${RP_ORIG_ARGS[@]}"}
fi
fi
[ -n "$RP_SNAPSHOT" ] && rm -f "$RP_SNAPSHOT"

MERGED_SHA="$(git rev-parse --short HEAD)"

# ── shared diff surfaces, computed ONCE ─────────────────────────────────────
DIFF_ALL="$(git diff --name-only "$BASE"...HEAD 2>/dev/null | LC_ALL=C sort -u)"
DIFF_SCRIPTS="$(printf '%s\n' "$DIFF_ALL" | grep -E '^scripts/.*\.sh$' || true)"
# ORDER 2415-ea3h: the fixture phase's subjects are the shell AND Lua scripts the
# diff touched. DIFF_SCRIPTS stays *.sh for the deciders that read it.
DIFF_SUBJECTS="$(printf '%s\n' "$DIFF_ALL" | grep -E '^scripts/.*\.(sh|lua)$' || true)"
FRAGMENTS_ADDED=0
if grep -q '^plan/index\.d/' <<<"$DIFF_ALL"; then FRAGMENTS_ADDED=1; fi

# ── phase 2: plan-binary currency, only IF the surface moved ───────────────
if grep -q '^crates/tillandsias-plan/' <<<"$DIFF_ALL"; then
    if [ "$STUB" = 1 ]; then
        _item cycle-preflight skip:stub 0
        _item check-plan-binary-current skip:stub 0
    else
        _t="$(timing_now_ms)"
        _cap bash "$SELF_DIR/cycle-preflight.sh"; _cp_rc=$?
        if [ "$_cp_rc" -ne 0 ] || grep -q '^blocked:' <<<"$_CAP_OUT"; then
            _item cycle-preflight red "$_t"
            printf '%s\n' "$_CAP_OUT" | sed 's/^/  /' >&2
            echo "refused:relay-preflight:cycle-preflight:$(printf '%s' "$_CAP_OUT" | tail -1)"
            _afford "the plan binary must rebuild after a merge that touches crates/tillandsias-plan, and cycle-preflight refused" \
                "read the cycle-preflight output above, fix it, then re-run"
            _restore_clean
            timing_emit relay-preflight relay "$T0" 1
            exit 1
        fi
        _item cycle-preflight ok "$_t"
        _t="$(timing_now_ms)"
        if ! _cap bash "$SELF_DIR/check-plan-binary-current.sh"; then
            _item check-plan-binary-current red "$_t"
            printf '%s\n' "$_CAP_OUT" | sed 's/^/  /' >&2
            echo "refused:relay-preflight:check-plan-binary-current"
            _afford "the rebuilt plan binary does not carry the semantics check-plan-binary-current.sh expects" \
                "read scripts/lua/test-expire-claims-write-is-opt-in.lua's output above, fix it, then re-run"
            _restore_clean
            timing_emit relay-preflight relay "$T0" 1
            exit 1
        fi
        _item check-plan-binary-current ok "$_t"
    fi
fi

# ── phase 3: deciders, judged by rc only ────────────────────────────────────
DECIDER_NAMES="check-bash-dialect check-sigpipe-verdict-pipelines-added check-plan-binary-probe-usage check-litmus-pin-claims check-script-exec-bits check-added-fragments-parse check-scorable-obligation-added check-gate-step-regimes check-added-test-is-referenced check-refusal-affordance-added check-rust-source-pin-added check-no-python-scripts check-jq-callsite-ratchet preflight-fixtures-default-target check-issue-citation-convention trace-coverage check-carried-obligations"

PLAN_BIN=""
POLICY_BIN=""
if [ "$FRAGMENTS_ADDED" = 1 ] && [ "$STUB" != 1 ]; then
    command -v resolve_plan_binary >/dev/null 2>&1 && PLAN_BIN="$(resolve_plan_binary 2>/dev/null || true)"
    if command -v resolve_target_binary >/dev/null 2>&1; then
        POLICY_BIN="$(resolve_target_binary tillandsias-policy release "$ROOT" 2>/dev/null || true)"
        [ -n "$POLICY_BIN" ] || POLICY_BIN="$(resolve_target_binary tillandsias-policy debug "$ROOT" 2>/dev/null || true)"
    fi
    [ -n "$PLAN_BIN" ] && DECIDER_NAMES="$DECIDER_NAMES plan-strict-fragments"
    [ -n "$POLICY_BIN" ] && DECIDER_NAMES="$DECIDER_NAMES policy-plan-orders"
fi

# _lua_runner <decider> -> sets _lb, or DEC_OUT and returns 3. 1384-ddua: a Lua
# decider runs through the one runner. No runner is a loud could-not-run
# (rc 3), which this phase refuses like any rc.
_lua_runner() {
    _lb=""
    command -v resolve_plan_binary >/dev/null 2>&1 && _lb="$(resolve_plan_binary 2>/dev/null || true)"
    if [ -z "$_lb" ] || ! grep -qx script <<<"$("$_lb" capabilities 2>/dev/null)"; then
        DEC_OUT="could-not-run:$1:no-script-runner — no tillandsias-plan with \`script run\` resolves; rebuild it (cargo build --release -p tillandsias-plan)"
        return 3
    fi
}

_run_decider() { # name -> sets DEC_OUT, returns rc
    local name="$1" _lb=""
    case "$name" in
        # The runner finds its repo root from TILLANDSIAS_REPO_ROOT, then
        # PROJECT_ROOT, then cwd; a caller (the litmus runner) may export
        # PROJECT_ROOT for another tree, so pin THIS one.
        check-bash-dialect)
            _lua_runner "$name" || return 3
            _cap env TILLANDSIAS_REPO_ROOT="$ROOT" TILLANDSIAS_SCRIPT_RUNNER_BIN="$_lb" "$_lb" script run "$SELF_DIR/lua/check-bash-dialect.lua" ;;
        # 1577-568c: the landing switch. A merged change that touches a
        # carried-obligation backlog's area and neither pays an item nor
        # carries a `Carried-Waiver:` trailer refuses here, as the land queue
        # evicts it. HEAD is the relay branch, so every ref's commits are read.
        check-carried-obligations)
            _lua_runner "$name" || return 3
            _cap env TILLANDSIAS_REPO_ROOT="$ROOT" TILLANDSIAS_CARRIED_BASE="$BASE" "$_lb" script run "$SELF_DIR/lua/check-carried-obligations.lua" -- --landing ;;
        check-sigpipe-verdict-pipelines-added)
            # 2701-gr4c: a Lua decider since its port.
            _lua_runner "$name" || return 3
            _cap env TILLANDSIAS_REPO_ROOT="$ROOT" TILLANDSIAS_SIGPIPE_ROOT="$ROOT" TILLANDSIAS_SIGPIPE_BASE="$BASE" "$_lb" script run "$SELF_DIR/lua/check-sigpipe-verdict-pipelines-added.lua" ;;
        check-plan-binary-probe-usage)
            # 2701-gr4c: a Lua decider since its port; PLAN_PROBE_ROOT pins THIS tree.
            _lua_runner "$name" || return 3
            _cap env TILLANDSIAS_REPO_ROOT="$ROOT" PLAN_PROBE_ROOT="$ROOT" "$_lb" script run "$SELF_DIR/lua/check-plan-binary-probe-usage.lua" ;;
        check-litmus-pin-claims)
            # 2706-pxc6: a Lua decider since its port.
            _lua_runner "$name" || return 3
            _cap env TILLANDSIAS_REPO_ROOT="$ROOT" "$_lb" script run "$SELF_DIR/lua/check-litmus-pin-claims.lua" ;;
        check-script-exec-bits)
            # 2754-yygq: a Lua decider since its port.
            _lua_runner "$name" || return 3
            _cap env TILLANDSIAS_REPO_ROOT="$ROOT" "$_lb" script run "$SELF_DIR/lua/check-script-exec-bits.lua" ;;
        check-added-fragments-parse)
            _lua_runner "$name" || return 3
            _cap env TILLANDSIAS_REPO_ROOT="$ROOT" TILLANDSIAS_FRAGMENT_PARSE_BASE="$BASE" TILLANDSIAS_SCRIPT_RUNNER_BIN="$_lb" "$_lb" script run "$SELF_DIR/lua/check-added-fragments-parse.lua" ;;
        check-scorable-obligation-added)
            # 2790-nnae: a Lua decider since its port.
            _lua_runner "$name" || return 3
            _cap env TILLANDSIAS_REPO_ROOT="$ROOT" "$_lb" script run "$SELF_DIR/lua/check-scorable-obligation-added.lua" -- "$BASE" ;;
        check-gate-step-regimes)
            _lua_runner "$name" || return 3
            _cap env TILLANDSIAS_REPO_ROOT="$ROOT" "$_lb" script run "$SELF_DIR/lua/check-gate-step-regimes.lua" ;;
        check-added-test-is-referenced)
            # 2632-fmvu: a Lua decider since its port.
            _lua_runner "$name" || return 3
            _cap env TILLANDSIAS_REPO_ROOT="$ROOT" TILLANDSIAS_ADDED_TEST_BASE="$BASE" "$_lb" script run "$SELF_DIR/lua/check-added-test-is-referenced.lua" ;;
        check-refusal-affordance-added)
            # 2754-yygq: a Lua decider since its port.
            _lua_runner "$name" || return 3
            _cap env TILLANDSIAS_REPO_ROOT="$ROOT" TILLANDSIAS_AFFORDANCE_BASE="$BASE" "$_lb" script run "$SELF_DIR/lua/check-refusal-affordance-added.lua" ;;
        check-rust-source-pin-added)
            _lua_runner "$name" || return 3
            _cap env TILLANDSIAS_REPO_ROOT="$ROOT" TILLANDSIAS_RUST_PIN_BASE="$BASE" "$_lb" script run "$SELF_DIR/lua/check-rust-source-pin-added.lua" ;;
        check-no-python-scripts)
            _lua_runner "$name" || return 3
            _cap env TILLANDSIAS_REPO_ROOT="$ROOT" "$_lb" script run "$SELF_DIR/lua/check-no-python-scripts.lua" ;;
        check-jq-callsite-ratchet)
            # 2701-gr4c: a Lua decider since its port.
            _lua_runner "$name" || return 3
            _cap env TILLANDSIAS_REPO_ROOT="$ROOT" "$_lb" script run "$SELF_DIR/lua/check-jq-callsite-ratchet.lua" -- --root "$ROOT" ;;
        preflight-fixtures-default-target) DEC_OUT="$(TILLANDSIAS_DEFAULT_TARGET_BASE="$BASE" bash "$SELF_DIR/preflight-fixtures-default-target.sh" 2>&1)"; return $? ;;
        check-issue-citation-convention)
            # 2800-fxsm: a Lua decider since its port.
            _lua_runner "$name" || return 3
            _cap env TILLANDSIAS_ISSUE_CITATION_BASE="$BASE" "$_lb" script run "$SELF_DIR/lua/check-issue-citation-convention.lua" ;;
        trace-coverage)
            # 2624-tclu: the ghost-trace ratchet is Lua since scripts/trace-coverage.sh's port.
            _lua_runner "$name" || return 3
            _cap "$_lb" script run "$SELF_DIR/lua/trace-coverage.lua" -- --gate --root "$ROOT" ;;
        plan-strict-fragments) DEC_OUT="$("$PLAN_BIN" check --strict-fragments 2>&1)"; return $? ;;
        policy-plan-orders) DEC_OUT="$("$POLICY_BIN" plan-orders --index plan/index.yaml 2>&1)"; return $? ;;
        *) DEC_OUT="unknown decider $name"; return 3 ;;
    esac
    local _rc=$?
    DEC_OUT="$_CAP_OUT"
    return "$_rc"
}

decider_n=0
FIRST_FAIL_TOKEN=""
FIRST_FAIL_RC=0
for name in $DECIDER_NAMES; do
    if [ "$PLAN_MODE" = 1 ]; then
        echo "plan:decider:$name"
        decider_n=$((decider_n + 1))
        continue
    fi
    # check-no-python-scripts, in scripts/lua/ since 1630-dwab, is unlike its siblings: it unconditionally
    # `cargo build`s tillandsias-policy before it can even ask its question
    # (its own header names this — "preflight: serial — cargo-builds ...").
    # That is a CARGO phase by the packet's own definition, so it is stubbed
    # loudly rather than silently, same as cycle-preflight/fmt/crate tests.
    if [ "$name" = "check-no-python-scripts" ] && [ "$STUB" = 1 ]; then
        _item "$name" skip:stub 0
        decider_n=$((decider_n + 1))
        continue
    fi
    _t="$(timing_now_ms)"
    if _run_decider "$name"; then
        _item "$name" ok "$_t"
        decider_n=$((decider_n + 1))
    else
        _item "$name" red "$_t"
        printf '%s\n' "$DEC_OUT" | sed 's/^/  /' >&2
        decider_n=$((decider_n + 1))
        if [ "$KEEP_GOING" != 1 ]; then
            echo "refused:relay-preflight:deciders:$name"
            _afford "$name refused on the merged tree (its own output is above)" \
                "fix what $name named, commit onto the ref that carries it, and re-run relay-preflight"
            _restore_clean
            timing_emit relay-preflight relay "$T0" 1
            exit 1
        fi
        [ -n "$FIRST_FAIL_TOKEN" ] || { FIRST_FAIL_TOKEN="deciders:$name"; FIRST_FAIL_RC=1; }
    fi
done

# BEGIN-DERIVED-CHECKS
# ORDER 2282-asxn — EVERY check-* DECIDER THE DIFF TOUCHES, DERIVED. The list
# above is hand-kept, and what it left out was learned from evictions, a full
# gate each (2026-11-24: check-gate-step-inputs #1109, native-argv-added #1135,
# check-shell-ratchet #1190). gate-changed derives the population from build.sh
# and gate-steps.d and the selection from the diff, so a decider wired tomorrow
# is run with no edit here. A change it cannot scope runs every check-*.
derived_state="skip"
if [ "$PLAN_MODE" = 1 ]; then
    derived_state="plan"
    TILLANDSIAS_GATE_DIFF_BASE="$BASE" bash "$SELF_DIR/gate-changed.sh" --list --checks "$BASE" 2>/dev/null \
        | sed -n 's/^select:fixture:\([^ ]*\).*/plan:derived-check:\1/p'
elif [ "$STUB" = 1 ]; then
    derived_state="stub"
    _item derived-checks skip:stub 0
else
    _t="$(timing_now_ms)"
    # Roots by cwd, never by an exported root: check-archive-answerability tests a
    # COPY of the tree, and an inherited root sent its reads back to this one.
    _cap env -u TILLANDSIAS_REPO_ROOT -u PROJECT_ROOT TILLANDSIAS_GATE_DIFF_BASE="$BASE" bash "$SELF_DIR/gate-changed.sh" --run --checks "$BASE"
    _dc_rc=$?
    _dc_bad="$(sed -n 's/^fail:gate-changed:fixture:\([^ ]*\).*/\1/p' <<<"$_CAP_OUT")"
    _dc_bad="${_dc_bad%%$'\n'*}"
    if [ "$_dc_rc" -eq 0 ]; then
        derived_state="ok"
        _item derived-checks ok "$_t"
    else
        _dc_name="${_dc_bad##*/}"; _dc_name="${_dc_name%.*}"
        [ -n "$_dc_name" ] || _dc_name="could-not-run:rc=$_dc_rc"
        _item "derived-checks:$_dc_name" red "$_t"
        grep -v '^ok:gate-changed:fixture:\|^select:' <<<"$_CAP_OUT" | sed 's/^/  /' >&2
        if [ "$KEEP_GOING" != 1 ]; then
            echo "refused:relay-preflight:derived-checks:$_dc_name"
            _afford "a decider the gate runs on this diff refused on the merged tree (its own output is above)" \
                "fix what $_dc_name named, commit onto the ref that carries it, and re-run relay-preflight"
            _restore_clean
            timing_emit relay-preflight relay "$T0" 1
            exit 1
        fi
        [ -n "$FIRST_FAIL_TOKEN" ] || { FIRST_FAIL_TOKEN="derived-checks:$_dc_name"; FIRST_FAIL_RC=1; }
    fi
fi
# END-DERIVED-CHECKS

# ── phase 4: cargo fmt --check, when *.rs moved ─────────────────────────────
fmt_state="skip"
if grep -qE '\.rs$' <<<"$DIFF_ALL"; then
    if [ "$PLAN_MODE" = 1 ]; then
        fmt_state="plan"
    elif [ "$STUB" = 1 ]; then
        _item cargo-fmt skip:stub 0
        fmt_state="skip"
    else
        _t="$(timing_now_ms)"
        if _cap cargo fmt --check; then
            _item cargo-fmt ok "$_t"
            fmt_state="ok"
        else
            _item cargo-fmt red "$_t"
            printf '%s\n' "$_CAP_OUT" | sed 's/^/  /' >&2
            if [ "$KEEP_GOING" != 1 ]; then
                echo "refused:relay-preflight:fmt:cargo-fmt"
                _afford "cargo fmt --check found unformatted Rust in the merged tree" \
                    "run cargo fmt, commit, and re-run"
                _restore_clean
                timing_emit relay-preflight relay "$T0" 1
                exit 1
            fi
            [ -n "$FIRST_FAIL_TOKEN" ] || { FIRST_FAIL_TOKEN="fmt:cargo-fmt"; FIRST_FAIL_RC=1; }
            fmt_state="red"
        fi
    fi
fi
if [ "$PLAN_MODE" = 1 ]; then
    echo "plan:fmt:$([ "$fmt_state" = plan ] && echo ok || echo skip)"
fi

# ── phase 5: touched fixtures, LISTED before any of them run ────────────────
# ORDER 2415-ea3h (doris, relayed as 2413-3dap): the population and the subjects
# were *.sh only, so a Lua-only diff selected ZERO fixtures on every host and the
# line still read ok (fixtures=0 on every relay of 2026-11-26). Lua fixtures are
# scripts/lua/test-*.lua; a caller that sets only DIFF_SCRIPTS (a fixture cutting
# this block) still selects as before.
_all_fixtures="$(git ls-files 'scripts/test-*.sh' 'scripts/lua/test-*.lua' 2>/dev/null | grep -v '^scripts/test-support/' | LC_ALL=C sort -u)"
_fx_subjects="${DIFF_SUBJECTS-$DIFF_SCRIPTS}"
_set_a="$(printf '%s\n' "$_fx_subjects" | grep -E '^scripts/(test-[^/]+\.sh|lua/test-[^/]+\.lua)$' | grep -v '^scripts/test-support/' || true)"
# ORDER 1594-mtc3: DIFF_SCRIPTS includes the paths the diff DELETES, and every
# shell->lua port deletes a test-*.sh, so _set_a selected a fixture that no
# longer exists and reported it red ("No such file"; #314 on 2026-10-11).
# Keep only the ones present, as _set_b below already does.
# BEGIN-SET-A-EXISTS
_set_a_present=""
while IFS= read -r _fa; do
    [ -n "$_fa" ] && [ -f "$_fa" ] && _set_a_present="${_set_a_present}${_fa}
"
done <<SETAEOF
$_set_a
SETAEOF
_set_a="$_set_a_present"
# END-SET-A-EXISTS
_set_b=""
if [ -n "$_fx_subjects" ]; then
    while IFS= read -r _fx; do
        [ -n "$_fx" ] || continue
        [ -f "$_fx" ] || continue
        _hit=0
        while IFS= read -r _sp; do
            [ -n "$_sp" ] || continue
            grep -qF -- "$_sp" "$_fx" 2>/dev/null && { _hit=1; break; }
        done <<DIFFEOF
$_fx_subjects
DIFFEOF
        [ "$_hit" = 1 ] && _set_b="${_set_b}${_fx}
"
    done <<ALLEOF
$_all_fixtures
ALLEOF
fi
fixtures="$(printf '%s\n%s\n' "$_set_a" "$_set_b" | grep . | LC_ALL=C sort -u)"
fixture_n=0
if [ -n "$fixtures" ]; then
    fixture_n="$(printf '%s\n' "$fixtures" | grep -c .)"
fi
while IFS= read -r _fx; do
    [ -n "$_fx" ] || continue
    if [ "$PLAN_MODE" = 1 ]; then
        echo "plan:fixture:$(basename "$_fx" .sh)"
    else
        echo "item: fixture:$(basename "$_fx" .sh) selected 0" >&2
    fi
done <<FXEOF
$fixtures
FXEOF

# ORDER 2399-vsok: a fixture that drives the macOS VM (boots the guest through
# the installed tray, execs in it) declares `# drives-vm: <why>` in its header,
# and the preflight names it skipped unless this run opts in. It was selected
# on 2026-11-26 because it names a path the diff touched, and it drove the
# operator's VM through a stale dev tray for ~300 s. A bare `# drives-vm:` with
# no reason is not a declaration.
# BEGIN-DRIVES-VM
_drives_vm() { # fixture path: 0 when it declares drives-vm and the run did not opt in
    [ "${TILLANDSIAS_RELAY_DRIVE_VM:-0}" = 1 ] && return 1
    grep -qE '^# drives-vm: [^ ]' "$1" 2>/dev/null
}
# END-DRIVES-VM
if [ "$PLAN_MODE" != 1 ]; then
    _fx_ran=0
    while IFS= read -r _fx; do
        [ -n "$_fx" ] || continue
        _name="fixture:$(basename "$_fx" .sh)"
        _t="$(timing_now_ms)"
        _fx_ran=$((_fx_ran + 1))
        if _drives_vm "$_fx"; then
            _item "$_name" skip-drives-vm 0
            echo "skip:relay-preflight:$_name:drives-the-macos-vm — set TILLANDSIAS_RELAY_DRIVE_VM=1 to run it (2399-vsok)" >&2
            continue
        fi
        # 2415-ea3h: a .lua fixture runs through the one runner; no runner is red
        # (DEC_OUT says why), never a skip.
        _fx_cmd=(bash "$_fx")
        if [ "${_fx%.lua}" != "$_fx" ]; then
            # 2419-8him: 175 Lua fixtures read TILLANDSIAS_PLAN_BIN or ..._SCRIPT_RUNNER_BIN and
            # refuse without it, so the runner is named to the fixture as well as running it.
            if _lua_runner "$_name"; then _fx_cmd=(env TILLANDSIAS_PLAN_BIN="$_lb" TILLANDSIAS_SCRIPT_RUNNER_BIN="$_lb" "$_lb" script run "$_fx"); else _fx_cmd=(sh -c 'printf "%s\n" "$1"; exit 3' _ "$DEC_OUT"); fi
        fi
        if _cap "${_fx_cmd[@]}"; then
            _item "$_name" ok "$_t"
        else
            _item "$_name" red "$_t"
            printf '%s\n' "$_CAP_OUT" | sed 's/^/  /' >&2
            if [ "$KEEP_GOING" != 1 ]; then
                echo "refused:relay-preflight:fixtures:$(basename "$_fx" .sh)"
                _afford "$_fx failed on the merged tree" \
                    "run it directly for the full output, fix it, commit, and re-run"
                _restore_clean
                timing_emit relay-preflight relay "$T0" 1
                exit 1
            fi
            [ -n "$FIRST_FAIL_TOKEN" ] || { FIRST_FAIL_TOKEN="fixtures:$(basename "$_fx" .sh)"; FIRST_FAIL_RC=1; }
        fi
    done <<FXEOF2
$fixtures
FXEOF2
    # The count this phase reports is the count it RAN (1520-zjmk): a loop that
    # ends early must refuse, never print fixtures=<selected> over a subset.
    if [ "$_fx_ran" != "$fixture_n" ]; then
        echo "refused:relay-preflight:fixtures:population:ran=$_fx_ran:selected=$fixture_n"
        _afford "the fixture phase selected $fixture_n fixture(s) but ran $_fx_ran; the loop ended early, so the rest were never judged" \
            "run the unlisted fixtures directly (the selected list is above), and report the loop against 1520-zjmk"
        _restore_clean
        timing_emit relay-preflight relay "$T0" 1
        exit 1
    fi
fi

# ── phase 6: crate tests for touched crates ─────────────────────────────────
crate_dirs="$(printf '%s\n' "$DIFF_ALL" | awk -F/ '$1=="crates" && NF>=2 {print $1"/"$2}' | LC_ALL=C sort -u)"
crate_n=0
crate_names=""
if [ -n "$crate_dirs" ]; then
    while IFS= read -r _cd; do
        [ -n "$_cd" ] || continue
        [ -f "$_cd/Cargo.toml" ] || continue
        _cn="$(awk -F'"' '/^name[[:space:]]*=/{print $2; exit}' "$_cd/Cargo.toml" 2>/dev/null)"
        [ -n "$_cn" ] || _cn="$(basename "$_cd")"
        crate_names="${crate_names}${_cn}
"
        crate_n=$((crate_n + 1))
    done <<CDEOF
$crate_dirs
CDEOF
fi
# 2065-skdk: ANY headless source, not only src/tray/. The tray,listen-vsock
# tests count what other modules register (mcp_socket.rs's tool list): #1034
# changed only mcp_socket.rs and audio_studio.rs, skipped this pass, and was
# evicted at the land gate on three tool-count pins.
# BEGIN-TRAY-TRIGGER
_tray_touched=0
grep -qE '^crates/tillandsias-headless/(src|tests)/|^crates/tillandsias-headless/Cargo\.toml$' <<<"$DIFF_ALL" && _tray_touched=1
# END-TRAY-TRIGGER

if [ "$PLAN_MODE" = 1 ]; then
    while IFS= read -r _cn; do
        [ -n "$_cn" ] || continue
        echo "plan:crate:$_cn"
    done <<CNEOF
$crate_names
CNEOF
    [ "$_tray_touched" = 1 ] && echo "plan:crate:tillandsias-headless+tray,listen-vsock"
else
    while IFS= read -r _cn; do
        [ -n "$_cn" ] || continue
        if [ "$STUB" = 1 ]; then
            _item "cargo-test:$_cn" skip:stub 0
            continue
        fi
        _t="$(timing_now_ms)"
        if _cap cargo test -p "$_cn"; then
            _item "cargo-test:$_cn" ok "$_t"
        else
            _item "cargo-test:$_cn" red "$_t"
            printf '%s\n' "$_CAP_OUT" | sed 's/^/  /' >&2
            if [ "$KEEP_GOING" != 1 ]; then
                echo "refused:relay-preflight:crates:$_cn"
                _afford "cargo test -p $_cn failed on the merged tree" \
                    "reproduce locally (cargo test -p $_cn), fix, commit, and re-run"
                _restore_clean
                timing_emit relay-preflight relay "$T0" 1
                exit 1
            fi
            [ -n "$FIRST_FAIL_TOKEN" ] || { FIRST_FAIL_TOKEN="crates:$_cn"; FIRST_FAIL_RC=1; }
        fi
    done <<CNEOF2
$crate_names
CNEOF2
    if [ "$_tray_touched" = 1 ]; then
        if [ "$STUB" = 1 ]; then
            _item "cargo-test:tillandsias-headless+tray" skip:stub 0
        else
            _t="$(timing_now_ms)"
            if _cap cargo test -p tillandsias-headless --features tray,listen-vsock -- --test-threads=1; then
                _item "cargo-test:tillandsias-headless+tray" ok "$_t"
            else
                _item "cargo-test:tillandsias-headless+tray" red "$_t"
                printf '%s\n' "$_CAP_OUT" | sed 's/^/  /' >&2
                if [ "$KEEP_GOING" != 1 ]; then
                    echo "refused:relay-preflight:crates:tillandsias-headless+tray"
                    _afford "the tray,listen-vsock serial pass failed on the merged tree" \
                        "reproduce locally, fix, commit, and re-run"
                    _restore_clean
                    timing_emit relay-preflight relay "$T0" 1
                    exit 1
                fi
                [ -n "$FIRST_FAIL_TOKEN" ] || { FIRST_FAIL_TOKEN="crates:tillandsias-headless+tray"; FIRST_FAIL_RC=1; }
            fi
        fi
    fi
fi

# ── phase 7: covering litmus, scoped (T4, 1437-yfuh) ────────────────────────
litmus_run=0
litmus_deferred=0
_lcs_args=(--relay-scope); [ "$ALL_COVERING" != 1 ] || _lcs_args+=(--all-covering)
_lcs_out="$(plan_lua_run "$SELF_DIR/lua/litmus-covering-specs.lua" -- "${_lcs_args[@]}" "$BASE" 2>/dev/null || true)"
case "$_lcs_out" in
    *ok:litmus-relay-scope:*)
        litmus_run="$(printf '%s\n' "$_lcs_out" | grep -c '^run:' || true)"
        litmus_deferred="$(printf '%s\n' "$_lcs_out" | grep -c '^deferred:' || true)"
        ;;
    # 2908-tjnj: no answer is not "nothing covers it". The count below stays 0/0.
    *) echo "relay-preflight: NOTICE — no covering litmus was selected or run: ${_lcs_out:-the query printed nothing}" >&2 ;;
esac
[ -n "${litmus_run:-}" ] || litmus_run=0
[ -n "${litmus_deferred:-}" ] || litmus_deferred=0

if [ "$PLAN_MODE" = 1 ]; then
    printf '%s\n' "$_lcs_out" | awk -F'\t' '$1 ~ /^(run|deferred):/ { split($1,a,":"); print "plan:litmus:" a[1] ":" a[2] }'
else
    _run_specs="$(printf '%s\n' "$_lcs_out" | awk -F'\t' '$1 ~ /^run:/ { split($1,a,":"); print a[3]"\t"$3 }')"
    if [ -n "$_run_specs" ]; then
        while IFS="$(printf '\t')" read -r _spec _size; do
            [ -n "$_spec" ] || continue
            if [ "$STUB" = 1 ]; then
                _item "litmus:$_spec" skip:stub 0
                continue
            fi
            _t="$(timing_now_ms)"
            if _cap bash "$SELF_DIR/run-litmus-test.sh" "$_spec" --phase pre-build --size "${_size:-instant}" --compact; then
                _item "litmus:$_spec" ok "$_t"
            else
                _item "litmus:$_spec" red "$_t"
                printf '%s\n' "$_CAP_OUT" | sed 's/^/  /' >&2
                if [ "$KEEP_GOING" != 1 ]; then
                    echo "refused:relay-preflight:litmus:$_spec"
                    _afford "litmus spec $_spec failed on the merged tree" \
                        "scripts/run-litmus-test.sh $_spec --phase pre-build --compact, fix, commit, and re-run"
                    _restore_clean
                    timing_emit relay-preflight relay "$T0" 1
                    exit 1
                fi
                [ -n "$FIRST_FAIL_TOKEN" ] || { FIRST_FAIL_TOKEN="litmus:$_spec"; FIRST_FAIL_RC=1; }
            fi
        done <<LTEOF
$_run_specs
LTEOF
    fi
fi

# ── phase 8: one verdict line ────────────────────────────────────────────────
if [ -n "$FIRST_FAIL_TOKEN" ]; then
    echo "refused:relay-preflight:$FIRST_FAIL_TOKEN"
    _afford "the first red phase under --keep-going was $FIRST_FAIL_TOKEN (every item ran; see the item: lines above)" \
        "fix what $FIRST_FAIL_TOKEN named, commit, and re-run"
    _restore_clean
    timing_emit relay-preflight relay "$T0" "$FIRST_FAIL_RC"
    exit "$FIRST_FAIL_RC"
fi

# ORDER 2415-ea3h: zero selected is legitimate (a plan-only diff) but is not a
# passing fixture run, so the count says not-run rather than 0. The ok: prefix
# is an interface (land queue, pushgreen) and stays.
_fx_field="$fixture_n"; [ "$fixture_n" = 0 ] && _fx_field=not-run

if [ "$PLAN_MODE" = 1 ]; then
    echo "ok:relay-preflight:plan:refs=${#refs[@]} deciders=$decider_n fixtures=$_fx_field crates=$crate_n litmus=${litmus_run}/${litmus_deferred}"
    timing_emit relay-preflight relay "$T0" 0
    exit 0
fi

echo "ok:relay-preflight:${MERGED_SHA}:refs=${#refs[@]} deciders=$decider_n fmt=${fmt_state} fixtures=$_fx_field crates=$crate_n litmus=${litmus_run}/${litmus_deferred}"
timing_emit relay-preflight relay "$T0" 0
exit 0
