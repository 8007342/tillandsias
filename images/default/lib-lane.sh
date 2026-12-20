#!/usr/bin/env bash
# @trace spec:mcp-tool-socket, order:1863-eckw, order:1874-6p63
#
# lib-lane.sh — the lane MCP socket's state, with no side effects on source.
# Sourced by lib-common.sh (from its own directory) and by tillandsias-doctor,
# which cannot source lib-common.sh: that file runs CA trust and exports at
# source time.

# ── Host lane socket state (order 1863-eckw) ────────────────
# The lane MCP socket ($TILLANDSIAS_CONTROL_SOCKET) carries publish_local,
# browser.open and the host toolchains (flutter). A web-mode forge outlived the
# CLI that served it, and its socket refused every call for the session while
# the agent saw only "tool not shipped" or "flutter exits 69". Prints one
# token: ready | stale (socket file present, nothing accepts) | absent | unset.
lane_socket_state() {
    local sock="${TILLANDSIAS_CONTROL_SOCKET:-}"
    [[ -n "$sock" ]] || { echo unset; return 0; }
    [[ -S "$sock" ]] || { echo absent; return 0; }
    # connect() is the whole question, and it is asked by lua/lane.lua on the
    # plan binary's helper runner (2703-fjbp; forge-lua-helpers): ready when a
    # listener takes the connection, stale when it is refused. With no runner
    # or no module the lane cannot be judged: unknown, never ready.
    local run="${TILLANDSIAS_PLAN_BIN:-tillandsias-plan}" lua="" c out
    if ! command -v "$run" >/dev/null 2>&1; then
        printf 'refused:no-plan-binary:lane_socket_state — %s is not on PATH, so the lane cannot be judged (2690-3msj)\n' "$run" >&2
        printf '  why: the lane probe runs lua/lane.lua on the plan binary; without it the state is unknown, never ready\n  remedy: the forge image must ship /usr/local/bin/tillandsias-plan (or set TILLANDSIAS_PLAN_BIN)\n' >&2
        echo unknown
        return 0
    fi
    for c in "${BASH_SOURCE[0]%/*}/lua/lane.lua" /usr/local/lib/tillandsias/lua/lane.lua; do
        if [[ -r "$c" ]]; then lua="$c"; break; fi
    done
    [[ -n "$lua" ]] || { echo unknown; return 0; }
    out="$("$run" script run --helper "$lua" -- connect "$sock" 2>/dev/null)"
    case "$out" in
        ready | stale) echo "$out" ;;
        *) echo unknown ;;
    esac
}

# Wait (up to $1 seconds, default 10) for the lane socket to accept before the
# agent's MCP client starts: OpenCode tries host-browser once and never again.
wait_for_lane_socket() {
    local budget="${1:-10}" waited=0 state
    state="$(lane_socket_state)"
    while [[ "$state" != ready && "$state" != unset && "$waited" -lt "$budget" ]]; do
        sleep 1
        waited=$((waited + 1))
        state="$(lane_socket_state)"
    done
    trace_lifecycle "lane" "host lane socket ${state} after ${waited}s" 2>/dev/null || true
}
