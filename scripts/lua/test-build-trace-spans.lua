-- @env PATH HOME TMPDIR XDG_RUNTIME_DIR TOOLBOX_PATH container CARGO_TARGET_DIR TILLANDSIAS_HOST_KIND TILLANDSIAS_SKIP_TOOLBOX TILLANDSIAS_SHARED_TARGET_HELD TILLANDSIAS_SHARED_TARGET
-- @trace spec:methodology-accountability
--
-- test-build-trace-spans.lua — the build's OTel-shaped spans, end to end
-- (openspec change build-telemetry-otel). Real runner, real `build.sh
-- --gate-steps` over a scratch root, real report.
--
--   1 a script run under TILLANDSIAS_TRACE_DIR writes ONE span for itself, in the
--     trace and under the parent TILLANDSIAS_TRACE_PARENT names
--   2 CONTROL without TILLANDSIAS_TRACE_DIR the same run writes nothing
--   3 common.trace: a span opened in the script is a child of the script's span,
--     a process started inside it is handed that span as its parent, an error
--     closes the span as an error and still reaches the verdict
--   4 a traced gate writes its own span, one per step, and a Lua step's runner
--     span hangs under that step's span, all in one trace
--   5 CONTROL an untraced gate over the same root writes no span file
--   6 the report ranks the CRITICAL PATH: of two lanes it names the steps that
--     decided the end, and lists the longest step, which ran beside them, as off-path
--   7 a trace directory with no span is could-not-run (exit 3), never an empty ok
--   8 a line that does not parse is counted in dropped= and the report still answers
--
-- RUN AGAINST THE PRE-FIX CODE (2026-11-27, the runner and build.sh hooks
-- reverted, this file and the library kept): arms 1, 3 and 4 FAIL (spans=0).
-- Arms 6-8 exercise the report and the reader, which the pre-fix tree does not
-- have at all; 2, 5 and 7 are the controls.
--
-- Usage: tillandsias-plan script run scripts/lua/test-build-trace-spans.lua
-- Verdict: ok:build-trace-spans:<n> arms | violation:build-trace-spans:<n>-failed
local fixture = require "common.fixture"
local trace = require "common.trace"
local T = fixture.new("build-trace-spans")
local ROOT, SH = fixture.repo_root(), fixture.posix_shell()
local PLAN = fixture.plan_binary()
if PLAN == "" then T:skip("no-validator") end

local TRACE_ID, PARENT = "0af7651916cd43dd8448eb211c80319c", "b7ad6b7169203331"
local UNSET = { "TILLANDSIAS_TRACE*" }
local W = T:scratch()

local function read(rel)
    local spans, dropped = {}, 0
    if fs.exists(rel) then spans, dropped = trace.read_text(fs.read(rel)) end
    return spans, dropped
end
local function find(spans, pred)
    for _, s in ipairs(spans) do if pred(s) then return s end end
    return nil
end
local function script(name, body, tdir)
    fs.write(W.rel .. "/" .. name .. ".lua", "-- @trace spec:methodology-accountability\n" .. body .. "\n")
    local e = {}
    if tdir then
        e.TILLANDSIAS_TRACE_DIR = W.abs .. "/" .. tdir
        e.TILLANDSIAS_TRACE_PARENT = "00-" .. TRACE_ID .. "-" .. PARENT .. "-01"
    end
    return T:run{ PLAN, "script", "run", W.abs .. "/" .. name .. ".lua", cwd = ROOT, env = e, env_unset = UNSET, timeout_ms = 60000 }
end

