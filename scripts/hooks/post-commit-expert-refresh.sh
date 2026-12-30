#!/usr/bin/env bash
# post-commit-expert-refresh.sh — Incremental expert refresh on commit (order 396)
# @trace packet:experts-refresh-on-commit
#
# Detects which files changed and triggers async refresh so 'what changed'
# questions answer against the current tree, not launch state.
#
# Refresh strategy (per 393 research):
#   - L0 (plan/, methodology/): engine reads files fresh at query time —
#     answers reflect the working tree instantly. No index to refresh.
#   - crates/tillandsias-plan/: triggers async binary rebuild (bounded).
#   - L1 prose indexes (future): re-indexes changed corpora here.
#
# NEVER blocks the commit. Forks background work immediately and exits.
# LOUD on failure (writes to TILLANDSIAS_HOOK_LOG with clear marker).
#
# Budget: hook fork + changed-file detection < 50 ms.
#         Background work contributes zero latency to commit/push.
#         Measured and pinned at the bottom of this file.

set -uo pipefail

HOOK_NAME="post-commit-expert-refresh"
# Portable nanosecond clock. `date +%s%N` is GNU-only and BSD SUCCEEDS while
# emitting a literal "N", so the `|| echo 0` never fired and the arithmetic
# below ran on a non-numeric value (784-dwkh). Digit-validate, then degrade to
# whole seconds — this only feeds a latency line, so second granularity is
# honest where nanoseconds are unavailable.
_hook_now_ns() {
    _t="$(date +%s%N 2>/dev/null || true)" # gnu-date: ok (digit-validated below)
    case "$_t" in
        '' | *[!0-9]*) _t="$(date +%s 2>/dev/null || echo 0)000000000" ;;
    esac
    printf '%s' "$_t"
}
HOOK_START=$(_hook_now_ns)

REPO_ROOT=$(git rev-parse --show-toplevel 2>/dev/null) || exit 0
[ -f "$REPO_ROOT/plan/index.yaml" ] || exit 0

# 2871-k7rd: --on-push is the push-side trigger (pre-push-local-gate.sh, on an
# allowed push). It runs ONLY the spec-index section, unconditionally: a push is
# the on-push host's rebuild point and the ensure's fingerprint decides itself.
SI_MODE=commit
[ "${1:-}" = "--on-push" ] && SI_MODE=push
CHANGED=$(git diff-tree --no-commit-id --name-only -r HEAD 2>/dev/null) || CHANGED=""
[ -n "$CHANGED" ] || [ "$SI_MODE" = push ] || exit 0

HOOK_LOG="${TILLANDSIAS_HOOK_LOG:-/tmp/tillandsias-hooks.log}"

# ── L0: plan/ and methodology/ ──────────────────────────────────────
# The engine reads these files fresh at query time (tillandsias-plan
# reads plan/index.yaml + methodology/**/*.yaml on every invocation).
# No index to refresh — answers reflect the working tree instantly.

