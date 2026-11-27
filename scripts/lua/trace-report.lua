-- @trace spec:methodology-accountability
-- @env TILLANDSIAS_TRACE_DIR
-- @read-env TILLANDSIAS_TRACE_DIR
--
-- trace-report.lua — where did one recorded gate's wall clock go?
-- (openspec change build-telemetry-otel, design §6.)
--
-- Reads the OTLP-JSON span files of ONE trace directory and prints the
-- CRITICAL PATH: the chain of steps that decided when the gate ended. With
-- steps running in a pool and in lanes, the slowest step is not always the
-- bottleneck — a step that ran beside a longer one cost the gate nothing — so
-- the ranking is of the steps ON that chain, by the wall clock each held.
--
--   trace:<trace id> root="<name>" wall=<s> spans=<n> dropped=<n> files=<n>
--   critical-path: steps=<n> wall=<s>
--      # wall_s   cpu_s  wait_s  %gate  kind        name
--      1 ...                                         (top N, default 10)
--   off-path: the largest steps that did NOT decide the gate's end (top 5)
--   ok:trace-report:top=<n>:spans=<n>:critical=<n>              exit 0
--   could-not-run:trace-report:<reason>                         exit 3
--
-- A directory with no span is a could-not-run, never an empty green: a report
-- over nothing says nothing about the gate. Lines that do not parse are
-- counted in dropped=, never fatal and never silent.
--
-- Usage: tillandsias-plan script run scripts/lua/trace-report.lua -- [--dir <dir>] [--top <n>] [--deep]
--   --dir    a trace directory (default: TILLANDSIAS_TRACE_DIR, else the one
--            target/trace/latest names — the newest gate run with TILLANDSIAS_TRACE=1)
--   --deep   open gate steps too, down to the scripts and processes inside them
--   --summary [--days <n>]   instead of one trace: count, p50, p90 and max of every gate
--            recorded under target/trace (or --dir) in the last n days (default 7), per tier
--            ok:trace-report:summary:gates=<n>
local trace = require "common.trace"

local dir, top, deep, summary, days = nil, 10, false, false, 7
local i = 1
while i <= #arg do
    local a = arg[i]
    if a == "--dir" then dir = arg[i + 1]; i = i + 1
    elseif a == "--top" then top = tonumber(arg[i + 1]) or top; i = i + 1
    elseif a == "--deep" then deep = true
    elseif a == "--summary" then summary = true
    elseif a == "--days" then days = tonumber(arg[i + 1]) or days; i = i + 1
    else verdict.could_not_run("trace-report", "usage:unknown-argument:" .. tostring(a)) end
    i = i + 1
end

