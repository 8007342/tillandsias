-- @trace order:2797-6bei, order:2791-iwvg, order:1001-q3zf, order:1074-96z9, order:721-nyev, order:769-aqpc, order:1004-j4p4, order:2624-tclu, order:902-j49y
--
-- common.metrics_recurrence — slice 3 of the cycle-metrics port (2797-6bei, R7):
-- the repeat:, recur:, skippable:, plan:, repo: and verdict: lines of
-- scripts/cycle-metrics.sh, as a module the last slice (2798-sws2) composes.
-- The .sh keeps the rationale for every rule until that slice deletes it.
--
-- repeat:/recur:/skippable: are the .sh's single jq program over the timing
-- log, ported rule for rule: rows kept when duration_ms is a number in
-- [0, 86400000) and ts parses as %Y-%m-%dT%H:%M:%SZ (an optional fraction is
-- dropped); step keys sanitised (control, whitespace, comma -> `_`; a literal
-- `:runs=` -> `_runs=`; empty -> `-`); floor/round as jq's; ties broken by the
-- step name in byte order, which is jq's codepoint order for these keys.
--
-- Logs may live outside the checkout, so every read goes through a child.
--
-- Named differences from the .sh (pinned by test-cycle-metrics-recurrence-parity.lua):
--   Q1 plan: the .sh's `plan check` / `plan ready` append two rows to the expert
--      usage log (the binary logs its own CLI calls); the Lua runs them with that
--      log at /dev/null, so reading metrics is not counted as expert usage. The
--      printed lines are identical; only the side effect differs.
--   Otherwise none for well-formed timestamps. The .sh's jq-missing branches
--   (`:unreadable`, `:unwindowable`) cannot occur here: this module never
--   shells out to jq, and its clock always round-trips.

local flow = require "common.metrics_flow"

local M = {}

local function getenv(k) local v = env.get(k); if v == nil or v == "" then return nil end; return v end
local function sh(argv, timeout, cwd, envt) return proc.run{ argv = argv, timeout_ms = timeout or 30000, cwd = cwd, env = envt } end
-- The plan binary appends its own CLI calls to the expert usage log. Reading the
-- plan for this report is not expert usage, so those children log nowhere.
local QUIET = { TILLANDSIAS_EXPERT_USAGE_LOG = "/dev/null" }
local function slurp(p) local r = sh({ "cat", "--", p }, 60000); return r.code == 0 and (r.stdout or "") or "" end

-- JSON null: json.parse yields a userdata that does NOT compare equal to
-- json.null in this runtime (measured 2026-12-11), so a null step rendered as
-- "null" and `exit: null` counted as a failure, where jq's `//` treats both as
-- missing. Any userdata here is the parser's null.
local function is_null(v) return v == nil or v == json.null or type(v) == "userdata" end
local function jround(x) if x >= 0 then return math.floor(x + 0.5) else return -math.floor(-x + 0.5) end end

local function jtostring(v)
    if is_null(v) then return "null" end
    if type(v) == "number" then return flow.jqnum(v) end
    if type(v) == "boolean" then return tostring(v) end
    if type(v) == "string" then return v end
    return json.encode(v)
end

-- a knob normalised exactly as the .sh does: non-numeric or more than nine
-- digits is the default; leading zeros dropped
local function knob(v, default)
    if v == nil or not v:match("^%d+$") or #v > 9 then return default end
    return tonumber(v)
end

-- days since 1970-01-01 for a proleptic Gregorian date (Howard Hinnant's algorithm)
local function days_from_civil(y, m, d)
    if m <= 2 then y = y - 1 end
    local era = (y >= 0 and y or y - 399) // 400
    local yoe = y - era * 400
    local mp = (m + 9) % 12
    local doy = (153 * mp + 2) // 5 + d - 1
    local doe = yoe * 365 + yoe // 4 - yoe // 100 + doy
    return era * 146097 + doe - 719468
end

local MDAYS = { 31, 29, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 }
-- `sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601?`: seconds since the epoch, or nil
local function iso_epoch(s)
    if type(s) ~= "string" then return nil end
    s = s:gsub("%.%d+Z$", "Z")
    local y, mo, d, h, mi, se = s:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)T(%d%d):(%d%d):(%d%d)Z$")
    if not y then return nil end
    y, mo, d, h, mi, se = tonumber(y), tonumber(mo), tonumber(d), tonumber(h), tonumber(mi), tonumber(se)
    if mo < 1 or mo > 12 or d < 1 or d > MDAYS[mo] or h > 23 or mi > 59 or se > 60 then return nil end
    return days_from_civil(y, mo, d) * 86400 + h * 3600 + mi * 60 + se
end

local function sanitise(s) return (s:gsub("[%c%s,]", "_")) end