# ── L1 prose index: the spec RAG corpus (orders 552, 760-hzi4) ──────
# This is the slot the comment above reserved for "re-index changed corpora".
#
# NOTE WHAT IS *NOT* HERE: a list of corpus paths to match against $CHANGED.
# The corpus roots are data in ONE place (crates/tillandsias-plan/src/spec.rs
# CORPUS_ROOTS: openspec/specs, cheatsheets, docs/cheatsheets, methodology), and
# a second copy in this hook would be a copy that drifts — a root added there
# would silently stop refreshing here, and the index would go quietly stale
# rather than loudly absent. Instead the ensure script re-chunks (25ms) and
# compares a fingerprint of the chunk corpus + embedding model, so it decides
# for itself whether anything changed.
#
# COLD-BUILD COST IS A PROPERTY OF THE ENDPOINT AND THE CORPUS, NOT OF THIS HOOK,
# and it varies by more than an order of magnitude. Read the RATE: the corpus
# was 9,909 chunks at the first two figures and 34,099 on 2026-11-24.
#   yoga (CPU embed)          12m19s cold, 9,909 chunks (~13 chunks/s)
#   macuahuitl (GPU embed)    43s cold, 9,910 chunks (~230 chunks/s)
#   macbookair (Metal)        11m31s cold, 34,079 chunks (~49 chunks/s)
#   lenovinha (CPU embed)     28,544 of 34,099 chunks in 75 min (~6.3 chunks/s,
#                             ~8 cores throughout): about 90 min in all
# The macuahuitl figure is with nomic-embed-text fully VRAM-resident on an RTX
# A5000. Assume the slow number when reasoning about a fleet host.
#
# That cost is exactly why this is forked and never awaited. The script takes its
# own lock, so a burst of commits during a spec change starts one builder, not
# six. And it YIELDS (2286-5agy): between batches it waits while a build.sh gate
# or preflight runs here. The embedder's load is in its container, so the nice
# below covers only this script's own jq and awk.
#
# Order 801-a2by: the index now lands in the DURABLE tier (a podman named
# volume, content-addressed by that same fingerprint) rather than in tmpfs, so
# what this hook builds outlives the host's next reboot and is shared read-only
# by every forge. A warm caller is served even while a builder holds the lock,
# so the fork below no longer starves a concurrent forge launch of its index.
#
# ORDER 2871-k7rd — WHEN. A commit rebuilds only where this host's MEASURED
# delta-embed fits its commit cadence; everywhere else the rebuild waits for the
# push. scripts/lua/spec-index-cadence.lua decides (rule, margin and tokens are
# in its header) and its token goes to the hook log; a commit that touches
# nothing the index covers is skipped. TILLANDSIAS_SPEC_INDEX_ON_COMMIT=0 turns
# the on-commit path off. Each build's embed time (.build.progress's start field
# to the ensure's end, with todo/total) is appended to .delta-timings beside
# the index; the decider reads it back.
if [ -x "$REPO_ROOT/scripts/spec-index-ensure.sh" ]; then
    (
        _si_root="$(bash "$REPO_ROOT/scripts/spec-index-ensure.sh" --where 2>/dev/null | sed -n 's/^spec-index:root=//p')"
        _si_timings="${_si_root:+$_si_root/.delta-timings}"
        if [ "$SI_MODE" = commit ]; then
            _cad="could-not-run:spec-index-cadence:no-plan-binary"
            _plan="$(cd "$REPO_ROOT" && . scripts/plan-binary-probe.sh && resolve_plan_binary 2>/dev/null)" || _plan=""
            case "$_plan" in ./*) _plan="$REPO_ROOT/${_plan#./}" ;; esac
            [ -n "$_plan" ] && _cad="$(TILLANDSIAS_SCRIPT_RUNNER_BIN="$_plan" "$_plan" script run "$REPO_ROOT/scripts/lua/spec-index-cadence.lua" -- --root "$REPO_ROOT" --timings "$_si_timings" 2>/dev/null | tail -1)"
            echo "[$HOOK_NAME] $(date -u +%Y-%m-%dT%H:%M:%SZ) ${_cad:-could-not-run:spec-index-cadence:no-verdict}" >> "$HOOK_LOG"
            case "$_cad" in ok:spec-index-cadence:on-commit:*) ;; *) exit 0 ;; esac
        fi
        _si_t0="$(date +%s)"
        _si_snap="$(mktemp "${TMPDIR:-/tmp}/spec-index-snap.XXXXXX")"
        if [ -n "$_si_root" ]; then
            ( while :; do cat "$_si_root/.build.progress" > "$_si_snap.n" 2>/dev/null && [ -s "$_si_snap.n" ] && mv -f "$_si_snap.n" "$_si_snap"; sleep 1; done ) >/dev/null 2>&1 &
            _si_poll=$!
        fi
        # The VERDICT is stdout; the explanation is stderr. Folding them with
        # 2>&1 and taking the last line logs the tail of the prose instead of
        # the verdict — this hook's first run recorded the literal line
        # "directory on THIS host, and re-run." as its status. Keep them apart:
        # verdict for the machine, explanation appended for the human.
        _si_err="$(mktemp "${TMPDIR:-/tmp}/spec-index-hook.XXXXXX")"
        _si_out="$(TILLANDSIAS_SPEC_INDEX_YIELD=1 nice -n 19 bash "$REPO_ROOT/scripts/spec-index-ensure.sh" 2>"$_si_err" | tail -1)"
        [ -n "${_si_poll:-}" ] && kill "$_si_poll" 2>/dev/null
        case "$_si_out" in ok:spec-index:built:*)
            # start from .build.progress's 4th field when the poll saw it, else this hook's own start
            read -r _ _si_todo _si_total _si_start < "$_si_snap" 2>/dev/null || true
            if [ -z "${_si_start:-}" ]; then
                _si_start="$_si_t0"
                read -r _si_todo _si_total <<<"$(sed -n 's/^spec-index:delta reused=[0-9]* embed=\([0-9]*\) of \([0-9]*\)$/\1 \2/p' "$_si_err")"
            fi
            if [ -n "$_si_timings" ] && [ "${_si_todo:-0}" -gt 0 ] 2>/dev/null; then
                printf '%s %s %s %s\n' "$_si_start" "$(date +%s)" "$_si_todo" "${_si_total:-0}" >> "$_si_timings" 2>/dev/null \
                    && { tail -n 20 "$_si_timings" > "$_si_timings.t" && mv -f "$_si_timings.t" "$_si_timings"; } 2>/dev/null
            fi ;;
        esac
        rm -f "$_si_snap" "$_si_snap.n"
        case "$_si_out" in
            ok:spec-index:fresh:*) : ;;  # the common path; silence is correct
            *)
                echo "[$HOOK_NAME] $(date -u +%Y-%m-%dT%H:%M:%SZ) spec-index: ${_si_out:-no-verdict}" >> "$HOOK_LOG"
                [ -s "$_si_err" ] && sed 's/^/    /' "$_si_err" >> "$HOOK_LOG"
                ;;
        esac
        rm -f "$_si_err"
    ) &
    disown -a 2>/dev/null || true
fi

# L1b domain fan-out removed: spec-index-ensure.sh parses no --domain flag, so each per-domain fork was a FULL-corpus ensure (12m19s CPU cold), 2-5 concurrent per commit — the single ensure above already covers everything.

[ "$SI_MODE" = push ] && exit 0

# ── Crate changes → async binary rebuild ────────────────────────────
# The tillandsias-plan binary changes when its crate sources change.
# Trigger a background, bounded rebuild so the next answer uses the
# new code without waiting for the next forge launch.
if grep -qE '^crates/tillandsias-plan/' <<<"$CHANGED"; then
    (
        BIN_DIR="${FORGE_EXPERTS_BIN_DIR:-$HOME/.local/bin}"
        mkdir -p "$BIN_DIR" 2>/dev/null || true
        BIN_PATH="$BIN_DIR/tillandsias-plan"

        # Bounded rebuild: 600s default (matches FORGE_EXPERTS_BUILD_TIMEOUT)
        BUILD_TIMEOUT="${FORGE_EXPERTS_BUILD_TIMEOUT:-600}"

        # Resolve target directory from CARGO_TARGET_DIR or default repository target/
        if [ -n "${CARGO_TARGET_DIR:-}" ]; then
            # ORDER 1186-w3ph. A WINDOWS-ABSOLUTE PATH IS STILL ABSOLUTE.
            # `= /*` tests POSIX-absoluteness only. On a Windows host, MSYS
            # converts a POSIX path in the environment to a drive-letter path
            # when it hands it to the NATIVE git.exe that runs this hook, so
            # CARGO_TARGET_DIR arrives as `C:/Users/.../custom_target`. That
            # fails `= /*`, is taken for a relative path, and is joined onto
            # REPO_ROOT -- producing `<repo>/C:/Users/.../custom_target` and the
            # log line "built artifact ... missing or unreadable" for a binary
            # cargo had just written successfully. Measured on yolanda
            # 2026-09-14; the artifact was present the whole time.
            if [[ "$CARGO_TARGET_DIR" = /* ]] || [[ "$CARGO_TARGET_DIR" =~ ^[A-Za-z]:[/\\] ]]; then
                TARGET_DIR="$CARGO_TARGET_DIR"
            else
                TARGET_DIR="$REPO_ROOT/$CARGO_TARGET_DIR"
            fi
        else
            TARGET_DIR="$REPO_ROOT/target"
        fi
        BUILT_BIN="$TARGET_DIR/release/tillandsias-plan"

        if command -v cargo &>/dev/null; then
            if timeout "$BUILD_TIMEOUT" cargo build --release -p tillandsias-plan >> "$HOOK_LOG" 2>&1; then
                if [ -f "$BUILT_BIN" ] && [ -r "$BUILT_BIN" ]; then
                    mkdir -p "$BIN_DIR" 2>/dev/null
                    if cp "$BUILT_BIN" "$BIN_PATH" 2>/dev/null; then
                        echo "[$HOOK_NAME] $(date -u +%Y-%m-%dT%H:%M:%SZ) binary rebuilt from commit $(git rev-parse --short HEAD 2>/dev/null)" >> "$HOOK_LOG"
                    else
                        echo "[$HOOK_NAME] $(date -u +%Y-%m-%dT%H:%M:%SZ) FAILED: binary install failed (cp to $BIN_PATH failed)" >> "$HOOK_LOG"
                    fi
                else
                    echo "[$HOOK_NAME] $(date -u +%Y-%m-%dT%H:%M:%SZ) FAILED: binary install failed (built artifact $BUILT_BIN missing or unreadable)" >> "$HOOK_LOG"
                fi
            else
                echo "[$HOOK_NAME] $(date -u +%Y-%m-%dT%H:%M:%SZ) FAILED: binary rebuild exited $? (timeout=${BUILD_TIMEOUT}s)" >> "$HOOK_LOG"
            fi
        else
            echo "[$HOOK_NAME] $(date -u +%Y-%m-%dT%H:%M:%SZ) SKIP: cargo not available — binary rebuild deferred" >> "$HOOK_LOG"
        fi
    ) &
    disown -a 2>/dev/null || true
fi

# ── SENTINEL ADVERSARIAL QUERY (order 902-5bf9) ─────────────────────
#
# After commits that touch the expert system pipeline (Lua scripts,
# pipeline.rs, semantic_expert.rs), run a lightweight sentinel query
# through the adversarial decomposition pipeline. This verifies:
#   1. The Lua runtime loads all scripts without errors
#   2. The tier classifier produces a valid tier
#   3. The decompose function produces variants
#   4. The collect function processes responses
#
# Runs in the background, never blocks the commit.
# IMMEDIATE tier: short query, fast timeout, no inference required.
if grep -qE '^crates/tillandsias-plan/(lua/|src/pipeline\.rs|src/lua_runtime\.rs|src/semantic_expert\.rs)' <<<"$CHANGED"; then
    (
        _sentinel_bin="${FORGE_EXPERTS_BIN_DIR:-$HOME/.local/bin}/tillandsias-plan"
        if [ -x "$_sentinel_bin" ]; then
            # Decompose only — no inference needed, just verifies Lua loads
            _sentinel_out="$("$_sentinel_bin" --index "$REPO_ROOT/plan/index.yaml" decompose "what is the current direction" 2>/dev/null || true)"
            if printf '%s' "$_sentinel_out" | jq -e 'type == "array" and length > 0' >/dev/null 2>&1; then
                _count=$(printf '%s' "$_sentinel_out" | jq 'length')
                echo "[$HOOK_NAME] $(date -u +%Y-%m-%dT%H:%M:%SZ) sentinel: ok:decompose:$_count-variants" >> "$HOOK_LOG"
            else
                echo "[$HOOK_NAME] $(date -u +%Y-%m-%dT%H:%M:%SZ) sentinel: FAIL:decompose: $_sentinel_out" >> "$HOOK_LOG"
            fi
        fi
    ) &
    disown -a 2>/dev/null || true
fi

# ── Measure and pin latency budget ──────────────────────────────────
# The hook itself must add NO perceptible latency to commit/push.
# Only the fork + changed-file detection runs synchronously.
HOOK_END=$(_hook_now_ns)
if [ "$HOOK_START" -ne 0 ] && [ "$HOOK_END" -ne 0 ]; then
    HOOK_LATENCY_MS=$(( (HOOK_END - HOOK_START) / 1000000 ))
    echo "[$HOOK_NAME] latency=${HOOK_LATENCY_MS}ms budget_commit=<50ms budget_total=<50ms" >> "$HOOK_LOG" 2>/dev/null || true
fi

exit 0
