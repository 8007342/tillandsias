#!/usr/bin/env bash
# =============================================================================
# harness-supervisor.sh — minimal PID-1 crash supervision for forge harnesses
# (order 767-nkkq; disposition chosen by 604-vmcg's forensics).
#
#   harness-supervisor <harness-name> <command> [args...]
#
# Today the agent harness is exec'd as PID 1, so a runtime fault (the
# build-id-verified Bun/JSC SIGSEGV class: 2026-08-03 + 2026-08-10 x86_64,
# 2026-07-27 arm64) kills the container with status 139 and NOTHING in the
# lane says so — only host-side systemd-coredump noticed, and in-flight work
# died silently (the 741-3y48 class, one level down).
#
# This wrapper stays PID 1 itself, runs the harness as a child, and:
#   * clean exit (rc < 128): passes the exit code through UNTOUCHED, with
#     zero wrapper output — the happy path is byte-identical to before;
#   * fatal signal (rc >= 128): emits ONE loud, machine-grepable line
#         fail:harness-crashed:harness=<name>:signal=<n>:rc=<rc>
#     on BOTH stdout and stderr (launchers capture different streams),
#     persists a crash-evidence file, and exits with the same rc so the
#     container status still tells the truth;
#   * NEVER restarts the agent. A crashed drain cycle must not re-run its
#     prompt unattended (packet constraint; the order-417 bounded-keepalive
#     precedent is about liveness probes, not agent re-runs — this is a
#     hard zero-restart policy, stricter on purpose);
#   * forwards SIGTERM/SIGINT to the child so `podman stop` semantics are
#     unchanged, and keeps bash's default PID-1 child reaping.
#
# Evidence surface (741-3y48 rules — the checkout is ephemeral): the loud
# stdout/stderr line IS the primary durable channel (every launcher — the
# litmus tee, the host lane runner, an attached operator — captures it), and
# a copy of the crash report is written to $TILLANDSIAS_CRASH_EVIDENCE_DIR
# (default /tmp/forge-crash-evidence; a fixture override and, in-forge, a
# surface the lifecycle log and any later harvest can read). The report
# names the signal, rc, harness, timestamp, and a last-output pointer
# (TILLANDSIAS_CRASH_LAST_OUTPUT, when the caller has one to offer).
# =============================================================================
set -uo pipefail

if [ "$#" -lt 2 ]; then
    echo "usage: harness-supervisor <harness-name> <command> [args...]" >&2
    exit 2
fi

HARNESS_NAME="$1"
shift

EVIDENCE_DIR="${TILLANDSIAS_CRASH_EVIDENCE_DIR:-/tmp/forge-crash-evidence}"

child_pid=0
# A signal WE forwarded is an ordered shutdown (`podman stop`, operator ^C) —
# the child dying of it is expected and must NOT read as a crash, or every
# graceful stop would emit a false crashed verdict. A fatal signal the
# supervisor never relayed (SEGV, ABRT, OOM-killer's KILL) stays loud.
forwarded_shutdown=0
forward() { # <signal>
    forwarded_shutdown=1
    [ "$child_pid" -gt 0 ] && kill -s "$1" "$child_pid" 2>/dev/null
}
trap 'forward TERM' TERM
trap 'forward INT' INT

supervise_start="$(date -u +%s)"
run_child() {
    "$@" &
    child_pid=$!
    # wait is interrupted by trapped signals; loop until the child truly exits.
    rc=127
    while :; do
        if wait "$child_pid"; then
            rc=0
            break
        else
            rc=$?
            # If the child is still alive, the wait was interrupted by a trap —
            # keep waiting. If it is gone, rc is the child's real status.
            kill -0 "$child_pid" 2>/dev/null || break
        fi
    done
}
run_child "$@"

