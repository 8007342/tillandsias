#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:856-s56y, order:864-t4nq, order:864-w7rc, order:872-c9nd, order:872-k4pv, order:1196-5hva, order:2901-25p5, order:2902-fhfa
-- @env PATH HOME TILLANDSIAS_HEARTBEAT_SILENT_MINS TILLANDSIAS_PLAN_BIN TILLANDSIAS_SCRIPT_RUNNER_BIN
--
-- fleet-heartbeat.lua — which hosts are working, and what to do about the others.
--
-- The bucket names are instructions:
--   healthy  active within the window, no open record       nothing to do
--   BLOCKED  it filed what is wrong, active or not          read that record
--   WEDGED   quiet, and a row it claimed is still open      adjudicate its worktree
--   dead     quiet, with no record and no open claim        restart it
--   never    no signal in the last 180 days
--
-- ACTIVITY is the newest of four signals, each of which names the host (2902-fhfa):
--   plan commit    a subject `plan(<host>): ...`, on any ref
--   commit author  the host's name in the author; some hosts commit under a shared one
--   ledger write   the `host:` beside a field correction (set-field writes it)
--   ledger event   an agent_id, <platform>-<workstation>-<backend>-<timestamp>, so the
--                  host is what follows exactly one component (872-k4pv)
-- Attestations (plan/mo-full-attestations.d) were the first signal here. Hosts stopped
-- writing them, so every one read WEDGED or dead while working; now a file there only
-- puts a host on the list, and its age means nothing.
--
-- WHAT THIS CANNOT SEE: a host that writes every cycle, lands nothing and files nothing
-- reads healthy. Filing your own wedge is a commit too, so activity proves a host is
-- alive and never that its work lands. File the record; it is what makes it BLOCKED.
--
-- AN OPEN RECORD is a plan/issues/*<host>*.md with `- Status: blocked`, or a ledger
-- packet whose `blocked_by:` names the host or a capability it answers to (kind:,
-- locus:, tier:, schedulable:, from the capability matrix). Both token kinds count
-- (operator, 2026-09-15); a token nobody answers to matches nothing. The fragment
-- only attributes: whether the packet is STILL blocked is asked of the folded ledger.
-- An OPEN CLAIM works the same way: the fragment names the last host to set the row
-- in_progress, and the folded ledger says whether it still is.
--
-- Output: one line per host, then
--   ok:fleet-heartbeat:<healthy>/<wedged>/<blocked>/<dead>/<never>
--   degraded:fleet-heartbeat:<the same counts>:ledger-not-read      (exit 1)
--       a source named above on stderr could not be read, so a host may read healthy,
--       WEDGED or dead above for want of it
--   could-not-run:fleet-heartbeat:no-hosts                          (exit 3)
--
-- TILLANDSIAS_HEARTBEAT_SILENT_MINS: the window, 1440 (24 h) unless set.
--
-- Usage: tillandsias-plan script run scripts/lua/fleet-heartbeat.lua

local fixture = require "common.fixture"
local ATTEST_DIR, ISSUES, FRAGMENTS = "plan/mo-full-attestations.d", "plan/issues", "plan/index.d"
local SILENT = (tonumber(env.get("TILLANDSIAS_HEARTBEAT_SILENT_MINS") or "") or 1440) * 60
local NOW = os.time()
local ISO = "20%d%d%-%d%d%-%d%dT%d%d:%d%d:%d%dZ"

local function starts(s, p) return s:sub(1, #p) == p end
local function names(dir, suffix)
    local got = {}
    if not fs.exists(dir) then return got end
    for _, p in ipairs(fs.list(dir)) do
        local n = p:match("([^/]+)$")
        if n:sub(-#suffix) == suffix then got[#got + 1] = n end
    end
    table.sort(got)
    return got
end

-- ISO-8601 (UTC) to epoch by arithmetic: exact, and no platform's date is asked.
local function epoch(iso)
    local y, m, d, h, mi, s = (iso or ""):match("^(%d%d%d%d)%-(%d%d)%-(%d%d)T(%d%d):(%d%d):(%d%d)Z$")
    if not y then return nil end
    y, m, d = tonumber(y), tonumber(m), tonumber(d)
    if m <= 2 then y = y - 1; m = m + 12 end
    local days = 365 * y + y // 4 - y // 100 + y // 400 + (153 * (m - 3) + 2) // 5 + d - 719469
    return days * 86400 + h * 3600 + mi * 60 + s
end
local function human(sec)
    sec = math.max(0, math.floor(sec))
    return ("%dh%02dm"):format(sec // 3600, sec % 3600 // 60)
end

-- ── what the plan binary knows ──────────────────────────────────────────────
local PLAN = fixture.shim_plan_binary()
local unread = {}
local function plan(...)
    local r = PLAN and proc.run({ argv = { PLAN, ... }, timeout_ms = 120000 }) or { status = "no-plan-binary" }
    if r.status == "exited" and r.code == 0 then return r.stdout or "" end
    unread[#unread + 1] = (...) .. ": " .. (r.status == "exited" and "exit " .. r.code or tostring(r.status))
    return nil
end

local roster, on_roster = {}, {}
local function add(host)
    if host and not on_roster[host] then on_roster[host] = true; roster[#roster + 1] = host end
end
for line in (plan("capability-matrix", "--hosts") or ""):gmatch("[^\n]+") do add(line:match("^(%S+)")) end
-- A host that attested once may be missing from the matrix.
for _, n in ipairs(names(ATTEST_DIR, ".md")) do if n ~= "README.md" then add(n:sub(1, -4)) end end
table.sort(roster)
if #roster == 0 then
    log.raw("fleet-heartbeat: no host in the capability matrix or " .. ATTEST_DIR .. " " .. table.concat(unread, "; "))
    verdict.emit("could-not-run:fleet-heartbeat:no-hosts", 3)
end

-- answers[host]: the tokens a blocked_by may name it by.
local answers = {}
for _, h in ipairs(roster) do answers[h] = { [h] = true } end
local current
for line in (plan("capability-matrix") or ""):gmatch("[^\n]+") do
    if starts(line, "host:") then
        current = answers[line:match("^host:(%S+)")]
        for word in line:gmatch("%S+") do
            if current and (starts(word, "kind:") or starts(word, "locus:")) then current[word] = true end
            local tier = word:match("^derived_tier:(.+)$")
            if current and tier then current["tier:" .. tier] = true end
        end
    else
        -- <class>/<lane>/<engine>: a blocker may name the class or the whole triple.
        local lane = line:match("^%s*schedulable:%s*(.-)%s*$")
        if current and lane and lane ~= "none" then
            current["schedulable:" .. lane] = true
            current["schedulable:" .. lane:match("^[^/]*")] = true
        end
    end
end

-- The packets in a status NOW. With no answer the ledger is not a source at all: an
-- immutable fragment cannot say whether its block was lifted, or its claim closed.
local function orders_now(status)
    local got = {}
    for line in (plan("query", "--status", status, "--limit", "1000000") or ""):gmatch("[^\n]+") do
        local order = line:match("^(%S+)")
        if order then got[order] = true end
    end
    return got
end
local still_blocked, still_claimed = orders_now("blocked"), orders_now("in_progress")

-- ── one pass over the ledger: who wrote, who claimed, and who blocks on whom ──
local active = {}              -- host -> { at = epoch, by = signal }
local blocked_by = {}          -- packet_id -> { ts, tokens }
local claimed_by = {}          -- packet_id -> { ts, host } of the newest status correction
local order_of = {}            -- packet_id -> order
local function scalar(line) return (line:match("^[^:]*:%s*(.-)%s*$")) end
local function bare(line) return (scalar(line):gsub('"', "")) end

local function saw(host, at, by)
    if on_roster[host] and at and at > (active[host] and active[host].at or 0) then active[host] = { at = at, by = by } end
end

local function read_activity(body)
    local ids, newest = {}, ""
    for line in body:gmatch("[^\n]+") do
        local id = line:match("^%s*agent_id:%s*[a-z0-9_]+%-(.*)$")
        if id then ids[#ids + 1] = id end
        local ts = line:match('^%s*ts:%s*"?(' .. ISO .. ")")
        if ts and ts > newest then newest = ts end
    end
    for _, id in ipairs(ids) do
        for _, h in ipairs(roster) do
            if starts(id, h .. "-") then saw(h, epoch(newest), "ledger event") end
        end
    end
end

local function read_items(body)
    local pid, by, ts, field, value, host
    local function flush()
        if not pid then return end
        if field == "blocked_by" then by = value end
        if by and by ~= "" then
            local old = blocked_by[pid]
            if not old or (ts or "") >= old.ts then blocked_by[pid] = { ts = ts or "", tokens = by } end
        end
        if field and host and ts then
            saw(host, epoch(ts), "ledger write")
            local old = claimed_by[pid]
            if field == "status" and (not old or ts >= old.ts) then claimed_by[pid] = { ts = ts, host = host } end
        end
    end
    for line in body:gmatch("[^\n]+") do
        local key = line:match("^%s*%-?%s*([%w_]+):")
        if key == "packet_id" and line:find("^%s*%-") then
            flush()
            pid, by, ts, field, value, host = scalar(line), nil, nil, nil, nil, nil
        elseif line:find("^%s*%-") then -- another list item's first key names no field here
        elseif key == "order" and pid then order_of[pid] = scalar(line)
        elseif key == "ts" then ts = bare(line)
        elseif key == "blocked_by" then by = scalar(line)
        elseif key == "field" then field = bare(line)
        elseif key == "value" and field then value = value or scalar(line)
        elseif key == "host" then host = bare(line)
        end
    end
    flush()
end

for _, n in ipairs(names(FRAGMENTS, ".yaml")) do
    local body = fs.read(FRAGMENTS .. "/" .. n)
    if body:find("agent_id:", 1, true) then read_activity(body) end
    if body:find("blocked_by", 1, true) or body:find("order:", 1, true) or body:find("field:", 1, true) then read_items(body) end
end
if fs.exists("plan/index.yaml") then read_items(fs.read("plan/index.yaml")) end

local ledger = {}              -- { order, token }, for packets blocked now
for pid, b in pairs(blocked_by) do
    local order = order_of[pid] or pid
    if still_blocked[order] then
        for tok in b.tokens:gmatch('[^%s,"%[%]]+') do ledger[#ledger + 1] = { order, tok } end
    end
end
table.sort(ledger, function(a, b) return a[1] .. " " .. a[2] < b[1] .. " " .. b[2] end)

local claims = {}              -- host -> the orders it claimed that are still in progress
for pid, c in pairs(claimed_by) do
    local order = order_of[pid] or pid
    if still_claimed[order] then
        claims[c.host] = claims[c.host] or {}
        table.insert(claims[c.host], order)
    end
end

-- ── one pass over the commits of every ref ──────────────────────────────────
do
    local r = proc.run({ argv = { "git", "log", "--all", "--since=180 days ago", "--format=%ct%x09%an <%ae>%x09%s" }, timeout_ms = 120000 })
    if r.status ~= "exited" or r.code ~= 0 or r.truncated then
        unread[#unread + 1] = "git log: " .. (r.truncated and "output cut short" or r.status == "exited" and "exit " .. r.code or tostring(r.status))
    end
    for at, author, subject in (r.stdout or ""):gmatch("(%d+)\t([^\t\n]*)\t([^\n]*)") do
        local named = subject:match("^plan%(([^)]+)%)")
        if named then saw(named, tonumber(at), "plan commit") end
        for _, h in ipairs(roster) do
            if author:find(h, 1, true) then saw(h, tonumber(at), "commit author") end
        end
    end
end

-- ── per host ────────────────────────────────────────────────────────────────
local issues = names(ISSUES, ".md")
local function open_record(host)
    for _, n in ipairs(issues) do
        if n:find(host, 1, true) then
            for line in fs.read(ISSUES .. "/" .. n):gmatch("[^\n]+") do
                if line:lower():find("^%- status:%s*blocked") then return ISSUES .. "/" .. n end
            end
        end
    end
    for _, e in ipairs(ledger) do
        if answers[host][e[2]] then return ("ledger packet %s (blocked_by: %s)"):format(e[1], e[2]) end
    end
    return nil
end

local healthy, wedged, blocked, dead, never = 0, 0, 0, 0, 0
for _, host in ipairs(roster) do
    local sign, rec, held = active[host], open_record(host), claims[host]
    local age = sign and NOW - sign.at
    local say = sign and ("%s ago (%s)"):format(human(age), sign.by) or "no signal in 180 days"
    if rec then
        blocked = blocked + 1
        say = say .. "  <-- BLOCKED (it said so): " .. rec
    elseif not sign then
        never = never + 1
    elseif age <= SILENT then
        healthy = healthy + 1
    elseif held then
        wedged = wedged + 1
        table.sort(held)
        say = say .. ("  <-- WEDGED, quiet with %d claimed row(s) still open: %s%s"):format(#held,
            table.concat(held, " ", 1, math.min(#held, 3)), #held > 3 and " ..." or "")
    else
        dead = dead + 1
        say = say .. "  <-- SILENT, nothing open (likely a dead terminal)"
    end
    out.line(("%-24s %s"):format(host, say))
end

if wedged + blocked > 0 then
    log.raw("  BLOCKED: read the record it filed; it usually names the unblock path.\n"
        .. "  WEDGED: adjudicate its worktree before a restart, or close the claim.")
end
local counts = table.concat({ healthy, wedged, blocked, dead, never }, "/")
if #unread > 0 then
    log.raw("fleet-heartbeat: not read: " .. table.concat(unread, "; "))
    verdict.emit("degraded:fleet-heartbeat:" .. counts .. ":ledger-not-read", 1)
end
verdict.ok("fleet-heartbeat", counts)
