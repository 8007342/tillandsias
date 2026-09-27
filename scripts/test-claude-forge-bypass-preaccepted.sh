#!/usr/bin/env bash
# test-claude-forge-bypass-preaccepted.sh — order 1437-y2wu.
#
# Spec default-image "Forge harness permission bypass is pre-accepted at
# launch, never prompted" (operator answer 2026-09-27 to 1419-e2sm: pre-accept).
# The forge passes --dangerously-skip-permissions (gated on
# TILLANDSIAS_HOST_KIND=forge), but the consent dialog appeared on the first
# launch after a Vault wipe because nothing seeded the consent itself.
#
# WHICH KEY THE DIALOG READS (open question 5 in
# plan/issues/operator-directives-reset-survivors-and-harness-bypass-2026-09-27.md),
# read from the installed Claude Code 2.1.283 bundle on lenovinha, 2026-09-27:
# the gate is `!N1() && !le().bypassPermissionsModeAccepted`, where le() is the
# global config (~/.claude.json), and a startup migration copies that key into
# user settings as `skipDangerousModePermissionPrompt: true`. So both keys are
# live in that version, and the seed writes both. A newer forge-image claude may
# differ; re-read the bundle before dropping either.
#
# The function under test is EXTRACTED from the real images/default/lib-common.sh
# (definition to its closing brace) rather than by sourcing the whole file,
# which would run the forge's start-up side effects on this host.
#
# Arms:
#   1 FORGE      HOST_KIND=forge, empty HOME: both keys written as true, mode 0600
#   2 NON-FORGE  HOST_KIND unset: neither file gains either key (positive control)
#   3 EXPLICIT   an existing bypassPermissionsModeAccepted:false and
#                skipDangerousModePermissionPrompt:false are left alone
#   4 ORDERING   first-run seed -> bypass seed -> an approvals-style restore
#                (`$v * .`, vault under local) with a vault doc of false keeps true
set -uo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LIB="$ROOT/images/default/lib-common.sh"
FAIL=0
ok()  { printf 'ok:   %s\n' "$1"; }
bad() { printf 'FAIL: %s\n' "$1"; FAIL=1; }
command -v jq >/dev/null 2>&1 || { echo "blocked:no-jq"; exit 2; }

extract_fn() {   # <name>: print the function's definition from lib-common.sh
    awk -v n="$1" '$0 ~ "^"n"\\(\\) \\{" { p = 1 } p { print } p && /^}/ { exit }' "$LIB"
}
FN="$(extract_fn seed_claude_bypass_consent)"
[ -n "$FN" ] || { echo "FAIL: seed_claude_bypass_consent not found in $LIB"; exit 1; }
FIRST="$(extract_fn seed_claude_first_run_defaults)"
trace_lifecycle() { :; }
eval "$FN"
eval "$FIRST"

scratch="$(mktemp -d "${TMPDIR:-/tmp}/bypass-seed.XXXXXX")"
trap 'rm -rf "$scratch"' EXIT
key() { jq -r --arg k "$2" 'if has($k) then .[$k] | tostring else "absent" end' "$1" 2>/dev/null || echo "nofile"; }

# ARM 1 — forge
H="$scratch/forge"; mkdir -p "$H"
( HOME="$H"; TILLANDSIAS_HOST_KIND=forge; seed_claude_bypass_consent )
a="$(key "$H/.claude.json" bypassPermissionsModeAccepted)"
b="$(key "$H/.claude/settings.json" skipDangerousModePermissionPrompt)"
m="$(stat -c %a "$H/.claude/settings.json" 2>/dev/null)"
if [ "$a" = true ] && [ "$b" = true ] && [ "$m" = 600 ]; then
    ok "ARM1 forge: both keys seeded true (settings mode $m)"
else bad "ARM1 forge: bypassPermissionsModeAccepted=$a skipDangerousModePermissionPrompt=$b mode=$m"; fi