# 2952-5rcx: a RECOVERABLE session error is continued, never torn down
# silently. `opencode run` (1.19.6) exits 1 on ANY session error, including a
# context overflow or a transient 503 the local router answered (macuahuitl
# 2026-12-18 23:20Z: the lane died 54 min in, nothing pushed). Only when the
# caller opts in (HARNESS_CONTINUE_MAX > 0, the --prompt lane), the exit is 1,
# no shutdown was forwarded, and the router stamped HARNESS_CONTINUE_MARKER
# during this run, the same command runs again with its LAST argument (the
# prompt) replaced by HARNESS_CONTINUE_FLAG (default --continue) and
# HARNESS_CONTINUE_PROMPT, at most HARNESS_CONTINUE_MAX times. Each one says so
# on both streams. A crash (rc >= 128) is still never restarted (767-nkkq).
continues=0
continue_max="${HARNESS_CONTINUE_MAX:-0}"
case "$continue_max" in ''|*[!0-9]*) continue_max=0 ;; esac
while [ "$rc" -eq 1 ] && [ "$continue_max" -gt 0 ] && [ "$forwarded_shutdown" -eq 0 ] \
    && [ -n "${HARNESS_CONTINUE_MARKER:-}" ] && [ -n "${HARNESS_CONTINUE_PROMPT:-}" ] && [ "$#" -ge 2 ]; do
    run_started="${run_started:-$supervise_start}"
    marker_ts="$(stat -c %Y "$HARNESS_CONTINUE_MARKER" 2>/dev/null || stat -f %m "$HARNESS_CONTINUE_MARKER" 2>/dev/null || echo 0)"
    reason="$(head -c 200 "$HARNESS_CONTINUE_MARKER" 2>/dev/null | tr -d '\n' | cut -d' ' -f2)"
    if [ "$marker_ts" -lt "$run_started" ]; then break; fi
    if [ "$continues" -ge "$continue_max" ]; then
        gave_up="fail:harness-continue-exhausted:harness=${HARNESS_NAME}:attempts=${continues}:reason=${reason:-unknown}:rc=${rc}"
        echo "$gave_up"
        echo "$gave_up" >&2
        break
    fi
    continues=$((continues + 1))
    note="note:harness-continue:harness=${HARNESS_NAME}:attempt=${continues}/${continue_max}:reason=${reason:-unknown}:rc=${rc}"
    echo "$note"
    echo "$note" >&2
    run_started="$(date -u +%s)"
    argv=("$@")
    unset 'argv[${#argv[@]}-1]'
    # 2965-g4cx (macuahuitl 2026-12-19 06:34Z: two --continue attempts replayed
    # the same oversize session and both overflowed): after a context overflow
    # the session is NOT continued. OpenCode 1.19.6 has no non-interactive
    # compaction (`run` has no compact flag, `session` only list/delete, and
    # /compact is a TUI keybind), so the same command runs in a FRESH session
    # (no continue flag) with HARNESS_CONTINUE_OVERFLOW_PROMPT, the original
    # prompt (the last argument) and, when set, HARNESS_CONTINUE_OVERFLOW_TAIL:
    # a first-turn-sized context, never the one that overflowed.
    if [ "$reason" = context-overflow ] && [ -n "${HARNESS_CONTINUE_OVERFLOW_PROMPT:-}" ]; then
        reseed="note:harness-continue-reseed:harness=${HARNESS_NAME}:attempt=${continues}:mode=fresh-session"
        echo "$reseed"
        echo "$reseed" >&2
        reseed_prompt="${HARNESS_CONTINUE_OVERFLOW_PROMPT}"$'\n\n'"${!#}"
        [ -n "${HARNESS_CONTINUE_OVERFLOW_TAIL:-}" ] && reseed_prompt+=$'\n\n'"${HARNESS_CONTINUE_OVERFLOW_TAIL}"
        run_child "${argv[@]}" "$reseed_prompt"
        continue
    fi
    run_child "${argv[@]}" "${HARNESS_CONTINUE_FLAG:---continue}" "$HARNESS_CONTINUE_PROMPT"
done

# 1941-rlim: a provider usage limit recorded DURING this run (by the log
# follower, lib-provider-limit.sh) ends it as itself: one verdict line on
# both streams and exit 75 (try again later), whatever the harness exit was.
# No record from this run, no output: the happy path is unchanged.
if [ -r "${TILLANDSIAS_PROVIDER_LIMIT_LIB:-/usr/local/lib/tillandsias/lib-provider-limit.sh}" ]; then
    # shellcheck source=/dev/null
    . "${TILLANDSIAS_PROVIDER_LIMIT_LIB:-/usr/local/lib/tillandsias/lib-provider-limit.sh}"
    limit_file="$(provider_limit_dir)/${HARNESS_NAME}"
    if [ -e "$limit_file" ] && [ "$(stat -c %Y "$limit_file" 2>/dev/null || stat -f %m "$limit_file" 2>/dev/null || echo 0)" -ge "$supervise_start" ] \
        && limit_until="$(provider_limit_active "${HARNESS_NAME}")"; then
        limit_verdict="blocked:provider-usage-limit:provider=${HARNESS_NAME}:retry_after=${limit_until}:rc=${rc}"
        echo "$limit_verdict"
        echo "$limit_verdict" >&2
        exit 75
    fi
fi

if [ "$rc" -lt 128 ]; then
    # Clean (or ordinary-failure) exit: pass through untouched, say nothing.
    exit "$rc"
fi

sig=$((rc - 128))

# Ordered shutdown: we relayed TERM/INT ourselves and the child died of a
# stop-shaped signal — that is `podman stop` semantics, not a crash.
if [ "$forwarded_shutdown" -eq 1 ] && { [ "$sig" -eq 15 ] || [ "$sig" -eq 2 ] || [ "$sig" -eq 1 ]; }; then
    exit "$rc"
fi
ts="$(date -u +%Y%m%dT%H%M%SZ 2>/dev/null || echo unknown)"
verdict="fail:harness-crashed:harness=${HARNESS_NAME}:signal=${sig}:rc=${rc}"

echo "$verdict"
echo "$verdict" >&2

mkdir -p "$EVIDENCE_DIR" 2>/dev/null || true
report="$EVIDENCE_DIR/crash-${HARNESS_NAME}-${ts}.txt"
{
    echo "verdict: $verdict"
    echo "harness: $HARNESS_NAME"
    echo "signal: $sig"
    echo "rc: $rc"
    echo "ts: $ts"
    echo "cmd: $*"
    echo "last_output_pointer: ${TILLANDSIAS_CRASH_LAST_OUTPUT:-<none-provided>}"
    echo "supervision: 767-nkkq — no restart attempted (by design); container exits rc=$rc"
    echo "forensics: host-side coredump (if any) via coredumpctl; preserved incidents in ~/claudia/tillandsias-forensics/604-vmcg/ on the host"
} > "$report" 2>/dev/null || true

exit "$rc"
