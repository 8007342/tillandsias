#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:1268-fx87, order:1252-fg9e, spec:ci-release
--
-- test-litmus-verdict-reads-stdout-only.lua — a litmus step's verdict is read
-- from STDOUT ONLY, and its stderr is kept and named on failure (1268-fx87).
--
-- THE DEFECT. scripts/run-litmus-test.sh ran every step with `2>&1`, so any
-- write to stderr became a candidate verdict: four arms were red only where
-- the Windows build emitted rustc warnings (`cargo build -q` silences cargo,
-- not rustc) and the Linux build did not (yolanda 2026-09-19). On Linux they
-- were green before and after, for the wrong reason: nothing wrote to stderr.
-- So the control here manufactures the contaminant instead of waiting for one.
--
-- Runs the REAL runner over a throwaway corpus (TILLANDSIAS_LITMUS_TESTS_DIR,
-- TILLANDSIAS_LITMUS_RUNTIME_DIR), one test per arm:
--   1 NEGATIVE CONTROL  stdout carries the token, stderr carries a contaminant
--                       the step's failure_pattern names -> the step PASSES
--   2 MUTATION          the same test through a copy of the runner with the
--                       merged capture restored (`2>&1`, asserted to land
--                       exactly once) -> it FAILS on the contaminant. Without
--                       this arm, 1 passes vacuously wherever nothing writes
--                       to stderr, which is every Linux host
--   3 STDOUT ONLY       the token ONLY on stderr -> FAILS (the read is not a
--                       search of both streams)
--   4 EXPLICIT MERGE    the same token, the step writing `2>&1` itself -> PASSES
--   5 NAMED ON FAILURE  a failing step's [FAIL] detail carries stderr=<path>,
--                       and that file holds what the step wrote to stderr
--   6 EXIT              (2309-fa7q) a step that prints its expected_behavior and
--                       exits 1 FAILS, and is told how to declare the exit
--   7 EXIT CONTROL      a text match that exits 0, and one that declares
--                       assert_exit 1, pass and are not in the census
--   8 EXIT (2706-9ahi) a success_pattern match that exits 1 FAILS naming
--                       assert_exit; at exit 0 it passes; a declared exit passes;
--                       and without the rule (mutant runner) it passes again
--   9 MUTATION          arm 6's step passes in a runner without the exit rule
--  10 LOOSE             "1" is not "10"; `test result: ok` with 0 tests FAILS; the
--                       right number and a run that passed a test PASS
--  11 MUTATION          arm 10's failing steps pass in a runner without the rules
--
-- Usage: tillandsias-plan script run scripts/lua/test-litmus-verdict-reads-stdout-only.lua

local function run(argv, opts)
    local spec = { argv = argv, timeout_ms = 300000 }
    for k, v in pairs(opts or {}) do spec[k] = v end
    return proc.run(spec)
end
local ROOT = text.trim(run({ "git", "rev-parse", "--show-toplevel" }).stdout or "")
if ROOT == "" then
    verdict.could_not_run("litmus-verdict-stdout-fixture", "not inside a git checkout")
end
local REL = "target/plan-scratch/fx87-" .. tostring(math.random(100000, 999999)) .. tostring(math.random(100000, 999999))
local W = ROOT .. "/" .. REL
fs.mkdir(REL .. "/lt")
fs.mkdir(REL .. "/rt")

-- The prefix is assembled, as test-litmus-structured-assert.sh does: a literal
-- `<prefix>:<name>` in scripts/ is a pin claim the pin checker resolves.
local LIT = "litmus"
local function write_case(name, command, extra)
    local y = "test: litmus-" .. name .. "\nsize: instant\nseverity: low\nphase: pre-build\n"
        .. "critical_path:\n"
        .. "  - step: \"the only step\"\n"
        .. "    command: \"" .. command .. "\"\n"
        .. "    timeout_ms: 20000\n"
        .. extra
    fs.write(REL .. "/lt/litmus-" .. name .. ".yaml", y)
end
write_case("fx87-contam", "printf 'ok: token\\\\n'; printf 'warning: unused variable\\\\n' >&2",
    "    success_pattern: \"^ok: token$\"\n    failure_pattern: \"^warning:\"\n")