# ARM 2 — non-forge: nothing written
H="$scratch/host"; mkdir -p "$H"
( HOME="$H"; unset TILLANDSIAS_HOST_KIND; seed_claude_bypass_consent )
if [ ! -e "$H/.claude.json" ] && [ ! -e "$H/.claude/settings.json" ]; then
    ok "ARM2 non-forge: neither file created"
else bad "ARM2 non-forge wrote: $(ls -A "$H" "$H/.claude" 2>/dev/null | tr '\n' ' ')"; fi

# ARM 3 — an explicit false survives
H="$scratch/explicit"; mkdir -p "$H/.claude"
printf '{"bypassPermissionsModeAccepted": false, "theme": "light"}\n' >"$H/.claude.json"
printf '{"skipDangerousModePermissionPrompt": false, "model": "x"}\n' >"$H/.claude/settings.json"
( HOME="$H"; TILLANDSIAS_HOST_KIND=forge; seed_claude_bypass_consent )
a="$(key "$H/.claude.json" bypassPermissionsModeAccepted)"
b="$(key "$H/.claude/settings.json" skipDangerousModePermissionPrompt)"
t="$(key "$H/.claude.json" theme)"; mo="$(key "$H/.claude/settings.json" model)"
if [ "$a" = false ] && [ "$b" = false ] && [ "$t" = light ] && [ "$mo" = x ]; then
    ok "ARM3 explicit false left alone, other keys preserved"
else bad "ARM3 bypass=$a skip=$b theme=$t model=$mo"; fi

# ARM 4 — ordering with the approvals restore's merge (vault under local)
H="$scratch/order"; mkdir -p "$H"
( HOME="$H"; TILLANDSIAS_HOST_KIND=forge
  seed_claude_first_run_defaults
  seed_claude_bypass_consent
  v='{"bypassPermissionsModeAccepted": false, "hasCompletedOnboarding": true}'
  jq --argjson v "$v" '($v * .)' "$H/.claude.json" >"$H/.claude.json.r" && mv "$H/.claude.json.r" "$H/.claude.json" )
a="$(key "$H/.claude.json" bypassPermissionsModeAccepted)"
o="$(key "$H/.claude.json" hasCompletedOnboarding)"
if [ "$a" = true ] && [ "$o" = true ]; then
    ok "ARM4 first-run seed -> bypass seed -> restore keeps the seeded true"
else bad "ARM4 bypass=$a onboarding=$o"; fi
grep -q 'jq --argjson v "$doc"' "$ROOT/images/default/claude-approvals-vault.sh" \
  && grep -q '(\$v \* \.)' "$ROOT/images/default/claude-approvals-vault.sh" \
  && ok "ARM4b the real restore still merges vault-under-local (\$v * .)" \
  || bad "ARM4b claude-approvals-vault.sh no longer merges \$v * . — ARM4 no longer models it"

# ARM 5 — the entrypoint calls the seed between the first-run seed and the restore
E="$ROOT/images/default/entrypoint-forge-claude.sh"
s1="$(grep -n '^seed_claude_first_run_defaults$' "$E" | head -1 | cut -d: -f1)"
s2="$(grep -n '^seed_claude_bypass_consent$' "$E" | head -1 | cut -d: -f1)"
s3="$(grep -n 'claude-approvals-vault restore' "$E" | head -1 | cut -d: -f1)"
if [ -n "$s1" ] && [ -n "$s2" ] && [ -n "$s3" ] && [ "$s1" -lt "$s2" ] && [ "$s2" -lt "$s3" ]; then
    ok "ARM5 entrypoint order: first-run seed ($s1) < bypass seed ($s2) < restore ($s3)"
else bad "ARM5 entrypoint order first-run=$s1 bypass=$s2 restore=$s3"; fi

[ "$FAIL" -eq 0 ] && { echo "PASS: claude-forge-bypass-preaccepted (1437-y2wu)"; exit 0; }
echo "FAILED: claude-forge-bypass-preaccepted (1437-y2wu)"; exit 1
