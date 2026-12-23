#!/usr/bin/env -S tillandsias-plan script run
-- @env MO_FULL_HOST TILLANDSIAS_PLAN_BIN TILLANDSIAS_SCRIPT_RUNNER_BIN PATH HOME TILLANDSIAS_ETC_HOSTNAME TILLANDSIAS_REPO_ROOT
-- @trace order:2872-ntxp, order:742-ye7w, order:651-2x5s, order:848-bx2q, order:2764-phiz
-- @trace spec:meta-orchestration
--
-- check-mo-full-attestations.lua: a THIN SHIM. RETIRE AFTER ONE RELEASE
-- (2872-ntxp): once gate step 848, the plan-only lane in
-- scripts/hooks/pre-push-local-gate.sh and the litmus files call
-- `tillandsias-plan check-mo-full-attestations --host <label>` directly, delete
-- this file and its frozen fallback.
--
-- The check is now a plan-binary subcommand (crates/tillandsias-plan/src/
-- mo_full_attestations.rs), with the same verdict line, REFUSED: lines and exit
-- codes. The Lua it replaced is frozen byte for byte at
-- scripts/lua/testdata/frozen-lua/check-mo-full-attestations.lua.
-- test-check-mo-full-attestations.lua runs it beside this shim on every scenario.
--
-- THE HOST LABEL stays here, in Lua: common.mofull_host is shared with the
-- ledger's writer (mo-full-attest.lua), and the shim hands its answer to the
-- subcommand as --host. An empty label still fails closed (host-unresolved).
--
-- A STALE BINARY: the plan-only push lane runs this with whatever plan binary
-- it resolves, which can predate the subcommand. When the binary says
-- "unknown subcommand", the shim runs the frozen Lua instead, so the lane does
-- not go red fleet-wide until every host has rebuilt.

local host = (require "common.mofull_host").label(nil, (arg or {})[0]) or ""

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
    if ok then return fx.shim_plan_binary{ runner_first = false } end
    local p = declared("TILLANDSIAS_PLAN_BIN") or declared("TILLANDSIAS_SCRIPT_RUNNER_BIN") -- plan-bin-env-ok: floor when lib/lua/common/fixture.lua is absent
    if p then return p end
    p = (arg or {})[-1]
    if type(p) == "string" and (p:sub(1, 1) == "/" or p:match("^%a:[/\\]")) then
        local t = proc.run{ argv = { "test", "-x", p }, timeout_ms = 5000 }
        if t.status == "exited" and t.code == 0 then return p end
    end
    return nil
end
local PLAN = plan_binary() or ""

if PLAN == "" then
    log.raw("[check-mo-full-attestations] no plan binary named (TILLANDSIAS_SCRIPT_RUNNER_BIN or TILLANDSIAS_PLAN_BIN): the check is the plan binary's check-mo-full-attestations subcommand (2872-ntxp)")
    verdict.emit("could-not-run:mo-full-attestations:no-plan-binary", 3)
end

local e = { MO_FULL_HOST = host }
local root = declared("TILLANDSIAS_REPO_ROOT")
if root then e.TILLANDSIAS_REPO_ROOT = root end
local r = proc.run{ argv = { PLAN, "check-mo-full-attestations", "--host", host }, env = e, timeout_ms = 120000 }
if r.status ~= "exited" then
    log.raw("[check-mo-full-attestations] " .. PLAN .. " check-mo-full-attestations did not exit (" .. tostring(r.status) .. "): " .. (r.stderr or ""))
    verdict.emit("could-not-run:mo-full-attestations:subcommand-" .. tostring(r.status), 3)
end

local out = text.trim(r.stdout or "")
if out == "" and (r.stderr or ""):find("unknown subcommand", 1, true) then
    -- a binary older than 2872-ntxp: run the frozen Lua with the same runner
    local script = (arg or {})[0] or ""
    local frozen = (script:match("^(.*)/[^/]+$") or "scripts/lua") .. "/testdata/frozen-lua/check-mo-full-attestations.lua"
    if not fs.exists(frozen) then
        log.raw("[check-mo-full-attestations] " .. PLAN .. " predates the check-mo-full-attestations subcommand and the frozen fallback " .. frozen .. " is absent: rebuild the plan binary")
        verdict.emit("could-not-run:mo-full-attestations:stale-binary", 3)
    end
    r = proc.run{ argv = { PLAN, "script", "run", frozen }, env = e, timeout_ms = 120000 }
    if r.status ~= "exited" then
        verdict.emit("could-not-run:mo-full-attestations:fallback-" .. tostring(r.status), 3)
    end
    out = text.trim(r.stdout or "")
end
for _, l in ipairs(text.lines(r.stderr or "")) do if l ~= "" then log.raw(l) end end
if out == "" then
    log.raw("[check-mo-full-attestations] " .. PLAN .. " printed no verdict (rc " .. tostring(r.code) .. ")")
    verdict.emit("could-not-run:mo-full-attestations:no-verdict", 3)
end
verdict.emit(out, r.code)
