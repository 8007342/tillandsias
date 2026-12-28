#!/bin/bash
# v56.10.18.1 macOS smoke: 1788-qlwq slices 1-8 and 13, run INSIDE the forge
# against the forge image's real PATH, global gitconfig and plan binary.
# Scratch repos live under a mktemp dir; nothing is pushed anywhere but a
# local bare repo.
set -u
OUT_DIR=/tmp/smoke-1788; mkdir -p "$OUT_DIR"
OUT="$OUT_DIR/out-discipline.txt"
exec > >(tee "$OUT") 2>&1
verdict() { printf 'ARM %s %s %s\n' "$1" "$2" "$3"; }
echo "date=$(date -u +%FT%TZ) user=$(id -un) host=$(hostname)"

# --- slice 2 PLAN-ON-PATH -------------------------------------------------
L="$(bash -lc 'command -v tillandsias-plan' 2>&1)"
N="$(bash -c 'command -v tillandsias-plan' 2>&1)"
echo "login=$L nonlogin=$N"
ls -la ~/.local/bin/tillandsias-plan /usr/local/bin/tillandsias-plan 2>&1
for b in "$L" /usr/local/bin/tillandsias-plan; do printf "%s discipline-capable=%s\n" "$b" "$("$b" capabilities 2>/dev/null | grep -cx discipline)"; done
echo "project=$PWD PROJECT_ROOT=${PROJECT_ROOT:-} PATH=$PATH"
if [ -n "$L" ] && [ -n "$N" ]; then verdict 2a PASS "on PATH login+non-login"; else verdict 2a FAIL "login=$L nonlogin=$N"; fi

W="$(mktemp -d)"; cd "$W" || exit 1
GLOBAL_HP="$(git config --global --get core.hooksPath 2>/dev/null)"
echo "global core.hooksPath=${GLOBAL_HP:-<unset>}"
GH_BEFORE="$( [ -n "$GLOBAL_HP" ] && ls -la "${GLOBAL_HP/#\~/$HOME}" 2>&1 | sha256sum )"

git init -q --bare remote.git
git init -q -b main p && cd p || exit 1
git config user.name smoke; git config user.email smoke@example.invalid
echo one > README; git add README; git commit -qm one
git remote add origin "$W/remote.git"

# --- slice 1 HOOKS-PATH -------------------------------------------------
IH="$(tillandsias-plan discipline install-hooks 2>&1)"; IH_RC=$?
echo "$IH"
LOCAL_HP="$(git config --local --get core.hooksPath 2>/dev/null)"
echo "install-hooks rc=$IH_RC local core.hooksPath=${LOCAL_HP:-<unset>}"
GH_AFTER="$( [ -n "$GLOBAL_HP" ] && ls -la "${GLOBAL_HP/#\~/$HOME}" 2>&1 | sha256sum )"
if [ -z "$GLOBAL_HP" ]; then verdict 1 NOT-EXERCISED "no global core.hooksPath in this forge image"
elif [ "$IH_RC" -eq 0 ] && [ -n "$LOCAL_HP" ] && printf '%s' "$IH" | grep -q 'local-hooks-path' && [ "$GH_BEFORE" = "$GH_AFTER" ]; then
  verdict 1 PASS "rc=0, local hooksPath set and named, global hooks dir unchanged"
else verdict 1 FAIL "rc=$IH_RC local=$LOCAL_HP global_unchanged=$([ "$GH_BEFORE" = "$GH_AFTER" ] && echo yes || echo no)"; fi

# --- slices 4 + 6: level 1 seed with a custom message --------------------
tillandsias-plan discipline raise --to 1 --integration game 2>&1 | sed 's/^/raise1: /'
printf 'messages:\n  default_branch_denied: "KUMBIA-1788: {default} is release-only; land on {integration}"\n' >> .tillandsias/branch-discipline.yaml
git add -A; git commit -qm seed
P1="$(git push origin main 2>&1)"; P1_RC=$?
echo "$P1" | sed 's/^/push-warned: /'
case "$P1" in *no-plan-binary*) verdict 2b FAIL "pre-push printed no-plan-binary";; *) verdict 2b PASS "pre-push stub found the plan binary";; esac
if [ "$P1_RC" -eq 0 ] && printf '%s' "$P1" | grep -q 'THIS PUSH WILL BE ACCEPTED: refs/heads/main'; then verdict 6 PASS "warned push accepted and says so"; else verdict 6 FAIL "rc=$P1_RC"; fi
git push -q origin HEAD:game 2>&1 | sed 's/^/push-game: /'
git fetch -q origin
echo two >> README; git commit -qam two
P2="$(git push origin main 2>&1)"; P2_RC=$?
echo "$P2" | sed 's/^/push-refused: /'
if [ "$P2_RC" -ne 0 ] && printf '%s' "$P2" | grep -q 'KUMBIA-1788: main is release-only; land on game' && ! printf '%s' "$P2" | grep -q 'WILL BE ACCEPTED'; then verdict 4 PASS "refusal printed the seed's own message"; else verdict 4 FAIL "rc=$P2_RC"; fi

