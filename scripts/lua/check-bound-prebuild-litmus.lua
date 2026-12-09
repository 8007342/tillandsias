-- @trace order:2723-zfsa, order:748-tkjx, spec:ci-release
--
-- check-bound-prebuild-litmus.lua — run the pre-build litmus tests bound to the
-- files a candidate changes, and refuse on a red.
--
-- WHY: ./build.sh --check runs no litmus (748-tkjx), so a change that broke a
-- pre-build litmus landed green and the red surfaced only at the release cut.
-- The v56.12.9.1 cut found 16 at once (2026-12-09); one was #2161 removing the
-- plan-lane path-set fallback while litmus:plan-only-push-lane-shape's scaffold
-- copied the hook without the file. scripts/litmus-covering-specs.sh (748-tkjx's
-- reverse map) names that test for #2161's paths; only the running was missing.
--
-- Selection: every test litmus-covering-specs.sh maps a changed path to, at
-- either match tier, whose binding is `bound` and whose `phase:` is pre-build.
-- Each runs alone: run-litmus-test.sh <spec> --test <test> --phase pre-build.
--
-- Usage: tillandsias-plan script run scripts/lua/check-bound-prebuild-litmus.lua -- <base> [<head>]
--   <head> defaults to HEAD. The changed set is `git diff --name-only <base> <head>`.
--   TILLANDSIAS_BOUND_LITMUS_LIST=1 lists the selection and runs nothing.
-- Verdicts (stdout, last line):
--   ok:bound-prebuild-litmus:<n> ran           (0 when nothing changed is covered)
--   violation:bound-prebuild-litmus:<n>-red:<test>[,<test>...]
--   could-not-run:bound-prebuild-litmus:litmus-budget:<n>-unrun-after-<s>s   (the budget ran out)
--   could-not-run:bound-prebuild-litmus:<why>
-- A RED is a real [FAIL] that is NOT red at <base> too. Before the verdict:
--   skip:bound-prebuild-litmus:could-not-run:<tests>  (needs a tool this host lacks)
--   skip:bound-prebuild-litmus:trunk-red:<tests>      (red at <base> as well)
--   bound-litmus: selected=<n> ran=<n> red=<n> trunk-red=<n> could-not-run=<n> unrun=<n> <s>s
-- TILLANDSIAS_BOUND_LITMUS_BUDGET_S caps the run (default 600).
-- TILLANDSIAS_BOUND_LITMUS_RUNNER replaces scripts/run-litmus-test.sh (fixtures; an absolute path).
-- @env TILLANDSIAS_BOUND_LITMUS_LIST TILLANDSIAS_BOUND_LITMUS_BUDGET_S TILLANDSIAS_BOUND_LITMUS_RUNNER

local base, head = (arg or {})[1], (arg or {})[2] or "HEAD"
if not base or base == "" then
    verdict.could_not_run("bound-prebuild-litmus", "no base ref given")
end

local d = proc.run({ argv = { "git", "diff", "--name-only", base, head }, timeout_ms = 60000 })
if not d.ok then
    verdict.could_not_run("bound-prebuild-litmus", "git diff " .. base .. " " .. head .. " failed: " .. text.trim(d.stderr or ""))
