-- @trace spec:methodology-accountability
-- common.trace — spans for Lua scripts, and the reader the report uses
-- (openspec change build-telemetry-otel).
--
--   local trace = require "common.trace"
--   local r = trace.span("build image", { ["tillandsias.image"] = "forge" }, function()
--       return do_the_work()                 -- results are returned unchanged
--   end)
--   local r = trace.run("cargo test", { argv = { "cargo", "test" } })   -- proc.run, as a span
--   trace.attr("tillandsias.cache_hit", true)   -- on the innermost open span
--
-- THE RUNNER ALREADY RECORDS ONE SPAN PER SCRIPT. This library is for the
-- phases INSIDE a script and for the children it starts: a span opened here is
-- a child of the script's span, and a process started inside it (proc.run, or
-- a nested `script run`) is a child of the span that is open when it starts.
--
-- OFF IS FREE AND SILENT. Without TILLANDSIAS_TRACE_DIR, or under a runner
-- built before the `tracing` table existed, every function here runs the work
-- and records nothing. Telemetry never changes a result, a verdict or an exit
-- code: a span that cannot be written is counted by the runner
-- (tillandsias.spans_dropped on the script's span), never raised.
--
-- ATTRIBUTE KEYS are [a-z0-9_.], at most 64 bytes; values are strings (cut at
-- 256 bytes), integers or booleans. No free text: a key names a fact from a
-- closed set (design §4), so a trace is safe to read into a report.
--
-- THE READER (read_text, read_dir, critical_path) is pure Lua over the
-- OTLP-JSON lines, shared by scripts/lua/trace-report.lua and its fixture.
local M = {}

local okh, H = pcall(function() return tracing end)
if not okh or type(H) ~= "table" then H = nil end

function M.enabled() return H ~= nil and H.enabled() end

local open = {} -- the stack of spans this script has open

function M.attr(key, value)
    local s = open[#open]
    if s then s.attrs[key] = value end
end

-- trace.span(name, attrs?, fn): run fn inside a span. fn's results are
-- returned; an error closes the span as an error and is raised again.
function M.span(name, attrs, fn)
    if fn == nil then fn, attrs = attrs, nil end
    if not M.enabled() then return fn() end
    local s = { name = name, span_id = H.new_span_id(), parent = H.current(), start_ns = H.now_ns(), attrs = {} }
    for k, v in pairs(attrs or {}) do s.attrs[k] = v end
    open[#open + 1] = s
    H.set_current(s.span_id)
    local res = table.pack(pcall(fn))
    open[#open] = nil
    H.set_current(s.parent)
    s.end_ns = H.now_ns()
    s.error = not res[1]
    H.emit(s)
    if not res[1] then error(res[2], 0) end
    return table.unpack(res, 2, res.n)
end

-- trace.run(name, opts, attrs?): proc.run(opts) as a span. The child carries
-- the span as its parent; the span carries how the child ended.
function M.run(name, opts, attrs)
    if not M.enabled() then return proc.run(opts) end
    return M.span(name, attrs, function()
        local r = proc.run(opts)
        M.attr("tillandsias.kind", "process")
        M.attr("tillandsias.status", tostring(r.status))
        if r.code ~= nil then M.attr("process.exit_code", r.code) end
        if r.wall_ms ~= nil then M.attr("tillandsias.wall_ms", r.wall_ms) end
        return r
    end)
end

-- ---------------------------------------------------------------- the reader

local function attr_value(v)
    if type(v) ~= "table" then return nil end
    if v.stringValue ~= nil then return v.stringValue end
    if v.intValue ~= nil then return tonumber(v.intValue) end
    if v.boolValue ~= nil then return v.boolValue end
    if v.doubleValue ~= nil then return v.doubleValue end
    return nil
end

local function attrs_of(list)
    local t = {}
    for _, a in ipairs(type(list) == "table" and list or {}) do
        if type(a) == "table" and type(a.key) == "string" then t[a.key] = attr_value(a.value) end
    end
    return t
end

local HEX = "^[0-9a-f]+$"

-- read_text(text, into?) -> spans, dropped. One OTLP-JSON export request per
-- line. A line that does not parse, or a span without ids and both times, is
-- COUNTED in `dropped`, never fatal and never silent.
function M.read_text(body, spans)
    spans = spans or {}
    local dropped = 0
    for _, line in ipairs(text.lines(body or "")) do
        if text.trim(line) ~= "" then
            local ok, doc = pcall(json.parse, line)
            local seen = 0
            if ok and type(doc) == "table" and type(doc.resourceSpans) == "table" then
                for _, rs in ipairs(doc.resourceSpans) do
                    local res = attrs_of(type(rs.resource) == "table" and rs.resource.attributes or nil)
                    for _, ss in ipairs(type(rs.scopeSpans) == "table" and rs.scopeSpans or {}) do
                        for _, s in ipairs(type(ss.spans) == "table" and ss.spans or {}) do
                            local a, b = tonumber(s.startTimeUnixNano), tonumber(s.endTimeUnixNano)
                            if type(s.traceId) == "string" and #s.traceId == 32 and s.traceId:find(HEX)
                                and type(s.spanId) == "string" and #s.spanId == 16 and s.spanId:find(HEX)
                                and a and b and b >= a then
                                local parent = s.parentSpanId
                                if parent == "" then parent = nil end
                                spans[#spans + 1] = {
                                    trace_id = s.traceId, span_id = s.spanId, parent = parent,
                                    name = tostring(s.name or "?"), start_ns = a, end_ns = b,
                                    ms = (b - a) / 1e6,
                                    error = type(s.status) == "table" and s.status.code == 2,
                                    attrs = attrs_of(s.attributes), resource = res,
                                }
                                seen = seen + 1
                            else
                                dropped = dropped + 1
                            end
                        end
                    end
                end
            end
            if seen == 0 and not (ok and type(doc) == "table" and type(doc.resourceSpans) == "table") then
                dropped = dropped + 1
            end
        end
    end
    return spans, dropped
end

-- read_dir(dir) -> spans, dropped, files. Every *.otlp.jsonl under dir.
function M.read_dir(dir)
    local spans, dropped, files = {}, 0, 0
    for _, p in ipairs(fs.walk(dir, { suffix = ".otlp.jsonl" })) do
        local _, d = M.read_text(fs.read(p), spans)
        dropped = dropped + d
        files = files + 1
    end
    return spans, dropped, files
end

-- roots(spans) -> the top spans of every trace, longest first. A span whose
-- parent was never recorded (a gate killed before it wrote its own span) is
-- gathered under a synthetic root named for what is missing, so the trace of
-- a gate that died is still readable.
function M.roots(spans)
    local by_id, roots, orphans = {}, {}, {}
    for _, s in ipairs(spans) do by_id[s.trace_id .. s.span_id] = s end
    for _, s in ipairs(spans) do
        if not s.parent then
            roots[#roots + 1] = s
        elseif not by_id[s.trace_id .. s.parent] then
            local k = s.trace_id .. s.parent
            local o = orphans[k]
            if not o then
                o = { trace_id = s.trace_id, span_id = s.parent, name = "(unrecorded parent)", start_ns = s.start_ns,
                      end_ns = s.end_ns, attrs = { ["tillandsias.kind"] = "unrecorded" }, resource = s.resource,
                      error = false, synthetic = true }
                orphans[k] = o
                roots[#roots + 1] = o
            end
            if s.start_ns < o.start_ns then o.start_ns = s.start_ns end
            if s.end_ns > o.end_ns then o.end_ns = s.end_ns end
        end
    end
    for _, r in ipairs(roots) do r.ms = (r.end_ns - r.start_ns) / 1e6 end
    table.sort(roots, function(a, b)
        if a.ms ~= b.ms then return a.ms > b.ms end
        return a.span_id < b.span_id
    end)
    return roots
end

-- Two clocks write one trace (the gate's shell in ms, the runner in ns), so a
-- child may end a hair after its parent. Ends within this are "at" the cursor.
local SLACK_NS = 2e6
-- A lane's next step starts when its last one ends; another lane's step that
-- ends inside this window of that moment is not the predecessor.
local LANE_NS = 250e6

-- critical_path(spans, root, descend?) -> rows, each
--   { span = <span>, ms = <wall on the path>, self = <bool> }
-- in time order. From the END of a span, walk back: the child that ended last
-- is on the path; before it, the child that ended last before IT started (the
-- same lane's, when the steps name one); and so on to the span's start. Time
-- of the span no chosen child covers is the span's own (`self = true`).
-- Children that ran beside the chosen ones are not on the path: making them
-- faster would not end the parent sooner. `descend(span)` says whether to
-- open a span's children or report it whole; the default opens everything.
function M.critical_path(spans, root, descend)
    local kids = {}
    for _, s in ipairs(spans) do
        if s.parent and s.trace_id == root.trace_id then
            local k = kids[s.parent]
            if not k then k = {}; kids[s.parent] = k end
            k[#k + 1] = s
        end
    end
    local rows = {}
    local function walk(p)
        local c = kids[p.span_id]
        if not c or (descend and not descend(p)) then
            rows[#rows + 1] = { span = p, ms = (p.end_ns - p.start_ns) / 1e6, self = false }
            return
        end
        local used, chain, covered = {}, {}, 0
        local cursor, lane = p.end_ns + SLACK_NS, nil
        while true do
            local best
            for i, k in ipairs(c) do
                if not used[i] and k.end_ns <= cursor then
                    if not best or k.end_ns > c[best].end_ns
                        or (k.end_ns == c[best].end_ns and k.span_id < c[best].span_id) then
                        best = i
                    end
                end
            end
            if not best then break end
            if lane and c[best].attrs["tillandsias.lane"] ~= lane then
                local alt
                for i, k in ipairs(c) do
                    if not used[i] and k.end_ns <= cursor and k.attrs["tillandsias.lane"] == lane
                        and c[best].end_ns - k.end_ns <= LANE_NS
                        and (not alt or k.end_ns > c[alt].end_ns) then
                        alt = i
                    end
                end
                best = alt or best
            end
            used[best] = true
            local k = c[best]
            chain[#chain + 1] = k
            covered = covered + (k.end_ns - k.start_ns)
            cursor, lane = k.start_ns + SLACK_NS, k.attrs["tillandsias.lane"]
            if k.start_ns <= p.start_ns then break end
        end
        for i = #chain, 1, -1 do walk(chain[i]) end
        local own = (p.end_ns - p.start_ns) - covered
        if own > SLACK_NS then rows[#rows + 1] = { span = p, ms = own / 1e6, self = true } end
    end
    walk(root)
    return rows
end

return M
