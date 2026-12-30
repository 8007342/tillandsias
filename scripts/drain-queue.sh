#!/usr/bin/env bash
# drain-queue.sh — Local sequential agent queue drain.
#
##Agent-Affordance:
##  use_when: "plan/index.yaml has ready packets and you want to drain them sequentially"
##  cost: "1 fresh agent session per packet (~5-30m each depending on packet complexity)"
##  output: "structured log to drain-queue-<date>.log with COMPLETE/FAILED/SKIP per packet"
##  see_also: "scripts/lua/claim-ledger-node.lua (used internally for node claiming)"
##  example: "./scripts/drain-queue.sh --drain --release v0.4 --limit 3"
##  example: "./scripts/drain-queue.sh --dry-run --tag linux"
#
# Parses the FOLDED plan ledger (plan/index.yaml ⊕ plan/index.d/ fragments, via
# the tillandsias-plan CLI) for ready packets and launches fresh agent sessions
# via ./repeat to drain them one at a time. Each cycle claims the node,
# runs one advance-work-from-plan session, and releases the claim.
#
# Usage:
#   ./scripts/drain-queue.sh --drain [--limit <n>] [--release <v0.4|v0.5>] [--tag <tag>] [--dry-run] [--help]
#
# Options:
#   --drain           Required to claim and launch; a bare run refuses (1404-4x3r)
#   --limit <n>       Max packets to drain (default: unlimited)
#   --release <ver>   Only packets for this desired_release (e.g. v0.4, v0.5)
#   --tag <tag>       Only packets whose capability_tags include this tag
#   --dry-run         Print the drain plan without executing
#   --help            Show this help message
#
# Output format (one line per packet in the log):
#   COMPLETE:<order>:<packet_id>   — packet was processed successfully
#   FAILED:<order>:<packet_id>    — packet processing failed
#   SKIP:<order>:<packet_id>      — packet was already claimed by another agent
#
# Exit codes:
#   0 — all drained packets completed
#   1 — at least one packet failed
#   2 — refused: nothing was drained (a bare run, or the ledger could not be read)

set -euo pipefail

# ORDER 1255-s4im: a floor host's first plan-lane action arms its push guards
# (bash-only, silent when they already are, never fails this script).
bash "$(dirname "${BASH_SOURCE[0]}")/ensure-hooks.sh" --prelude || true

show_help() {
  cat >&2 <<'EOF'
drain-queue.sh — Local sequential agent queue drain.

Reads ready packets from the FOLDED plan ledger (base ⊕ fragments, via the
tillandsias-plan CLI) and launches fresh agent sessions via ./repeat to drain
them one at a time.

Usage:
  ./scripts/drain-queue.sh --drain [OPTIONS]
  ./scripts/drain-queue.sh --dry-run [OPTIONS]

Options:
  --drain           Claim packets and launch agent sessions (spends; required)
  --limit <n>       Max packets to drain (default: unlimited)
  --release <ver>   Only packets for this desired_release (e.g. v0.4, v0.5)
  --tag <tag>       Only packets whose capability_tags include this tag
  --dry-run         Print the drain plan without executing
  --help            Show this help message

Examples:
  # Dry run — see what would drain
  ./scripts/drain-queue.sh --dry-run --release v0.4

  # Drain up to 3 v0.4 packets
  ./scripts/drain-queue.sh --drain --release v0.4 --limit 3

  # Drain linux-tagged v0.5 work
  ./scripts/drain-queue.sh --drain --release v0.5 --tag linux

Output: logs to drain-queue-<date>.log with COMPLETE/FAILED/SKIP per packet.
EOF
}

LIMIT=""
RELEASE_FILTER=""
TAG_FILTER=""
DRY_RUN=false
DRAIN=false

while [[ $# -gt 0 ]]; do
  case "$1" in
    --limit) LIMIT="$2"; shift 2 ;;
    --release) RELEASE_FILTER="$2"; shift 2 ;;
    --tag) TAG_FILTER="$2"; shift 2 ;;
    --dry-run) DRY_RUN=true; shift ;;
    --drain) DRAIN=true; shift ;;
    --help|-h) show_help; exit 0 ;;
    *) echo "Unknown option: $1 (try --help)" >&2; exit 1 ;;
  esac
done

# ORDER 1404-4x3r. Every drained packet is a claim on origin plus a paid agent
# session, and a bare run used to drain the WHOLE queue: on yoga, 2026-09-26,
# it claimed packet 278 and ran codex for ~6 minutes. Spend must be asked for
# by name, so without --drain (or --dry-run) refuse before anything is written.
if ! $DRAIN && ! $DRY_RUN; then
  show_help
  echo "refused:drain-queue:bare-invocation: this claims packets and launches paid agent sessions; pass --drain to do that, or --dry-run to see the plan" >&2
  exit 2
fi

LOGFILE="drain-queue-$(date -u '+%Y%m%d').log"
DRAIN_COUNT=0

log() {
  local ts
  ts="$(date -u '+%Y-%m-%dT%H:%M:%SZ')"
  echo "$ts $1" | tee -a "$LOGFILE"
}