-- the knobs, flag over env over default, as the .sh resolves them
function M.knobs(argv)
    local k = {
        cycle_start = getenv("TILLANDSIAS_CYCLE_START_TS") or "",
        days = getenv("TILLANDSIAS_RECUR_WINDOW_DAYS") or "7",
        min_runs = getenv("TILLANDSIAS_SKIP_MIN_RUNS") or "5",
        floor_ms = getenv("TILLANDSIAS_SKIP_FLOOR_MS") or "2000",
        since = "",
    }
    local a = argv or {}
    local i = 1
    while i <= #a do
        local x = a[i]
        if x == "--cycle-start" then if a[i + 1] then i = i + 1; k.cycle_start = a[i] end
        elseif x:match("^%-%-cycle%-start=") then k.cycle_start = x:sub(15)
        elseif x == "--recur-window-days" then if a[i + 1] then i = i + 1; k.days = a[i] end
        elseif x:match("^%-%-recur%-window%-days=") then k.days = x:sub(21)
        elseif x == "--experts-only" or x == "--no-experts" or x == "--no-repo-scan" then -- flags, not a ref
        elseif k.since == "" then k.since = x end
        i = i + 1
    end
    k.days = knob(k.days, 7)
    k.min_runs = knob(k.min_runs, 5)
    k.floor_ms = knob(k.floor_ms, 2000)
    return k
end