write_case("fx87-stderr-only", "printf 'ok: from-stderr\\\\n' >&2",
    "    expected_behavior: \"ok: from-stderr\"\n")
write_case("fx87-explicit", "{ printf 'ok: from-stderr\\\\n' >&2; } 2>&1",
    "    expected_behavior: \"ok: from-stderr\"\n")
write_case("fx87-named", "printf 'not the token\\\\n'; printf 'the-reason-is-here\\\\n' >&2; exit 1",
    "    expected_behavior: \"ok: never-printed\"\n")

write_case("fa7q-nonzero", "printf 'ok: token\\\\n'; exit 1", "    expected_behavior: \"ok: token\"\n")
write_case("fa7q-pattern", "printf 'ok: token\\n'; exit 1", "    success_pattern: \"^ok: token$\"\n")
write_case("9ahi-pattern-ok", "printf 'ok: token\\n'", "    success_pattern: \"^ok: token$\"\n")
write_case("9ahi-declared", "printf 'ok: token\\n'; exit 1",
    "    assert_exit: 1\n    assert_output_matches: \"^ok: token$\"\n")
write_case("fa7q-declared", "printf 'ok: token\\\\n'; exit 1",
    "    assert_exit: 1\n    assert_output_contains: \"ok: token\"\n")

-- 2309-fa7q, the two expectations containment cannot judge.
local JUDGED = {
    { "fa7q-number-ten", "echo 10", "1", false },
    { "fa7q-number-one", "echo ' 1'", "1", true },
    { "fa7q-zero-tests", "echo 'test result: ok. 0 passed; 0 failed'", "test result: ok", false },
    { "fa7q-some-tests", "echo 'test result: ok. 0 passed'; echo 'test result: ok. 12 passed; 0 failed'", "test result: ok", true },
}
for _, j in ipairs(JUDGED) do write_case(j[1], j[2], "    expected_behavior: \"" .. j[3] .. "\"\n") end

-- The bindings are half of the seam (1252-znbn): `--test` runs a test through
-- the spec that binds it, so the throwaway corpus carries its own.
local bind = "version: '1.0'\ndescription: throwaway bindings for the 1268-fx87 fixture\nspecs:\n"
    .. "- spec_id: fx87-probe\n  status: active\n  litmus_tests:\n"
for _, nm in ipairs({ "fx87-contam", "fx87-stderr-only", "fx87-explicit", "fx87-named",
    "fa7q-nonzero", "fa7q-declared", "fa7q-pattern", "9ahi-pattern-ok", "9ahi-declared" }) do
    bind = bind .. "  - " .. LIT .. ":" .. nm .. "\n"
end
for _, j in ipairs(JUDGED) do bind = bind .. "  - " .. LIT .. ":" .. j[1] .. "\n" end
bind = bind .. "  coverage_ratio: 100\n"
fs.write(REL .. "/bindings.yaml", bind)

local SEAMS = {
    TILLANDSIAS_LITMUS_BINDINGS = W .. "/bindings.yaml",
    TILLANDSIAS_LITMUS_TESTS_DIR = W .. "/lt",
    TILLANDSIAS_LITMUS_RUNTIME_DIR = W .. "/rt",
}
local function litmus(runner, name) -- -> rc, combined output
    local r = run({ "bash", runner, "--test", LIT .. ":" .. name }, { cwd = ROOT, env = SEAMS })
    return (r.status == "exited" and r.code or -1), (r.stdout or "") .. (r.stderr or "")
end

local passed, failed = 0, 0
local function check(name, cond, why)
    if cond then passed = passed + 1; out.line("ok:   " .. name)
    else failed = failed + 1; out.line("FAIL: " .. name .. " — " .. why) end
end
local function short(s) return (s:gsub("%s+", " ")):sub(1, 300) end

local RUNNER = ROOT .. "/scripts/run-litmus-test.sh"

-- 1 NEGATIVE CONTROL
local rc, o = litmus(RUNNER, "fx87-contam")
check("1 a stderr contaminant does not decide a stdout verdict", rc == 0, "rc=" .. rc .. " " .. short(o))

