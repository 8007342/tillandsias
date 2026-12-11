#!/usr/bin/env bash
# @trace order:1437-664a, order:1520-zjmk, spec:ci-release
#
# Fixture for scripts/relay-preflight.sh (1437-664a): the SIX ARMS the
# packet's verifiable_closure names, over a scratch repo carrying a base
# branch and two work refs. The cargo and litmus phases are stubbed via
# TILLANDSIAS_RELAY_PREFLIGHT_STUB so this runs in seconds; none of the six
# arms below ever touches a crates/ or openspec/ path, so those phases
# no-op on their own selection logic anyway — the stub is set regardless,
# because the packet requires it and a future arm may add one.
#
# PRE-FIX RESULT: FAILS — scripts/relay-preflight.sh does not exist; the
# relay lane hand-types the sequence today.
#
# ALL SCRATCH REPOS LIVE UNDER target/plan-scratch (mktemp -d there), never
# in the real checkout or its .git, and every git call carries an EXPLICIT
# identity (-c user.email/-c user.name) so this fixture cannot depend on, or
# pollute, any operator or host git config.
set -uo pipefail
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/test-support/scratch-git.sh"  # 2245-scgt: scratch_git, scratch_trap

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
UNDER_TEST="$ROOT/scripts/relay-preflight.sh"
[ -f "$UNDER_TEST" ] || { echo "fail:relay-preflight-fixture:0/6 (scripts/relay-preflight.sh not present)"; exit 1; }
command -v git >/dev/null 2>&1 || { echo "skip:relay-preflight-fixture:no-git"; exit 0; }

_tmpbase="$ROOT/target/plan-scratch"; mkdir -p "$_tmpbase" 2>/dev/null || _tmpbase="${TMPDIR:-/tmp}"
W="$(mktemp -d "$_tmpbase/relay-preflight.XXXXXX")"
scratch_trap 'rm -rf "$W"'

pass=0
total=14
ok()  { echo "ok:   $1"; pass=$((pass + 1)); }
bad() { echo "FAIL: $1: $2"; }

GC=(-c user.email=fixture@relay-preflight.invalid -c user.name=relay-preflight-fixture)
export TILLANDSIAS_RELAY_PREFLIGHT_STUB=1

