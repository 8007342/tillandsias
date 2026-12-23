#!/usr/bin/env -S tillandsias-plan script run
-- @trace spec:meta-orchestration, order:2921-zza8, order:790-u8x6, order:1553-kvmf
-- @env TILLANDSIAS_LEDGER_LEASE_ROOT TILLANDSIAS_LEDGER_LEASE_TTL_SECS TILLANDSIAS_LEDGER_LEASE_ID
-- @env TILLANDSIAS_LEDGER_CLAIM_INDEX TILLANDSIAS_PLAN_BIN TILLANDSIAS_SCRIPT_RUNNER_BIN
-- @env XDG_RUNTIME_DIR TILLANDSIAS_ENSURE_HOOKS
--
-- claim-ledger-node.lua — an advisory, per-host lease on a plan packet, so two
-- cycles do not re-derive the same closure. Ported from claim-ledger-node.sh.
--
-- Usage: tillandsias-plan script run scripts/lua/claim-ledger-node.lua -- [claim|release|status] <node-id>
--   claim    (default) reserve the node
--   release  drop its lease; never resolves the id, so a renamed packet's lease can go
--   status   is there a live lease
--
-- Verdicts, one line on stdout:
--   ok:ledger-claim:claimed:<id> 0          the node is yours
--   ok:ledger-claim:reclaimed:<id> 0        so is this one; its lease had expired
--   blocked:ledger-claim:in-flight:<id> 1   claim: someone else holds it, skip it
--   refused:ledger-claim:unknown:<id> 2     claim: no packet has this id; nothing leased
--   ok:ledger-claim:released:<id> 0
--   ok:ledger-claim:live:<id> 0 | ok:ledger-claim:free:<id> 0    status
--   refused:ledger-claim:usage 2
-- Without a ledger or a plan binary to resolve the id, claim says so on stderr
-- and leases anyway.
--
-- A LEASE is the directory <root>/<id, / as __>.lease: mkdir has one winner. Its
-- `holder` file is read by inspect_lease in crates/tillandsias-plan/src/main.rs,
-- which also has the default root. It lasts 4 h (TILLANDSIAS_LEDGER_LEASE_TTL_SECS).
--
-- TAKING OVER an expired lease has one winner too: mkdir of `taking-over` inside
-- it, then a second look at the expiry, then a new holder in place. The .sh
-- removed the directory and made its own, so every claimer that had seen the old
-- lease expired could remove the winner's new one: 8 claimers, up to 4 winners.

local function getenv(k) local v = env.get(k) or ""; return v ~= "" and v or nil end
local ROOT = getenv("TILLANDSIAS_LEDGER_LEASE_ROOT") or (getenv("XDG_RUNTIME_DIR") or "/tmp") .. "/tillandsias-locks/ledger-nodes"
local TTL = tonumber(getenv("TILLANDSIAS_LEDGER_LEASE_TTL_SECS") or "14400")
local INDEX = getenv("TILLANDSIAS_LEDGER_CLAIM_INDEX") or "plan/index.yaml"
local fixture = require "common.fixture"
local PLAN = fixture.shim_plan_binary()

local function run(argv, stdin)
    local r = proc.run{ argv = argv, stdin = stdin or "", timeout_ms = 60000 }
    return r.status == "exited" and r.code or -1, r.stdout or "", r.stderr or ""
end
local function afford(why, remedy) log.raw("  why: " .. why .. "\n  remedy: " .. remedy) end

-- 1255-s4im: a host's first plan-lane action arms its push guards.
local _, _, hooks = run{ fixture.posix_shell(), "scripts/ensure-hooks.sh", "--prelude" }
if hooks ~= "" then log.raw((hooks:gsub("\n+$", ""))) end

local args = { table.unpack(arg) }
local command = "claim"
if args[1] == "claim" or args[1] == "release" or args[1] == "status" then command = table.remove(args, 1) end
local id = args[1] or ""
if #args ~= 1 or not id:match("^[%w._/-]+$") or not TTL then
    verdict.emit("refused:ledger-claim:usage", 2, "usage: claim-ledger-node.lua [claim|release|status] <node-id>, of letters, digits, . _ / -")
