#!/usr/bin/env bash
# @trace spec:ci-release, plan 792-ksr8
#
# Fixture for the SIGPIPE-under-pipefail verdict defect and the diff-scoped
# gate that refuses newly-added instances of it.
#
# Two halves, and the first is the reason the second exists:
#   MECHANISM — reproduce the race itself, plus the two controls that prove it
#               is SIGPIPE and not something else. Without the controls a
#               flaky failure is just a flaky failure.
#   GATE      — the diff-scoped guard refuses an added dangerous pipeline,
#               passes an added safe one, honours a recorded exemption, and
#               never touches the legacy corpus.
#
# Run: scripts/test-sigpipe-verdict-pipelines.sh   (exit 0 = pass)
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# 2701-gr4c: the guard is Lua since its port; it runs on the checkout's plan binary.
GATE="$ROOT/scripts/lua/check-sigpipe-verdict-pipelines-added.lua"
. "$ROOT/scripts/plan-binary-probe.sh"
PLANB="$(cd "$ROOT" && resolve_plan_binary 2>/dev/null)" || PLANB=""
case "$PLANB" in ./*) PLANB="$ROOT/${PLANB#./}" ;; esac
[ -n "$PLANB" ] || { echo "could-not-run:sigpipe-verdict-pipelines-fixture:no-plan-binary"; exit 3; }
fail=0

npass=0
pass() { npass=$((npass + 1)); echo "ok: $1"; }
bad()  { echo "FAIL: $1" >&2; fail=1; }

# ── MECHANISM ───────────────────────────────────────────────────────────────
# A large producer into an EARLY match under pipefail: the producer is still
# writing when grep exits, takes SIGPIPE, and pipefail promotes 141.
mech_early="$(bash -c '
set -uo pipefail
big=$(seq 1 200000)
f=0
for i in $(seq 1 20); do printf "%s\n" "$big" | grep -qx "1"; [ $? -ne 0 ] && f=$((f+1)); done
echo "$f"')"
if [ "$mech_early" -ge 15 ]; then
    pass "MECHANISM early match under pipefail fails ${mech_early}/20 despite matching"
else
    bad "MECHANISM did not reproduce (only ${mech_early}/20) — the race may be host-dependent"
fi

# CONTROL 1: the same match at the END of the stream. The producer finishes
# before grep exits, so there is nothing to signal.
mech_late="$(bash -c '
set -uo pipefail
big=$(seq 1 200000)
f=0
for i in $(seq 1 20); do printf "%s\n" "$big" | grep -qx "200000"; [ $? -ne 0 ] && f=$((f+1)); done
echo "$f"')"
if [ "$mech_late" -eq 0 ]; then
    pass "CONTROL late match is clean 0/20 (proves it is the early exit, not grep)"
else
    bad "CONTROL late match failed ${mech_late}/20 — mechanism is not what we think"
fi

# CONTROL 2: the same early match with pipefail OFF. 141 is no longer promoted.
mech_nopf="$(bash -c '
set -uo pipefail
big=$(seq 1 200000)
set +o pipefail
f=0
for i in $(seq 1 20); do printf "%s\n" "$big" | grep -qx "1"; [ $? -ne 0 ] && f=$((f+1)); done
echo "$f"')"
if [ "$mech_nopf" -eq 0 ]; then
    pass "CONTROL early match without pipefail is clean 0/20 (proves pipefail promotes it)"
else
    bad "CONTROL pipefail-off failed ${mech_nopf}/20 — mechanism is not what we think"
fi

# CONTROL 3: the recommended rewrite is immune under the same conditions.
mech_fix="$(bash -c '
set -uo pipefail
big=$(seq 1 200000)
f=0
for i in $(seq 1 20); do grep -qx "1" <<<"$big"; [ $? -ne 0 ] && f=$((f+1)); done
echo "$f"')"
if [ "$mech_fix" -eq 0 ]; then
    pass "FIX here-string is clean 0/20 under the conditions that break the pipe"
else
    bad "FIX here-string failed ${mech_fix}/20 — the recommended rewrite does not hold"
fi

# ── GATE ────────────────────────────────────────────────────────────────────
# A throwaway repo with a real base ref, so the gate's diff scoping is
# exercised for real rather than simulated.
tdir="$(mktemp -d)"
trap "rm -rf '$tdir'" EXIT
repo="$tdir/repo"
mkdir -p "$repo/scripts"
git -C "$repo" init -q
git -C "$repo" config user.email f@localhost
git -C "$repo" config user.name f
printf '#!/usr/bin/env bash\nset -uo pipefail\necho base\n' > "$repo/scripts/victim.sh"
git -C "$repo" add -A
git -C "$repo" commit -qm base
git -C "$repo" branch -f testbase HEAD

run_gate() { # <expect-rc> <label>
    local want="$1" label="$2" out rc
    out="$(TILLANDSIAS_SIGPIPE_ROOT="$repo" TILLANDSIAS_SIGPIPE_BASE=testbase "$PLANB" script run "$GATE" 2>&1)"
    rc=$?
    if [ "$rc" -eq "$want" ]; then
        pass "$label"
    else
        bad "$label — want rc=$want got rc=$rc [$out]"
    fi
}

# 1. Legacy corpus untouched: no diff at all -> clean.
run_gate 0 "GATE no change passes"

# 2. An ADDED dangerous pipeline is refused.
printf '#!/usr/bin/env bash\nset -uo pipefail\nif cat /etc/hosts | grep -q root; then :; fi\n' > "$repo/scripts/victim.sh"
run_gate 1 "GATE MUTATION added unbounded-producer verdict pipeline is refused"

# 2b. ORDER 1070-a4gc: a PLAIN RECURSIVE GREP is an unbounded producer too.
# The producer list recognised `git grep` and not `grep -r`, so this exact shape
# was invisible even when newly added — and it is not a hypothetical shape: it
# is what made validate-traces.sh report the three best-traced specs as
# UNCOVERED (1069-c9w6), because `grep -q` closed the pipe, the still-traversing
# `grep -rl` took SIGPIPE, pipefail propagated 141, and the `if` took the else
# branch. The metric was inverted and host-dependent, and this guard could not
# see the line that did it.
#
# MEASURED PRE-FIX: this case passes rc=0 against the guard as it stood, which
# is the arm having no teeth. Post-fix it is refused.
printf '#!/usr/bin/env bash\nset -uo pipefail\nif grep -rl needle . | grep -q .; then :; fi\n' > "$repo/scripts/victim.sh"
run_gate 1 "GATE MUTATION added recursive-grep verdict pipeline is refused (1070-a4gc)"

# 2c. NEGATIVE CONTROL for 2b: a recursive grep whose output is CAPTURED first
# is the recommended rewrite and must stay clean, or the widened producer list
# would refuse the fix it recommends.
printf '#!/usr/bin/env bash\nset -uo pipefail\nhits="$(grep -rl needle .)"\ncase "$hits" in *needle*) :;; esac\n' > "$repo/scripts/victim.sh"
run_gate 0 "GATE recursive grep captured into a variable stays clean (1070-a4gc)"

# 2d. ORDER 2141-2m3f: a WRITER piped into a READER THAT MAY NOT READ. #1187 was
# evicted by test-git-credential-helper.sh:53 at exactly these bytes: the
# helper's erase exits without reading stdin, printf takes EPIPE, and pipefail
# fails the line though the helper did what it should. No early-exit consumer
# is involved, so the class above could not see it.
# MEASURED PRE-FIX: rc=0 (unseen). Post-fix: refused.
# The pipe is spliced in from a variable so THIS file never carries the shape
# itself (the decider reads a heredoc body as code, and refused this fixture);
# the victim still receives the exact #1187 bytes.
_pipe='|'
{ printf '#!/usr/bin/env bash\nset -uo pipefail\n'
  printf "printf 'protocol=https\\\\n\\\\n' %s \"\$HELPER\" erase >/dev/null 2>&1 || fail \"case3: erase must be a no-op\"\n" "$_pipe"
} > "$repo/scripts/victim.sh"
grep -qF "printf 'protocol=https\\n\\n' | \"\$HELPER\" erase" "$repo/scripts/victim.sh" || bad "2d sabotage-changed-nothing: victim lacks the #1187 bytes"
run_gate 1 "GATE MUTATION writer into a reader that may not read is refused (2141-2m3f)"

# 2e. NEGATIVE CONTROL for 2d: the same bytes as a here-string cannot SIGPIPE.
cat > "$repo/scripts/victim.sh" <<'VICTIM'
#!/usr/bin/env bash
set -uo pipefail
"$HELPER" erase >/dev/null 2>&1 <<<$'protocol=https\n' || fail "case3: erase must be a no-op"
VICTIM
run_gate 0 "GATE the here-string into the helper stays clean (2141-2m3f)"

# 2f. NEGATIVE CONTROL: a writer into a FULL reader (sort reads all of stdin)
# is not the class, or the rule would refuse half the corpus.
cat > "$repo/scripts/victim.sh" <<'VICTIM'
#!/usr/bin/env bash
set -uo pipefail
printf 'b\na\n' | sort >/dev/null || fail "sort failed"
VICTIM
run_gate 0 "GATE a writer into a full reader stays clean (2141-2m3f)"

# 2g. NEGATIVE CONTROL: the same writer into the helper, with NO verdict on its
# status, decides nothing, so it is not the class either.
cat > "$repo/scripts/victim.sh" <<'VICTIM'
#!/usr/bin/env bash
set -uo pipefail
printf 'protocol=https\n\n' | "$HELPER" store >/dev/null 2>&1
VICTIM
run_gate 0 "GATE an undecided writer into the helper stays clean (2141-2m3f)"

# 2h. ORDER 2632-iu72: the guard ASSERTS ITS POPULATION. Handed a base its root's
# git cannot resolve, it must not answer ok. It used to print
# ok:sigpipe-verdict-added:base-unavailable (rc 0), a silent pass.
out_2h="$(TILLANDSIAS_SIGPIPE_ROOT="$repo" TILLANDSIAS_SIGPIPE_BASE=0000000000000000000000000000000000000bad "$PLANB" script run "$GATE" 2>/dev/null)"; rc_2h=$?
case "$rc_2h:$out_2h" in
    3:could-not-run:sigpipe-verdict-added:base-unavailable:*) pass "GATE an unusable base is could-not-run, not ok (2632-iu72) [$out_2h]" ;;
    *) bad "GATE an unusable base must be could-not-run rc=3 (2632-iu72) — got rc=$rc_2h [$out_2h]" ;;
esac

# 2i. ORDER 2632-iu72, the legitimate case: NO base named and NO origin/linux-next
# in the checkout (a shallow or single-branch clone, a forge mirror without the
# ref). That must not red a gate, and must not read as ok either: a NAMED skip, rc 0.
out_2i="$(env -u TILLANDSIAS_SIGPIPE_BASE -u TILLANDSIAS_GATE_DIFF_BASE TILLANDSIAS_SIGPIPE_ROOT="$repo" "$PLANB" script run "$GATE" 2>/dev/null)"; rc_2i=$?
case "$rc_2i:$out_2i" in
    0:skip:sigpipe-verdict-added:base-unavailable:no-base-in-checkout:origin/linux-next) pass "GATE no base named and none in the checkout is a named skip rc 0, not ok and not a fail (2632-iu72)" ;;
    *) bad "GATE no base named and none in the checkout must be a named skip rc=0 (2632-iu72) — got rc=$rc_2i [$out_2i]" ;;
esac

# 3. The recommended rewrite of the same check passes.
printf '#!/usr/bin/env bash\nset -uo pipefail\nout="$(cat /etc/hosts)"\nif grep -q root <<<"$out"; then :; fi\n' > "$repo/scripts/victim.sh"
run_gate 0 "GATE the here-string rewrite of the same check passes"

# 4. A recorded exemption is honoured.
printf '#!/usr/bin/env bash\nset -uo pipefail\nif cat /etc/hosts | grep -q root; then :; fi # sigpipe-ok: bounded\n' > "$repo/scripts/victim.sh"
run_gate 0 "GATE a recorded sigpipe-ok exemption is honoured"

# 5. RETIRED BY MEASUREMENT (order 1307-ermc) — this arm used to assert the
#    OPPOSITE, and the old assertion is kept here rather than deleted.
#
#    IT REQUIRED: "a bounded producer must NOT be refused, or the gate would be
#    the false-alarm generator this packet argued against." That was 792-ksr8's
#    decision, and it held for five weeks.
#
#    WHAT OVERTURNED IT: 1306-ifhv, measured on yoga 2026-09-20. The flaking
#    line was a printf of a variable holding a 15,569-byte captured transcript.
#    Under a 64 KB pipe it fits one write and never flakes — forty replays
#    clean; under the 8 KB pipes a loaded host hands out once its open pipes
#    pass /proc/sys/fs/pipe-user-pages-soft, it flaked 2 in 20. "Bounded" is a
#    property of the VARIABLE and is not visible from the text, so a text
#    checker cannot have this arm and catch that defect.
#
#    THE FALSE-ALARM CONCERN WAS NOT WRONG, IT WAS PRICED. The gate is
#    diff-scoped, and over the 7 days to 2026-09-20 exactly 9 added lines
#    fleet-wide come into scope. Each pays one `# sigpipe-ok:` or a `<<<`
#    rewrite. Arm 6 below is the relief valve on this very line.
#
#    THIS IS THE SECOND COPY OF THIS CONTROL. The other is arm 5 of
#    test-sigpipe-guard-sees-paths-and-continuations.sh, and it was found first;
#    this one surfaced only because the sibling fixtures were run before gating.
#    Two fixtures encoding one decision is how a retired decision comes back.
printf '#!/usr/bin/env bash\nset -uo pipefail\nif printf %%s "$PWD" | grep -q x; then :; fi\n' > "$repo/scripts/victim.sh"
run_gate 1 "GATE a bounded printf producer IS now refused — the breadth is chosen (1307-ermc), and this arm is its record"

# 6. AND ITS RELIEF VALVE, on the same line. Arm 5 alone is a refusal; 5 and 6
#    together are a choice with its price shown.
printf '#!/usr/bin/env bash\nset -uo pipefail\nif printf %%s "$PWD" | grep -q x; then :; fi # sigpipe-ok: $PWD is one path\n' > "$repo/scripts/victim.sh"
run_gate 0 "GATE the same bounded line clears with one sigpipe-ok — the breadth costs a line, not a rewrite"

# 6. A file WITHOUT pipefail cannot have the defect, so it is not refused.
printf '#!/usr/bin/env bash\nset -u\nif cat /etc/hosts | grep -q root; then :; fi\n' > "$repo/scripts/victim.sh"
run_gate 0 "GATE NEGATIVE no pipefail means no defect, not refused"

# 7. An unavailable base ref is neither a VIOLATION nor a PASS. It still never
#    refuses the change as SIGPIPE-unsafe (634-39ik: this guard only ever ADDS
#    enforcement), but since 2632-iu72 it no longer answers ok either: it says
#    it could not run (rc 3), because a guard must assert its population.
printf '#!/usr/bin/env bash\nset -uo pipefail\nif cat /etc/hosts | grep -q root; then :; fi\n' > "$repo/scripts/victim.sh"
out7="$(TILLANDSIAS_SIGPIPE_ROOT="$repo" TILLANDSIAS_SIGPIPE_BASE=no-such-ref "$PLANB" script run "$GATE" 2>/dev/null)"; rc7=$?
if [ "$rc7" -eq 3 ] && [ "$out7" = "could-not-run:sigpipe-verdict-added:base-unavailable:no-such-ref" ]; then
    pass "GATE unavailable base ref is could-not-run, not violation and not ok (634-39ik, 2632-iu72)"
else
    bad "GATE unavailable base ref must be could-not-run rc=3 [rc=$rc7 $out7]"
fi

# ── ORDER 1391-8ikx: UNTRACKED FILES ARE IN SCOPE, AND THE COUNT IS HONEST ──
# The gate enumerated `git diff --name-only <base>`, which never lists an
# untracked file, so a brand-new script was invisible until staged, and the gate
# printed ok:...:0 checked over that empty population. It bit twice on
# 2026-09-26 (macbookair's 1385 fixture, refused only at relay).
git -C "$repo" checkout -q -- . 2>/dev/null
git -C "$repo" clean -qfd -- scripts 2>/dev/null

# U1. A NEW, UNTRACKED script adding a dangerous verdict pipeline is refused.
#     PRE-FIX: FAILS (rc=0, the file is never enumerated).
printf '#!/usr/bin/env bash\nset -uo pipefail\nif cat /etc/hosts | grep -q root; then :; fi\n' > "$repo/scripts/brand-new.sh"
if git -C "$repo" ls-files --error-unmatch scripts/brand-new.sh >/dev/null 2>&1; then
    bad "GATE U1 precondition: brand-new.sh must be UNTRACKED"
fi
run_gate 1 "GATE U1 an untracked new script's verdict pipeline is refused"

# U2. A clean untracked script is EXAMINED and COUNTED: `checked` names the
#     files looked at, so ok:...:0 can only mean nothing was in scope.
#     PRE-FIX: FAILS (the counter moved only on a violation, so ok always read 0).
printf '#!/usr/bin/env bash\nset -uo pipefail\nv="$(cat /etc/hosts)"\ngrep -q root <<<"$v" && :\n' > "$repo/scripts/brand-new.sh"
out_u2="$(TILLANDSIAS_SIGPIPE_ROOT="$repo" TILLANDSIAS_SIGPIPE_BASE=testbase "$PLANB" script run "$GATE" 2>/dev/null)"
case "$out_u2" in
    "ok:sigpipe-verdict-added:0 checked") bad "GATE U2 a clean untracked script was not counted [$out_u2]" ;;
    ok:sigpipe-verdict-added:[1-9]*" checked") pass "GATE U2 a clean untracked script is examined and counted [$out_u2]" ;;
    *) bad "GATE U2 unexpected verdict [$out_u2]" ;;
esac
rm -f "$repo/scripts/brand-new.sh"

if [ "$fail" -eq 0 ]; then
    echo "ok:sigpipe-verdict-pipelines-fixture:$npass"
    exit 0
fi
echo "fail:sigpipe-verdict-pipelines-fixture"
exit 1
