-- @trace order:856-s56y, order:864-t4nq, order:864-w7rc, order:872-c9nd, order:872-k4pv, order:1196-5hva, order:2901-25p5
-- @env PATH HOME TILLANDSIAS_HEARTBEAT_SILENT_MINS TILLANDSIAS_PLAN_BIN TILLANDSIAS_SCRIPT_RUNNER_BIN
--
-- fleet-heartbeat.lua — each host's liveness, telling a DEAD terminal from a host
-- that is alive and failing every cycle. (Port of scripts/fleet-heartbeat.sh.)
--
-- The bucket names are instructions:
--   healthy  attested within the window                     nothing to do
--   WEDGED   no attestation, but recent activity            adjudicate its worktree
--   BLOCKED  no attestation, and it filed what is wrong     read that record
--   dead     no attestation, no activity, no record         restart it
--   never    has never attested
-- A dirty-start refusal never attests, so attestation age alone calls a wedged host
-- "silent": yoga read that way for ten hours on 2026-08-24 while it pushed a record
-- of its own wedge.
--
-- Two orderings matter:
--   * a host that still COMMITS is asked for its record before it is called WEDGED;
--     filing what blocked you is itself a commit (1196-5hva);
--   * a host that ATTESTS keeps its healthy bucket, with its open record beside it:
--     a wedge once "ended" when a fresh clone destroyed the work (872-c9nd).
--
-- ACTIVITY is the later of two signals: a commit by that name, and a ledger event
-- whose agent_id declares it. Git authorship is incidental: one host never matched
-- it, so it could only ever read dead (872-k4pv). The declared identity is
-- <platform>-<workstation>-<backend>-<timestamp>, so the host is what follows
-- exactly one component.
--
-- AN OPEN RECORD is a plan/issues/*<host>*.md with `- Status: blocked`, or a ledger
-- packet whose `blocked_by:` names the host or a capability it answers to (kind:,
-- locus:, tier:, schedulable:, from the capability matrix). Both token kinds count
-- (operator, 2026-09-15); a token nobody answers to matches nothing. The fragment
-- only attributes: whether the packet is STILL blocked is asked of the folded ledger.
--
-- Output: one line per host, then
--   ok:fleet-heartbeat:<healthy>/<wedged>/<blocked>/<dead>/<never>
--   degraded:fleet-heartbeat:<the same counts>:ledger-not-read      (exit 1)
--       the blocked set or the matrix could not be read, so a host that filed its
--       blocker in the ledger may read WEDGED or dead above
--   could-not-run:fleet-heartbeat:no-hosts                          (exit 3)
--
-- Usage: tillandsias-plan script run scripts/lua/fleet-heartbeat.lua

local fixture = require "common.fixture"
local ATTEST_DIR, ISSUES, FRAGMENTS = "plan/mo-full-attestations.d", "plan/issues", "plan/index.d"
local SILENT = (tonumber(env.get("TILLANDSIAS_HEARTBEAT_SILENT_MINS") or "") or 360) * 60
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
-- A host missing from the matrix may still have attested.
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

-- The packets blocked NOW. With no answer the ledger is not a source at all: an
-- immutable fragment cannot say whether its block was lifted.
local still_blocked = {}
for line in (plan("query", "--status", "blocked", "--limit", "1000000") or ""):gmatch("[^\n]+") do
    local order = line:match("^(%S+)")
    if order then still_blocked[order] = true end
end

-- ── one pass over the ledger: who declared activity, and who blocks on whom ──
local declared = {}            -- host -> newest ts it declared
local blocked_by = {}          -- packet_id -> { ts, tokens }
local order_of = {}            -- packet_id -> order
local function scalar(line) return (line:match("^[^:]*:%s*(.-)%s*$")) end

local function read_activity(body)
    local hosts, newest = {}, ""
    for line in body:gmatch("[^\n]+") do
        local id = line:match("^%s*agent_id:%s*[a-z0-9_]+%-(.*)$")
        if id then hosts[#hosts + 1] = id end
        local ts = line:match('^%s*ts:%s*"?(' .. ISO .. ")")
        if ts and ts > newest then newest = ts end
    end
    if newest == "" then return end
    for _, id in ipairs(hosts) do
        for _, h in ipairs(roster) do
            if starts(id, h .. "-") and newest > (declared[h] or "") then declared[h] = newest end
        end
    end
end

local function read_blockers(body)
    local pid, by, ts, is_field
    local function flush()
        if pid and by and by ~= "" then
            local old = blocked_by[pid]
            if not old or (ts or "") >= old.ts then blocked_by[pid] = { ts = ts or "", tokens = by } end
        end
    end
    for line in body:gmatch("[^\n]+") do
        local key = line:match("^%s*%-?%s*([%w_]+):")
        if key == "packet_id" and line:find("^%s*%-") then
            flush()
            pid, by, ts, is_field = scalar(line), nil, nil, false
        elseif line:find("^%s*%-") then -- another list item's first key names no field here
        elseif key == "order" and pid then order_of[pid] = scalar(line)
        elseif key == "ts" then ts = scalar(line):gsub('"', "")
        elseif key == "blocked_by" then by = scalar(line)
        elseif key == "field" then is_field = scalar(line):gsub('"', "") == "blocked_by"
        elseif key == "value" and is_field then by = scalar(line); is_field = false
        end
    end
    flush()
end

for _, n in ipairs(names(FRAGMENTS, ".yaml")) do
    local body = fs.read(FRAGMENTS .. "/" .. n)
    if body:find("agent_id:", 1, true) then read_activity(body) end
    if body:find("blocked_by", 1, true) or body:find("order:", 1, true) then read_blockers(body) end
end
if fs.exists("plan/index.yaml") then read_blockers(fs.read("plan/index.yaml")) end

local ledger = {}              -- { order, token }, for packets blocked now
for pid, b in pairs(blocked_by) do
    local order = order_of[pid] or pid
    if still_blocked[order] then
        for tok in b.tokens:gmatch('[^%s,"%[%]]+') do ledger[#ledger + 1] = { order, tok } end
    end
end
table.sort(ledger, function(a, b) return a[1] .. " " .. a[2] < b[1] .. " " .. b[2] end)

-- ── per host ────────────────────────────────────────────────────────────────
local function last_attested(host)
    local path, newest = ATTEST_DIR .. "/" .. host .. ".md", ""
    if not fs.exists(path) then return nil end
    for line in fs.read(path):gmatch("[^\n]+") do
        local ts = line:match("^## (" .. ISO .. ")")
        if ts and ts > newest then newest = ts end
    end
    return epoch(newest)
end

local function last_active(host)
    local r = proc.run({ argv = { "git", "log", "--all", "--author=" .. host, "-1", "--format=%ct" }, timeout_ms = 120000 })
    local commit = r.code == 0 and tonumber(((r.stdout or ""):match("^%d+"))) or nil
    local event = epoch(declared[host])
    if commit and event then return math.max(commit, event) end
    return commit or event
end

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

local healthy, wedged, blocked, dead, never, stale_record = 0, 0, 0, 0, 0, 0
for _, host in ipairs(roster) do
    local attested, active = last_attested(host), last_active(host)
    local a_age, c_age = attested and NOW - attested, active and NOW - active
    local recent = c_age and c_age < SILENT
    local say
    if not a_age then
        never = never + 1
        say = recent and "NEVER ATTESTED but active " .. human(c_age) .. " ago  <-- ALIVE, NOT ATTESTING"
            or "NEVER ATTESTED, no recent commits"
    else
        local rec = open_record(host)
        if a_age <= SILENT then
            healthy = healthy + 1
            say = human(a_age)
            if rec then
                stale_record = stale_record + 1
                say = say .. "  <-- attesting, but its own blocker is still OPEN: " .. rec
            end
        elseif recent and c_age < a_age then
            say = "attested " .. human(a_age) .. " ago BUT ACTIVE " .. human(c_age) .. " ago  <-- "
            if rec then
                blocked = blocked + 1
                say = say .. "BLOCKED, alive and failing (it said so): " .. rec
            else
                wedged = wedged + 1
                say = say .. "WEDGED, alive and failing"
            end
        elseif rec then
            blocked = blocked + 1
            say = human(a_age) .. "  <-- BLOCKED (it said so): " .. rec
        else
            dead = dead + 1
            say = human(a_age) .. "  <-- SILENT, no activity either (likely a dead terminal)"
        end
    end
    out.line(("%-24s %s"):format(host, say))
end

if stale_record > 0 then
    log.raw("  A host can ATTEST and still be blocked: its record outlives the symptom.\n"
        .. "  Either close the record or say why the block persists (872-c9nd).")
end
if wedged + blocked > 0 then
    log.raw("  A WEDGED or BLOCKED host needs its WORKTREE adjudicated, not a restart.\n"
        .. "  Read the record it filed about itself; it usually names the unblock path.")
end
local counts = table.concat({ healthy, wedged, blocked, dead, never }, "/")
if #unread > 0 then
    log.raw("fleet-heartbeat: the ledger was not consulted for blockers: " .. table.concat(unread, "; "))
    verdict.emit("degraded:fleet-heartbeat:" .. counts .. ":ledger-not-read", 1)
end
verdict.ok("fleet-heartbeat", counts)