-- 2 MUTATION: the merged capture restored, in a SCRATCH copy whose PROJECT_ROOT line is
-- pinned to the real root, so stdlib resolves the same way (2288-s2na: it sat in scripts/).
local src = fs.read("scripts/run-litmus-test.sh")
local NEEDLE = [[>"$step_capture" 2>"$step_errcap" || exit_code=$?]]
local n = 0
for _ in string.gmatch(src, (NEEDLE:gsub("[%^%$%(%)%%%.%[%]%*%+%-%?]", "%%%0"))) do n = n + 1 end
if n ~= 1 then
    check("2 the mutation lands exactly once", false, "the capture line occurs " .. n .. " times")
else
    local mutant_rel = REL .. "/fx87-mutant-runner.sh"
    local s, e = string.find(src, NEEDLE, 1, true)
    local body, pinned = (src:sub(1, s - 1) .. [[>"$step_capture" 2>&1 || exit_code=$?]] .. src:sub(e + 1))
        :gsub("\nreadonly PROJECT_ROOT=[^\n]*", function() return "\nreadonly PROJECT_ROOT=\"" .. ROOT .. "\"" end, 1)
    fs.write(mutant_rel, body)
    rc, o = litmus(ROOT .. "/" .. mutant_rel, "fx87-contam")
    check("2 with the merged capture restored, the contaminant IS the verdict (control is not vacuous)",
        pinned == 1 and rc == 1 and text.contains(o, "[FAIL]"), "pinned=" .. pinned .. " rc=" .. rc .. " " .. short(o))
end

-- 3 STDOUT ONLY
rc, o = litmus(RUNNER, "fx87-stderr-only")
check("3 a token only on stderr does not pass (the step ran and FAILED)",
    rc == 1 and text.contains(o, "[FAIL]"), "rc=" .. rc .. " " .. short(o))

-- 4 EXPLICIT MERGE
rc, o = litmus(RUNNER, "fx87-explicit")
check("4 a step that writes 2>&1 itself still grades stderr", rc == 0, "rc=" .. rc .. " " .. short(o))

-- 5 NAMED ON FAILURE
rc, o = litmus(RUNNER, "fx87-named")
local path
for _, l in ipairs(text.lines(o)) do
    local p = l:match("stderr=(%S+)")
    if p then path = p end
end
local held = false
if path then
    local r = run({ "cat", path })
    held = r.status == "exited" and r.code == 0 and text.contains(r.stdout or "", "the-reason-is-here")
end
check("5 a failing step names its stderr log, and the log holds the stderr",
    rc == 1 and path ~= nil and held, "rc=" .. rc .. " path=" .. tostring(path) .. " held=" .. tostring(held))

-- 6 EXIT, 7 its controls, 8 CENSUS, 9 MUTATION
local CENSUS = "census:nonzero-text-match "
rc, o = litmus(RUNNER, "fa7q-nonzero")
check("6 an expected text at a nonzero exit fails, and names assert_exit",
    rc == 1 and text.contains(o, "[FAIL]") and text.contains(o, "declare assert_exit: 1"), "rc=" .. rc .. " " .. short(o))
for _, name in ipairs({ "fx87-explicit", "fa7q-declared" }) do
    rc, o = litmus(RUNNER, name)
    check("7 " .. name .. " passes and is not in the census",
        rc == 0 and text.contains(o, "[OK]") and not text.contains(o, CENSUS), "rc=" .. rc .. " " .. short(o))
end

-- 8 (2706-9ahi, was CENSUS): a success_pattern match at a nonzero exit FAILS and
-- names assert_exit; the same match at exit 0 passes; a declared exit is honoured.
rc, o = litmus(RUNNER, "fa7q-pattern")
check("8 a success_pattern match at a nonzero exit fails, and names assert_exit",
    rc == 1 and text.contains(o, "[FAIL]") and text.contains(o, "declare assert_exit: 1 and assert_output_matches")
    and not text.contains(o, CENSUS), "rc=" .. rc .. " " .. short(o))
