#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH
-- @trace order:1247-amcu, order:1162-qbrx, spec:methodology-accountability
--
-- test-gate-step-prefix-affordances.lua — every refusal of
-- scripts/lua/allocate-gate-step-prefix.lua says WHY it refused and WHAT would make
-- it not a refusal (1247-amcu): labelled "  why:" / "  remedy:" lines on stderr
-- beside its stdout verdict.
--
-- The four usage refusals are reached before the script reads or moves a step,
-- so they are RUN here; test-gate-step-prefix-allocation.lua runs no-gap,
-- overflow and commit-failed.
--
--   1 an unknown flag refuses usage with why and remedy;
--   2 a missing --base refuses usage with why and remedy;
--   3 outside a git checkout refuses with why and remedy;
--   4 a --base that resolves to no commit refuses usage with why and remedy;
--   5 STATIC: the script emits a verdict other than ok: in one place only, the
--     function that prints why and remedy first.
--
-- Usage: tillandsias-plan script run scripts/lua/test-gate-step-prefix-affordances.lua
-- Verdict: ok:gate-step-prefix-affordances:<n> arms | violation:gate-step-prefix-affordances:<arm>

local SUBJECT = "scripts/lua/allocate-gate-step-prefix.lua"
local fixture = require "common.fixture"
local ROOT, PLAN = fixture.repo_root(), fixture.plan_binary()
if not PLAN then verdict.emit("could-not-run:gate-step-prefix-affordances:no-plan-binary", 3) end
local arms, failed = 0, {}

local function arm(name, cond, detail)
    if cond then
        arms = arms + 1
        out.line("ok:   " .. name)
    else
        failed[#failed + 1] = name
        out.line("FAIL: " .. name .. " — " .. tostring(detail))
    end
end

local function afforded(err)
    return err:find("  why: %S") ~= nil and err:find("  remedy: %S") ~= nil
end

local function refuses(name, args, want, dir)
    dir = dir or ROOT
    local argv = { PLAN, "script", "run", ROOT .. "/" .. SUBJECT, "--" }
    for _, a in ipairs(args) do argv[#argv + 1] = a end
    local r = proc.run{ argv = argv, cwd = dir, timeout_ms = 30000, env = { PWD = dir } }
    local so, se = text.trim(r.stdout or ""), r.stderr or ""
    arm(name, r.code == 2 and so:find(want, 1, true) ~= nil and afforded(se),
        "rc=" .. tostring(r.code) .. " stdout=" .. so .. " stderr=" .. se)
end

refuses("1 an unknown flag refuses usage with why and remedy",
    { "--frobnicate" }, "refused:gate-step-prefix:usage:--frobnicate")
refuses("2 a missing --base refuses usage with why and remedy",
    {}, "refused:gate-step-prefix:usage:--base <ref> is required")
refuses("3 outside a git checkout refuses with why and remedy",
    { "--base", "HEAD" }, "refused:gate-step-prefix:not-a-git-checkout", ROOT:match("^%a:") and ROOT:sub(1, 3) or "/")
refuses("4 an unresolvable --base refuses usage with why and remedy",
    { "--base", "refs/heads/no-such-ref-gate-step-prefix-fixture", "--dry-run" },
    "refused:gate-step-prefix:usage:refs/heads/no-such-ref-gate-step-prefix-fixture does not resolve")

-- 5 static: one place emits anything but ok:, after it has printed the affordance.
local src = fs.read(SUBJECT) or ""
local stray = {}
for _, l in ipairs(text.lines(src)) do
    local w = l:match("^[^-].-verdict%.[%w_]+(%b())")
    if w and not w:find('^%("ok:') then stray[#stray + 1] = text.trim(l) end
end
arm("5 only the function that prints why and remedy emits a refusal",
    #stray == 1 and stray[1] == "verdict.emit(word, code)" and src:find('log%.raw%("  why: "[^\n]+remedy: [^\n]+\n    verdict%.emit%(word, code%)') ~= nil,
    table.concat(stray, " | "))

if #failed > 0 then
    verdict.emit("violation:gate-step-prefix-affordances:" .. failed[1]:gsub("%s+", "-"), 1)
end
verdict.emit("ok:gate-step-prefix-affordances:" .. arms .. " arms", 0)