-- ARM 1
local r = script("one", 'verdict.emit("ok:one", 0)', "t1")
local spans = read(W.rel .. "/t1/script.otlp.jsonl")
local s = spans[1]
T:arm("1 a traced run writes one span for itself, in the trace, under the given parent",
    r.code == 0 and #spans == 1 and s.trace_id == TRACE_ID and s.parent == PARENT
        and s.attrs["tillandsias.kind"] == "script-run" and s.attrs["tillandsias.script"] == "one"
        and s.attrs["tillandsias.verdict"] == "ok" and s.attrs["process.exit_code"] == 0 and not s.error,
    "rc=" .. tostring(r.code) .. " spans=" .. #spans .. " " .. tostring(r.stderr))

-- ARM 2. Counted around this run alone, so the control does not lean on arm 1.
local before = #fs.walk(W.rel, { suffix = ".otlp.jsonl" })
r = script("off", 'local trace = require "common.trace"\nlocal v = trace.span("x", function() return 7 end)\nverdict.emit("ok:off:" .. v .. ":" .. tostring(trace.enabled()), 0)', nil)
local stray = fs.walk(W.rel, { suffix = ".otlp.jsonl" })
T:arm("2 CONTROL without TILLANDSIAS_TRACE_DIR nothing is written and the work still runs",
    r.code == 0 and text.contains(r.stdout or "", "ok:off:7:false") and #stray == before,
    "rc=" .. tostring(r.code) .. " out=" .. tostring(r.stdout) .. " files=" .. #stray)

-- ARM 3
r = script("nest", table.concat({
    'local trace = require "common.trace"',
    'local seen = trace.span("outer", { ["tillandsias.kind"] = "phase" }, function()',
    '    return tracing.traceparent()',
    'end)',
    'out.line("handed=" .. tostring(seen))',
    'local ok, err = pcall(trace.span, "broken", function() error("boom", 0) end)',
    'verdict.emit((ok and "ok" or "violation") .. ":nest:" .. tostring(err), ok and 0 or 1)',
}, "\n"), "t3")
spans = read(W.rel .. "/t3/script.otlp.jsonl")
local root = find(spans, function(x) return x.attrs["tillandsias.kind"] == "script-run" end)
local outer = find(spans, function(x) return x.name == "outer" end)
local broken = find(spans, function(x) return x.name == "broken" end)
T:arm("3 a library span is the script span's child, hands itself to children, and an error marks it and is raised",
    r.code == 1 and text.contains(r.stdout or "", "violation:nest:boom") and root ~= nil and outer ~= nil and broken ~= nil
        and outer.parent == root.span_id and broken.parent == root.span_id and broken.error and not outer.error
        and root.error and text.contains(r.stdout or "", "handed=00-" .. TRACE_ID .. "-" .. outer.span_id .. "-01"),
    "rc=" .. tostring(r.code) .. " spans=" .. #spans .. " out=" .. tostring(r.stdout) .. tostring(r.stderr))

-- ARMS 4 and 5: a real gate over a scratch root. On Windows build.sh re-execs
-- into the builder distro, whose own gate runs this.
if SH ~= "bash" then
    out.line("skip: 4-5 build-sh-re-execs-into-wsl")
else
    local G = T:scratch("gate")
    fs.mkdir(G.rel .. "/scripts/gate-steps.d"); fs.mkdir(G.rel .. "/scripts/lua")
    fs.write(G.rel .. "/scripts/a.sh", 'echo "ok:a"\n')
    fs.write(G.rel .. "/scripts/lua/b.lua", '-- @trace spec:methodology-accountability\nverdict.emit("ok:b", 0)\n')
    fs.write(G.rel .. "/scripts/gate-steps.d/100-a.step", 'STEP_DESC="a"\nSTEP_SCRIPT="scripts/a.sh"\n')
    fs.write(G.rel .. "/scripts/gate-steps.d/200-b.step", 'STEP_DESC="b"\nSTEP_LUA="scripts/lua/b.lua"\n')
    local function gate(tdir)
        local e = fixture.gate_inherit({ TILLANDSIAS_GATE_STEP_JOBS = "1" })
        for _, k in ipairs{ "PATH", "HOME", "TMPDIR", "XDG_RUNTIME_DIR", "TILLANDSIAS_HOST_KIND" } do
            local v = env.get(k)
            if v and v ~= "" then e[k] = v end
        end
        if tdir then e.TILLANDSIAS_TRACE_DIR = W.abs .. "/" .. tdir end
        return T:run{ SH, ROOT .. "/build.sh", "--gate-steps", G.abs, cwd = ROOT, env = e, env_unset = UNSET, stdin = "", timeout_ms = 300000 }
    end
    r = gate("t4")
    local gs = read(W.rel .. "/t4/gate.otlp.jsonl")
    local ss = read(W.rel .. "/t4/script.otlp.jsonl")
    local g = find(gs, function(x) return x.attrs["tillandsias.kind"] == "gate" end)
    local a = find(gs, function(x) return x.attrs["tillandsias.step"] == "100-a.step" end)
    local b = find(gs, function(x) return x.attrs["tillandsias.step"] == "200-b.step" end)
    local bs = find(ss, function(x) return x.attrs["tillandsias.script"] == "b" end)
    T:arm("4 a traced gate writes its span, one per step, and the Lua step's runner span under the step's",
        r.code == 0 and g ~= nil and a ~= nil and b ~= nil and bs ~= nil and g.parent == nil
            and g.attrs["tillandsias.tier"] == "gate-steps" and g.attrs["process.exit_code"] == 0
            and a.attrs["tillandsias.runner"] == "bash" and b.attrs["tillandsias.runner"] == "lua"
            and a.attrs["tillandsias.cache_hit"] == false and a.attrs["tillandsias.wall_ms"] ~= nil
            and bs.parent == b.span_id and bs.trace_id == g.trace_id and a.trace_id == g.trace_id
            and a.span_id ~= b.span_id and a.start_ns >= g.start_ns and b.end_ns <= g.end_ns,
        "rc=" .. tostring(r.code) .. " gate-spans=" .. #gs .. " script-spans=" .. #ss .. "\n" .. tostring(r.stdout) .. tostring(r.stderr))
    r = gate(nil)
    T:arm("5 CONTROL an untraced gate over the same root writes no span file",
        r.code == 0 and not fs.exists(W.rel .. "/t5/gate.otlp.jsonl") and #fs.walk(G.rel, { suffix = ".otlp.jsonl" }) == 0,
        "rc=" .. tostring(r.code))
end

-- ARMS 6-8: the report over recorded files. Times are offsets from a fixed
-- base inside the file; nothing is compared with the clock.
local BASE = 1700000000
local function line(id, parent, name, t0_ms, t1_ms, attrs)
    local a = {}
    for k, v in pairs(attrs) do a[#a + 1] = { key = k, value = { stringValue = v } } end
    table.sort(a, function(x, y) return x.key < y.key end)
    local sp = { traceId = TRACE_ID, spanId = id, name = name, kind = 1,
        startTimeUnixNano = string.format("%d%03d000000", BASE + t0_ms // 1000, t0_ms % 1000),
        endTimeUnixNano = string.format("%d%03d000000", BASE + t1_ms // 1000, t1_ms % 1000),
        attributes = a, status = { code = 1 } }
    if parent then sp.parentSpanId = parent end
    return json.encode({ resourceSpans = { { resource = { attributes = { { key = "host.name", value = { stringValue = "fixture" } } } },
        scopeSpans = { { scope = { name = "fixture" }, spans = { sp } } } } } })
end
local function step(id, name, lane, t0, t1)
    return line(id, "00000000000000f1", "gate-step " .. name, t0, t1,
        { ["tillandsias.kind"] = "gate-step", ["tillandsias.step"] = name, ["tillandsias.lane"] = lane })
end
local recorded = table.concat({
    line("00000000000000e1", nil, "gate check", 0, 100000, { ["tillandsias.kind"] = "gate", ["tillandsias.tier"] = "check" }),
    line("00000000000000f1", "00000000000000e1", "the lanes", 0, 100000, { ["tillandsias.kind"] = "phase" }),
    step("00000000000000a1", "110-first.step", "cargo", 0, 60000),
    step("00000000000000a2", "120-second.step", "cargo", 60050, 100000),
    step("00000000000000a3", "130-longest.step", "podman", 0, 90000),
    step("00000000000000a4", "140-after.step", "podman", 90000, 95000),
}, "\n") .. "\n"
fs.mkdir(W.rel .. "/t6"); fs.write(W.rel .. "/t6/gate.otlp.jsonl", recorded)
local function report(dir)
    local x = T:run{ PLAN, "script", "run", ROOT .. "/scripts/lua/trace-report.lua", "--", "--dir", W.rel .. "/" .. dir,
        cwd = ROOT, env_unset = UNSET, timeout_ms = 60000 }
    return x, (x.stdout or "") .. (x.stderr or "")
end
local o
r, o = report("t6")
local first = o:match("\n%s+1%s+[^\n]*")
local second = o:match("\n%s+2%s+[^\n]*")
local offpath = o:match("off%-path:.*") or ""
local crit = o:match("critical%-path:(.-)off%-path:") or o
T:arm("6 the report ranks the steps that decided the end, and the longest step is off-path",
    r.code == 0 and first ~= nil and second ~= nil and text.contains(first, "110-first.step") and text.contains(first, "60.0")
        and text.contains(second, "120-second.step") and text.contains(offpath, "130-longest.step")
        and not text.contains(crit, "130-longest.step")
        and text.contains(o, "ok:trace-report:top=") and text.contains(o, "spans=6 dropped=0"),
    "rc=" .. tostring(r.code) .. "\n" .. o)

-- ARM 7
fs.mkdir(W.rel .. "/t7"); fs.write(W.rel .. "/t7/gate.otlp.jsonl", "\n")
r, o = report("t7")
T:arm("7 a trace directory with no span is could-not-run, never an empty ok",
    r.code == 3 and text.contains(o, "could-not-run:trace-report") and text.contains(o, "no-spans") and not text.contains(o, "ok:trace-report"),
    "rc=" .. tostring(r.code) .. "\n" .. o)

-- ARM 8
fs.mkdir(W.rel .. "/t8"); fs.write(W.rel .. "/t8/gate.otlp.jsonl", recorded .. '{"resourceSpans":[{"scopeSp\n')
r, o = report("t8")
T:arm("8 a line that does not parse is counted, and the report still answers",
    r.code == 0 and text.contains(o, "spans=6 dropped=1") and text.contains(o, "110-first.step"),
    "rc=" .. tostring(r.code) .. "\n" .. o)

T:finish()
