#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2872-847h, order:1384-bxhk, order:1577-57u3, order:1624-bv73
-- @env TILLANDSIAS_PLAN_BIN TILLANDSIAS_SCRIPT_RUNNER_BIN TILLANDSIAS_REPO_ROOT
--
-- check-shell-ratchet.lua: a THIN SHIM. RETIRE AFTER ONE RELEASE (2872-847h):
-- once every caller runs `tillandsias-plan check-shell-ratchet` directly
-- (gate step 856, test-shell-ratchet.lua, the specs and methodology that cite
-- this path), delete this file.
--
-- The shell ratchet is now a plan-binary subcommand (crates/tillandsias-plan/
-- src/shell_ratchet.rs): the same verdict lines, stdout, stderr and exit codes
-- (0 ok, 1 violation, 3 could-not-run), measured at about 0.5 s against 10 s
-- for the Lua on memo. The Lua it replaced is frozen, byte for byte, at
-- scripts/lua/testdata/frozen-lua/check-shell-ratchet.lua, and
-- test-shell-ratchet.lua runs both on the same scratch trees.
--
-- This shim execs the subcommand and passes its stdout, stderr and exit code
-- through. It prefers the runner that is running it (TILLANDSIAS_SCRIPT_RUNNER_BIN,
-- which build.sh sets for every STEP_LUA), since that binary is the one known
-- to carry the subcommand; a stale named binary would not. A binary without
-- the subcommand answers "unknown subcommand"; the shim then runs the frozen
-- Lua with the same binary, so a hand run with a stale binary still judges
-- the tree. In a stripped regime (no binary named) it looks beside its own
-- checkout first, as check-mo-full-attestations.lua does (2872-ntxp).

local function named_plan_binary()
    local ok, fx = pcall(require, "common.fixture")
    if ok then return fx.named_plan_binary() end
    return nil
end
local function declared(n)
    local ok, v = pcall(env.get, n)
    if ok and type(v) == "string" and v ~= "" then return v end
    return nil
end

-- Last, the probe (target/release, then PATH): a hand run such as the
-- `-- --dump-floors` remedy names no binary at all.
local function probed_plan_binary()
    local ok, fx = pcall(require, "common.fixture")
    if ok then local p = fx.plan_binary(); if p and p ~= "" then return p end end
    return nil
end
-- The checkout this script lives in, when arg[0] is absolute: a fixture's
-- scratch repo has no target/, and fs.exists refuses a path outside its root,
-- so test(1) is asked instead.
local function beside_checkout()
    local co = ((arg or {})[0] or ""):match("^(.*)/scripts/lua/[^/]+%.lua$")
    if not (co and (co:sub(1, 1) == "/" or co:match("^%a:[/\\]"))) then return nil end
    for _, p in ipairs({ co .. "/target/release/tillandsias-plan", co .. "/target/debug/tillandsias-plan" }) do
        local t = proc.run{ argv = { "test", "-x", p }, timeout_ms = 5000 }
        if t.status == "exited" and t.code == 0 then return p end
    end
    return nil
end
local PLAN = declared("TILLANDSIAS_SCRIPT_RUNNER_BIN") or named_plan_binary() or beside_checkout() or probed_plan_binary()
if not PLAN or PLAN == "" then
    log.raw("[check-shell-ratchet] no plan binary named (TILLANDSIAS_SCRIPT_RUNNER_BIN or TILLANDSIAS_PLAN_BIN): the ratchet is the plan binary's check-shell-ratchet subcommand (2872-847h)")
    verdict.emit("could-not-run:shell-ratchet:no-plan-binary", 3)
end

local argv = { PLAN, "check-shell-ratchet" }
for i = 1, #arg do argv[#argv + 1] = arg[i] end
local ok_fx, fx = pcall(require, "common.fixture")
local root = declared("TILLANDSIAS_REPO_ROOT") or (ok_fx and fx.repo_root()) or nil
local spec = { argv = argv, timeout_ms = 300000 }
if root then spec.cwd = root; spec.env = { TILLANDSIAS_REPO_ROOT = root } end
local r = proc.run(spec)

if r.status ~= "exited" then
    log.raw("[check-shell-ratchet] " .. PLAN .. " check-shell-ratchet did not exit (" .. tostring(r.status) .. "): " .. (r.stderr or ""))
    verdict.emit("could-not-run:shell-ratchet:subcommand-" .. tostring(r.status), 3)
end
if text.trim(r.stdout or "") == "" and (r.stderr or ""):find("unknown subcommand", 1, true) then
    -- a binary older than 2872-847h: run the frozen Lua with it
    local script = (arg or {})[0] or ""
    local frozen = (script:match("^(.*)/[^/]+$") or "scripts/lua") .. "/testdata/frozen-lua/check-shell-ratchet.lua"
    local t = proc.run{ argv = { "test", "-f", frozen }, cwd = spec.cwd, timeout_ms = 5000 }
    if not (t.status == "exited" and t.code == 0) then
        log.raw("[check-shell-ratchet] " .. PLAN .. " predates the check-shell-ratchet subcommand and the frozen fallback " .. frozen .. " is absent: rebuild the plan binary")
        verdict.emit("could-not-run:shell-ratchet:stale-binary", 3)
    end
    local fargv = { PLAN, "script", "run", frozen }
    if #arg > 0 then fargv[#fargv + 1] = "--"; for i = 1, #arg do fargv[#fargv + 1] = arg[i] end end
    r = proc.run{ argv = fargv, cwd = spec.cwd, env = spec.env, timeout_ms = 300000 }
    if r.status ~= "exited" then
        verdict.emit("could-not-run:shell-ratchet:fallback-" .. tostring(r.status), 3)
    end
end
for _, l in ipairs(text.lines(r.stderr or "")) do log.raw(l) end
local lines = text.lines(r.stdout or "")
while #lines > 0 and lines[#lines] == "" do lines[#lines] = nil end
if #lines == 0 then
    log.raw("[check-shell-ratchet] " .. PLAN .. " check-shell-ratchet printed no verdict (rc " .. tostring(r.code) .. "); a binary without the subcommand predates 2872-847h: rebuild it")
    verdict.emit("could-not-run:shell-ratchet:no-verdict", 3)
end
for i = 1, #lines - 1 do out.line(lines[i]) end
verdict.emit(lines[#lines], r.code)