-- --summary: every gate this checkout still holds a trace of, per tier. A
-- gate started by another gate (a fixture's nested one) has a parent and is
-- not counted. A gate that re-ran nothing (a memoised one) is counted apart,
-- so it cannot pull the percentiles of gates that worked down to zero.
if summary then
    local root_dir = (dir and dir ~= "") and dir or "target/trace"
    local oks, all, sdropped = pcall(trace.read_dir, root_dir)
    if not oks then verdict.could_not_run("trace-report", "unreadable:" .. root_dir .. " — " .. tostring(all)) end
    local since_ns = (time.now_ms() - days * 86400000) * 1000000
    local tiers, order, total = {}, {}, 0
    for _, s in ipairs(all) do
        if s.attrs["tillandsias.kind"] == "gate" and not s.parent and s.end_ns >= since_ns then
            local t = tostring(s.attrs["tillandsias.tier"] or "?")
            if not tiers[t] then tiers[t] = { ms = {}, hits = 0, red = 0 }; order[#order + 1] = t end
            if s.attrs["tillandsias.cache_hit"] == true then tiers[t].hits = tiers[t].hits + 1
            else tiers[t].ms[#tiers[t].ms + 1] = s.ms end
            if s.error then tiers[t].red = tiers[t].red + 1 end
            total = total + 1
        end
    end
    if total == 0 then
        verdict.could_not_run("trace-report", "no-gates:" .. root_dir .. " in the last " .. days .. "d (spans=" .. #all .. " dropped=" .. sdropped .. ") — run gates with TILLANDSIAS_TRACE=1")
    end
    table.sort(order)
    out.line("summary: window=" .. days .. "d gates=" .. total .. " dropped=" .. sdropped .. " (only the traces this checkout still holds)")
    for _, t in ipairs(order) do
        local ms = tiers[t].ms
        table.sort(ms)
        local function pct(p) if #ms == 0 then return "-" end return string.format("%.1fs", ms[math.max(1, math.ceil(p * #ms))] / 1000) end
        out.line(string.format("  tier=%s ran=%d p50=%s p90=%s max=%s cache_hits=%d red=%d", t, #ms, pct(0.5), pct(0.9), pct(1.0), tiers[t].hits, tiers[t].red))
    end
    verdict.emit("ok:trace-report:summary:gates=" .. total, 0)
end
if not dir or dir == "" then dir = env.get("TILLANDSIAS_TRACE_DIR") end
if not dir or dir == "" then
    if not fs.exists("target/trace/latest") then
        verdict.could_not_run("trace-report", "no-trace-recorded — run a gate with TILLANDSIAS_TRACE=1, or pass --dir <trace directory>")
    end
    dir = "target/trace/" .. text.trim(fs.read("target/trace/latest"))
end

local okr, spans, dropped, files = pcall(trace.read_dir, dir)
if not okr then verdict.could_not_run("trace-report", "unreadable:" .. dir .. " — " .. tostring(spans)) end
if #spans == 0 then
    verdict.could_not_run("trace-report", "no-spans:" .. dir .. " (files=" .. files .. " dropped=" .. dropped .. ")")
end

-- The gate's own span when there is one; else the longest root (a gate killed
-- before it wrote its span is the synthetic "(unrecorded parent)").
local roots = trace.roots(spans)
local root = roots[1]
for _, r in ipairs(roots) do
    if r.attrs["tillandsias.kind"] == "gate" then root = r; break end
end

local OPEN = { gate = true, phase = true, unrecorded = true }
local rows = trace.critical_path(spans, root, function(s)
    return deep or OPEN[s.attrs["tillandsias.kind"] or ""] == true
end)

local function secs(ms) return string.format("%.1f", (ms or 0) / 1000) end
local function col(v) if v == nil then return "-" end return secs(v) end
local gate_ms = (root.end_ns - root.start_ns) / 1e6
out.line(string.format('trace:%s root="%s" wall=%ss spans=%d dropped=%d files=%d host=%s tier=%s exit=%s',
    root.trace_id, root.name, secs(gate_ms), #spans, dropped, files,
    tostring((root.resource or {})["host.name"] or "?"), tostring(root.attrs["tillandsias.tier"] or "?"),
    tostring(root.attrs["process.exit_code"] or "?")))

local on_path, ranked, path_ms = {}, {}, 0
for _, r in ipairs(rows) do
    on_path[r.span.span_id] = true
    ranked[#ranked + 1] = r
    path_ms = path_ms + r.ms
end
table.sort(ranked, function(a, b)
    if a.ms ~= b.ms then return a.ms > b.ms end
    return a.span.span_id < b.span.span_id
end)
out.line(string.format("critical-path: steps=%d wall=%ss (%s; own = time a span held with no recorded child)",
    #rows, secs(path_ms), deep and "opened to the leaves" or "gate steps reported whole; --deep opens them"))
out.line("   #  wall_s   cpu_s  wait_s  %gate  kind        name")
local shown = 0
for n, r in ipairs(ranked) do
    if n > top then break end
    local s = r.span
    local kind = tostring(s.attrs["tillandsias.kind"] or "span") .. (r.self and "(own)" or "")
    -- cpu and wait describe the WHOLE span, so they are shown only for a row that is one.
    local cpu, wait = nil, nil
    if not r.self then cpu, wait = s.attrs["tillandsias.cpu_ms"], s.attrs["tillandsias.wait_ms"] end
    out.line(string.format("  %2d %7s %7s %7s %5.1f%%  %-11s %s%s", n, secs(r.ms), col(cpu), col(wait),
        gate_ms > 0 and (100 * r.ms / gate_ms) or 0, kind, s.name,
        s.attrs["tillandsias.cache_hit"] == true and " [cache hit]" or ""))
    shown = shown + 1
end

-- Largest steps that ran BESIDE the path: speeding one up alone ends the gate no sooner.
-- Only THIS gate's steps: a step of a gate some fixture started inside one of
-- them (another gate span between it and the root) is that fixture's business.
local by_id = {}
for _, s in ipairs(spans) do if s.trace_id == root.trace_id then by_id[s.span_id] = s end end
local function own_step(s)
    local p, hops = by_id[s.parent or ""], 0
    while p and hops < 64 do
        if p.span_id == root.span_id then return true end
        if p.attrs["tillandsias.kind"] == "gate" then return false end
        p, hops = by_id[p.parent or ""], hops + 1
    end
    return root.synthetic == true
end
local off = {}
for _, s in ipairs(spans) do
    if s.trace_id == root.trace_id and s.attrs["tillandsias.kind"] == "gate-step" and not on_path[s.span_id] and own_step(s) then
        off[#off + 1] = s
    end
end
table.sort(off, function(a, b)
    if a.ms ~= b.ms then return a.ms > b.ms end
    return a.span_id < b.span_id
end)
if #off > 0 then
    out.line("off-path: " .. #off .. " gate step(s) ran beside the critical path; the largest:")
    for n, s in ipairs(off) do
        if n > 5 then break end
        out.line(string.format("     %7s  %s", secs(s.ms), s.name))
    end
end
verdict.emit("ok:trace-report:top=" .. shown .. ":spans=" .. #spans .. ":critical=" .. #rows, 0)
