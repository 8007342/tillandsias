#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:766-7zqf, order:2708-itkj
-- @env PATH HOME
--
-- generate-dashboard.lua — render plan/metrics-dashboard.md (Mermaid charts of
-- the forge image's build duration, size and download size, plus a latest-build
-- table) from the per-host build-metrics JSONL. Ported from
-- scripts/generate-dashboard.sh; same output, byte for byte.
--
-- Usage: tillandsias-plan script run scripts/lua/generate-dashboard.lua -- <metrics.jsonl> <dashboard.md>
--
-- 766-7zqf: the dashboard is a COMMITTED, cross-host artifact; the telemetry is
-- per-host ephemeral cache. A host that never built the forge image has an
-- EMPTY series, and regenerating would destroy the committed history. So a
-- poorer regeneration is REFUSED (stderr, exit 0 — the refusal is the correct
-- outcome, not an error, and must never fail the calling build).
--
-- Fidelity to the .sh's shell semantics: values are the last 20 forge rows as
-- jq -r printed them (a missing duration_s/size_bytes prints `null`; the other
-- two default to 0); an empty series still counts as ONE point (`echo "" | wc -l`);
-- the MB columns are awk int($1/1024/1024), which reads `null` or an empty line
-- as 0.
--
--   ok:generate-dashboard:<n>-points            0  (written)
--   skip:generate-dashboard:no-metrics-file     0
--   skip:generate-dashboard:refused-poorer:<new><<old>   0  (history kept)
--   refused:generate-dashboard:usage            3

local METRICS, DASH = arg[1], arg[2]
if not METRICS or not DASH then verdict.emit("refused:generate-dashboard:usage", 3) end

local function read(p)
    local r = proc.run{ argv = { "cat", p }, timeout_ms = 30000 }
    if r.status == "exited" and r.code == 0 then return r.stdout or "" end
    return nil
end
local body = read(METRICS)
if not body then verdict.emit("skip:generate-dashboard:no-metrics-file", 0) end

-- jq -r's number printing: the shortest form that round-trips.
local function num(x)
    if x == math.floor(x) and math.abs(x) < 1e15 then return string.format("%d", x) end
    for p = 1, 17 do
        local s = string.format("%." .. p .. "g", x)
        if tonumber(s) == x then return s end
    end
    return string.format("%.17g", x)
end
local function show(v)
    if v == nil then return "null" end
    if type(v) == "number" then return num(v) end
    if type(v) == "boolean" then return tostring(v) end
    return tostring(v)
end

local dur, size, dl, hits = {}, {}, {}, {}
for line in (body .. "\n"):gmatch("([^\n]*)\n") do
    local ok, rec = pcall(json.parse, line)
    if ok and type(rec) == "table" and rec.image == "forge" then
        dur[#dur + 1] = show(rec.duration_s)
        size[#size + 1] = show(rec.size_bytes)
        dl[#dl + 1] = show(rec.bytes_downloaded ~= nil and rec.bytes_downloaded or 0)
        hits[#hits + 1] = show(rec.cache_hits ~= nil and rec.cache_hits or 0)
    end
end
local function last20(t)
    local out = {}
    for i = math.max(1, #t - 19), #t do out[#out + 1] = t[i] end
    return out
end
dur, size, dl, hits = last20(dur), last20(size), last20(dl), last20(hits)

local new_points = 0
for _, v in ipairs(dur) do if v:match("^%d") then new_points = new_points + 1 end end
local old_points = 0
local old = read(DASH)
if old then old_points = tonumber(old:match('x%-axis "Builds" 1 %-> (%d+)') or "0") or 0 end
if new_points < old_points then
    io.stderr:write("[generate-dashboard] REFUSED: local telemetry carries " .. new_points .. " forge build point(s) but "
        .. DASH .. " records " .. old_points .. " — regenerating would destroy committed history (766-7zqf). Keeping the richer file.\n")
    verdict.emit("skip:generate-dashboard:refused-poorer:" .. new_points .. "<" .. old_points, 0)
end

-- `echo "$X"` of an empty series is one empty line.
local function lines_of(t) if #t == 0 then return { "" } end return t end
local function mb(t)
    local out = {}
    for _, v in ipairs(lines_of(t)) do
        local n = tonumber(v:match("^%s*([-+]?%d*%.?%d+)")) or 0
        local q = n / 1024 / 1024
        out[#out + 1] = string.format("%d", q < 0 and math.ceil(q) or math.floor(q))
    end
    return out
end
local D, S, B = lines_of(dur), mb(size), mb(dl)
local H = lines_of(hits)

local out = table.concat({
    "# Forge Build Telemetry Dashboard",
    "",
    "Auto-generated metrics tracking the build performance and size of the forge image.",
    "",
    "## Build Duration Over Time",
    "",
    "```mermaid",
    "xychart-beta",
    '    title "Forge Build Duration (seconds)"',
    '    x-axis "Builds" 1 -> ' .. #D,
    '    y-axis "Seconds"',
    "    line [" .. table.concat(D, ",") .. "]",
    "```",
    "",
    "## Image Size Over Time",
    "",
    "```mermaid",
    "xychart-beta",
    '    title "Forge Image Size (MB)"',
    '    x-axis "Builds" 1 -> ' .. #S,
    '    y-axis "MB"',
    "    bar [" .. table.concat(S, ",") .. "]",
    "```",
    "",
    "## Download Size Over Time",
    "",
    "```mermaid",
    "xychart-beta",
    '    title "Forge Build Download Size (MB)"',
    '    x-axis "Builds" 1 -> ' .. #lines_of(dl),
    '    y-axis "MB"',
    "    bar [" .. table.concat(B, ",") .. "]",
    "```",
    "",
    "## Latest Build Summary",
    "",
    "| Metric | Value |",
    "|---|---|",
    "| Duration | " .. D[#D] .. "s |",
    "| Image Size | " .. S[#S] .. " MB |",
    "| Bytes Downloaded | " .. B[#B] .. " MB |",
    "| Cache Hits (steps) | " .. H[#H] .. " |",
    "",
    "*Metrics are extracted from the build metrics input via semantic distillation. \\",
    "New in this version: download-size tracking, cache-hit tracking, and canonical ImageBuildEvent sink (`$XDG_STATE_HOME/tillandsias/image-build-events.jsonl`).*",
}, "\n") .. "\n"

-- tee: the dashboard may live outside the repository (fs.write is repository-only).
local w = proc.run{ argv = { "tee", DASH }, stdin = out, timeout_ms = 30000 }
if w.status ~= "exited" or w.code ~= 0 then verdict.emit("could-not-run:generate-dashboard:unwritable:" .. DASH, 2) end
verdict.emit("ok:generate-dashboard:" .. #D .. "-points", 0)
