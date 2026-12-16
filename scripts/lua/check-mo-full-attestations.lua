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
-- The frozen Lua's order: the shared resolver when lib/lua/common/fixture.lua
-- loads, else TILLANDSIAS_PLAN_BIN read directly (the plan-only lane litmus runs
-- this from a scratch repo that copies only mofull_host/git/proc/shell, so
-- common.fixture is absent and the lane names the binary only there), then the
-- runner. 2872-ntxp: without the direct read the lane refused no-plan-binary.
local function named_plan_binary()
    local ok, fx = pcall(require, "common.fixture")
    if ok then
        local b = fx.named_plan_binary()
        if b then return b end
    end
    return declared("TILLANDSIAS_PLAN_BIN") -- plan-bin-env-ok: foreign-root fallback when lib/lua/common/fixture.lua is absent
end
local PLAN = named_plan_binary() or declared("TILLANDSIAS_SCRIPT_RUNNER_BIN") or ""
-- the frozen Lua's own fallback order: the checkout's builds
for _, p in ipairs({ "target/release/tillandsias-plan", "target/debug/tillandsias-plan" }) do
    if PLAN == "" and fs.exists(p) then PLAN = p end
end
-- last, the shared probe (the runner, then the checkout beside this script):
-- a fixture's scratch repo has no target/, and a stripped regime names nothing
if PLAN == "" then
    local co = ((arg or {})[0] or ""):match("^(.*)/scripts/lua/[^/]+%.lua$")
    if co and (co:sub(1, 1) == "/" or co:match("^%a:[/\\]")) then
        for _, p in ipairs({ co .. "/target/release/tillandsias-plan", co .. "/target/debug/tillandsias-plan" }) do
            -- fs.exists refuses a path outside the scratch repo's root: ask test(1)
            if PLAN == "" then
                local t = proc.run{ argv = { "test", "-x", p }, timeout_ms = 5000 }
                if t.status == "exited" and t.code == 0 then PLAN = p end
            end
        end
    end
end
if PLAN == "" then
    local ok, fx = pcall(require, "common.fixture")
    if ok then PLAN = fx.plan_binary() or "" end
end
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
