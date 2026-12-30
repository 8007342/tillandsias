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
#   * idle-continue verdicts (2980-spf4, --prompt lane only, see below) end
#     a clean run with their own code, so a give-up never reads as success;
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
#
# Exit codes (2980-spf4; before it, rows 4 and 5 exited 0):
#   0        DONE on the last line (note:harness-done), or idle-continue off
#   4        idle-continue gave up: cap (fail:harness-idle-continue-exhausted)
#            or stall (fail:harness-idle-continue-stalled); the log line names which
#   5        BLOCKED: <reason> on the last line (note:harness-blocked:<reason>)
#   rc       the harness's own exit otherwise, untouched: a non-zero other
#            than recoverable 1, the exit-1 give-up (rc 1), an unreadable
#            store (note:harness-idle-unreadable, rc 0 as before)
#   2        usage (missing command)
#   75       a provider usage limit recorded during the run (wins over all above)
#   128+n    fatal signal n (fail:harness-crashed), rc kept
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
# 2957-d7vr: an exit 0 is not "finished" for a small local model, which may
# end its turn without a tool call mid-task (macuahuitl 2026-12-19: a results
# table, then exit 0 after 38 min with five handoff steps open). Only when the
# caller opts in (HARNESS_IDLE_CONTINUE_MAX > 0, the --prompt lane) and names
# a reader (HARNESS_IDLE_READER, `text|tools <since-ms>`), an exit 0 whose
# final assistant text does not END with a completion token is continued the
# same way, with HARNESS_IDLE_CONTINUE_PROMPT, on its own counter. Token: the
# last non-empty line, markdown emphasis stripped, is exactly DONE (one closing
# "." or "!" allowed: Bonsai-8B writes "DONE.", 3092-aurf) or starts with
# BLOCKED: (case-sensitive). It stops on the token, the cap, any other
# exit, a store it cannot read, or two continuations in a row with no tool
# call and no new text (the stall guard).
continues=0
continue_max="${HARNESS_CONTINUE_MAX:-0}"
case "$continue_max" in ''|*[!0-9]*) continue_max=0 ;; esac
idle_continues=0
idle_max="${HARNESS_IDLE_CONTINUE_MAX:-0}"
case "$idle_max" in ''|*[!0-9]*) idle_max=0 ;; esac
idle_streak=0
last_text=""
verdict_rc=""
say() { echo "$1"; echo "$1" >&2; }
# The completion token on the last non-empty line, or nothing.
completion_token() { # <text>
    printf '%s\n' "$1" | sed -e 's/[*`]//g' -e 's/^[[:space:]>#_]*//' -e 's/[[:space:]_]*$//' \
        | awk 'NF { l = $0 } END { if (l ~ /^DONE[.!]?$/) print "DONE"; else if (l ~ /^BLOCKED:/) print l }'
}
continue_with() { # <prompt>
    argv=("${orig_argv[@]}")
    unset 'argv[${#argv[@]}-1]'
    run_started="$(date -u +%s)"
    run_child "${argv[@]}" "${HARNESS_CONTINUE_FLAG:---continue}" "$1"
}
orig_argv=("$@")
run_started="$supervise_start"
while [ "$forwarded_shutdown" -eq 0 ] && [ "$#" -ge 2 ]; do
    if [ "$rc" -eq 1 ] && [ "$continue_max" -gt 0 ] \
        && [ -n "${HARNESS_CONTINUE_MARKER:-}" ] && [ -n "${HARNESS_CONTINUE_PROMPT:-}" ]; then
        marker_ts="$(stat -c %Y "$HARNESS_CONTINUE_MARKER" 2>/dev/null || stat -f %m "$HARNESS_CONTINUE_MARKER" 2>/dev/null || echo 0)"
        reason="$(head -c 200 "$HARNESS_CONTINUE_MARKER" 2>/dev/null | tr -d '\n' | cut -d' ' -f2)"
        if [ "$marker_ts" -lt "$run_started" ]; then break; fi
        if [ "$continues" -ge "$continue_max" ]; then
            say "fail:harness-continue-exhausted:harness=${HARNESS_NAME}:attempts=${continues}:reason=${reason:-unknown}:rc=${rc}"
            break
        fi
        continues=$((continues + 1))
        say "note:harness-continue:harness=${HARNESS_NAME}:attempt=${continues}/${continue_max}:reason=${reason:-unknown}:rc=${rc}"
        # 2965-g4cx (macuahuitl 2026-12-19 06:34Z: two --continue attempts replayed
        # the same oversize session and both overflowed): after a context overflow
        # the session is NOT continued. OpenCode 1.19.6 has no non-interactive
        # compaction (`run` has no compact flag, `session` only list/delete, and
        # /compact is a TUI keybind), so the same command runs in a FRESH session
        # (no continue flag) with HARNESS_CONTINUE_OVERFLOW_PROMPT, the original
        # prompt (the last argument) and, when set, HARNESS_CONTINUE_OVERFLOW_TAIL:
        # a first-turn-sized context, never the one that overflowed.
        # 2957-d7vr: the original prompt already ends with the completion
        # suffix (HARNESS_COMPLETION_SUFFIX); with a tail it is dropped, so the
        # reseeded prompt asks for DONE/BLOCKED once.
        if [ "$reason" = context-overflow ] && [ -n "${HARNESS_CONTINUE_OVERFLOW_PROMPT:-}" ]; then
            say "note:harness-continue-reseed:harness=${HARNESS_NAME}:attempt=${continues}:mode=fresh-session"
            task="${orig_argv[${#orig_argv[@]}-1]}"
            if [ -n "${HARNESS_CONTINUE_OVERFLOW_TAIL:-}" ] && [ -n "${HARNESS_COMPLETION_SUFFIX:-}" ]; then
                task="${task%$'\n\n'"$HARNESS_COMPLETION_SUFFIX"}"
            fi
            reseed_prompt="${HARNESS_CONTINUE_OVERFLOW_PROMPT}"$'\n\n'"${task}"
            [ -n "${HARNESS_CONTINUE_OVERFLOW_TAIL:-}" ] && reseed_prompt+=$'\n\n'"${HARNESS_CONTINUE_OVERFLOW_TAIL}"
            argv=("${orig_argv[@]}")
            unset 'argv[${#argv[@]}-1]'
            run_started="$(date -u +%s)"
            run_child "${argv[@]}" "$reseed_prompt"
            continue
        fi
        continue_with "$HARNESS_CONTINUE_PROMPT"
    elif [ "$rc" -eq 0 ] && [ "$idle_max" -gt 0 ] \
        && [ -n "${HARNESS_IDLE_READER:-}" ] && [ -n "${HARNESS_IDLE_CONTINUE_PROMPT:-}" ]; then
        since_ms=$((run_started * 1000))
        if ! final_text="$("$HARNESS_IDLE_READER" text "$since_ms" 2>/dev/null)" \
            || ! tools="$("$HARNESS_IDLE_READER" tools "$since_ms" 2>/dev/null)"; then
            say "note:harness-idle-unreadable:harness=${HARNESS_NAME}:rc=${rc}"
            break
        fi
        token="$(completion_token "$final_text")"
        case "$token" in
            DONE) say "note:harness-done:harness=${HARNESS_NAME}"; break ;;
            BLOCKED:*)
                why="$(printf '%s' "${token#BLOCKED:}" | sed 's/^[[:space:]]*//' | tr -c '[:alnum:][:space:]._,;:/()=_-' ' ' | cut -c1-200)"
                say "note:harness-blocked:${why:-unspecified}"
                verdict_rc=5
                break ;;
        esac
        # The stall guard counts only continuations: the first run is the task.
        if [ "$idle_continues" -gt 0 ]; then
            case "$tools" in ''|*[!0-9]*) tools=0 ;; esac
            if [ "$tools" -eq 0 ] && { [ -z "$final_text" ] || [ "$final_text" = "$last_text" ]; }; then
                idle_streak=$((idle_streak + 1))
            else
                idle_streak=0
            fi
            if [ "$idle_streak" -ge 2 ]; then
                say "fail:harness-idle-continue-stalled:harness=${HARNESS_NAME}:attempts=${idle_continues}"
                verdict_rc=4
                break
            fi
        fi
        last_text="$final_text"
        if [ "$idle_continues" -ge "$idle_max" ]; then
            say "fail:harness-idle-continue-exhausted:harness=${HARNESS_NAME}:attempts=${idle_continues}"
            verdict_rc=4
            break
        fi
        idle_continues=$((idle_continues + 1))
        say "note:harness-idle-continue:${idle_continues}/${idle_max}:harness=${HARNESS_NAME}"
        continue_with "$HARNESS_IDLE_CONTINUE_PROMPT"
    else
        break
    fi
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
    # An idle-continue verdict (set only after an exit 0) replaces the 0.
    exit "${verdict_rc:-$rc}"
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