-- repeat:, recur:, skippable: over the timing log
function M.recurrence_lines(log, k, now)
    local source = "absent"
    local text_ = ""
    if log and sh({ "test", "-f", log }).code == 0 and sh({ "test", "-r", log }).code == 0 then
        source = log
        text_ = slurp(log)
    end
    now = now or (time.now_ms() // 1000)
    local rows = {}
    if text_ ~= "" then
        if text_:sub(-1) ~= "\n" then text_ = text_ .. "\n" end
        for l in text_:gmatch("([^\n]*)\n") do
            local ok, o = pcall(json.parse, l)
            if ok and type(o) == "table" and o ~= json.null and #o == 0 then
                local d = o.duration_ms
                if type(d) == "number" and d >= 0 and d < 86400000 then
                    local t = iso_epoch(jtostring(o.ts))
                    if t then
                        -- `.step // "-"`: null and false are both missing to jq
                        local raw = (is_null(o.step) or o.step == false) and "-" or jtostring(o.step)
                        local s = sanitise(raw):gsub(":runs=", "_runs=")
                        if s == "" then s = "-" end
                        local ex = o.exit
                        if is_null(ex) or ex == false then ex = 0 end
                        rows[#rows + 1] = { t = t, s = s, d = d, fail = jtostring(ex) ~= "0" }
                    end
                end
            end
        end
    end
    local cs = k.cycle_start
    local cslabel = sanitise(cs)
    local cstart = cs ~= "" and iso_epoch(cs) or nil
    local unparsed = cs ~= "" and cstart == nil
    local rstart = cstart or (now - 10800)
    local rwin = cs == "" and "3h" or (unparsed and ("since=" .. cslabel .. ":unparsed") or ("since=" .. cslabel))
    local wstart = now - k.days * 86400

    local function group(sel)
        local by, keys = {}, {}
        for _, r in ipairs(rows) do
            if sel(r) then
                local g = by[r.s]
                if not g then g = { s = r.s, n = 0, total = 0, fails = 0 }; by[r.s] = g; keys[#keys + 1] = g end
                g.n = g.n + 1; g.total = g.total + r.d
                if r.fail then g.fails = g.fails + 1 end
            end
        end
        return keys
    end
    local rep = unparsed and {} or group(function(r) return r.t >= rstart end)
    table.sort(rep, function(a, b) if a.n ~= b.n then return a.n > b.n end return a.s < b.s end)
    local nw = 0
    for _, r in ipairs(rows) do if r.t >= wstart then nw = nw + 1 end end
    local agg = group(function(r) return r.t >= wstart end)
    for _, g in ipairs(agg) do
        g.total = math.floor(g.total)
        g.avg = g.total // g.n
        g.fail_pct = jround(g.fails * 100 / g.n)
    end
    local rec, skip = {}, {}
    for _, g in ipairs(agg) do
        if g.n >= 2 then rec[#rec + 1] = g end
        if g.n >= k.min_runs and g.avg >= k.floor_ms and (g.fails == 0 or g.fails == g.n) then
            g.saved = g.total - g.avg
            skip[#skip + 1] = g
        end
    end
    table.sort(rec, function(a, b) if a.total ~= b.total then return a.total > b.total end return a.s < b.s end)
    table.sort(skip, function(a, b) if a.saved ~= b.saved then return a.saved > b.saved end return a.s < b.s end)
    local function top3(t, fmt)
        if #t == 0 then return "-" end
        local p = {}
        for i = 1, math.min(3, #t) do p[#p + 1] = fmt(t[i]) end
        return table.concat(p, ",")
    end
    local I = math.tointeger
    local repeat_line = string.format("window=%s steps=%d top3=%s", rwin, #rep,
        top3(rep, function(g) return g.s .. "=" .. g.n end))
    local recur_line = string.format("window=%dd runs=%d steps=%d top3=%s", k.days, nw, #rec,
        top3(rec, function(g) return string.format("%s:runs=%d:total_ms=%d:avg_ms=%d:fail_pct=%d", g.s, g.n, I(g.total), I(g.avg), I(g.fail_pct)) end))
    local skip_line = string.format("candidates=%d floor_ms=%d min_runs=%d top3=%s", #skip, k.floor_ms, k.min_runs,
        top3(skip, function(g) return string.format("%s:runs=%d:avg_ms=%d:fail_pct=%d:saved_ms_upper=%d", g.s, g.n, I(g.avg), I(g.fail_pct), I(g.saved)) end))
    return {
        string.format("repeat: %s source=%s", repeat_line, source),
        string.format("recur: %s source=%s", recur_line, source),
        string.format("skippable: window=%dd %s source=%s", k.days, skip_line, source),
    }
end

-- plan: (721-nyev: the binary is resolved by execution, by the probe)
function M.plan_line(plan, root)
    local packets, ready = "-", "-"
    if plan ~= "" then
        local bin = plan:match("^%./") and (root .. "/" .. plan:sub(3)) or plan
        local chk = sh({ bin, "check" }, 120000, root, QUIET)
        local last = ""
        for l in ((chk.stdout or "") .. "\n"):gmatch("([^\n]*)\n") do if l ~= "" then last = l end end
        if last:match("^ok:") and last:find("packets", 1, true) then
            local n = last:match("ok: (%d*) packets")
            packets = (n == nil or n == "") and "-" or n
        end
        local r = sh({ bin, "ready" }, 120000, root, QUIET)
        local n = 0
        for l in ((r.stdout or "") .. "\n"):gmatch("([^\n]*)\n") do if l ~= "" then n = n + 1 end end
        ready = tostring(n)
    end
    return string.format("plan: packets=%s ready=%s plan_bin=%s", packets, ready, plan ~= "" and plan or "absent")
end

-- repo: (769-aqpc first-parent commits; 1004-j4p4 / 2624-tclu traces from the Lua gate)
function M.repo_fields(root, plan, since)
    local worktree = "unknown"
    if sh({ "git", "-C", root, "rev-parse", "--git-dir" }).code == 0 then
        local st = sh({ "git", "-C", root, "status", "--porcelain" }, 60000)
        worktree = text.trim(st.stdout or "") == "" and "clean" or "dirty"
    end
    local commits = "-"
    if since ~= "" and sh({ "git", "-C", root, "rev-parse", "--verify", since }).code == 0 then
        local c = sh({ "git", "-C", root, "rev-list", "--count", "--first-parent", since .. "..HEAD" })
        commits = c.code == 0 and text.trim(c.stdout or "") or "-"
    end
    local traces
    local probe = root .. "/scripts/lua/trace-coverage.lua"
    local bin = plan:match("^%./") and (root .. "/" .. plan:sub(3)) or plan
    if getenv("TILLANDSIAS_CYCLE_METRICS_SKIP_TRACES") == "1" then
        traces = "skipped:source=TILLANDSIAS_CYCLE_METRICS_SKIP_TRACES"
    elseif sh({ "test", "-f", probe }).code ~= 0 then
        traces = "unavailable:probe-missing:scripts/lua/trace-coverage.lua"
    elseif bin == "" then
        traces = "unavailable:no-plan-binary"
    else
        local r = sh({ bin, "script", "run", probe, "--", "--gate", "--root", root }, 300000, root)
        if r.code == 0 then
            traces = (r.stdout or ""):find("ok:ghost-trace-gate", 1, true) and "current" or "unavailable:probe-verdict-unrecognised"
        elseif r.code == 1 then
            traces = "stale"
        else
            traces = "unavailable:probe-exit-" .. tostring(r.code)
        end
    end
    return worktree, commits, traces
end

-- verdict: named reasons only (902-j49y: `calls > 0` guards the answered-nothing arm)
function M.verdict_line(worktree, traces, st)
    local v = "ok:nothing-flagged"
    if worktree == "dirty" then v = "attention:worktree-dirty"
    elseif traces == "stale" then v = "attention:ghost-trace-gate-red"
    elseif traces:match("^unavailable:") then v = "attention:traces-probe-" .. traces:sub(13)
    elseif st.degraded > 0 then v = "attention:experts-degraded-" .. st.degraded .. "-calls-could-not-run"
    elseif st.calls > 0 and st.graded > 0 and st.answered == 0 then v = "attention:expert-answered-nothing-check-base-branch"
    elseif st.calls == 0 then v = "attention:experts-never-called" end
    return "verdict: " .. v
end

-- every slice-3 line, in the .sh's order. opts: root, plan, argv, stats (from
-- common.metrics_experts after its lines ran), timing_log
function M.lines(opts)
    opts = opts or {}
    local root = opts.root
    local k = M.knobs(opts.argv)
    local out = M.recurrence_lines(opts.timing_log, k)
    out[#out + 1] = M.plan_line(opts.plan or "", root)
    local worktree, commits, traces = M.repo_fields(root, opts.plan or "", k.since)
    out[#out + 1] = string.format("repo: commits_this_cycle=%s worktree=%s traces=%s", commits, worktree, traces)
    out[#out + 1] = M.verdict_line(worktree, traces, opts.stats or { calls = 0, answered = 0, degraded = 0, graded = 0 })
    return out
end

return M
