-- @trace order:2795-8mav, order:2791-iwvg, order:2135-z6gh, order:682-m8ek, order:737-zcj5, order:801-m9tk, order:786-kjke, order:888-miiy
--
-- common.metrics_experts — slice 1 of the cycle-metrics port (2795-8mav, R7):
-- the experts:, experts_substitution:, mcp:, mcp_outage: and expert_accuracy:
-- lines of scripts/cycle-metrics.sh, as a module the last slice (2798-sws2)
-- composes. The .sh keeps the rationale for every rule until that slice
-- deletes it; read it there. What this module adds is #1213's BOUNDED,
-- NAMED WINDOW (2135-z6gh, 351c36183): past TILLANDSIAS_EXPERT_USAGE_WINDOW_BYTES
-- (default 8 MiB) the usage figures cover the log's tail from its first whole
-- line, and each line that reports them ends ` window=tail:<bytes>`. Under the
-- cap the lines are byte-identical to the .sh's.
--
-- Logs may live outside the checkout (/tmp is a valid home), and fs.* is
-- repo-confined, so every log read goes through a child process.
--
-- Named differences from the .sh (pinned by test-cycle-metrics-experts-parity.lua):
--   D1 health=down:<csv> lists servers in byte order; the .sh lists them in awk's
--      for-in order, which is unspecified. Identical when one server is down.
--   D2 a malformed usage line is skipped when collecting tools=; jq stops at it
--      and drops every tool after it (and the legacy mcp: servers= counts those tools).
--   D3 the window (above): the .sh on trunk has no window yet.

local M = {}

local function getenv(k) local v = env.get(k); if v == nil or v == "" then return nil end; return v end

local function sh(argv, timeout)
    return proc.run{ argv = argv, timeout_ms = timeout or 30000 }
end

local function readable(p) return p ~= nil and p ~= "" and sh({ "test", "-r", p }).code == 0 end
local function nonempty(p) return p ~= nil and p ~= "" and sh({ "test", "-s", p }).code == 0 end
local function slurp(p) local r = sh({ "cat", "--", p }, 60000); return r.code == 0 and (r.stdout or "") or "" end