# Extract ready packets: order, packet_id, desired_release, capability_tags
#
# ORDER 582-26mm. Was an awk parse of plan/index.yaml — the BASE only, so a
# ready packet filed as a plan/index.d/ fragment was invisible here and the
# queue silently never drained it. Now routes through the compiled
# tillandsias-plan CLI, which folds base ⊕ fragments. Output contract is
# unchanged: `order\tpacket_id\tdesired_release\tcapability_tags` per line,
# which is exactly what `query --status ready` emits (see main.rs).
plan_bin() {
  if [ -n "${TILLANDSIAS_PLAN_BIN:-}" ] && [ -x "${TILLANDSIAS_PLAN_BIN}" ]; then
    printf '%s' "${TILLANDSIAS_PLAN_BIN}"
  else
    # Order 721-nyev: resolve by EXECUTION through the shared probe rather
    # than by the executable bit, which lies across the Windows/WSL boundary.
    . "$(dirname "${BASH_SOURCE[0]}")/plan-binary-probe.sh"
    resolve_plan_binary || true
  fi
}
extract_ready_packets() {
  # `--limit 0` = no cap: the original awk listed EVERY ready packet (the
  # `--limit <n>` option downstream decides how many get drained, not how many
  # are listed), and a capped extraction would silently starve the queue.
  "$PLAN_BIN" --index "plan/index.yaml" query --status ready --limit 0
}

log "=== Drain Queue Started ==="
log "Host: ${TILLANDSIAS_HOST_KIND:-unknown}"
log "Branch: $(git branch --show-current)"

# Build the packet list. ORDER 2928-7dzt: a ledger that could not be read is a
# refusal. The old error line went to stdout and was counted as a packet.
PLAN_BIN="$(plan_bin)"
if [[ -z "$PLAN_BIN" ]]; then
  log "refused:drain-queue:no-plan-binary"
  echo "  why: the ready packets come from the folded ledger, and only the plan binary reads it" >&2
  echo "  remedy: cargo build --release -p tillandsias-plan, or set TILLANDSIAS_PLAN_BIN, then re-run" >&2
  exit 2
fi
if ! PACKETS=$(extract_ready_packets); then
  log "refused:drain-queue:query-failed"
  echo "  why: $PLAN_BIN could not list the ready packets (its message is above), and that is not an empty queue" >&2
  echo "  remedy: run '$PLAN_BIN check' and fix what it reports, then re-run" >&2
  exit 2
fi

# Apply filters
if [[ -n "$RELEASE_FILTER" ]]; then
  PACKETS=$(echo "$PACKETS" | awk -F'\t' -v rel="$RELEASE_FILTER" '$3 == rel')
fi
if [[ -n "$TAG_FILTER" ]]; then
  PACKETS=$(echo "$PACKETS" | awk -F'\t' -v tag="$TAG_FILTER" '$4 ~ tag')
fi

TOTAL=$(echo "$PACKETS" | grep -c '[^[:space:]]' || true)
log "Ready packets found: $TOTAL"
[[ -n "$RELEASE_FILTER" ]] && log "  Filtered by release: $RELEASE_FILTER"
[[ -n "$TAG_FILTER" ]] && log "  Filtered by tag: $TAG_FILTER"

if [[ "$TOTAL" -eq 0 ]]; then
  log "No ready packets to drain."
  exit 0
fi

# Show drain plan
log "--- Drain Plan ---"
echo "$PACKETS" | while IFS=$'\t' read -r ord pid rel tags; do
  log "  [$ord] $pid (release=$rel, tags=$tags)"
done
log "---"

if $DRY_RUN; then
  log "Dry run — exiting without executing."
  exit 0
fi

# Drain loop. ORDER 2928-7dzt: not the right side of a pipe, where both counts
# were set in a subshell and lost (a failed packet exited 0). The list is on fd 3
# and the agent gets no stdin, so it cannot swallow the packets after it.
FAILED_COUNT=0
while IFS=$'\t' read -r -u 3 ord pid rel tags; do
  [[ -z "$ord" ]] && continue

  if [[ -n "$LIMIT" ]] && [[ "$DRAIN_COUNT" -ge "$LIMIT" ]]; then
    log "Limit reached ($LIMIT). Stopping."
    break
  fi

  log "=== Draining [$ord] $pid ==="

  # Claim the node first
  CLAIM_RESULT=$("$PLAN_BIN" script run scripts/lua/claim-ledger-node.lua -- claim "$pid" </dev/null || true)
  log "Claim: $CLAIM_RESULT"

  # Launch only on a claim: a held node, an unknown id and a claim that did not
  # run all mean this drain does not hold it (2921-zza8).
  if [[ "$CLAIM_RESULT" != ok:ledger-claim:* ]]; then
    log "SKIP: $pid was not claimed."
    continue
  fi

  # Run one agent cycle for this packet
  PROMPT="Use the /advance-work-from-plan skill to work on packet $ord $pid"
  log "Prompt: $PROMPT"

  if ./repeat --prompt "$PROMPT" --times 1 --timeout 30m </dev/null 2>&1 | tee -a "$LOGFILE"; then
    log "COMPLETE: [$ord] $pid"
    "$PLAN_BIN" script run scripts/lua/claim-ledger-node.lua -- release "$pid" >/dev/null 2>&1 || true
  else
    log "FAILED: [$ord] $pid (exit code $?)"
    "$PLAN_BIN" script run scripts/lua/claim-ledger-node.lua -- release "$pid" >/dev/null 2>&1 || true
    FAILED_COUNT=$((FAILED_COUNT + 1))
  fi

  DRAIN_COUNT=$((DRAIN_COUNT + 1))
  log "Progress: $DRAIN_COUNT / ${LIMIT:-unlimited}"
done 3<<<"$PACKETS"

log "=== Drain Queue Complete: $DRAIN_COUNT packets processed, $FAILED_COUNT failed ==="

if [[ "$FAILED_COUNT" -gt 0 ]]; then
  exit 1
fi
