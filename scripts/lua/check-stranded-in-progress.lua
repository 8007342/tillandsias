#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME CARGO_TARGET_DIR TILLANDSIAS_PLAN_BIN TILLANDSIAS_STRANDED_HOURS TILLANDSIAS_STRANDED_NOW_EPOCH
-- @trace spec:methodology-accountability, order:946-pdpi, order:641-e2qa, order:2653-5uka
--
-- check-stranded-in-progress.lua — name the claims that stopped moving.
-- Ported from scripts/check-stranded-in-progress.sh (2653-5uka): the same
-- `stranded` rows, `hint:` and `summary:` lines, then one verdict line. The
-- JSON comes back through the runtime's json, so no jq is needed.
--
-- A claim is `status: in_progress`, and nothing but that hides a packet from
-- every other host (943-unii). A claim whose last event is older than the
-- threshold (TILLANDSIAS_STRANDED_HOURS, default 8) is STRANDED: the packet is
-- hidden and nobody is moving it. The age comes from the plan binary's own
-- `expire-claims --dry-run` (its last-activity instant, 946-pdpi), never from a
-- count of events over all history: that predicate flagged neither of two
-- long-worked packets told apart only by when they were last touched.
--
-- REPORT, NOT A GATE. A packet legitimately in flight is indistinguishable from
-- one abandoned an hour ago, so the discrimination is human judgement
-- (skills/meta-orchestration "Stranded-claim sweep"); scripts/reclaim-stranded-
-- claims.sh reads the `stranded` rows to act on the 24h TTL (641-e2qa).
--
-- Output, in order:
--   stranded\t<order>\t<role>\t<packet_id>\tidle-since=<instant|unknown>   (one per stranded claim)
--   hint: <n> claim(s) past the 24h TTL — ...                             (when any)
--   summary: population=<n> in_progress=<n> stranded=<n> threshold_events=<n>
--   ok:stranded-in-progress:<stranded> of <population> (0)
-- When it could not look: `summary: unavailable:<why>` and
--   skip:stranded-in-progress:<why> (0), or for a malformed threshold
--   unavailable:stranded-in-progress:bad-stranded-hours:<value> (2).
--
-- The binary it queries is resolved by plan-binary-probe.sh, so
-- TILLANDSIAS_PLAN_BIN pins it independent of the runner (the fixture points
-- it at a wrapper over a planted ledger). TILLANDSIAS_STRANDED_NOW_EPOCH pins
-- "now" for fixtures (761-g36m: no date arithmetic in a test).
--
-- Usage: tillandsias-plan script run scripts/lua/check-stranded-in-progress.lua

local function unavailable(why)
    print("summary: unavailable:" .. why)
    verdict.emit("skip:stranded-in-progress:" .. why, 0)
end

local SH
do
    local r = proc.run{ argv = { "git", "--exec-path" }, timeout_ms = 10000 }
    local ep = text.trim(r.stdout or "")
    if ep:find("^%a:/.*/libexec/git%-core$") then SH = (ep:gsub("/[^/]+/libexec/git%-core$", "/bin/bash.exe")) end
    SH = SH or "bash"
end
local pr = proc.run{ argv = { SH, "-s" }, timeout_ms = 60000,
    stdin = '. scripts/plan-binary-probe.sh\np="$(resolve_plan_binary 2>/dev/null)" || exit 1\nprintf "%s" "$p"\n' }
local PLAN = text.trim(pr.stdout or "")
if pr.code ~= 0 or PLAN == "" then unavailable("no-runnable-plan-binary") end

local q = proc.run{ argv = { PLAN, "query", "--status", "in_progress", "--limit", "200", "--json" }, timeout_ms = 120000 }
if not q.ok then unavailable("plan-query-failed") end
local okj, rows = pcall(json.parse, q.stdout or "")
if not okj or type(rows) ~= "table" then unavailable("plan-query-unparseable") end

local function str(v)
    if type(v) == "number" then
        local i = math.tointeger(v)
        return tostring(i or v)
    end
    return tostring(v)
end

local total = 0
local list = {}
for _, r in ipairs(rows) do
    total = total + 1
    local role = r.pickup_role
    if role == nil then role = "unassigned" end
    list[#list + 1] = { order = str(r.order), role = str(role), pid = r.packet_id }
end

local hours = env.get("TILLANDSIAS_STRANDED_HOURS")
if hours == nil or hours == "" then hours = "8" end
if not hours:match("^%d+$") or tonumber(hours) <= 0 then
    print("summary: unavailable:bad-stranded-hours:" .. hours)
    verdict.emit("unavailable:stranded-in-progress:bad-stranded-hours:" .. hours, 2)
end

local stranded = 0
if #list > 0 then
    local argv = { PLAN, "expire-claims", "--ttl-hours", hours, "--dry-run" }
    local now = env.get("TILLANDSIAS_STRANDED_NOW_EPOCH")
    if now and now ~= "" then argv[#argv + 1] = "--now-epoch"; argv[#argv + 1] = now end
    local a = proc.run{ argv = argv, timeout_ms = 120000 }
    if not a.ok then
        print("summary: unavailable:expire-claims-failed")
        verdict.emit("unavailable:stranded-in-progress:expire-claims-failed", 2)
    end
    -- First expire-candidate line naming the packet; its first ISO instant.
    local since_of = {}
    for _, l in ipairs(text.lines(a.stdout or "")) do
        local f = {}
        for x in (l .. "\t"):gmatch("([^\t]*)\t") do f[#f + 1] = x end
        if f[1] == "expire-candidate" and f[3] and since_of[f[3]] == nil then
            local s = "unknown"
            for i = 4, #f do
                if f[i]:match("^%d%d%d%d%-%d%d%-%d%dT%d%d:%d%d:%d%dZ$") then s = f[i]; break end
            end
            since_of[f[3]] = s
        end
    end
    for _, r in ipairs(list) do
        local since = r.pid and since_of[r.pid]
        if since then
            print("stranded\t" .. r.order .. "\t" .. r.role .. "\t" .. r.pid .. "\tidle-since=" .. since)
            stranded = stranded + 1
        end
    end
end

local threshold = 0
local caps = proc.run{ argv = { PLAN, "capabilities" }, timeout_ms = 30000 }
local has = false
for _, l in ipairs(text.lines(caps.stdout or "")) do if l == "expire-claims" then has = true end end
if has then
    local d = proc.run{ argv = { PLAN, "expire-claims", "--dry-run" }, timeout_ms = 120000 }
    for _, l in ipairs(text.lines(d.stdout or "")) do
        if l:sub(1, 16) == "expire-candidate" then threshold = threshold + 1 end
    end
    if threshold > 0 then
        print("hint: " .. threshold .. " claim(s) past the 24h TTL — run 'tillandsias-plan expire-claims --write' to return them to ready (641-e2qa criterion 2)")
    end
end
print(string.format("summary: population=%d in_progress=%d stranded=%d threshold_events=%d", total, total, stranded, threshold))
verdict.emit(string.format("ok:stranded-in-progress:%d of %d", stranded, total), 0)
