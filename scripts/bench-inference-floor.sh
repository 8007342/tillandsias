#!/usr/bin/env bash
# @trace spec:inference-container, order:2918-h7xz
#
# bench-inference-floor.sh — a shim. The harness is scripts/lua/bench-inference-floor.lua
# since 2918-h7xz (it parses JSON in the runner, so jq is no longer needed); this
# file keeps the old entry point for callers and docs that name it. Same
# environment (BENCH_*), same `--tool-call` flag, same output lines, followed by
# the runner's verdict line.
set -u
_bif_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/plan-binary-probe.sh
. "$_bif_dir/plan-binary-probe.sh"
_bif_plan="${TILLANDSIAS_PLAN_BIN:-$(resolve_plan_binary 2>/dev/null)}" || _bif_plan=""
[ -n "$_bif_plan" ] || { echo "bench: ERROR no runnable tillandsias-plan binary" >&2; exit 2; }
exec "$_bif_plan" script run "$_bif_dir/lua/bench-inference-floor.lua" -- "$@"