end
local LEASE = ROOT .. "/" .. id:gsub("/", "__") .. ".lease"
local HOLDER, TAKING = LEASE .. "/holder", LEASE .. "/taking-over"

local function now() return time.now_ms() // 1000 end
local function age(path)
    local code, m = run{ "stat", "-c", "%Y", path }
    if code ~= 0 then code, m = run{ "stat", "-f", "%m", path } end
    m = code == 0 and tonumber((m:gsub("%s+$", "")))
    return m and now() - m
end
-- Expired only on proof. A lease with no holder yet is a winner still writing
-- it: live, until the directory itself is older than the lease time. During a
-- takeover that age is gone (mkdir of `taking-over` touched it), so no holder is
-- then an orphan still.
local function expired(taking)
    local _, holder = run{ "cat", HOLDER }
    local t = tonumber(("\n" .. holder):match("\nexpires_epoch=(%d+)"))
    if t then return now() >= t end
    if taking then return true end
    local a = age(LEASE)
    return a ~= nil and a >= TTL
end
local function write_holder()
    local _, host = run{ "uname", "-n" }
    host = text.trim(host) ~= "" and text.trim(host) or "unknown"
    local t = now()
    local body = "node_id=" .. id .. "\nlease_id=" .. (getenv("TILLANDSIAS_LEDGER_LEASE_ID") or host .. "-" .. time.now_ms())
        .. "\nhost=" .. host .. "\nacquired_epoch=" .. t .. "\nexpires_epoch=" .. t + TTL
        .. "\nacquired_at=" .. os.date("!%Y-%m-%dT%H:%M:%SZ", t) .. "\n"
    if run({ "tee", HOLDER .. ".new" }, body) ~= 0 or run{ "mv", "-f", HOLDER .. ".new", HOLDER } ~= 0 then
        run{ "rm", "-rf", LEASE }
        afford("the lease on " .. id .. " could not be written under " .. ROOT, "free space or fix permissions there, then claim again")
        verdict.emit("blocked:ledger-claim:unwritable:" .. id, 1)
    end
end

if command == "release" then
    run{ "rm", "-rf", LEASE }
    verdict.emit("ok:ledger-claim:released:" .. id, 0)
elseif command == "status" then
    local live = run{ "test", "-d", LEASE } == 0 and not expired()
    verdict.emit("ok:ledger-claim:" .. (live and "live:" or "free:") .. id, 0)
end

-- 790-u8x6: a lease on an id no packet has protects nothing and looks like success.
if PLAN and run{ "test", "-f", INDEX } == 0 then
    local code = run{ PLAN, "--index", INDEX, "status", id }
    if code > 0 then
        afford("no packet has the id " .. id .. " in " .. INDEX .. ", so nothing was leased", "check it with: tillandsias-plan status " .. id)
        verdict.emit("refused:ledger-claim:unknown:" .. id, 2)
    elseif code < 0 then
        PLAN = nil
    end
else
    PLAN = nil
end
if not PLAN then log.raw("  note: could not verify " .. id .. " (no plan binary, or no ledger at " .. INDEX .. "); leasing it unverified") end

if run{ "mkdir", "-p", ROOT } ~= 0 then
    afford("the lease root " .. ROOT .. " cannot be created", "fix its permissions, or set TILLANDSIAS_LEDGER_LEASE_ROOT")
    verdict.emit("blocked:ledger-claim:unwritable:" .. id, 1)
end
if run{ "mkdir", LEASE } == 0 then
    write_holder()
    verdict.emit("ok:ledger-claim:claimed:" .. id, 0)
end
if expired() then
    -- A takeover lasts milliseconds; one older than a minute was killed.
    local a = age(TAKING)
    if a and a >= 60 then run{ "rmdir", TAKING } end
    if run{ "mkdir", TAKING } == 0 then
        local mine = expired(true)
        if mine then write_holder() end
        run{ "rmdir", TAKING }
        if mine then verdict.emit("ok:ledger-claim:reclaimed:" .. id, 0) end
    end
end
afford("another cycle on this host holds a live lease on " .. id, "take the next eligible node; a lease expires by itself")
verdict.emit("blocked:ledger-claim:in-flight:" .. id, 1)
