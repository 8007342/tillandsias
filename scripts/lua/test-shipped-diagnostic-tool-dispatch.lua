#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME TILLANDSIAS_PLAN_BIN TILLANDSIAS_SCRIPT_RUNNER_BIN
-- @trace spec:ci-release, order:799-tb7q, order:956-llei, order:1384-ddua
--
-- test-shipped-diagnostic-tool-dispatch.lua — SHIPPED diagnostics degrade, they
-- do not refuse. Lua port of the .sh fixture.
--
-- A diagnostic must always produce its DATA; only the PRESENTATION may degrade,
-- and a missing parser is never reported as a fault of the thing diagnosed. Both
-- shipped diagnostics used to `exit 1` with "brew install jq", the same code as
-- "could not invoke tillandsias-tray", so a healthy tray and an absent parser
-- read alike. The degrade path prints the RAW tray output: no second parser.
--
-- The no-parser PATH is a CURATED bin dir of symlinks. `PATH=<empty dir>` alone
-- keeps /usr/bin's jq in some shells, and the first draft of the .sh silently
-- tested the WITH-parser case that way; so the absence of jq and toolbox is
-- asserted, not assumed.
--   0 PRECONDITION the curated PATH lacks jq and toolbox
--   1 DATA         no parser: the tray's raw answer still reaches stdout
--   2 NOT-1        exit is not 1 (not a broken tray)
--   3 EXIT-3       exit is the documented parser-absent 3
--   4 BLAME        stderr says this is NOT a tray fault
--   5 NO-BREW      no "brew install jq" to an end user
--   6 CONTROL      with a host jq nothing degrades (skipped without one)
--   7 NO-BARE-JQ   neither diagnostic calls jq bare on an executable line
--   8 DISPATCH     both take the documented toolbox fallback
--   9 BASH-3.2     check-bash-dialect.lua (the one definition) passes the tree
--
-- Usage: tillandsias-plan script run scripts/lua/test-shipped-diagnostic-tool-dispatch.lua
-- Verdict: ok:shipped-diagnostic-tool-dispatch:all | violation:shipped-diagnostic-tool-dispatch:<arms>

local NAME = "shipped-diagnostic-tool-dispatch"
local fixture = require("common.fixture")
local top = proc.run({ argv = { "git", "rev-parse", "--show-toplevel" }, timeout_ms = 30000 })
local ROOT = text.trim(top.stdout or "")
if top.code ~= 0 or ROOT == "" then verdict.could_not_run(NAME, "git rev-parse --show-toplevel did not answer") end
-- diagnose-macos-provision.sh was retired (2758-8dkc: unshipped, caller-less).
-- tray-diagnose.sh is the one shipped diagnostic left that parses JSON, so the
-- dispatch arms 7-8 pin it alone; the self-containment and no-brew properties
-- moved onto the shipped installers in test-tool-dispatch-lib and
-- test-no-end-user-brew-instruction.
local DIAGS = { "scripts/tray-diagnose.sh" }
local BODY = {}
for _, f in ipairs(DIAGS) do
    local ok, b = pcall(fs.read, f)
    if not ok or not b then verdict.could_not_run(NAME, "cannot read " .. f) end
    BODY[f] = b
end

