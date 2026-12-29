#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2725-mghs, order:2868-26c2, order:2723-zfsa, order:748-tkjx, spec:ci-release
--
-- check-bound-prebuild-litmus.lua — run the pre-build litmus tests bound to the
-- files a candidate changes, and refuse on a red.
--
-- WHY: ./build.sh --check runs no litmus (748-tkjx), so a change that broke a
-- pre-build litmus landed green and the red surfaced only at the release cut.
-- The v56.12.9.1 cut found 16 at once (2026-12-09); one was #2161 removing the
-- plan-lane path-set fallback while litmus:plan-only-push-lane-shape's scaffold
-- copied the hook without the file. scripts/lua/litmus-covering-specs.lua (748-tkjx's
-- reverse map) names that test for #2161's paths; only the running was missing.
--
-- Selection: every test litmus-covering-specs.lua maps a changed path to, at
-- either match tier, whose binding is `bound` and whose `phase:` is pre-build.
-- Each runs alone: run-litmus-test.sh <spec> --test <test> --phase pre-build.
--
-- Usage: tillandsias-plan script run scripts/lua/check-bound-prebuild-litmus.lua -- [--plan-bin <path>] <base> [<head>]
--   --plan-bin is passed to every run-litmus-test.sh run (2868-26c2).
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
--   skip:bound-prebuild-litmus:cached:<tests>         (inputs unchanged since a green run, 2725-mghs)
--   bound-litmus: selected=<n> ran=<n> cached=<n> red=<n> trunk-red=<n> could-not-run=<n> unrun=<n> <s>s
-- TILLANDSIAS_BOUND_LITMUS_BUDGET_S caps the run (default 600).
-- TILLANDSIAS_BOUND_LITMUS_RUNNER replaces scripts/run-litmus-test.sh (fixtures; an absolute path).
-- TILLANDSIAS_BOUND_LITMUS_COVERING replaces scripts/lua/litmus-covering-specs.lua (fixtures; a Lua script's absolute path).
-- @env PATH TILLANDSIAS_BOUND_LITMUS_LIST TILLANDSIAS_BOUND_LITMUS_BUDGET_S TILLANDSIAS_BOUND_LITMUS_RUNNER TILLANDSIAS_BOUND_LITMUS_NO_CACHE TILLANDSIAS_BOUND_LITMUS_CACHE_TTL_S TILLANDSIAS_BOUND_LITMUS_CACHE_DIR TILLANDSIAS_BOUND_LITMUS_COVERING

-- ORDER 2868-26c2: `--plan-bin <path>` first names the plan binary the caller
-- refreshed and label-checked (the land queue's $PLAN); it reaches each
-- run-litmus-test.sh run as the same flag, never through this process's env.
local argv0 = arg or {}
local PLAN_BIN, ai = nil, 1
if argv0[1] == "--plan-bin" then
    PLAN_BIN, ai = argv0[2], 3
    if not PLAN_BIN or PLAN_BIN == "" or not fs.exists(PLAN_BIN) then
        verdict.could_not_run("bound-prebuild-litmus", "--plan-bin names no file: " .. tostring(PLAN_BIN))
    end
end
local base, head = argv0[ai], argv0[ai + 1] or "HEAD"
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

local cplan = PLAN_BIN or require("common.fixture").shim_plan_binary()
if not cplan then verdict.could_not_run("bound-prebuild-litmus", "no tillandsias-plan binary to ask which litmus covers the change") end
local cargv = { cplan, "script", "run", env.get("TILLANDSIAS_BOUND_LITMUS_COVERING") or "scripts/lua/litmus-covering-specs.lua", "--" }
for _, f in ipairs(files) do cargv[#cargv + 1] = f end
local c = proc.run({ argv = cargv, timeout_ms = 120000 })
local cov = c.stdout or ""
if not ("\n" .. cov):find("\nok:litmus%-coverage:") then
    verdict.could_not_run("bound-prebuild-litmus", "litmus-covering-specs.lua gave no coverage verdict: " .. text.trim(c.stderr or ""))
end

local function phase_of(test)
    local p = "openspec/litmus-tests/litmus-" .. test:gsub("^litmus:", "") .. ".yaml"
    if not fs.exists(p) then return nil end
    return fs.read(p):match("\nphase:%s*([%w%-]+)") or fs.read(p):match("^phase:%s*([%w%-]+)")
end

-- by_test: each test's SELECTING paths, every changed path that mapped to it.
-- They join the cache key (2725-mghs), so a change to a file that binds a test
-- without its yaml naming it still changes the key and re-runs the test.
--
-- LAUNCHERS (2786-xc26). A launcher is a file nearly every test's command names
-- only to start the plan binary: `"$(. scripts/plan-binary-probe.sh &&
-- resolve_plan_binary)" script run ...`. litmus-covering-specs.lua maps it by
-- match:command to every such test: on #2286 (17 files) it selected 414 of 404
-- picked, and the run ended could-not-run with 335 unrun after 590 s. A
-- launcher-only command match stops selecting a test ONLY when the launcher is
-- proven behaviour-equivalent: its <base> and <head> copies, each sourced in a
-- clean shell, resolve the same plan binary in three regimes (plain
-- ./target, CARGO_TARGET_DIR, TILLANDSIAS_PLAN_BIN) against a planted stub.
-- Then the launcher's own declared tests still run, and any
-- test another changed path selects still runs. When
-- the proof fails or cannot be made, every command match selects, as before.
local LAUNCHERS = { ["scripts/plan-binary-probe.sh"] = "resolve_plan_binary" }
local launcher_equiv = {}
local function launcher_equivalent(path)
    if launcher_equiv[path] ~= nil then return launcher_equiv[path] end
    local fn = LAUNCHERS[path]
    local eq = false
    local b = proc.run({ argv = { "git", "show", base .. ":" .. path }, timeout_ms = 30000 })
    local h = proc.run({ argv = { "git", "show", head .. ":" .. path }, timeout_ms = 30000 })
    if fn and b.ok and h.ok then
        local dir = "target/plan-scratch/bound-litmus-launcher-" .. tostring(time.now_ms())
        pcall(fs.mkdir, dir)
        local bf, hf = dir .. "/base.sh", dir .. "/head.sh"
        fs.write(bf, b.stdout or ""); fs.write(hf, h.stdout or "")
        -- Hermetic: a stub plan binary planted where each regime looks, so the
        -- proof does not depend on what this host has built. Every regime
        -- must resolve, and resolve identically, under both copies.
        local abs = text.trim(proc.run({ argv = { "pwd" }, timeout_ms = 10000 }).stdout or "") .. "/" .. dir
        local stub = "#!/bin/sh\necho stub-plan\nexit 0\n"
        for _, p in ipairs({ "/target/release", "/ctd/release", "/override" }) do
            pcall(fs.mkdir, dir .. p)
            fs.write(dir .. p .. "/tillandsias-plan", stub)
            proc.run({ argv = { "chmod", "+x", dir .. p .. "/tillandsias-plan" }, timeout_ms = 10000 })
        end
        fs.write(dir .. "/driver.sh", ". \"$1\" >/dev/null 2>&1 && " .. fn .. "\n")
        local regimes = { {}, { CARGO_TARGET_DIR = abs .. "/ctd" },
            { TILLANDSIAS_PLAN_BIN = abs .. "/override/tillandsias-plan" } }
        local function resolve(f, extra)
            -- native-argv: the launcher is a bash library; the land queue runs on Linux only (2723-zfsa)
            local r = proc.run({ argv = { "bash", abs .. "/driver.sh", abs .. "/" .. f:match("[^/]+$") },
                cwd = abs, env = extra, env_unset = { "TILLANDSIAS_*", "CARGO_TARGET_DIR" }, timeout_ms = 60000 })
            local o = text.trim(r.stdout or "")
            return r.ok and o ~= "" and o or nil
        end
        eq = true
        for _, extra in ipairs(regimes) do
            local rb, rh = resolve(bf, extra), resolve(hf, extra)
            if rb == nil or rb ~= rh then eq = false end
        end
        pcall(proc.run, { argv = { "rm", "-rf", dir }, timeout_ms = 30000 })
    end
    launcher_equiv[path] = eq
    if eq then log.raw("bound-litmus: launcher " .. path .. " resolves the same at base and head; its command-only matches do not select")
    elseif fn then log.raw("bound-litmus: launcher " .. path .. " not proven equivalent; every command match selects") end
    return eq
end

local picked, seen, by_test = {}, {}, {}
for _, l in ipairs(text.lines(cov)) do
    local path, spec, test, how, bind = l:match("^([^\t]*)\tspec:([^\t]+)\ttest:([^\t]+)\t([^\t]*)\tbinding:(%S+)")
    if spec and bind == "bound" and how == "match:command" and LAUNCHERS[path] and launcher_equivalent(path) then
        spec = nil
    end
    if spec and bind == "bound" then
        if not seen[test] and phase_of(test) == "pre-build" then
            seen[test] = true
            by_test[test] = {}
            picked[#picked + 1] = { spec = spec, test = test, sel = by_test[test] }
        end
        if by_test[test] and path ~= "" then by_test[test][#by_test[test] + 1] = path end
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
    local rargv = { "bash", RUNNER, p.spec, "--test", p.test, "--phase", "pre-build", "--compact" }
    if PLAN_BIN then rargv[#rargv + 1] = "--plan-bin"; rargv[#rargv + 1] = PLAN_BIN end
    local r = proc.run({ argv = rargv, cwd = cwd, timeout_ms = timeout_ms })
    -- the runner prints its Test Verdicts tally on STDERR
    local o = ((r.stdout or "") .. "\n" .. (r.stderr or "")):gsub("\27%[[%d;]*m", "")
    local passed, advisory, failed = o:match("Test Verdicts: passed=(%d+) advisory=(%d+) skipped=%d+ not%-run=%d+ failed=(%d+)")
    passed, advisory, failed = tonumber(passed or ""), tonumber(advisory or ""), tonumber(failed or "")
    -- green needs a property that HELD: a test whose steps all skipped or could not
    -- run (2730-zzzk counts an rc-3 could-not-run with skipped) asked nothing, and
    -- must never be cached as green
    if r.ok and failed == 0 and (passed or 0) + (advisory or 0) > 0 then return "ok", o end
    if failed and failed > 0 and not o:find("[ENV-FAIL]", 1, true) then return "red", o end
    return "could-not-run", o
end

-- VERDICT CACHE (2725-mghs). #2161's paths select 17 tests, 427s a candidate,
-- and most of them see the same inputs on the next candidate. A test's key is
-- the sha256 of `git ls-tree <head> -- <paths>`, the object ids at <head> of:
-- its own yaml, every repo path the yaml names (the same tokens
-- litmus-covering-specs.lua matches), every changed path that SELECTED it (a
-- file can bind a test without its yaml naming it), the runner, and two transitive inputs
-- every test shares (lib/lua, the plan crate). HEAD itself is not in the key,
-- so an unrelated commit does not invalidate it. Only a GREEN run is stored:
-- a red, a could-not-run or a budget miss always runs again.
-- TILLANDSIAS_BOUND_LITMUS_NO_CACHE=1 disables it; TTL default 86400 s.
local CACHE_DIR = env.get("TILLANDSIAS_BOUND_LITMUS_CACHE_DIR") or "target/plan-scratch/bound-litmus-cache"
local NO_CACHE = (env.get("TILLANDSIAS_BOUND_LITMUS_NO_CACHE") or "") ~= ""
local CACHE_TTL_S = tonumber(env.get("TILLANDSIAS_BOUND_LITMUS_CACHE_TTL_S") or "") or 86400
local ALWAYS = { "lib/lua", "crates/tillandsias-plan", "scripts/run-litmus-test.sh" }

local function input_key(p)
    local yaml = "openspec/litmus-tests/litmus-" .. p.test:gsub("^litmus:", "") .. ".yaml"
    -- read at <head>: the key describes the tree being judged, not the working copy
    local y = proc.run({ argv = { "git", "show", head .. ":" .. yaml }, timeout_ms = 30000 })
    if not y.ok then return nil end
    local paths, seen = { yaml }, { [yaml] = true }
    for _, a in ipairs(ALWAYS) do if not seen[a] then seen[a] = true; paths[#paths + 1] = a end end
    for _, a in ipairs(p.sel or {}) do if not seen[a] then seen[a] = true; paths[#paths + 1] = a end end
    for tok in (y.stdout or ""):gmatch("[%w_%.%-/]+") do
        tok = tok:gsub("^%./", ""):gsub("[%.]+$", "")
        if tok:find("/", 1, true) and tok:sub(1, 1) ~= "/" and not tok:find("^%a:[/\\]") and not seen[tok] then
            seen[tok] = true
            paths[#paths + 1] = tok
        end
    end
    table.sort(paths)
    local argv = { "git", "ls-tree", head, "--" }
    for _, x in ipairs(paths) do argv[#argv + 1] = x end
    local r = proc.run({ argv = argv, timeout_ms = 60000 })
    if not r.ok or text.trim(r.stdout or "") == "" then return nil end
    return hash.sha256(p.spec .. "\0" .. p.test .. "\0" .. RUNNER .. "\0" .. r.stdout)
end

local function cache_hit(key)
    if NO_CACHE or not key then return nil end
    local f = CACHE_DIR .. "/" .. key .. ".ok"
    if not fs.exists(f) then return nil end
    local ts = tonumber((fs.read(f) or ""):match("ts_ms=(%d+)"))
    if not ts then return nil end
    local age = math.floor((time.now_ms() - ts) / 1000)
    if age < 0 or age > CACHE_TTL_S then return nil end
    return age
end

local function cache_put(key, p)
    if NO_CACHE or not key then return end
    pcall(fs.mkdir, CACHE_DIR)
    pcall(fs.write, CACHE_DIR .. "/" .. key .. ".ok", "ts_ms=" .. tostring(time.now_ms()) .. " test=" .. p.test .. "\n")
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
local red, cnr, trunk_red, unrun, cached = {}, {}, {}, {}, {}
for i, p in ipairs(picked) do
    local left = BUDGET_MS - (time.now_ms() - t0)
    if left < 15000 then
        for j = i, #picked do unrun[#unrun + 1] = picked[j].test end
        break
    end
    local key = input_key(p)
    local age = cache_hit(key)
    local k, o
    if age then
        k, o = "cached", ""
        cached[#cached + 1] = p.test
        out.line("ok:   " .. p.test .. " cached (inputs unchanged since a green run " .. age .. "s ago)")
    else
        k, o = run_one(p, nil, left)
        if k == "ok" then cache_put(key, p) end
    end
    if k == "cached" then
        -- counted above
    elseif k == "ok" then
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
out.line(string.format("bound-litmus: selected=%d ran=%d cached=%d red=%d trunk-red=%d could-not-run=%d unrun=%d %ds",
    #picked, #picked - #unrun - #cached, #cached, #new_red, #trunk_red, #cnr, #unrun, secs))
if #cached > 0 then out.line("skip:bound-prebuild-litmus:cached:" .. table.concat(cached, ",")) end
if #cnr > 0 then out.line("skip:bound-prebuild-litmus:could-not-run:" .. table.concat(cnr, ",")) end
if #trunk_red > 0 then out.line("skip:bound-prebuild-litmus:trunk-red:" .. table.concat(trunk_red, ",")) end
if #new_red > 0 then
    verdict.emit("violation:bound-prebuild-litmus:" .. #new_red .. "-red:" .. table.concat(new_red, ","), 1)
end
if #unrun > 0 then
    verdict.emit("could-not-run:bound-prebuild-litmus:litmus-budget:" .. #unrun .. "-unrun-after-" .. secs .. "s", 3)
end
verdict.ok("bound-prebuild-litmus", (#picked - #cnr - #trunk_red) .. " ran")