# --- slice 3 WORK-REF-DEFAULT -------------------------------------------
cd "$W" && git init -q -b main r2 && cd r2 || exit 1
git config user.name smoke; git config user.email smoke@example.invalid
echo one > README; git add README; git commit -qm one
R2="$(tillandsias-plan discipline raise --to 2 --integration game 2>&1)"; echo "$R2" | sed 's/^/raise2: /'
CR="$(tillandsias-plan discipline check-ref refs/heads/work/1234-abcd 2>&1)"; echo "check-ref: $CR"
grep -n work_ref .tillandsias/branch-discipline.yaml
sed -i 's#work_ref: "work/\[0-9\]{3,4}-\[a-z0-9\]{4}"#work_ref: "work/<id>"#' .tillandsias/branch-discipline.yaml
SH="$(tillandsias-plan discipline show 2>&1)"; echo "$SH" | grep -i 'work-ref' | sed 's/^/show: /'
if grep -q 'work_ref: "work/<id>"' .tillandsias/branch-discipline.yaml && printf '%s' "$CR" | grep -q '^ok:discipline:' && printf '%s' "$SH" | grep -q 'refused:discipline-seed:work-ref-template'; then
  verdict 3 PASS "work_ref written, work/1234-abcd ok, template refused"; else verdict 3 FAIL "see raise2/check-ref/show lines"; fi

# --- slice 5 DERIVE-HOOKS-PATH (in the slice-1 repo, local hooksPath) ----
cd "$W/p" || exit 1
DV="$(tillandsias-plan discipline derive --json 2>/dev/null | jq -c '.observations[] | select(.name=="installed_hooks") | .value')"
echo "installed_hooks=$DV"
case "$DV" in *pre-push*) verdict 5 PASS "derive lists pre-push from core.hooksPath";; *) verdict 5 FAIL "installed_hooks=$DV";; esac

# --- slice 7 NO-CWD-METRICS ---------------------------------------------
if [ -e "$W/p/.cache" ] || [ -e "$W/r2/.cache" ]; then verdict 7 FAIL "$(ls -d "$W"/*/.cache)"; else verdict 7 PASS "no .cache/ in either scratch project"; fi

# --- slice 8 NO-TRAILING-SLASH ------------------------------------------
ALL="$IH$P1$P2$R2$CR$(tillandsias-plan discipline show 2>&1)$(tillandsias-plan discipline derive 2>&1)$(tillandsias-plan discipline check-ref refs/heads/main 2>&1)$(tillandsias-plan discipline target --platform forge 2>&1)"
if printf '%s' "$ALL" | grep -qE 'game/([[:space:]]|$|[^[:alnum:]_<\[])'; then verdict 8 FAIL "$(printf '%s' "$ALL" | grep -oE '.{20}game/.{20}' | head -3)"; else verdict 8 PASS "no 'game/' rendering in any output"; fi

# --- slice 13 DART-MATCHES-FLUTTER --------------------------------------
cd "$OUT_DIR" || exit 1
DART_V="$(dart --version 2>&1 | tail -1)"; echo "dart --version: $DART_V (dart=$(command -v dart))"
FL_V="$(flutter --version 2>&1 | tr '\n' ' ' | grep -oE 'Dart [0-9]+\.[0-9]+\.[0-9]+' | head -1)"; echo "flutter --version dart line: $FL_V"
D1="$(printf '%s' "$DART_V" | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1)"
D2="$(printf '%s' "$FL_V" | grep -oE 'Dart [0-9]+\.[0-9]+\.[0-9]+' | grep -oE '[0-9.]+' | head -1)"
if [ -n "$D1" ] && [ "$D1" = "$D2" ]; then verdict 13 PASS "dart $D1 == flutter's dart $D2"; else verdict 13 FAIL "dart=$D1 flutter-dart=$D2"; fi
echo "done=$(date -u +%FT%TZ)"
