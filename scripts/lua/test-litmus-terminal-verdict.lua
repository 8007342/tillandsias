#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:1309-fhxb, order:2399-lrg3, order:2730-zzzk
-- @env PATH HOME
--
-- test-litmus-terminal-verdict.lua — a named skip and a declared advisory are TERMINAL
-- NON-FAILURE verdicts, and widening what counts as a non-failure did NOT widen what counts as
-- a pass: a fabricated `skip:` after a genuine failure stays RED. Ported from
-- test-litmus-terminal-verdict.sh (2399-lrg3); same sixteen checks, in its order.
--
--   recogniser   step_terminal_verdict, cut from the real runner and called through a
--                one-file shell harness (the decision IS that function)
--   runner text  the assert_exit override, the Pass Rate format, the all-skip derivation,
--                the Test Verdicts labels and their two populations
--
-- PORT NOTE. The all-skip arm inspects the runner's derivation, never a scratch litmus: a
-- fixture that spells a litmus name no corpus file declares is refused by
-- check-litmus-pin-claims, so no such name appears here either.
--
-- GRAMMAR ok:litmus-terminal-verdict:<n> arms | violation:litmus-terminal-verdict:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("litmus-terminal-verdict")
local ROOT = fixture.repo_root()
local SH = fixture.posix_shell()
local RUNNER = fs.read("scripts/run-litmus-test.sh") or ""
if RUNNER == "" then T:refuse("no-runner", "scripts/run-litmus-test.sh is unreadable") end

local W = T:scratch()
-- The harness loads the function exactly as the .sh did (awk range from the runner) and
-- applies it to the contents of one input file. $(cat) drops trailing newlines, as the
-- .sh's $(printf ...) did.
fs.write(W.rel .. "/harness.sh", table.concat({
    'eval "$(awk \'/^step_terminal_verdict\\(\\) \\{/,/^\\}/\' "$1")"',
    'declare -f step_terminal_verdict >/dev/null || { echo "LOAD-FAILED"; exit 3; }',
    'step_terminal_verdict "$(cat "$2")"', "" }, "\n"))
local n = 0
local function v(input)
    n = n + 1
    local f = W.rel .. "/in-" .. n
    fs.write(f, input)
    local r = T:run{ SH, W.abs .. "/harness.sh", ROOT .. "/scripts/run-litmus-test.sh", W.abs .. "/in-" .. n,
        cwd = ROOT, env_unset = { "TILLANDSIAS_*" }, timeout_ms = 30000 }
    local o = text.trim(r.stdout or "")
    if o == "LOAD-FAILED" then T:refuse("no-recogniser", "could not load step_terminal_verdict from the runner") end
    return o
end

T:arm("a named skip is a skip (test-spawn-failure-names-program's own output)", v("skip:no-cargo") == "skip")
T:arm("a declared advisory is an advisory (check-bash-composition-hazards' own output)",
    v("advisory:bash-hazards:pgrep-f-literal:pipelines=4:files=3") == "advisory")

-- THE LOAD-BEARING CONTROL: fabrication must not work.
for _, failure in ipairs({ "violation:something-real", "refused:preflight:x", "blocked:plan-ledger-incomplete",
    "FAIL: the assertion was false" }) do
    local got = v(failure .. "\nskip:not-my-fault\n")
    T:arm("a fabricated skip AFTER '" .. failure:match("^[^:]*") .. ":' does not rescue the step", got == "", got)
end

T:arm("a skip that is not the last line is not a verdict", v("skip:mentioned-in-passing\nok:the-real-verdict\n") == "")
T:arm("an indented/inline mention of a failure word is not a failure verdict",
    v("the script prints violation: when it refuses\nok:done\n") == "")
T:arm("NEGATIVE CONTROL: an ordinary ok: output is not a skip or advisory", v("ok:everything-fine") == "")
T:arm("NEGATIVE CONTROL: empty output is not a terminal verdict", v("") == "")

T:arm("a step declaring assert_exit that the status contradicts still FAILS, whatever it printed",
    text.contains(RUNNER, 'step_assert_exit" && "$exit_code" != "$step_assert_exit"'))
T:arm("the existing Pass Rate line keeps its exact format (seven parsers read this surface)",
    text.contains(RUNNER, "Pass Rate%b: %d%% (%d/%d executed)"))
T:arm("an all-skip test is SKIPPED, not a vacuous PASS (the derivation is wired)",
    text.contains(RUNNER, '_t_pass" -eq 0 && "$_t_skip" -gt 0'))