rc, o = litmus(RUNNER, "9ahi-pattern-ok")
check("8 the same success_pattern match at exit 0 passes", rc == 0 and text.contains(o, "[OK]"), "rc=" .. rc .. " " .. short(o))
rc, o = litmus(RUNNER, "9ahi-declared")
check("8 a declared assert_exit: 1 with assert_output_matches passes", rc == 0 and text.contains(o, "[OK]"), "rc=" .. rc .. " " .. short(o))
-- 8 MUTATION: without the 2706-9ahi exit rule, fa7q-pattern passes again
local RULE8 = '            if [[ "$exit_code" -ne 0 ]]; then\n                printf \' %b[FAIL]%b rc=%s\\n\' "${RED}" "${NC}" "$exit_code" >&2\n                printf \'%s\\n\' "         the success_pattern matched'
local r8s, r8e = src:find(RULE8, 1, true)
if r8s == nil then
    check("8 MUTATION the success_pattern exit rule is there", false, "rule block moved")
else
    local body8, pinned8 = (src:sub(1, r8s - 1) .. '            if false; then\n                printf \' %b[FAIL]%b rc=%s\\n\' "${RED}" "${NC}" "$exit_code" >&2\n                printf \'%s\\n\' "         the success_pattern matched' .. src:sub(r8e + 1))
        :gsub("\nreadonly PROJECT_ROOT=[^\n]*", function() return "\nreadonly PROJECT_ROOT=\"" .. ROOT .. "\"" end, 1)
    fs.write(REL .. "/9ahi-mutant-runner.sh", body8)
    rc, o = litmus(W .. "/9ahi-mutant-runner.sh", "fa7q-pattern")
    check("8 MUTATION without the exit rule a nonzero success_pattern match passes", pinned8 == 1 and rc == 0 and text.contains(o, "[OK]"),
        "pinned=" .. pinned8 .. " rc=" .. rc .. " " .. short(o))
end
local RULE = 'elif [[ -n "$step_expected" && "$exit_code" -ne 0 ]]; then'
local rs, re = src:find(RULE, 1, true)
if rs == nil or src:find(RULE, re + 1, true) then
    check("9 the exit rule is there exactly once", false, "rule line moved")
else
    local body, pinned = (src:sub(1, rs - 1) .. "elif false; then" .. src:sub(re + 1))
        :gsub("\nreadonly PROJECT_ROOT=[^\n]*", function() return "\nreadonly PROJECT_ROOT=\"" .. ROOT .. "\"" end, 1)
    fs.write(REL .. "/fa7q-mutant-runner.sh", body)
    rc, o = litmus(W .. "/fa7q-mutant-runner.sh", "fa7q-nonzero")
    check("9 without the exit rule the same step passes", pinned == 1 and rc == 0 and text.contains(o, "[OK]"),
        "pinned=" .. pinned .. " rc=" .. rc .. " " .. short(o))
end

-- 10 LOOSE: red on the mutant value, green on the right one; 11 MUTATION
for _, j in ipairs(JUDGED) do
    rc, o = litmus(RUNNER, j[1])
    check("10 " .. j[1] .. (j[4] and " passes" or " fails"),
        rc == (j[4] and 0 or 1) and text.contains(o, j[4] and "[OK]" or "[FAIL]"), "rc=" .. rc .. " " .. short(o))
end
local ls = src:find('case "$expected_lc" in', 1, true)
local le = ls and src:find('if grep -Fqi "$expected"', ls, true)
if le == nil then
    check("11 the two rules are there", false, "rule lines moved")
else
    local body, pinned = (src:sub(1, ls - 1) .. src:sub(le))
        :gsub("\nreadonly PROJECT_ROOT=[^\n]*", function() return "\nreadonly PROJECT_ROOT=\"" .. ROOT .. "\"" end, 1)
    fs.write(REL .. "/fa7q-loose-runner.sh", body)
    for _, j in ipairs(JUDGED) do
        if not j[4] then
            rc, o = litmus(W .. "/fa7q-loose-runner.sh", j[1])
            check("11 without the rules " .. j[1] .. " passes", pinned == 1 and rc == 0 and text.contains(o, "[OK]"),
                "pinned=" .. pinned .. " rc=" .. rc .. " " .. short(o))
        end
    end
end

run({ "rm", "-rf", W })
if failed > 0 then
    verdict.emit("refused:litmus-verdict-stdout-fixture:" .. failed .. "-of-" .. (passed + failed), 1)
end
verdict.emit("ok:litmus-verdict-stdout-fixture:" .. passed .. " arms", 0)
