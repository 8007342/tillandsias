#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME
-- @trace order:1137-dzzu, order:1087-h2z9, order:1570-k4fx
--
-- test-gate-step-skip-exit.lua — a gate step that COULD NOT RUN must not report what the check
-- would have FOUND. Ported from scripts/test-gate-step-skip-exit.sh; same arms, same lines, plus a
-- final verdict line.
--
-- Background (esmeraldinha, WSL2): rg was absent, the cheatsheet checker exited 2, and build.sh's
-- gate loop printed its single STEP_ERROR ("a cheatsheet reference does not resolve") and refused
-- the land, having examined zero references. STEP_SKIP_EXIT lets a step nominate one code meaning
-- could-not-run.
--
-- REGIME. Arms 1 and 2 EXECUTE a stub subject (1570-k4fx) against a reproduced condition and pin
-- the two exit codes the design rests on being distinct. Arm 3 pins the wiring that binds them.
-- Arm 4 is STRUCTURAL: the loop body is build.sh's _gs_one and cannot run without a gate.
--
-- The stub is a checker that needs a tool no host carries, kept in this fixture's own data, so the
-- next port of a real tool-dependent checker cannot strand this fixture again.
--
-- Usage: tillandsias-plan script run scripts/lua/test-gate-step-skip-exit.lua
-- Verdict: ok:gate-step-skip-exit:<n>/<n> | violation:gate-step-skip-exit:<f>-failed

local fixture = require "common.fixture"
local T = fixture.new("gate-step-skip-exit")
local ROOT = fixture.repo_root()
local SH = fixture.posix_shell()

local pass, fail = 0, 0
local function ok(s) out.line("ok   " .. s); pass = pass + 1 end
local function bad(s) out.line("FAIL " .. s); fail = fail + 1 end
local function has(s, needle) return (s or ""):find(needle, 1, true) ~= nil end

local W = T:scratch("work")
local TOOL = "tillandsias-skip-exit-probe-tool"   -- a name no real host carries
local CHECKER = W.abs .. "/stub-checker.sh"
fs.write(W.rel .. "/stub-checker.sh", [[
#!/bin/sh
# Stub subject: COULD NOT RUN (exit 2) without its tool; a content failure
# (exit 1) when the reference it is given does not resolve; ok (0) otherwise.
if ! command -v tillandsias-skip-exit-probe-tool >/dev/null 2>&1; then
    echo "error: tillandsias-skip-exit-probe-tool is available neither on this host nor in the toolbox" >&2
    exit 2
fi
[ -f "$1" ] || { echo "unresolved reference: $1" >&2; exit 1; }
exit 0
]])
local STEP_TEXT = [[
STEP_DESC="Stub: checking a reference resolves"
STEP_SCRIPT="stub-checker.sh"
STEP_ERROR="a reference does not resolve (stub)"
STEP_OK="Stub passed"
STEP_SKIP_EXIT=2
STEP_SKIP_DESC="the stub's tool is absent"
]]
fs.write(W.rel .. "/999-stub.step", STEP_TEXT)
fs.mkdir(W.rel .. "/bin")
fs.write(W.rel .. "/bin/" .. TOOL, "#!/bin/sh\nexit 0\n")
T:must{ "chmod", "+x", W.abs .. "/bin/" .. TOOL }
fs.write(W.rel .. "/present-ref", "")

local function stub(path, ref)
    local r = T:run{ SH, CHECKER, ref, cwd = ROOT, env = { PATH = path } }
    return r.code, r.stderr or ""
end

-- ARM 1 — THE TOOLING GAP: genuine ABSENCE gives the could-not-run code, and says so on stderr.
local rc, err = stub("/usr/bin:/bin", W.abs .. "/present-ref")
if rc == 2 then
    ok("tool absent -> the subject exits 2 (could-not-run)")
else
    bad("tool absent -> the subject exits " .. tostring(rc) .. ", expected 2 — STEP_SKIP_EXIT=2 would then nominate the wrong code")
end
if has(err, "available neither on this host nor in the") then
    ok("the exit-2 path names the TOOLING gap on stderr, not a content verdict")
else
    bad("the exit-2 path did not explain itself: " .. (err:match("^[^\n]*") or ""))
end

