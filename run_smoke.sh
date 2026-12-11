#!/bin/bash
set -ex

# ORDER 2115-jkdv: the smoke lock is `tillandsias-plan lock run` (was scripts/with-smoke-lock.sh).
PLAN_BIN="$(. scripts/plan-binary-probe.sh && resolve_plan_binary)"

mkdir -p target/smoke-e2e

TILLANDSIAS_SMOKE_LOCK_LOG=target/smoke-e2e/00-smoke-lock.log \
  "$PLAN_BIN" lock run --name release-smoke-e2e -- \
  bash -c 'curl -fsSL http://localhost:8000/install.sh | bash' 2>&1 \
  | tee target/smoke-e2e/01-install.log

hash -r
~/.local/bin/tillandsias --version | tee target/smoke-e2e/01-version.txt

TILLANDSIAS_SMOKE_LOCK_LOG=target/smoke-e2e/00-smoke-lock.log \
  "$PLAN_BIN" lock run --name release-smoke-e2e -- \
  podman system reset --force 2>&1 | tee target/smoke-e2e/02-reset.log

# ORDER 900-z3kv — the reset empties the podman store and reaches NONE of the
# host-side state the guest Vault's identity lives in: the keychain items, the
# fallback_* files, and the host vault-data directory. Without this, `--init`
# below RECOVERS a pre-existing Shamir share instead of re-initialising, and the
# keychain-volume resync path this smoke exists to exercise does not run — which
# is what every Linux "clean room" pass silently carried since at least 2026-06.
#
# This script is the SECOND destroy path. The first (scripts/lua/e2e-step2-linux.lua, ported from the .sh by 2783-xzrz)
# was wired in the same commit; this one was found by the guard rather than by
# enumeration, which is the whole reason 803-49re built a guard instead of
# making careful edits. Best-effort, like its Windows sibling: absent is the
# desired end state and a failure is reported rather than fatal.
scripts/clear-vault-host-credentials.sh 2>&1 | tee target/smoke-e2e/02-clear-credentials.log || true

# Record which state this run actually started in (criterion 2), metadata only.
"$(. scripts/plan-binary-probe.sh && resolve_plan_binary)" script run scripts/lua/probe-credential-cold-state.lua 2>&1 | tee target/smoke-e2e/02-credential-state.txt || true

TILLANDSIAS_SMOKE_LOCK_LOG=target/smoke-e2e/00-smoke-lock.log \
  "$PLAN_BIN" lock run --name release-smoke-e2e -- \
  ~/.local/bin/tillandsias --debug --init 2>&1 | tee target/smoke-e2e/03-init.log

INIT_RC=${PIPESTATUS[0]}
echo "init exit: $INIT_RC"
if [ "$INIT_RC" -ne 0 ]; then
  exit 1
fi

# 1941-smkp: one short agent turn, never the /meta-orchestration loop on the
# shared hosted free tier. The token is spelled out so the prompt cannot match it.
SMOKE_PROMPT='Smoke check, one turn only. Run `bash scripts/check-credential-channel.sh` in the checkout and show its last line. Then reply with the word SMOKE-AGENT, a hyphen, and the word OK, as plain text with no spaces, alone on its own line. That word only reports that you answered: print it whatever the check said. Load no skill and do nothing else.'
TILLANDSIAS_SMOKE_LOCK_LOG=target/smoke-e2e/00-smoke-lock.log \
  "$PLAN_BIN" lock run --name release-smoke-e2e -- \
  env TILLANDSIAS_NO_TRAY=1 ~/.local/bin/tillandsias . --opencode --prompt "$SMOKE_PROMPT" 2>&1 \
  | tee target/smoke-e2e/04-opencode.log
grep -Eq '^[[:space:]]*SMOKE-AGENT-OK[[:space:]]*$' target/smoke-e2e/04-opencode.log