local passed, failed = 0, {}
local function arm(name, cond, got)
    if cond then passed = passed + 1; out.line("ok:   " .. name)
    else out.line("FAIL: " .. name .. (got and (" — got: " .. tostring(got)) or "")); failed[#failed + 1] = name end
end

local REL = "target/plan-scratch/shipped-diag-" .. tostring(time.now_ms())
local W = ROOT .. "/" .. REL
fs.mkdir(REL .. "/emptybin")
local SH = fixture.posix_shell()
local HOSTPATH = env.get("PATH") or ""

-- The curated bin dir: everything the diagnostic needs, nothing it must not find.
local function which(t)
    for d in HOSTPATH:gmatch("[^:]+") do
        local p = d .. "/" .. t
        local r = proc.run({ argv = { "test", "-x", p }, timeout_ms = 5000 })
        if r.code == 0 then return p end
    end
end
-- native-argv: tool NAMES symlinked into the curated dir, not an argv
for _, t in ipairs({ "bash", "sh", "env", "printf", "echo", "grep", "sed", "awk", "cat", "cut", "tr", "head",
    "tail", "sort", "uniq", "dirname", "basename", "mktemp", "rm", "mkdir", "test", "true", "false", "uname",
    "date", "wc" }) do
    local p = fixture.which(t)
    if p then
        fs.write(REL .. "/emptybin/" .. t, '#!/bin/sh\nexec "' .. p .. '" "$@"\n')
        proc.run({ argv = { "chmod", "+x", W .. "/emptybin/" .. t }, timeout_ms = 5000 })
    end
end
local function reachable(tool)
    fs.write(REL .. "/probe.sh", "command -v " .. tool .. "\n")
    local r = proc.run({ argv = { "env", "-i", "PATH=" .. W .. "/emptybin", W .. "/emptybin/sh", W .. "/probe.sh" },
        timeout_ms = 5000 })
    return r.code == 0
end
local jq_hidden, tb_hidden = not reachable("jq"), not reachable("toolbox")
arm("0 the curated PATH genuinely lacks jq and toolbox", jq_hidden and tb_hidden,
    "jq_hidden=" .. tostring(jq_hidden) .. " toolbox_hidden=" .. tostring(tb_hidden))

-- A fake tray that ANSWERS: the subject is healthy while the parser is absent.
fs.write(REL .. "/tray", table.concat({
    "#!/usr/bin/env bash",
    'case " $* " in',
    '  *" --diagnose "*|*" --diagnose"*)',
    [[    printf '%s\n' '{"version":"9.9.9","in_app":true,"image_root":"/tmp/x","checks":[]}']],
    "    exit 0 ;;",
    "esac",
    "exit 0",
}, "\n") .. "\n")
proc.run({ argv = { "chmod", "+x", W .. "/tray" } })

local function diagnose(extra_env)
    local e = { HOME = W, TILLANDSIAS_TRAY_EXE = W .. "/tray" }
    for k, v in pairs(extra_env) do e[k] = v end
    local argv = { "env", "-i" }
    for k, v in pairs(e) do argv[#argv + 1] = k .. "=" .. v end
    argv[#argv + 1] = W .. "/emptybin/bash"
    argv[#argv + 1] = ROOT .. "/scripts/tray-diagnose.sh"
    local r = proc.run({ argv = argv, cwd = W, timeout_ms = 60000 })
    return r.stdout or "", r.code, r.stderr or ""
end

local o1, c1, e1 = diagnose({ PATH = W .. "/emptybin" })
arm("1 no parser: the tray's RAW answer still reaches stdout", o1:find('"version":"9.9.9"', 1, true) ~= nil, o1:sub(1, 120))
arm("2 exit is not 1: a missing parser is not a broken tray", c1 ~= 1, "rc=" .. tostring(c1))
arm("3 exit 3 is the documented parser-absent code", c1 == 3, "rc=" .. tostring(c1))
arm("4 stderr states outright that this is NOT a tray fault", e1:find("NOT a tray", 1, true) ~= nil, e1:sub(1, 200))
arm("5 does not tell an end user to install a developer tool", not e1:lower():find("brew install jq", 1, true), e1:sub(1, 200))

-- 6: negative control. A degrade path that fires when it should not trains readers to ignore it.
if which("jq") then
    local _, c2, e2 = diagnose({ PATH = HOSTPATH })
    arm("6 with jq present the parser-absent path does not fire", c2 ~= 3 and not e2:find("no JSON processor available", 1, true),
        "rc=" .. tostring(c2) .. " " .. e2:sub(1, 200))
else
    out.line("skip: 6 no host jq, the with-parser control cannot run here")
end

-- 7: no bare jq on an executable line (comment lines are prose).
local bare = {}
for _, f in ipairs(DIAGS) do
    for i, l in ipairs(text.lines(BODY[f])) do
        if not l:match("^%s*#") and (l:find("|%s*jq ") or l:match("^%s*jq ")) then bare[#bare + 1] = f .. ":" .. i end
    end
end
arm("7 the shipped diagnostic calls no jq bare", #bare == 0, table.concat(bare, " "))

local nodisp = {}
for _, f in ipairs(DIAGS) do
    if not BODY[f]:find("toolbox run --container tillandsias-builder jq", 1, true) then nodisp[#nodisp + 1] = f end
end
arm("8 it takes the documented host-preferred / toolbox-fallback dispatch", #nodisp == 0, table.concat(nodisp, " "))

-- 9: delegated to the one checker, never a second copy of the rule.
local PLAN = fixture.named_plan_binary()
if not PLAN or PLAN == "" then PLAN = env.get("TILLANDSIAS_SCRIPT_RUNNER_BIN") end
if not PLAN or PLAN == "" then PLAN = fixture.plan_binary() end
if PLAN and PLAN:sub(1, 2) == "./" then PLAN = ROOT .. "/" .. PLAN:sub(3) end
if not PLAN or PLAN == "" then
    arm("9 bash-3.2 clean per check-bash-dialect.lua", false, "no plan binary to run the checker")
else
    local r = proc.run({ argv = { PLAN, "script", "run", "scripts/lua/check-bash-dialect.lua" }, cwd = ROOT,
        timeout_ms = 120000, env = { PATH = HOSTPATH, HOME = env.get("HOME") } })
    arm("9 both remain bash 3.2 clean (check-bash-dialect.lua)", r.code == 0, text.trim(r.stdout or ""):sub(1, 200))
end

proc.run({ argv = { "rm", "-rf", W } })
if #failed > 0 then verdict.emit("violation:" .. NAME .. ":" .. table.concat(failed, " | "), 1) end
verdict.emit("ok:" .. NAME .. ":all", 0)