-- lines exactly as grep counts them: a trailing newline ends the last line, it does not start one
local function grep_lines(s)
    local out = {}
    if s == "" then return out end
    if s:sub(-1) ~= "\n" then s = s .. "\n" end
    for l in s:gmatch("([^\n]*)\n") do out[#out + 1] = l end
    return out
end

local function has(l, needle) return l:find(needle, 1, true) ~= nil end

function M.repo_root()
    local r = sh({ "git", "rev-parse", "--show-toplevel" })
    return r.code == 0 and text.trim(r.stdout or "") or ""
end

-- the resolver's checkout branch (metrics-log-path.sh: <root>/.cache/metrics/<base>)
function M.default_log(root, base)
    pcall(fs.mkdir, ".cache/metrics")
    return root .. "/.cache/metrics/" .. base
end

-- returns the text the figures are computed over, and the note the lines carry
function M.usage_window(path)
    local cap = tonumber((getenv("TILLANDSIAS_EXPERT_USAGE_WINDOW_BYTES") or ""):match("^%d+$") or "") or 8388608
    if not readable(path) then return "", "" end
    if cap > 0 then
        local w = sh({ "wc", "-c", path })
        local size = tonumber(((w.stdout or ""):match("(%d+)")) or "0") or 0
        if size > cap then
            local t = sh({ "tail", "-c", tostring(cap), path }, 60000)
            local body = (t.stdout or ""):gsub("^[^\n]*\n?", "", 1) -- tail -c lands mid-record
            return body, " window=tail:" .. cap
        end
    end
    return slurp(path), ""
end

function M.experts_lines(usage_log, body, note)
    local calls, answered, unsupported, degraded, errors = 0, 0, 0, 0, 0
    local tools, source_state = "-", "absent"
    if readable(usage_log) then
        source_state = usage_log
        local stream = {}
        local lines = grep_lines(body)
        for _, l in ipairs(lines) do if not has(l, '"server":"') then stream[#stream + 1] = l end end
        for _, l in ipairs(lines) do if has(l, '"server":"forge-plan"') then stream[#stream + 1] = l end end
        for _, l in ipairs(lines) do if has(l, '"server":"cli"') then stream[#stream + 1] = l end end
        local seen, names = {}, {}
        for _, l in ipairs(stream) do
            if l ~= "" then calls = calls + 1 end
            if has(l, '"outcome":"answered"') then answered = answered + 1 end
            if has(l, '"outcome":"unsupported"') then unsupported = unsupported + 1 end
            if has(l, '"outcome":"degraded"') then degraded = degraded + 1 end
            if has(l, '"outcome":"error"') then errors = errors + 1 end
            local ok, row = pcall(json.parse, l)
            local t = ok and type(row) == "table" and row.tool or nil
            if t ~= nil and t ~= false and t ~= json.null then
                t = tostring(t)
                if not seen[t] then seen[t] = true; names[#names + 1] = t end
            end
        end
        table.sort(names)
        if #names > 0 then tools = table.concat(names, ",") end
    end
    local graded = answered + unsupported
    local rate = graded > 0 and (answered * 100 // graded) .. "%" or "-"
    return {
        string.format("experts: calls=%d answered=%d unsupported=%d degraded=%d errors=%d answer_rate=%s tools=%s source=%s%s",
            calls, answered, unsupported, degraded, errors, rate, tools, source_state, note),
        "experts_substitution: unknown (needs the agent harness tool log; not derivable in-repo)",
    }, { calls = calls, tools = tools, source = source_state,
         answered = answered, unsupported = unsupported, degraded = degraded }
end

function M.health(health_log, root)
    local state, outages = "unprobed", 0
    if nonempty(health_log) then
        local last, any = {}, false
        for _, l in ipairs(grep_lines(slurp(health_log))) do
            if has(l, '"server":') then
                local f = {}
                for piece in (l .. '"'):gmatch('([^"]*)"') do f[#f + 1] = piece end
                local srv, st = "", ""
                for i = 1, #f do
                    if f[i] == "server" then srv = f[i + 2] or "" end
                    if f[i] == "state" then st = f[i + 2] or "" end
                end
                if srv ~= "" and st ~= "" then last[srv] = st; any = true end
            end
            if has(l, '"state":"down"') or has(l, '"state":"absent"') then outages = outages + 1 end
        end
        if any then
            local down, absent, total = {}, 0, 0
            for s, v in pairs(last) do
                total = total + 1
                if v == "down" then down[#down + 1] = s elseif v == "absent" then absent = absent + 1 end
            end
            table.sort(down)
            if #down > 0 then state = "down:" .. table.concat(down, ",")
            elseif absent == total then state = "absent"
            else state = "ok" end
        end
    end
    if state == "ok" then
        local stamp = getenv("TILLANDSIAS_MCP_SURFACE_STAMP")
        if not stamp then
            local g = sh({ "git", "rev-parse", "--absolute-git-dir" })
            stamp = (g.code == 0 and text.trim(g.stdout or "") or (root .. "/.git")) .. "/tillandsias-mcp-surface"
        end
        if sh({ "test", "-f", stamp }).code == 0 then
            local claim, epoch
            for tok in slurp(stamp):gmatch("%S+") do
                claim = claim or tok:match("^claim=(.*)$")
                epoch = epoch or tok:match("^epoch=(%d*)$")
            end
            local fresh = true
            local maxage = tonumber(getenv("TILLANDSIAS_MCP_SURFACE_MAX_AGE") or "") or 14400
            if epoch and epoch ~= "" then
                if (time.now_ms() // 1000) - tonumber(epoch) > maxage then fresh = false end
            end
            if fresh and claim == "unexposed" then state = "ok-unexposed"; outages = outages + 1 end
        end
    end
    return state, outages
end

function M.mcp_lines(body, note, ex, health_state, outages, health_log)
    local out = {}
    local lines = grep_lines(body)
    local tagged = false
    for _, l in ipairs(lines) do if has(l, '"server":"') then tagged = true; break end end
    if tagged then
        local count, names, legacy = {}, {}, 0
        for _, l in ipairs(lines) do
            if not has(l, '"server":"') then legacy = legacy + 1 end
            for s in l:gmatch('"server":"([^"]*)"') do
                if not count[s] then names[#names + 1] = s; count[s] = 0 end
                count[s] = count[s] + 1
            end
        end
        table.sort(names)
        local parts = {}
        for _, s in ipairs(names) do parts[#parts + 1] = s .. "=" .. count[s] end
        out[#out + 1] = string.format("mcp: servers=%d per_server=%s legacy_untagged=%d health=%s source=%s%s",
            #names, #parts > 0 and table.concat(parts, ";") or "-", legacy, health_state, ex.source, note)
    else
        local n = 0
        if ex.tools ~= "-" then for _ in ex.tools:gmatch("[^,]+") do n = n + 1 end end
        out[#out + 1] = string.format("mcp: servers=%d plan-expert-calls=%d other-servers=uninstrumented-see-682-m8ek health=%s source=%s%s",
            n, ex.calls, health_state, ex.source, note)
    end
    if outages > 0 then
        out[#out + 1] = string.format("mcp_outage: records=%d health=%s log=%s action=record-and-continue-see-737-zcj5",
            outages, health_state, health_log)
    end
    return out
end

-- plan binary through the shared probe (859-b2zc), never an inline chain
function M.plan_binary()
    local shell = require "common.shell"
    local r = shell.run("cycle-metrics-plan-binary", [==[
. scripts/plan-binary-probe.sh
resolve_plan_binary || true
]==], { strict = false, timeout_ms = 60000 })
    return text.trim(r.stdout or "")
end

function M.accuracy_line(no_experts)
    if getenv("TILLANDSIAS_CYCLE_METRICS_SKIP_GRADE") == "1" then
        return "expert_accuracy: skipped source=TILLANDSIAS_CYCLE_METRICS_SKIP_GRADE (fixture asked for the mcp line only)"
    end
    if no_experts then return "expert_accuracy: skipped source=--no-experts (caller asked for telemetry only)" end
    local line = "expert_accuracy: deferred source=litmus:expert-groundtruth-harness"
    local bin = M.plan_binary()
    if bin == "" then return line end
    local function result(argv, ms)
        local r = sh(argv, ms)
        local hit
        for _, l in ipairs(grep_lines(r.stdout or "")) do if l:match("^groundtruth%-result:") then hit = l end end
        return hit
    end
    local gr, src
    local sets = {}
    for _, f in ipairs(fs.list("openspec/litmus-tests/groundtruth") or {}) do
        local name = type(f) == "table" and (f.name or f.path) or f
        if tostring(name):match("%.yaml$") then sets[#sets + 1] = "openspec/litmus-tests/groundtruth/" .. tostring(name):match("([^/]+)$") end
    end
    table.sort(sets)
    if #sets > 0 then
        local argv = { bin, "grade", "--root", "." }
        for _, s in ipairs(sets) do argv[#argv + 1] = s end
        gr = result(argv, 60000)
    end
    if not gr then gr = result({ bin, "grade", "--root", "." }, 30000); src = "groundtruth-rung1" else src = "groundtruth-all-sets" end
    if not gr then return line end
    local gp, gt = tonumber(gr:match("pass=(%d+)")), tonumber(gr:match("total=(%d+)"))
    local gs = tonumber(gr:match("skipped=(%d+)") or "0") or 0
    local gse = gr:match("skipped_engines=(%S+)")
    if gp and gt and gt > 0 then
        local graded = gt - gs
        -- 2797-6bei: the .sh's verdict reads THIS graded when the harness ran
        M.graded_override = graded
        if graded > 0 then
            line = string.format("expert_accuracy: pass=%d graded=%d total=%d rate=%d%% source=%s", gp, graded, gt, gp * 100 // graded, src)
        else
            line = string.format("expert_accuracy: pass=0 graded=0 total=%d rate=n/a source=%s", gt, src)
        end
        if gs > 0 then
            line = line .. " skipped=" .. gs .. (gse and (" skipped_engines=" .. gse) or "") .. " NOT-EXERCISED-ON-THIS-HOST"
        end
    end
    return line
end

-- every slice-1 line, in the .sh's order
function M.lines(opts)
    opts = opts or {}
    local root = M.repo_root()
    local usage = getenv("TILLANDSIAS_EXPERT_USAGE_LOG") or M.default_log(root, "forge-expert-usage.jsonl")
    local body, note = M.usage_window(usage)
    local out, ex = M.experts_lines(usage, body, note)
    local health_log = getenv("TILLANDSIAS_EXPERT_HEALTH_LOG") or M.default_log(root, "forge-expert-health.jsonl")
    local st, outages = M.health(health_log, root)
    for _, l in ipairs(M.mcp_lines(body, note, ex, st, outages, health_log)) do out[#out + 1] = l end
    M.graded_override = nil
    out[#out + 1] = M.accuracy_line(opts.no_experts)
    -- 2797-6bei: the verdict's inputs, as the .sh holds them when it reaches
    -- the verdict (graded: answered + unsupported, unless the harness graded)
    M.stats = { calls = ex.calls, answered = ex.answered, degraded = ex.degraded,
                graded = M.graded_override or (ex.answered + ex.unsupported) }
    return out
end

return M
