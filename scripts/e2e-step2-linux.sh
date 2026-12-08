#!/bin/bash
set -e
LOG_DIR="$1"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# ORDER 2115-jkdv: the smoke lock is `tillandsias-plan lock run` (was with-smoke-lock.sh).
PLAN_BIN="$(. "$SCRIPT_DIR/plan-binary-probe.sh" && resolve_plan_binary)"
TILLANDSIAS_SMOKE_LOCK_LOG="$LOG_DIR/00-smoke-lock.log" \
  "$PLAN_BIN" lock run --name build-install-smoke-e2e -- \
  "$PLAN_BIN" script run "$SCRIPT_DIR/lua/tillandsias-substrate-reset.lua" -- --apply 2>&1 | tee "$LOG_DIR/02-reset.log"
RESET_RC=${PIPESTATUS[0]}; printf 'reset_exit=%s\n' "$RESET_RC" | tee "$LOG_DIR/02-reset-exit.txt"
test "$RESET_RC" -eq 0
# 2679-v7nr: the wipe is scoped to what Tillandsias owns; toolboxes (label
# com.github.containers.toolbox) survive it. Assert none of OURS remains.
"$PLAN_BIN" script run "$SCRIPT_DIR/lua/tillandsias-substrate-reset.lua" -- --verify 2>&1 | tee "$LOG_DIR/02-empty-store.txt"
test "${PIPESTATUS[0]}" -eq 0

# ORDER 900-z3kv — THE STORE IS NOT THE WHOLE ROOM. `podman system reset
# --force` empties containers, volumes and images (asserted immediately above)
# and reaches NONE of the host-side state the guest Vault's identity lives in:
# the keychain items, the fallback_* files, and the host vault-data directory.
# So `--init` recovered a months-old Shamir share and logged "preserving
# existing data volume", and the keychain-volume resync path this smoke claims
# to exercise had not run on Linux since at least 2026-06 — measured on four
# hosts with differently-aged shares, which is what made it a property of the
# lane rather than one host's dirt.
#
# The clearer is the Linux sibling of clear-vault-host-credentials.ps1
# (803-49re/804-ckst). It preserves the installation anchor deliberately:
# clearing `installation-uuid-v1` would make the next vault UNDERIVABLE rather
# than merely re-initialised.
#
# BEST-EFFORT, like its Windows sibling: a credential that is absent is the
# desired end state, and a failure is reported rather than fatal, because a
# purge that aborts halfway leaves more stale state than one that finishes
# noisily. Its verdict is teed so a run can say which state produced it.
"$SCRIPT_DIR/clear-vault-host-credentials.sh" 2>&1 | tee "$LOG_DIR/02-clear-credentials.log" || true

# Record the resulting credential state in the findings, the way the Windows leg
# records its hashes (900-z3kv criterion 2). Metadata only — never the secret.
( cd "$SCRIPT_DIR/.." && "$(. scripts/plan-binary-probe.sh && resolve_plan_binary)" script run scripts/lua/probe-credential-cold-state.lua ) 2>&1 | tee "$LOG_DIR/02-credential-state.txt" || true
# Order 386: the full stack teardown above must leave zero straggling host
# processes — no tray-parented zombies, no orphaned terminal launchers. The
# probe exits nonzero on any straggler and fails the lane loud.
( cd "$SCRIPT_DIR/.." && "$(. scripts/plan-binary-probe.sh && resolve_plan_binary)" script run scripts/lua/container-teardown-straggler-probe.lua ) 2>&1 | tee "$LOG_DIR/02-straggler-probe.log"
test "${PIPESTATUS[0]}" -eq 0

# 1181-bkem: the reset above never touches the model cache — say so
# explicitly rather than by omission.
MODELS_DIR="${XDG_CACHE_HOME:-$HOME/.cache}/tillandsias/models"
if [ -d "$MODELS_DIR" ]; then
  printf 'models: %s kept (%s)\n' "$MODELS_DIR" "$(du -sh "$MODELS_DIR" 2>/dev/null | cut -f1)"
else
  printf 'models: %s absent\n' "$MODELS_DIR"
fi