# The scratch repos carry no plan binary, so the deciders that need one
# (check-added-fragments-parse) must be handed THIS checkout's, resolved here
# and absolutised BEFORE any cd: the default-target regime strips every PATH
# binary and unsets TILLANDSIAS_PLAN_BIN, and a scratch cwd resolves nothing
# (the 84f37ff24 remedy; land113 relay-fix).
. "$ROOT/scripts/plan-binary-probe.sh" 2>/dev/null || true
_pb="$(cd "$ROOT" && resolve_plan_binary 2>/dev/null)" || _pb=""
case "$_pb" in ./*) _pb="$ROOT/${_pb#./}" ;; esac
[ -n "$_pb" ] && export TILLANDSIAS_PLAN_BIN="$_pb"

# The deciders relay-preflight.sh shells out to, by their OWN relative
# location — copied into every scratch repo's scripts/ dir so they judge the
# SCRATCH tree, never this checkout's.
DECIDER_FILES="timing-log.sh plan-binary-probe.sh preflight-fixtures-default-target.sh litmus-covering-specs.sh"

# _seed <dir>: a fresh repo at <dir> with relay-preflight.sh and every decider
# it calls, one base commit, branch "linux-next".
# 1384-ddua: the scratch clones run the Lua decider through the checkout's
# own plan binary, which must know `script run`.
if [ -z "${TILLANDSIAS_PLAN_BIN:-}" ]; then
    TILLANDSIAS_PLAN_BIN="$(cd "$ROOT" && . scripts/plan-binary-probe.sh && resolve_plan_binary 2>/dev/null)" || TILLANDSIAS_PLAN_BIN=""
    case "$TILLANDSIAS_PLAN_BIN" in ./*) TILLANDSIAS_PLAN_BIN="$ROOT/${TILLANDSIAS_PLAN_BIN#./}" ;; esac
    export TILLANDSIAS_PLAN_BIN
fi

_seed() {
    local d="$1"
    mkdir -p "$d/scripts/lib"
    cp "$UNDER_TEST" "$d/scripts/relay-preflight.sh"
    local f
    for f in $DECIDER_FILES; do
        [ -f "$ROOT/scripts/$f" ] && cp "$ROOT/scripts/$f" "$d/scripts/$f"
    done
    # check-added-test-is-referenced.lua declares its reference surfaces in a
    # sibling manifest: data the decider reads, not code this script calls,
    # so DECIDER_FILES (a list of .sh basenames) never covers it.
    # 1384-ddua: check-bash-dialect is a Lua decider on the one runner.
    mkdir -p "$d/scripts/lua"
    cp "$ROOT/scripts/lua/check-bash-dialect.lua" "$d/scripts/lua/"
    # 2754-yygq: the exec-bit and refusal-affordance deciders are Lua since their port.
    cp "$ROOT/scripts/lua/check-script-exec-bits.lua" "$ROOT/scripts/lua/check-refusal-affordance-added.lua" "$d/scripts/lua/"
    # 1577-568c: the carried-obligation guard and the rule it reads.
    cp "$ROOT/scripts/lua/check-carried-obligations.lua" "$d/scripts/lua/"
    cp "$ROOT/scripts/lua/check-gate-step-regimes.lua" "$d/scripts/lua/"
    # 1630-dwab: check-no-python-scripts is a Lua decider since its port.
    cp "$ROOT/scripts/lua/check-no-python-scripts.lua" "$d/scripts/lua/"
    # 2223-afpl: check-added-fragments-parse is Lua since its port.
    cp "$ROOT/scripts/lua/check-added-fragments-parse.lua" "$d/scripts/lua/"
    cp "$ROOT/scripts/lua/check-issue-citation-convention.lua" "$d/scripts/lua/"  # 2800-fxsm
    # Arm 9 touches a check-*.sh to make a ref DUE; relay-preflight never runs this one.
    cp "$ROOT/scripts/check-no-competing-gate.sh" "$d/scripts/"
    # 2242-rspn: check-rust-source-pin-added is a Lua decider since its port.
    cp "$ROOT/scripts/lua/check-rust-source-pin-added.lua" "$d/scripts/lua/"
    # 2632-fmvu: check-added-test-is-referenced is a Lua decider since its port.
    cp "$ROOT/scripts/lua/check-added-test-is-referenced.lua" "$d/scripts/lua/"
    # 2768-ys8s: it requires common.proc, resolved from this tree's lib/lua.
    mkdir -p "$d/lib/lua/common"
    cp "$ROOT/lib/lua/common/proc.lua" "$d/lib/lua/common/"
    # 2701-gr4c: check-jq-callsite-ratchet is a Lua decider since its port.
    cp "$ROOT/scripts/lua/check-jq-callsite-ratchet.lua" "$d/scripts/lua/"
    cp "$ROOT/scripts/lua/check-plan-binary-probe-usage.lua" "$d/scripts/lua/"
    cp "$ROOT/scripts/lua/check-sigpipe-verdict-pipelines-added.lua" "$d/scripts/lua/"
    # 2706-pxc6: check-litmus-pin-claims is a Lua decider since its port.
    cp "$ROOT/scripts/lua/check-litmus-pin-claims.lua" "$d/scripts/lua/"
    # 2790-nnae: check-scorable-obligation-added is a Lua decider since its port.
    cp "$ROOT/scripts/lua/check-scorable-obligation-added.lua" "$d/scripts/lua/"
    # 2624-tclu: the ghost-trace ratchet is Lua since trace-coverage.sh's port,
    # and its scan is a module the runner loads from the tree's lib/lua/.
    cp "$ROOT/scripts/lua/trace-coverage.lua" "$d/scripts/lua/"
    mkdir -p "$d/lib/lua/common"
    cp "$ROOT/lib/lua/common/trace_coverage.lua" "$d/lib/lua/common/"
    mkdir -p "$d/methodology"
    cp "$ROOT/methodology/convergence.yaml" "$d/methodology/"
    # The runner's command-policy audit writes .cache/metrics/ under the repo
    # root (1443-w9hf); gitignored in the real checkout, so here too, or the
    # next run in the same clone reads dirty.
    printf '.cache/\n' > "$d/.gitignore"
    [ -f "$ROOT/scripts/test-reference-surfaces.manifest" ] && cp "$ROOT/scripts/test-reference-surfaces.manifest" "$d/scripts/"
    chmod +x "$d"/scripts/*.sh
    # trace-coverage.lua --gate (whole-tree: every @trace spec: token in the
    # copied deciders' own headers) needs openspec/specs/<name>/spec.md to
    # exist or it reads every one of those tokens as a brand-new ghost trace
    # against an empty baseline. The copied deciders carry exactly these
    # three (spec:ci-release, spec:meta-orchestration,
    # spec:methodology-accountability) — stub them, not the real prose.
    local _s
    for _s in ci-release meta-orchestration methodology-accountability; do
        mkdir -p "$d/openspec/specs/$_s"
        printf '# %s\n\nStub spec for the relay-preflight fixture.\n' "$_s" > "$d/openspec/specs/$_s/spec.md"
    done
    echo "base" > "$d/README.md"
    scratch_git "$d" init -q -b linux-next
    scratch_git "$d" "${GC[@]}" add -A
    scratch_git "$d" "${GC[@]}" commit -qm base
}

# _origin <seed-dir> <bare-dir>: push seed's linux-next to a bare "origin".
# The bare repo's own HEAD defaults to whatever branch name this host's git
# config picks (master/main), which is neither pushed nor present — a clone
# then fails to check anything out ("remote HEAD refers to nonexistent
# ref"). Point HEAD at linux-next explicitly before anything is pushed.
_origin() {
    git init -q --bare "$2"
    git -C "$2" symbolic-ref HEAD refs/heads/linux-next
    git -C "$1" remote add origin "$2"
    git -C "$1" "${GC[@]}" push -q origin linux-next
}

# _clone <bare-dir> <clone-dir>: a working clone the fixture invokes the
# script FROM (relay-preflight.sh cd's to its own dirname/.., so invoking it
# by path inside <clone-dir> makes <clone-dir> the ROOT it operates on).
_clone() {
    git clone -q "$1" "$2"
    # LOCAL repo config, not -c overrides: relay-preflight.sh itself calls
    # plain `git merge` (it cannot be handed -c flags), so the identity a
    # merge commit needs must already live in this clone's own .git/config —
    # never inherited from any host or operator global config.
    git -C "$2" config user.email fixture@relay-preflight.invalid
    git -C "$2" config user.name relay-preflight-fixture
    git -C "$2" checkout -q linux-next
}

# Output capture files MUST live OUTSIDE the clone's working tree: a
# redirect target is created the instant the subshell starts, before
# relay-preflight.sh's own first line runs, so a file inside $1 would make
# arm6's OWN test apparatus trip the dirty-worktree check it exists to
# pin (measured: every arm read dirty until this moved outside the tree).
_run() { # <clone-dir> <args...> -> sets OUT, ERR, RC
    local _o _e
    _o="$(mktemp "$W/run-out.XXXXXX")"; _e="$(mktemp "$W/run-err.XXXXXX")"
    ( cd "$1" && bash scripts/relay-preflight.sh "${@:2}" >"$_o" 2>"$_e" )
    RC=$?
    OUT="$(cat "$_o" 2>/dev/null)"
    ERR="$(cat "$_e" 2>/dev/null)"
    rm -f "$_o" "$_e"
}

# ── shared base + two clean work refs, reused by arms 1, 3 and 4 ──────────
BASE_SEED="$W/base-seed"
_seed "$BASE_SEED"
# arm 4's target: a non-test script, and a fixture that MENTIONS it by bytes.
cat > "$BASE_SEED/scripts/foo-target.sh" <<'EOF'
#!/usr/bin/env bash
echo hi
EOF
chmod +x "$BASE_SEED/scripts/foo-target.sh"
cat > "$BASE_SEED/scripts/test-mentions-foo.sh" <<'EOF'
#!/usr/bin/env bash
# exercises scripts/foo-target.sh
echo "ok: mentions-foo 1"
exit 0
EOF
chmod +x "$BASE_SEED/scripts/test-mentions-foo.sh"
scratch_git "$BASE_SEED" "${GC[@]}" add -A
scratch_git "$BASE_SEED" "${GC[@]}" commit -qm "add foo-target and its fixture"
BASE_BARE="$W/base-origin.git"
_origin "$BASE_SEED" "$BASE_BARE"

CLONE_A="$W/clone-a"
_clone "$BASE_BARE" "$CLONE_A"
scratch_git "$CLONE_A" "${GC[@]}" checkout -qb work/a
echo "change a" > "$CLONE_A/a.txt"
scratch_git "$CLONE_A" "${GC[@]}" add -A
scratch_git "$CLONE_A" "${GC[@]}" commit -qm "work/a: harmless file"
scratch_git "$CLONE_A" "${GC[@]}" checkout -qb work/b linux-next
echo "change b" > "$CLONE_A/b.txt"
scratch_git "$CLONE_A" "${GC[@]}" add -A
scratch_git "$CLONE_A" "${GC[@]}" commit -qm "work/b: harmless file"
scratch_git "$CLONE_A" "${GC[@]}" checkout -q linux-next

# ── arm 1 ────────────────────────────────────────────────────────────────────
_run "$CLONE_A" work/a work/b --base origin/linux-next
_a1_ok=1
case "$OUT" in
    ok:relay-preflight:*:refs=2\ deciders=*\ fmt=*\ fixtures=*\ crates=*\ litmus=*) ;;
    *) _a1_ok=0 ;;
esac
_a1_lines="$(printf '%s\n' "$OUT" | grep -c .)"
if [ "$_a1_ok" = 1 ] && [ "$_a1_lines" = 1 ] && [ "$RC" = 0 ] && grep -q '^item: ' <<<"$ERR"; then
    ok "arm1: one ok: line, refs=2, per-item lines on stderr"
else
    bad "arm1" "rc=$RC out=[$OUT]"
    printf '%s\n' "$ERR" | sed 's/^/    err: /' | head -20
fi

# ── arm 3: --plan determinism ────────────────────────────────────────────────
CLONE_C="$W/clone-c"
_clone "$BASE_BARE" "$CLONE_C"
scratch_git "$CLONE_C" "${GC[@]}" checkout -qb work/a
echo "change a" > "$CLONE_C/a.txt"
scratch_git "$CLONE_C" "${GC[@]}" add -A
scratch_git "$CLONE_C" "${GC[@]}" commit -qm "work/a: harmless file"
scratch_git "$CLONE_C" "${GC[@]}" checkout -qb work/b linux-next
echo "change b" > "$CLONE_C/b.txt"
scratch_git "$CLONE_C" "${GC[@]}" add -A
scratch_git "$CLONE_C" "${GC[@]}" commit -qm "work/b: harmless file"
scratch_git "$CLONE_C" "${GC[@]}" checkout -q linux-next

_run "$CLONE_C" --plan work/a work/b --base origin/linux-next
_plan1="$OUT"; _rc1="$RC"
scratch_git "$CLONE_C" "${GC[@]}" checkout -q linux-next
_run "$CLONE_C" --plan work/a work/b --base origin/linux-next
_plan2="$OUT"; _rc2="$RC"
if [ "$_rc1" = 0 ] && [ "$_rc2" = 0 ] && [ -n "$_plan1" ] && [ "$_plan1" = "$_plan2" ]; then
    ok "arm3: two --plan runs print byte-identical item lists"
else
    bad "arm3" "rc1=$_rc1 rc2=$_rc2"
    diff <(printf '%s\n' "$_plan1") <(printf '%s\n' "$_plan2") | sed 's/^/    diff: /' | head -20
fi

# ── arm 4: a diff touching scripts/foo-target.sh selects test-mentions-foo,
#    listed before it runs ──────────────────────────────────────────────────
CLONE_D="$W/clone-d"
_clone "$BASE_BARE" "$CLONE_D"
scratch_git "$CLONE_D" "${GC[@]}" checkout -qb work/touch-foo
printf '#!/usr/bin/env bash\necho hi\necho changed\n' > "$CLONE_D/scripts/foo-target.sh"
scratch_git "$CLONE_D" "${GC[@]}" add -A
scratch_git "$CLONE_D" "${GC[@]}" commit -qm "touch foo-target"
scratch_git "$CLONE_D" "${GC[@]}" checkout -q linux-next

_d_o="$(mktemp "$W/run-out.XXXXXX")"; _d_e="$(mktemp "$W/run-err.XXXXXX")"
( cd "$CLONE_D" && bash scripts/relay-preflight.sh work/touch-foo --base origin/linux-next >"$_d_o" 2>"$_d_e" )
_d_combined="$(cat "$_d_o" "$_d_e" 2>/dev/null)"
rm -f "$_d_o" "$_d_e"
_sel_line="$(grep -n 'item: fixture:test-mentions-foo selected' <<<"$_d_combined" | head -1 | cut -d: -f1)"
_run_line="$(grep -n 'item: fixture:test-mentions-foo ' <<<"$_d_combined" | grep -v selected | head -1 | cut -d: -f1)"
if [ -n "$_sel_line" ] && [ -n "$_run_line" ] && [ "$_sel_line" -lt "$_run_line" ]; then
    ok "arm4: touching scripts/foo-target.sh selects test-mentions-foo.sh, listed before it runs"
else
    bad "arm4" "sel_line=$_sel_line run_line=$_run_line"
    printf '%s\n' "$_d_combined" | sed 's/^/    /' | head -30
fi

# ── arm 2: a ref that makes check-bash-dialect red ──────────────────────────
CLONE_E="$W/clone-e"
_clone "$BASE_BARE" "$CLONE_E"
scratch_git "$CLONE_E" "${GC[@]}" checkout -qb work/bad-dialect
# ASSEMBLED, never spelled literally: check-bash-dialect's own gate
# scans THIS file's bytes too, and a literal bash4-ism here would trip it
# on its own fixture (the same reason litmus-covering-specs.sh assembles
# its "litmus:" prefix rather than spelling a fake claim outright).
_lower='$'"{x,,}"
printf '#!/usr/bin/env bash\nx="A"\ny=%s\necho "$y"\n' "$_lower" > "$CLONE_E/scripts/bad-dialect.sh"
chmod +x "$CLONE_E/scripts/bad-dialect.sh"
scratch_git "$CLONE_E" "${GC[@]}" add -A
scratch_git "$CLONE_E" "${GC[@]}" commit -qm "add an unguarded bash4-ism"
scratch_git "$CLONE_E" "${GC[@]}" checkout -q linux-next

_run "$CLONE_E" work/bad-dialect --base origin/linux-next
if [ "$RC" = 1 ] && [ "$OUT" = "refused:relay-preflight:deciders:check-bash-dialect" ]; then
    ok "arm2: check-bash-dialect red yields the exact refusal, exit 1, nothing later ran"
else
    bad "arm2" "rc=$RC out=[$OUT]"
    printf '%s\n' "$ERR" | sed 's/^/    err: /' | head -20
fi
# no later phase ran: no fixtures/crates/litmus item lines follow the refusal
if grep -qE '^item: (fixture:|cargo-test:|litmus:)' <<<"$ERR"; then
    bad "arm2-no-later-phase" "a later phase's item line appeared after the decider refusal"
fi

# ── arm 5: a conflicting ref, tree restored clean ───────────────────────────
CLONE_F="$W/clone-f"
_clone "$BASE_BARE" "$CLONE_F"
echo "trunk-version" > "$CLONE_F/conflict.txt"
scratch_git "$CLONE_F" "${GC[@]}" add -A
scratch_git "$CLONE_F" "${GC[@]}" commit -qm "trunk: conflict.txt"
scratch_git "$CLONE_F" "${GC[@]}" push -q origin linux-next
scratch_git "$CLONE_F" "${GC[@]}" checkout -qb work/conflict HEAD~1
echo "work-version" > "$CLONE_F/conflict.txt"
scratch_git "$CLONE_F" "${GC[@]}" add -A
scratch_git "$CLONE_F" "${GC[@]}" commit -qm "work/conflict: conflict.txt"
scratch_git "$CLONE_F" "${GC[@]}" checkout -q linux-next

_run "$CLONE_F" work/conflict --base origin/linux-next
_status_after="$(scratch_git "$CLONE_F" status --porcelain)"
_branch_after="$(scratch_git "$CLONE_F" symbolic-ref --short -q HEAD)"
if [ "$RC" = 2 ] && [ "$OUT" = "refused:relay-preflight:merge:merge-conflict:work/conflict" ] \
    && [ -z "$_status_after" ] && [ "$_branch_after" = "linux-next" ]; then
    ok "arm5: merge conflict refuses exit 2, tree restored clean on linux-next"
else
    bad "arm5" "rc=$RC out=[$OUT] status=[$_status_after] branch=$_branch_after"
    printf '%s\n' "$ERR" | sed 's/^/    err: /' | head -20
fi

# ── arm 6: NEGATIVE CONTROL — dirty worktree refused BEFORE any fetch ──────
CLONE_G="$W/clone-g"
_clone "$BASE_BARE" "$CLONE_G"
_relay_before="$(scratch_git "$CLONE_G" for-each-ref --format='%(refname)' refs/heads/relay/ | wc -l)"
echo "dirt" >> "$CLONE_G/README.md"
_run "$CLONE_G" work/a --base origin/linux-next
_relay_after="$(scratch_git "$CLONE_G" for-each-ref --format='%(refname)' refs/heads/relay/ | wc -l)"
if [ "$RC" = 1 ] && [ "$OUT" = "refused:relay-preflight:dirty-worktree" ] && [ "$_relay_before" = "$_relay_after" ]; then
    ok "arm6: a dirty worktree is refused before any fetch (no scratch relay/ branch appears)"
else
    bad "arm6" "rc=$RC out=[$OUT] relay_before=$_relay_before relay_after=$_relay_after"
    printf '%s\n' "$ERR" | sed 's/^/    err: /' | head -20
fi


# ── arm 7: a fixture that READS STDIN cannot end the loop early (1520-zjmk) ─
# The fixture loop is `while read; do _cap bash "$_fx"; done <<heredoc`, so a
# fixture inherits the loop's stdin. MEASURED on land115 (2026-09-30): the
# real test-preflight-front-door read it to EOF, the four fixtures sorted
# after it never ran, and the verdict still printed fixtures=6 and ok. Here
# test-zz-a drains stdin and test-zz-b refuses; the relay must run b and
# refuse naming it. PRE-FIX: a eats the list, b never runs, rc=0 — this arm
# FAILS.
Z_SEED="$W/zz-seed"
_seed "$Z_SEED"
printf '#!/usr/bin/env bash\necho v1\n' > "$Z_SEED/scripts/zz-subject.sh"
cat > "$Z_SEED/scripts/test-zz-a.sh" <<'EOF'
#!/usr/bin/env bash
# exercises scripts/zz-subject.sh, and drains whatever stdin it was handed
cat >/dev/null
echo "ok: zz-a 1"
EOF
cat > "$Z_SEED/scripts/test-zz-b.sh" <<'EOF'
#!/usr/bin/env bash
# exercises scripts/zz-subject.sh, and refuses
echo "FAIL: zz-b refuses on purpose"
exit 1
EOF
chmod +x "$Z_SEED"/scripts/zz-subject.sh "$Z_SEED"/scripts/test-zz-a.sh "$Z_SEED"/scripts/test-zz-b.sh
scratch_git "$Z_SEED" "${GC[@]}" add -A
scratch_git "$Z_SEED" "${GC[@]}" commit -qm "zz-subject and two fixtures that mention it"
Z_BARE="$W/zz-origin.git"
_origin "$Z_SEED" "$Z_BARE"
CLONE_Z="$W/clone-z"
_clone "$Z_BARE" "$CLONE_Z"
scratch_git "$CLONE_Z" "${GC[@]}" checkout -qb work/zz
printf '#!/usr/bin/env bash\necho v2\n' > "$CLONE_Z/scripts/zz-subject.sh"
scratch_git "$CLONE_Z" "${GC[@]}" add -A
scratch_git "$CLONE_Z" "${GC[@]}" commit -qm "work/zz: touch zz-subject"
scratch_git "$CLONE_Z" "${GC[@]}" checkout -q linux-next
_run "$CLONE_Z" work/zz --base origin/linux-next
if [ "$RC" != 0 ] && [ "$OUT" = "refused:relay-preflight:fixtures:test-zz-b" ]; then
    ok "arm7: a fixture that drains stdin does not end the loop; the next fixture runs and its refusal is reported"
else
    bad "arm7" "rc=$RC out=[$OUT] (pre-fix shape: rc=0 and an ok: verdict — test-zz-b never ran)"
    printf '%s\n' "$ERR" | grep -E 'fixture:' | sed 's/^/    err: /' | head -10
fi

# ── arm 8: a ref that DELETES a decider and repoints the tool (1522-ey4h) ──
# The pre-merge tool kept running its own decider list after the merge and
# refused at the deleted script ("No such file or directory"). The merged copy
# of the tool must take over, so the run reaches ok: and says it re-executed.
CLONE_H="$W/clone-h"
_clone "$BASE_BARE" "$CLONE_H"
scratch_git "$CLONE_H" "${GC[@]}" checkout -qb work/port
# The retired decider is a .sh, as a real port's is: deleting one pays the
# shell-to-lua carried obligation, so the landing switch (arms 9-10) does not
# refuse this ref for an unrelated reason. It was check-no-python-scripts until
# 1630-dwab ported that one to Lua; deleting a .lua pays nothing. It was then
# check-jq-callsite-ratchet until 2701-gr4c ported that one too, then
# check-litmus-pin-claims until 2706-pxc6, then check-script-exec-bits until
# 2754-yygq, then check-scorable-obligation-added until 2790-nnae, then
# check-issue-citation-convention until 2800-fxsm. That left no .sh decider in
# the CHECK area, so arm 8 now deletes preflight-fixtures-default-target.sh: outside
# the check-/test-/verify-/guard- area it is not DUE, so the landing switch still
# has no unrelated reason to refuse, and the merged-copy property is the same.
scratch_git "$CLONE_H" "${GC[@]}" rm -q scripts/preflight-fixtures-default-target.sh
sed -i.bak -e 's/ preflight-fixtures-default-target / /' -e '/^        preflight-fixtures-default-target) /d' "$CLONE_H/scripts/relay-preflight.sh"
rm -f "$CLONE_H/scripts/relay-preflight.sh.bak"
scratch_git "$CLONE_H" "${GC[@]}" add -A
scratch_git "$CLONE_H" "${GC[@]}" commit -qm "port: retire preflight-fixtures-default-target and repoint the tool"
scratch_git "$CLONE_H" "${GC[@]}" checkout -q linux-next
_run "$CLONE_H" work/port --base origin/linux-next
if [ "$RC" = 0 ] && grep -q '^ok:relay-preflight:' <<<"$OUT" && grep -q '^item: reexec:merged-copy ok' <<<"$ERR" \
   && ! grep -q 'No such file' <<<"$ERR"; then
    ok "arm8: a ref deleting a decider passes; the merged copy of the tool re-executed and ran (1522-ey4h)"
else
    bad "arm8" "rc=$RC out=[$OUT]"
    printf '%s\n' "$ERR" | grep -vE '^item: .* ok ' | sed 's/^/    err: /' | head -12
fi

# ── arms 9-10: the carried-obligation landing switch (1577-568c) ───────────
# A ref that edits a check-*.sh is DUE to the shell-to-lua backlog. Silent, it
# refuses at the guard; the same edit with a `Carried-Waiver:` trailer passes.
# PRE-FIX: relay-preflight runs no such decider and arm 9 reads ok:.
CLONE_W="$W/clone-w"
_clone "$BASE_BARE" "$CLONE_W"
scratch_git "$CLONE_W" "${GC[@]}" checkout -qb work/silent
printf '\n# touched\n' >> "$CLONE_W/scripts/check-no-competing-gate.sh"  # an area .sh the seed carries (2800-fxsm)
scratch_git "$CLONE_W" "${GC[@]}" add -A
scratch_git "$CLONE_W" "${GC[@]}" commit -qm "touch a decider, pay nothing"
scratch_git "$CLONE_W" "${GC[@]}" checkout -qb work/waived
scratch_git "$CLONE_W" "${GC[@]}" commit -q --allow-empty -m "waive it" -m "Carried-Waiver: shell-to-lua no-item-in-reach"
scratch_git "$CLONE_W" "${GC[@]}" checkout -q linux-next
_run "$CLONE_W" work/silent --base origin/linux-next
if [ "$RC" = 1 ] && [ "$OUT" = "refused:relay-preflight:deciders:check-carried-obligations" ] \
   && grep -q 'violation:carried:shell-to-lua:silent' <<<"$ERR"; then
    ok "arm9: a due, silent ref refuses at check-carried-obligations"
else
    bad "arm9" "rc=$RC out=[$OUT]"
    printf '%s\n' "$ERR" | grep -vE '^item: .* ok ' | sed 's/^/    err: /' | head -12
fi
_run "$CLONE_W" work/waived --base origin/linux-next
if [ "$RC" = 0 ] && grep -q '^ok:relay-preflight:' <<<"$OUT" && grep -q '^item: check-carried-obligations ok' <<<"$ERR"; then
    ok "arm10: the same change with a Carried-Waiver trailer passes the guard"
else
    bad "arm10" "rc=$RC out=[$OUT]"
    printf '%s\n' "$ERR" | grep -vE '^item: .* ok ' | sed 's/^/    err: /' | head -12
fi

# ── arm 11: the re-exec marker is consumed, never inherited (1577-568c) ────
# A ref that changes relay-preflight.sh makes it exec the merged copy with
# TILLANDSIAS_RELAY_PREFLIGHT_REEXEC exported. A selected fixture that runs
# relay-preflight itself (this file) inherited it, and its inner runs skipped
# their merge: measured relaying 1577-568c, 5 of 10 arms red. Here the selected
# fixture refuses if the marker reached it. PRE-FIX: refused at that fixture.
V_SEED="$W/v-seed"
_seed "$V_SEED"
printf '#!/usr/bin/env bash\necho v1\n' > "$V_SEED/scripts/vv-subject.sh"
cat > "$V_SEED/scripts/test-vv-env.sh" <<'EOF'
#!/usr/bin/env bash
# exercises scripts/vv-subject.sh; refuses if the relay's re-exec marker leaked
[ -z "${TILLANDSIAS_RELAY_PREFLIGHT_REEXEC:-}" ] || { echo "FAIL: inherited the re-exec marker"; exit 1; }
echo "ok: vv-env 1"
EOF
chmod +x "$V_SEED"/scripts/vv-subject.sh "$V_SEED"/scripts/test-vv-env.sh
scratch_git "$V_SEED" "${GC[@]}" add -A
scratch_git "$V_SEED" "${GC[@]}" commit -qm "vv-subject and an env-probing fixture"
V_BARE="$W/vv-origin.git"
_origin "$V_SEED" "$V_BARE"
CLONE_V="$W/clone-v"
_clone "$V_BARE" "$CLONE_V"
scratch_git "$CLONE_V" "${GC[@]}" checkout -qb work/vv
printf '#!/usr/bin/env bash\necho v2\n' > "$CLONE_V/scripts/vv-subject.sh"
printf '# a merged copy that differs, so the relay re-executes it\n' >> "$CLONE_V/scripts/relay-preflight.sh"
scratch_git "$CLONE_V" "${GC[@]}" add -A
scratch_git "$CLONE_V" "${GC[@]}" commit -qm "work/vv: touch vv-subject and the tool"
scratch_git "$CLONE_V" "${GC[@]}" checkout -q linux-next
_run "$CLONE_V" work/vv --base origin/linux-next
if [ "$RC" = 0 ] && grep -q '^ok:relay-preflight:' <<<"$OUT" && grep -q '^item: reexec:merged-copy ok' <<<"$ERR" \
   && grep -q '^item: fixture:test-vv-env ok' <<<"$ERR"; then
    ok "arm11: after the re-exec, a selected fixture does not inherit TILLANDSIAS_RELAY_PREFLIGHT_REEXEC"
else
    bad "arm11" "rc=$RC out=[$OUT]"
    printf '%s\n' "$ERR" | grep -vE '^item: .* ok ' | sed 's/^/    err: /' | head -12
fi

# ── arms 12-14: the caller's checkout is left as it was found (2252-2mnf) ───
# PRE-FIX: after a green run HEAD was refs/heads/relay/<utc> (yoga: the next
# commit landed there and the push sent the old head).
CLONE_R="$W/clone-r"
_clone "$BASE_BARE" "$CLONE_R"
scratch_git "$CLONE_R" "${GC[@]}" checkout -qb work/r
echo "change r" > "$CLONE_R/r.txt"
scratch_git "$CLONE_R" "${GC[@]}" add -A
scratch_git "$CLONE_R" "${GC[@]}" commit -qm "work/r: harmless file"
_h0="$(scratch_git "$CLONE_R" symbolic-ref HEAD)"
_run "$CLONE_R" work/r --base origin/linux-next
_h1="$(scratch_git "$CLONE_R" symbolic-ref HEAD)"; _rc1="$RC"; _e1="$ERR"
_relay="$(scratch_git "$CLONE_R" for-each-ref --format='%(refname:short)' refs/heads/relay/)"
_run "$CLONE_R" --plan work/r --base origin/linux-next
_h2="$(scratch_git "$CLONE_R" symbolic-ref HEAD)"; _rc2="$RC"
if [ "$_rc1" = 0 ] && [ "$_rc2" = 0 ] && [ "$_h1" = "$_h0" ] && [ "$_h2" = "$_h0" ] && [ -n "$_relay" ] \
   && grep -q "^note:relay-preflight:restored:work/r — the merged tree is on $_relay" <<<"$_e1"; then
    ok "arm12: a green run and a --plan run leave HEAD on $_h0, and name the kept relay branch"
else
    bad "arm12" "rc=$_rc1/$_rc2 before=$_h0 after=$_h1 plan=$_h2 relay=[$_relay]"
fi

scratch_git "$CLONE_E" "${GC[@]}" checkout -q work/bad-dialect
_run "$CLONE_E" work/bad-dialect --base origin/linux-next
_h1="$(scratch_git "$CLONE_E" symbolic-ref HEAD)"
scratch_git "$CLONE_R" "${GC[@]}" checkout -q --detach work/r
_d0="$(scratch_git "$CLONE_R" rev-parse HEAD)"
_rcr="$RC"; _run "$CLONE_R" work/r --base origin/linux-next
_d1="$(scratch_git "$CLONE_R" rev-parse HEAD)"
if [ "$_rcr" = 1 ] && [ "$_h1" = refs/heads/work/bad-dialect ] && [ "$RC" = 0 ] && [ "$_d1" = "$_d0" ] \
   && ! scratch_git "$CLONE_R" symbolic-ref -q HEAD >/dev/null; then
    ok "arm13: a refused run leaves HEAD on its branch; a detached caller is left detached at its SHA"
else
    bad "arm13" "refused rc=$_rcr head=$_h1; detached rc=$RC $_d0 -> $_d1"
fi

# A deadline kill: a selected fixture hangs, the group gets TERM.
K_SEED="$W/k-seed"
_seed "$K_SEED"
printf '#!/usr/bin/env bash\necho v1\n' > "$K_SEED/scripts/kk-subject.sh"
printf '#!/usr/bin/env bash\n# exercises scripts/kk-subject.sh\n: > "%s/kk-running"\nsleep 60\n' "$W" > "$K_SEED/scripts/test-kk-hang.sh"
chmod +x "$K_SEED"/scripts/kk-subject.sh "$K_SEED"/scripts/test-kk-hang.sh
scratch_git "$K_SEED" "${GC[@]}" add -A
scratch_git "$K_SEED" "${GC[@]}" commit -qm "kk-subject and a fixture that hangs"
_origin "$K_SEED" "$W/kk-origin.git"
CLONE_K="$W/clone-k"
_clone "$W/kk-origin.git" "$CLONE_K"
scratch_git "$CLONE_K" "${GC[@]}" checkout -qb work/kk
printf '#!/usr/bin/env bash\necho v2\n' > "$CLONE_K/scripts/kk-subject.sh"
scratch_git "$CLONE_K" "${GC[@]}" add -A
scratch_git "$CLONE_K" "${GC[@]}" commit -qm "work/kk"
set -m
( cd "$CLONE_K" && exec bash scripts/relay-preflight.sh work/kk --base origin/linux-next >"$W/kk.out" 2>&1 </dev/null ) &
_kp=$!
set +m
_n=0
while [ ! -e "$W/kk-running" ] && kill -0 "$_kp" 2>/dev/null && [ "$_n" -lt 600 ]; do sleep 0.1; _n=$((_n + 1)); done
_mid="$(scratch_git "$CLONE_K" symbolic-ref --short HEAD)"
kill -TERM -- "-$_kp" 2>/dev/null
wait "$_kp" 2>/dev/null; _krc=$?
_h1="$(scratch_git "$CLONE_K" symbolic-ref HEAD)"
case "$_mid" in (relay/*) _m=1 ;; (*) _m=0 ;; esac
if [ "$_m" = 1 ] && [ "$_krc" = 143 ] && [ "$_h1" = refs/heads/work/kk ]; then
    ok "arm14: a TERM mid-fixture (the deadline kill) leaves HEAD on its branch"
else
    bad "arm14" "mid=$_mid rc=$_krc head=$_h1"
    sed 's/^/    /' "$W/kk.out" | tail -5
fi

[ "$pass" = "$total" ] && echo "ok:relay-preflight:$pass/$total" || echo "fail:relay-preflight:$pass/$total"
[ "$pass" = "$total" ]
