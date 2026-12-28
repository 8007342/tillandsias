#!/usr/bin/env bash
# @trace spec:accel-capability-probe, order:2918-h7xz
#
# bench-accel-lane.sh — a shim. The benchmark is scripts/lua/bench-accel-lane.lua
# since 2918-h7xz (it parses JSON in the runner, so jq is no longer needed);
# this file keeps the old entry point for callers and docs that name it. Same
# flags and TILLANDSIAS_BENCH_* environment, same JSON object on stdout,
# followed by the runner's verdict line.
set -u
_bal_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/plan-binary-probe.sh
. "$_bal_dir/plan-binary-probe.sh"
_bal_plan="${TILLANDSIAS_PLAN_BIN:-$(resolve_plan_binary 2>/dev/null)}" || _bal_plan=""
[ -n "$_bal_plan" ] || { echo "bench-accel-lane: no runnable tillandsias-plan binary" >&2; exit 2; }
exec "$_bal_plan" script run "$_bal_dir/lua/bench-accel-lane.lua" -- "$@"