-- PIN THE PROPERTY, NOT THE SENTENCE: the five lines from 'Test Verdicts' on must define both
-- labels and the denominator rule (grep -A5, as the .sh read it).
local L, tv = text.lines(RUNNER), {}
for i, l in ipairs(L) do
    if text.contains(l, "Test Verdicts") then
        for j = i, math.min(#L, i + 5) do tv[#tv + 1] = L[j] end
    end
end
local tvs = table.concat(tv, " ")
local missing = {}
if not (text.contains(tvs, "skipped =") or text.contains(tvs, "skipped=")) then missing[#missing + 1] = "skipped" end
if not (text.contains(tvs, "not-run =") or text.contains(tvs, "not-run=")) then missing[#missing + 1] = "not-run" end
if not text.contains(tvs, "outside the rate") then missing[#missing + 1] = "denominator-rule" end
T:arm("both labels and the denominator rule are stated on the Test Verdicts line", #missing == 0,
    "missing: " .. table.concat(missing, " "))
T:arm("not-run is TESTS_SKIPPED minus the verdict skips — the two labels count different populations",
    text.contains(RUNNER, "TESTS_SKIPPED:-0} - ${TESTS_VERDICT_SKIPPED:-0}"))
T:arm("a test with some passing and some skipped steps stays PASSED (the rule keys on NO passing step)",
    text.contains(RUNNER, '_t_pass" -eq 0 &&'))

-- ORDER 2730-zzzk: rc 3 with a could-not-run: line is [COULD-NOT-RUN], never [FAIL]
-- (macbookair's darwin triage: four tests printed [FAIL] for it). step_could_not_run is
-- loaded from the real runner, as step_terminal_verdict is above.
fs.write(W.rel .. "/cnr.sh", table.concat({
    'eval "$(awk \'/^step_could_not_run\\(\\) \\{/,/^\\}/\' "$1")"',
    'declare -f step_could_not_run >/dev/null || { echo "LOAD-FAILED"; exit 3; }',
    'step_could_not_run "$3" "$4" "$(cat "$2")"', "" }, "\n"))
local function cnr(rc, assert_exit, input)
    n = n + 1
    fs.write(W.rel .. "/in-" .. n, input)
    local r = T:run{ SH, W.abs .. "/cnr.sh", ROOT .. "/scripts/run-litmus-test.sh", W.abs .. "/in-" .. n, rc, assert_exit,
        cwd = ROOT, env_unset = { "TILLANDSIAS_*" }, timeout_ms = 30000 }
    local o = text.trim(r.stdout or "")
    if o == "LOAD-FAILED" then T:refuse("no-cnr-recogniser", "could not load step_could_not_run from the runner") end
    return o
end
-- 871-4c3u: which steps a run without yq cannot answer.
fs.write(W.rel .. "/calls.sh", 'eval "$(awk \'/^step_calls_yq\\(\\) \\{/,/^\\}/\' "$1")"\n'
    .. 'declare -f step_calls_yq >/dev/null || { echo LOAD-FAILED; exit 3; }\nstep_calls_yq "$(cat "$2")" && echo calls || echo no\n')
for _, c in ipairs({
    { "calls", "B=$(yq '.a' f 2>/dev/null || true); echo ok" }, { "calls", "yq . f" }, { "calls", "cat f | yq ." },
    { "calls", "set -e; if yq . f; then echo ok; fi" }, { "calls", "true\nyq . f" },
    { "no", "grep -Fq 'yq . <file>' t && echo 'ok: yq offered'" }, { "no", "printf '%s' 'r=$(yq . f)' > s.sh" },
    { "no", "grep -q yq f" }, { "no", "command -v yq >/dev/null || exit 0; yq . f" } }) do
    fs.write(W.rel .. "/call-in", c[2])
    local r = T:run{ SH, W.abs .. "/calls.sh", ROOT .. "/scripts/run-litmus-test.sh", W.abs .. "/call-in", cwd = ROOT, env_unset = { "TILLANDSIAS_*" }, timeout_ms = 30000 }
    T:arm("yq in [" .. c[2]:gsub("\n", " ; ") .. "]: " .. c[1], text.trim(r.stdout or "") == c[1], (r.stdout or "") .. (r.stderr or ""))
end

local CNR = "could-not-run:podman-pull:registry-unreachable"
T:arm("rc 3 with a could-not-run: line is could-not-run, naming the line (2730-zzzk)",
    cnr("3", "", "pulling...\n" .. CNR .. "\n") == CNR, cnr("3", "", CNR .. "\n"))
T:arm("NEGATIVE CONTROL: rc 3 without a could-not-run: line is not could-not-run (it FAILs)",
    cnr("3", "", "error: something broke\n") == "")
T:arm("NEGATIVE CONTROL: rc 1 with a could-not-run: line is not could-not-run (only rc 3 is the grammar)",
    cnr("1", "", CNR .. "\n") == "")
T:arm("NEGATIVE CONTROL: a violation: beside a could-not-run: still FAILs",
    cnr("3", "", "violation:real-defect\n" .. CNR .. "\n") == "")
T:arm("NEGATIVE CONTROL: a step declaring assert_exit is judged by its own assertion",
    cnr("3", "0", CNR .. "\n") == "")
T:arm("the runner prints [COULD-NOT-RUN], counts it with skipped (not failed) and names it on a Could-Not-Run line",
    text.contains(RUNNER, '[COULD-NOT-RUN]') and text.contains(RUNNER, 'STEPS_COULD_NOT_RUN+1)); _t_skip=$((_t_skip+1))')
    and text.contains(RUNNER, "%bCould-Not-Run%b: %s"))

T:finish()