-- ARM 2 — THE NEGATIVE CONTROL: with the tool present, an unresolvable reference exits 1, and a
-- resolvable one exits 0.
local TOOLPATH = W.abs .. "/bin:/usr/bin:/bin"
rc = stub(TOOLPATH, W.abs .. "/no-such-ref")
if rc == 1 then
    ok("a genuinely unresolvable reference -> exit 1, distinct from the could-not-run 2")
else
    bad("an unresolvable reference -> exit " .. tostring(rc) .. ", expected 1 — a content failure sharing the skip code would be silently downgraded")
end
rc = stub(TOOLPATH, W.abs .. "/present-ref")
if rc == 0 then ok("POSITIVE CONTROL: tool present and reference resolves -> exit 0")
else bad("tool present and reference resolves -> exit " .. tostring(rc) .. ", expected 0") end

-- ARM 3 — THE WIRING. The step nominates the code arm 1 observed, never the one arm 2 observed.
local skip_exit = ""
for _, l in ipairs(text.lines(STEP_TEXT)) do
    local v = l:match('^STEP_SKIP_EXIT="?([^"]*)"?$')
    if v then skip_exit = v end
end
if skip_exit == "2" then
    ok("the step nominates exit 2 as could-not-run, matching what the subject actually returns")
else
    bad("the step nominates STEP_SKIP_EXIT='" .. skip_exit .. "'; the subject's could-not-run code is 2")
end
if skip_exit == "1" or skip_exit == "0" then
    bad("the step nominates " .. skip_exit .. ", which is success or the content-failure code — every real refusal in this step would read as a skip")
else
    ok("the nominated code is neither 0 nor 1, so success and content failure keep their meanings")
end
local has_error = false
for _, l in ipairs(text.lines(STEP_TEXT)) do
    if l:match('^STEP_ERROR=".+"$') then has_error = true end
end
if has_error then ok("the step still carries STEP_ERROR — the exit-1 refusal keeps its sentence")
else bad("the step lost STEP_ERROR; a genuine unresolved reference would refuse with no explanation") end
-- Step 165's subject has no could-not-run condition, so it must nominate NOTHING (1570-k4fx).
local s165 = fs.read("scripts/gate-steps.d/165-1087-h2z9.step")
if ("\n" .. s165):find("\nSTEP_SKIP_EXIT=") then
    bad("step 165 still nominates a skip code, though check-cheatsheet-refs.lua needs no tool — a broken checkout would read as a skip")
else
    ok("step 165 nominates no skip: its tool-free subject has no could-not-run condition")
end

-- ARM 4 — THE RUNNER'S DECISION (structural). The loop body is _gs_one (2155-gpar).
local loop, inside = {}, false
for _, l in ipairs(text.lines(fs.read("build.sh"))) do
    if not inside and l == "_gs_one() {" then inside = true end
    if inside then
        loop[#loop + 1] = l
        if l == "}" then break end
    end
end
loop = table.concat(loop, "\n")
if loop == "" then
    bad("could not locate the gate-step loop in build.sh — this fixture has drifted from the code it pins")
else
    if has(loop, '[ "$_step_rc" -eq "$STEP_SKIP_EXIT" ]') then
        ok("the skip branch tests an EXACT equality against the nominated code")
    else
        bad("the skip branch does not test exact equality against STEP_SKIP_EXIT")
    end
    if has(loop, '[ -n "$STEP_SKIP_EXIT" ]') then
        ok("the skip branch requires a non-empty nomination, so an unset field cannot open it")
    else
        bad("the skip branch does not require STEP_SKIP_EXIT to be non-empty — an unset field could open it")
    end
    if has(loop, 'STEP_SKIP_EXIT=""; STEP_SKIP_DESC=""') then
        ok("both skip fields are reset per step, so one step's nomination cannot leak into the next")
    else
        bad("STEP_SKIP_EXIT is not reset between steps — a nomination would leak to every later step")
    end
    if has(loop, "STEP_ERROR:-$_step_path failed") then
        ok("the refusal branch survives and still prints STEP_ERROR for every non-nominated non-zero exit")
    else
        bad("the refusal branch is gone or no longer prints STEP_ERROR")
    end
end

out.line("gate-step-skip-exit: " .. pass .. " passed, " .. fail .. " failed")
T:cleanup()
if fail == 0 then verdict.emit("ok:gate-step-skip-exit:" .. pass .. "/" .. pass, 0) end
verdict.emit("violation:gate-step-skip-exit:" .. fail .. "-failed", 1)
