#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2685-8mn5
-- @env CONTEXT_BUDGET_DIR
--
-- check-context-budget.lua — C1 of the context-metering lane: a RATCHET on what
-- the tool schemas cost per forwarded turn.
--
-- Reads every *.dump.json under openspec/groundtruth/context/ (or
-- CONTEXT_BUDGET_DIR) plus budget.json there. A dump is a router meter dump
-- ({chars, schema_chars, model, body}, the OPENCODE_ROUTER_METER_DUMP grammar
-- that scripts/lua/context-meter.lua reads) wrapped with a provenance block:
--   provenance: {host, release, profile, date, meter_version, synthetic}
--
-- Rules:
--   * every provenance field is present, else refused (a number with no origin
--     is not a measurement);
--   * a real dump (synthetic=false) carries body; its schema_chars is
--     recounted as the router does (JSON.stringify(tools).length, UTF-16
--     units) and a mismatch refuses;
--   * any dump whose schema_chars exceeds floor_schema_chars is a violation:
--     the schemas GREW. Lower the floor in budget.json when they shrink.
--
-- Output: one `budget: <file> profile=<p> schema_chars=<n> to-target=<n>` per
-- dump, then
--   ok:context-budget:<n>-dumps:max=<m>:floor=<f>:to-target=<m-target>   0
--   violation:context-budget:grew:<file>:<n>>floor=<f>                   1
--   refused:context-budget:<why>                                         3
--   could-not-run:context-budget:<why>                                   2

local DIR = env.get("CONTEXT_BUDGET_DIR") or ""
if DIR == "" then DIR = "openspec/groundtruth/context" end

local function cat(p)
    local r = proc.run{ argv = { "cat", p }, timeout_ms = 10000 }
    if r.status ~= "exited" or r.code ~= 0 then return nil end
    return r.stdout or ""
end
local function parse(p)
    local body = cat(p)
    if not body then return nil, "unreadable" end
    local ok, v = pcall(json.parse, body)
    if not ok or type(v) ~= "table" then return nil, "not-json" end
    return v
end
-- JS String.length: UTF-16 code units (same as context-meter.lua).
local function js_len(s)
    local _, cont = s:gsub("[\128-\191]", "")
    local _, astral = s:gsub("[\240-\247]", "")
    return #s - cont + astral
end

local budget, berr = parse(DIR .. "/budget.json")
if not budget then verdict.emit("could-not-run:context-budget:budget-json-" .. berr, 2) end
local FLOOR, TARGET = tonumber(budget.floor_schema_chars), tonumber(budget.target_schema_chars)
if not FLOOR or not TARGET then verdict.emit("refused:context-budget:budget-json-fields", 3) end

local ls = proc.run{ argv = { "ls", DIR }, timeout_ms = 10000 }
if ls.status ~= "exited" or ls.code ~= 0 then verdict.emit("could-not-run:context-budget:no-dir", 2) end
local files = {}
for _, f in ipairs(text.lines(ls.stdout or "")) do
    if f:find("%.dump%.json$") then files[#files + 1] = f end
end
table.sort(files)
if #files == 0 then verdict.emit("refused:context-budget:no-dumps", 3) end

local PROV = { "host", "release", "profile", "date", "meter_version" }
local max = 0
for _, f in ipairs(files) do
    local d, err = parse(DIR .. "/" .. f)
    if not d then verdict.emit("refused:context-budget:" .. err .. ":" .. f, 3) end
    local p = d.provenance
    if type(p) ~= "table" or type(p.synthetic) ~= "boolean" then
        verdict.emit("refused:context-budget:no-provenance:" .. f, 3)
    end
    for _, k in ipairs(PROV) do
        if type(p[k]) ~= "string" or p[k] == "" then
            verdict.emit("refused:context-budget:no-provenance-" .. k .. ":" .. f, 3)
        end
    end
    local n = tonumber(d.schema_chars)
    if not n then verdict.emit("refused:context-budget:no-schema-chars:" .. f, 3) end
    if not p.synthetic then
        if type(d.body) ~= "table" then verdict.emit("refused:context-budget:real-dump-without-body:" .. f, 3) end
        local tools = d.body.tools
        local recount = (type(tools) == "table" and #tools > 0) and js_len(json.encode(tools)) or 2
        if recount ~= n then
            verdict.emit("refused:context-budget:recount-drift:" .. f .. ":" .. n .. "~=" .. recount, 3)
        end
    end
    print(string.format("budget: %s profile=%s schema_chars=%d to-target=%d%s",
        f, p.profile, n, n - TARGET, p.synthetic and " synthetic" or ""))
    if n > FLOOR then
        verdict.emit(string.format("violation:context-budget:grew:%s:%d>floor=%d", f, n, FLOOR), 1)
    end
    if n > max then max = n end
end

verdict.emit(string.format("ok:context-budget:%d-dumps:max=%d:floor=%d:to-target=%d",
    #files, max, FLOOR, max - TARGET), 0)
