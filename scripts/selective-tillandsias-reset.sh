#!/bin/bash
set -euo pipefail

# @trace plan/issues/forge-image-creation-vs-firstrun-split-research-2026-07-04.md (order 222)
# @trace order:2679-v7nr
#
# Kept for callers of order 222's opt-in. It used to remove EVERY container in
# the rootless store (toolboxes included) and keep an allowlist of upstream
# base images. The default §2 wipe is now scoped to what Tillandsias owns, which
# keeps upstream bases and toolbox containers alike, so this delegates to it.
#
# Usage: scripts/selective-tillandsias-reset.sh [--dry-run]

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MODE="--apply"
if [[ "${1:-}" == "--dry-run" ]]; then
    MODE="--dry-run"
fi
PLAN_BIN="$(. "$SCRIPT_DIR/plan-binary-probe.sh" && resolve_plan_binary)"
exec "$PLAN_BIN" script run "$SCRIPT_DIR/lua/tillandsias-substrate-reset.lua" -- "$MODE"