end
local files = {}
for _, f in ipairs(text.lines(d.stdout or "")) do
    if f ~= "" and fs.exists(f) then files[#files + 1] = f end
end
if #files == 0 then verdict.ok("bound-prebuild-litmus", "0 ran") end

-- native-argv: the land queue runs this on its Linux host only (2723-zfsa)
local cargv = { "bash", "scripts/litmus-covering-specs.sh" }
for _, f in ipairs(files) do cargv[#cargv + 1] = f end
local c = proc.run({ argv = cargv, timeout_ms = 120000 })
local cov = c.stdout or ""
if not cov:find("ok:litmus%-coverage:") and not cov:find("\tspec:") then
    verdict.could_not_run("bound-prebuild-litmus", "litmus-covering-specs.sh gave no coverage verdict: " .. text.trim(c.stderr or ""))
end

local function phase_of(test)
    local p = "openspec/litmus-tests/litmus-" .. test:gsub("^litmus:", "") .. ".yaml"
    if not fs.exists(p) then return nil end
    return fs.read(p):match("\nphase:%s*([%w%-]+)") or fs.read(p):match("^phase:%s*([%w%-]+)")
end

local picked, seen = {}, {}
for _, l in ipairs(text.lines(cov)) do
    local spec, test, bind = l:match("^[^\t]*\tspec:([^\t]+)\ttest:([^\t]+)\t[^\t]*\tbinding:(%S+)")
    if spec and bind == "bound" and not seen[test] and phase_of(test) == "pre-build" then
        seen[test] = true
        picked[#picked + 1] = { spec = spec, test = test }
    end
end
table.sort(picked, function(a, b) return a.test < b.test end)

if env.get("TILLANDSIAS_BOUND_LITMUS_LIST") == "1" then
    for _, p in ipairs(picked) do out.line(p.spec .. "\t" .. p.test) end
    verdict.ok("bound-prebuild-litmus", #picked .. " selected (list only)")
end

-- One run of one test, classified. RED only on a real [FAIL] (failed>=1 and no
-- [ENV-FAIL]); a test that could not run here (needs node, a toolbox, podman)
-- is could-not-run and never evicts.
-- native-argv: the land queue runs this on its Linux host only (2723-zfsa)
local RUNNER = env.get("TILLANDSIAS_BOUND_LITMUS_RUNNER") or "scripts/run-litmus-test.sh"
local function run_one(p, cwd, timeout_ms)
    -- native-argv: the land queue runs this on its Linux host only (2723-zfsa)
    local r = proc.run({ argv = { "bash", RUNNER, p.spec, "--test", p.test, "--phase", "pre-build", "--compact" },
        cwd = cwd, timeout_ms = timeout_ms })
    -- the runner prints its Test Verdicts tally on STDERR
    local o = ((r.stdout or "") .. "\n" .. (r.stderr or "")):gsub("\27%[[%d;]*m", "")
    local failed = tonumber(o:match("Test Verdicts: passed=%d+ advisory=%d+ skipped=%d+ not%-run=%d+ failed=(%d+)") or "")
    if r.ok and failed == 0 then return "ok", o end
    if failed and failed > 0 and not o:find("[ENV-FAIL]", 1, true) then return "red", o end
    return "could-not-run", o
end

local function base_worktree()
    local top = text.trim(proc.run({ argv = { "git", "rev-parse", "--show-toplevel" }, timeout_ms = 30000 }).stdout or "")
    if top == "" then return nil end
    local dir = top .. "/target/plan-scratch/bound-litmus-base-" .. tostring(time.now_ms())
    local w = proc.run({ argv = { "git", "worktree", "add", "-q", "--detach", dir, base }, timeout_ms = 120000 })
    if not w.ok then return nil end
    return dir
end

local BUDGET_MS = (tonumber(env.get("TILLANDSIAS_BOUND_LITMUS_BUDGET_S") or "") or 600) * 1000
local t0 = time.now_ms()
local red, cnr, trunk_red, unrun = {}, {}, {}, {}
for i, p in ipairs(picked) do
    local left = BUDGET_MS - (time.now_ms() - t0)
    if left < 15000 then
        for j = i, #picked do unrun[#unrun + 1] = picked[j].test end
        break
    end
    local k, o = run_one(p, nil, left)
    if k == "ok" then
        out.line("ok:   " .. p.test)
    elseif k == "could-not-run" then
        out.line("SKIP: " .. p.test .. " could-not-run on this host (not a verdict on the change)")
        cnr[#cnr + 1] = p.test
    else
        out.line("RED:  " .. p.test .. " (spec " .. p.spec .. ")")
        for _, ln in ipairs(text.lines(o)) do
            if ln:find("FAIL", 1, true) or ln:find("expected=", 1, true) or ln:find("output=", 1, true) then out.line("      " .. ln) end
        end
        red[#red + 1] = p
    end
end

-- A test red at the BASE too is trunk-red: the candidate did not break it.
local new_red = {}
if #red > 0 then
    local wt = base_worktree()
    -- pcall: an error here must not leak the base worktree
    local okp, err = pcall(function()
    for _, p in ipairs(red) do
        local k = wt and run_one(p, wt, 300000) or "unknown"
        if k == "red" then
            trunk_red[#trunk_red + 1] = p.test
            out.line("TRUNK-RED: " .. p.test .. " is red at base " .. base:sub(1, 9) .. " too")
        else
            new_red[#new_red + 1] = p.test
        end
    end
    end)
    if wt then proc.run({ argv = { "git", "worktree", "remove", "--force", wt }, timeout_ms = 120000 }) end
    if not okp then error(err) end
end

local secs = math.floor((time.now_ms() - t0) / 1000)
out.line(string.format("bound-litmus: selected=%d ran=%d red=%d trunk-red=%d could-not-run=%d unrun=%d %ds",
    #picked, #picked - #unrun, #new_red, #trunk_red, #cnr, #unrun, secs))
if #cnr > 0 then out.line("skip:bound-prebuild-litmus:could-not-run:" .. table.concat(cnr, ",")) end
if #trunk_red > 0 then out.line("skip:bound-prebuild-litmus:trunk-red:" .. table.concat(trunk_red, ",")) end
if #new_red > 0 then
    verdict.emit("violation:bound-prebuild-litmus:" .. #new_red .. "-red:" .. table.concat(new_red, ","), 1)
end
if #unrun > 0 then
    verdict.emit("could-not-run:bound-prebuild-litmus:litmus-budget:" .. #unrun .. "-unrun-after-" .. secs .. "s", 3)
end
verdict.ok("bound-prebuild-litmus", (#picked - #cnr - #trunk_red) .. " ran")
