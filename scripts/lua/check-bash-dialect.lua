#!/usr/bin/env -S tillandsias-plan script run
-- @env TILLANDSIAS_PLAN_BIN TILLANDSIAS_SCRIPT_RUNNER_BIN TILLANDSIAS_REPO_ROOT TILLANDSIAS_DIALECT_SCAN_DIR TILLANDSIAS_DIALECT_SCAN_FILES TILLANDSIAS_BOOTSTRAP_ALLOWLIST
-- @read-env TILLANDSIAS_DIALECT_SCAN_DIR TILLANDSIAS_DIALECT_SCAN_FILES TILLANDSIAS_BOOTSTRAP_ALLOWLIST
-- @trace order:2872-79zg, order:2927-8rnm, order:761-g36m, order:1055-6yp8, order:1374-4u6i, order:1384-ddua, order:1553-x8js
--
-- check-bash-dialect.lua: a THIN SHIM. RETIRE AFTER ONE RELEASE once the port
-- (2872-79zg) is complete and every caller (gate step 474, the fixtures, the
-- relay preflight, the specs that cite this path) runs `tillandsias-plan
-- check-bash-dialect` directly.
--
-- The dialect check is now a plan-binary subcommand (crates/tillandsias-plan/
-- src/bash_dialect.rs): the same stderr lines in the same order, the same
-- verdict line and exit codes (0 clean, 1 blocked, 3 could-not-run). It was
-- ported in four slices; since slice 4 (2927-8rnm) every rule group runs in
-- Rust and no Lua delegate is embedded. The Lua it replaced is frozen, byte for byte, at
-- scripts/lua/testdata/frozen-lua/check-bash-dialect.lua, and
-- test-check-bash-dialect.lua runs both on every fixture and on the real tree.
--
-- This shim execs the subcommand and passes its stdout, stderr and exit code
-- through, as check-shell-ratchet.lua does (2872-847h): the runner running it
-- first, the runner running it (arg[-1], 2884-shbl) in a stripped regime, and a binary
-- without the subcommand runs the frozen Lua instead.

local function declared(n)
    local ok, v = pcall(env.get, n)
    if ok and type(v) == "string" and v ~= "" then return v end
    return nil
end
-- 2884-shbl: ONE lookup, common.fixture's shim_plan_binary (a named binary,
-- then the runner running this script, arg[-1], then the builds and the
-- probe). A tree with no lib/lua (a lane or preflight scratch copy) cannot
-- load it, so its first two rungs are the floor here.
local function plan_binary()
    local ok, fx = pcall(require, "common.fixture")
    if ok then return fx.shim_plan_binary{ runner_first = true } end
    local p = declared("TILLANDSIAS_SCRIPT_RUNNER_BIN") or declared("TILLANDSIAS_PLAN_BIN") -- plan-bin-env-ok: floor when lib/lua/common/fixture.lua is absent
    if p then return p end
    p = (arg or {})[-1]
    if type(p) == "string" and (p:sub(1, 1) == "/" or p:match("^%a:[/\\]")) then
        local t = proc.run{ argv = { "test", "-x", p }, timeout_ms = 5000 }
        if t.status == "exited" and t.code == 0 then return p end
    end
    return nil
end
local PLAN = plan_binary()
if not PLAN or PLAN == "" then
    log.raw("[check-bash-dialect] no plan binary named (TILLANDSIAS_SCRIPT_RUNNER_BIN or TILLANDSIAS_PLAN_BIN): the dialect check is the plan binary's check-bash-dialect subcommand (2872-79zg)")
    verdict.emit("could-not-run:bash-dialect:no-plan-binary", 3)
end

local argv = { PLAN, "check-bash-dialect" }
for i = 1, #arg do argv[#argv + 1] = arg[i] end
local ok_fx, fx = pcall(require, "common.fixture")
local root = declared("TILLANDSIAS_REPO_ROOT") or (ok_fx and fx.repo_root()) or nil
local spec = { argv = argv, timeout_ms = 300000 }
spec.env = {}
for _, n in ipairs({ "TILLANDSIAS_DIALECT_SCAN_DIR", "TILLANDSIAS_DIALECT_SCAN_FILES", "TILLANDSIAS_BOOTSTRAP_ALLOWLIST" }) do
    local v = declared(n); if v then spec.env[n] = v end
end
if root then spec.cwd = root; spec.env.TILLANDSIAS_REPO_ROOT = root end
local r = proc.run(spec)

if r.status ~= "exited" then
    log.raw("[check-bash-dialect] " .. PLAN .. " check-bash-dialect did not exit (" .. tostring(r.status) .. "): " .. (r.stderr or ""))
    verdict.emit("could-not-run:bash-dialect:subcommand-" .. tostring(r.status), 3)
end
if text.trim(r.stdout or "") == "" and (r.stderr or ""):find("unknown subcommand", 1, true) then
    -- a binary older than 2872-79zg: run the frozen Lua with it
    local script = (arg or {})[0] or ""
    local frozen = (script:match("^(.*)/[^/]+$") or "scripts/lua") .. "/testdata/frozen-lua/check-bash-dialect.lua"
    local t = proc.run{ argv = { "test", "-f", frozen }, cwd = spec.cwd, timeout_ms = 5000 }
    if not (t.status == "exited" and t.code == 0) then
        log.raw("[check-bash-dialect] " .. PLAN .. " predates the check-bash-dialect subcommand and the frozen fallback " .. frozen .. " is absent: rebuild the plan binary")
        verdict.emit("could-not-run:bash-dialect:stale-binary", 3)
    end
    local fargv = { PLAN, "script", "run", frozen }
    if #arg > 0 then fargv[#fargv + 1] = "--"; for i = 1, #arg do fargv[#fargv + 1] = arg[i] end end
    r = proc.run{ argv = fargv, cwd = spec.cwd, env = spec.env, timeout_ms = 300000 }
    if r.status ~= "exited" then
        verdict.emit("could-not-run:bash-dialect:fallback-" .. tostring(r.status), 3)
    end
end
for _, l in ipairs(text.lines(r.stderr or "")) do log.raw(l) end
local lines = text.lines(r.stdout or "")
while #lines > 0 and lines[#lines] == "" do lines[#lines] = nil end
if #lines == 0 then
    log.raw("[check-bash-dialect] " .. PLAN .. " check-bash-dialect printed no verdict (rc " .. tostring(r.code) .. "); a binary without the subcommand predates 2872-79zg: rebuild it")
    verdict.emit("could-not-run:bash-dialect:no-verdict", 3)
end
for i = 1, #lines - 1 do out.line(lines[i]) end
verdict.emit(lines[#lines], r.code)
