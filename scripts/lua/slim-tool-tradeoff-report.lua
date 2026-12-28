#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2930-frvk, order:2916-irmp, order:2886-qv5i, order:2935-w5e4, order:2938-qxq6, spec:inference-policy-router
-- @env HOME XDG_STATE_HOME LOCALAPPDATA STT_LOG STT_CUTOFF STT_FORMAT STT_JSON STT_PROFILE STT_NO_GIT GIT_CEILING_DIRECTORIES
-- @read-env STT_LOG
--
-- slim-tool-tradeoff-report.lua — BEFORE/AFTER view of the windows-small
-- (slim-8k) tool trade-off of #2510 (order 2916-irmp): Router LemonadeLocal got
-- task and lost bash/edit/write, the other local agents lost task, glob/grep
-- were denied, forge-slim-facts.md was shortened, experts_retrieve was kept.
-- Operator via coordinator 2026-12-17: "keep close track of it, so we can see
-- before and after. We'll want to fine tune that later on."  READ-ONLY.
--
-- Input: router.decision spans (crates/tillandsias-metrics/src/curated.rs
-- ROUTER_DECISION), one JSON object per line, from
--   * the tray's curated digest <state>/metrics-digest/curated-<YYYY-MM-DD>.jsonl
--     (the router sends to OPENCODE_ROUTER_METRICS_SOCKET, the tray admits and
--     appends; <state> is $XDG_STATE_HOME/tillandsias, else
--     ~/.local/state/tillandsias, else %LOCALAPPDATA%/tillandsias/logs), or
--   * a forge's local NDJSON (OPENCODE_ROUTER_DECISION_FILE), or a fixture.
-- STT_LOG = a file or a directory of *.jsonl, comma-separated; default the digest.
-- Other kinds and unparsable lines are skipped (and counted).
--
-- Split: STT_CUTOFF = ISO UTC (2026-12-17T18:00:00Z) or epoch ms. Default: the
-- committer time of the commit landing #2510 on HEAD (land-train 1b2102b0e,
-- found by git log -E --grep '[(,]#2510[,)]'); not on
-- HEAD and no STT_CUTOFF: could-not-run. A span is placed by ts_ms (2891-v9mr);
-- without ts_ms, by its digest file's day when that day is wholly before/after
-- the cutoff, else "undated".
--
-- Groups: period (before|after|undated) x profile x agent. agent is the span's
-- agent kind (2930-frvk: orchestrator|worker|full|chat|other, read off the
-- offered tools); spans recorded before 2930-frvk have none and group as "-".
-- Only chat/delegate/cloud lanes are agent turns (expert and embed are the
-- Local Experts answering). STT_PROFILE keeps one profile.
--
-- Columns (n/a = the field was not recorded on any span of the group; it is
-- never shown as 0):
--   spans            agent turns in the group
--   tasks            distinct conv (task id, 2930-frvk)
--   turns_per_task   turns that carry conv / tasks
--   task_success     tasks whose last turn (by ts_ms) has outcome ok / tasks
--   turn_ok          spans with outcome ok / spans (outcome is always recorded)
--   refusals         spans with outcome busy or fit_fail (the router refused the turn)
--   tool_fail        tool_args_valid=false / spans carrying tool_args_valid (2917-tgbj)
--   repeated_call    repeated_call=true / spans carrying repeated_call (2917-tgbj)
--   delegations      sum of task_calls (2930-frvk)
--   experts_calls    sum of experts_calls (2930-frvk)
--   tool_calls       sum of tool_calls (2930-frvk)
--   cold_refused     spans whose cold-load guard refused a model (2935-w5e4)
--   classifier_absent spans that took CODE unasked, the classifier not resident (2935-w5e4)
--   retried          spans with attempt > 1 (2935-w5e4)
--   (these three are only sent when they happened, so they are n/a for a group
--   with no span carrying prefix_stable/prefix_common_bytes (2938-qxq6, landed
--   with them), i.e. recorded before the router could say so)
-- The call counts are the PREVIOUS assistant message's (one turn late), so a
-- task's last turn's calls, if any, are not counted.
--
-- Provenance (2886-qv5i): Model:/Lane: commit trailers (#2500, 2887-mgyj) on
-- HEAD, counted before/after the cutoff; only Lane: local|cloud|mixed counts
-- (Lane: full|train is the landing queue's lane, not provenance). Its telemetry
-- join (design slice 3) is design-only, so commits are not joined to spans.
-- STT_NO_GIT=1 skips git entirely (needs STT_CUTOFF).
--
-- Output: a TSV table (header first) and a provenance line; STT_FORMAT=json
-- prints the JSON instead; STT_JSON=<path> also writes the JSON there.
-- Usage: STT_LOG=<file|dir> [STT_CUTOFF=<iso|ms>] tillandsias-plan script run scripts/lua/slim-tool-tradeoff-report.lua
-- Verdict: ok:slim-tool-tradeoff-report:<groups> groups spans=<n> cutoff=<iso>
--          could-not-run:slim-tool-tradeoff-report:<why>

local NAME = "slim-tool-tradeoff-report"
local NA = "n/a"
local fixture = require("common.fixture")
local ROOT = fixture.repo_root()

local function nonempty(s) return s ~= nil and s ~= "" end

-- days since 1970-01-01 of a civil date (Howard Hinnant's algorithm)
local function days_from_civil(y, m, d)
    y = (m <= 2) and (y - 1) or y
    local era = (y >= 0 and y or y - 399) // 400
    local yoe = y - era * 400
    local mp = (m + 9) % 12
    local doy = (153 * mp + 2) // 5 + d - 1
    local doe = yoe * 365 + yoe // 4 - yoe // 100 + doy
    return era * 146097 + doe - 719468
end
local function iso_to_ms(s)
    local y, mo, d, h, mi, se = tostring(s):match("^(%d%d%d%d)%-(%d%d)%-(%d%d)[Tt ](%d%d):(%d%d):(%d%d)")
    if not y then
        y, mo, d = tostring(s):match("^(%d%d%d%d)%-(%d%d)%-(%d%d)$")
        if not y then return nil end
        h, mi, se = 0, 0, 0
    end
    return ((days_from_civil(tonumber(y), tonumber(mo), tonumber(d)) * 24 + tonumber(h)) * 60 + tonumber(mi)) * 60000 + tonumber(se) * 1000
end
local function ms_to_iso(ms)
    local s = ms // 1000
    local z = s // 86400 + 719468
    local era = (z >= 0 and z or z - 146096) // 146097
    local doe = z - era * 146097
    local yoe = (doe - doe // 1460 + doe // 36524 - doe // 146096) // 365
    local doy = doe - (365 * yoe + yoe // 4 - yoe // 100)
    local mp = (5 * doy + 2) // 153
    local d = doy - (153 * mp + 2) // 5 + 1
    local m = mp < 10 and mp + 3 or mp - 9
    local y = yoe + era * 400 + (m <= 2 and 1 or 0)
    local r = s % 86400
    return string.format("%04d-%02d-%02dT%02d:%02d:%02dZ", y, m, d, r // 3600, (r % 3600) // 60, r % 60)
end

local function git(args)
    local argv = { "git", "-C", ROOT }
    for _, a in ipairs(args) do argv[#argv + 1] = a end
    local ceiling = env.get("GIT_CEILING_DIRECTORIES")
    if not nonempty(ceiling) then ceiling = fixture.plain_path(ROOT .. "/..") end
    return proc.run({ argv = argv, env = { GIT_CEILING_DIRECTORIES = ceiling }, timeout_ms = 60000 })
end
local use_git = env.get("STT_NO_GIT") ~= "1"

-- cutoff
local cutoff_src, cutoff = env.get("STT_CUTOFF"), nil
if nonempty(cutoff_src) then
    cutoff = cutoff_src:match("^%d+$") and tonumber(cutoff_src) or iso_to_ms(cutoff_src)
    if not cutoff then verdict.could_not_run(NAME, "bad STT_CUTOFF (" .. cutoff_src .. "): ISO UTC like 2026-12-17T18:00:00Z, or epoch ms") end
    cutoff_src = "STT_CUTOFF"
elseif use_git then
    local r = git({ "log", "-1", "--format=%ct %h", "-E", "--grep=[(,]#2510[,)]", "HEAD" })
    local ct, sha = (r.stdout or ""):match("^(%d+) (%x+)")
    if r.code ~= 0 or not ct then
        verdict.could_not_run(NAME, "#2510 (2916-irmp) is not on HEAD yet: pass STT_CUTOFF=<ISO UTC or epoch ms>")
    end
    cutoff, cutoff_src = tonumber(ct) * 1000, "#2510 " .. sha
else
    verdict.could_not_run(NAME, "STT_NO_GIT=1 needs STT_CUTOFF=<ISO UTC or epoch ms>")
end

-- inputs
local function default_digest()
    local x = env.get("XDG_STATE_HOME")
    if nonempty(x) then return x .. "/tillandsias/metrics-digest" end
    local la = env.get("LOCALAPPDATA")
    if nonempty(la) then return la .. "/tillandsias/logs/metrics-digest" end
    return (env.get("HOME") or "~") .. "/.local/state/tillandsias/metrics-digest"
end
local sources = env.get("STT_LOG")
if not nonempty(sources) then sources = default_digest() end
-- The script sandbox's fs reaches the repository only; the digest lives in the
-- state dir, so a path outside the repo is listed and read through ls/cat.
local function list_dir(p)
    local ok, names = pcall(fs.list, p)
    if ok then return names end
    local r = proc.run({ argv = { "ls", "-1", p }, timeout_ms = 30000 })
    return r.code == 0 and text.lines(r.stdout or "") or nil
end
local function is_file(p)
    local ok, yes = pcall(fs.exists, p)
    if ok then return yes end
    return proc.run({ argv = { "test", "-f", p }, timeout_ms = 30000 }).code == 0
end
local function read_file(p)
    local ok, body = pcall(fs.read, p)
    if ok then return true, body end
    local r = proc.run({ argv = { "cat", p }, timeout_ms = 60000 })
    return r.code == 0, r.stdout
end
local files = {}
for p in sources:gmatch("[^,]+") do
    p = text.trim(p)
    local names = list_dir(p)
    if type(names) == "table" and #names > 0 then
        table.sort(names)
        for _, n in ipairs(names) do
            local base = tostring(n):match("[^/\\]+$") or n
            if base:match("%.jsonl$") or base:match("%.ndjson$") then
                files[#files + 1] = tostring(n):find("[/\\]") and n or (p .. "/" .. n)
            end
        end
    elseif is_file(p) then
        files[#files + 1] = p
    end
end
if #files == 0 then verdict.could_not_run(NAME, "no router.decision log at " .. sources .. " (set STT_LOG to a digest dir, a forge's OPENCODE_ROUTER_DECISION_FILE, or a fixture)") end

local AGENT_LANE = { chat = true, delegate = true, cloud = true }
local groups, order, skipped, total = {}, {}, 0, 0
local function group(period, profile, agent)
    local k = period .. "\t" .. profile .. "\t" .. agent
    local g = groups[k]
    if not g then
        g = { period = period, profile = profile, agent = agent, spans = 0, ok = 0, refusals = 0,
            tav_n = 0, tav_bad = 0, rep_n = 0, rep_yes = 0, conv_turns = 0, convs = {},
            task_n = 0, task_sum = 0, exp_n = 0, exp_sum = 0, tc_n = 0, tc_sum = 0,
            new_n = 0, cold = 0, cls_absent = 0, retried = 0 }
        groups[k] = g; order[#order + 1] = k
    end
    return g
end
local want_profile = env.get("STT_PROFILE")
for _, f in ipairs(files) do
    local day = tostring(f):match("curated%-(%d%d%d%d%-%d%d%-%d%d)%.jsonl$")
    local day0 = day and iso_to_ms(day)
    local okr, body = read_file(f)
    for _, l in ipairs(okr and text.lines(body) or {}) do
        local ok, e = pcall(json.parse, l)
        if not ok or type(e) ~= "table" then
            if text.trim(l) ~= "" then skipped = skipped + 1 end
        elseif e.kind == "router.decision" and AGENT_LANE[e.lane or "chat"]
            and (not nonempty(want_profile) or e.profile == want_profile) then
            total = total + 1
            local t = tonumber(e.ts_ms)
            local period
            if t then period = t < cutoff and "before" or "after"
            elseif day0 and day0 + 86400000 <= cutoff then period = "before"
            elseif day0 and day0 >= cutoff then period = "after"
            else period = "undated" end
            local g = group(period, tostring(e.profile or "-"), tostring(e.agent or "-"))
            g.spans = g.spans + 1
            if e.outcome == "ok" then g.ok = g.ok + 1 end
            if e.outcome == "busy" or e.outcome == "fit_fail" then g.refusals = g.refusals + 1 end
            if type(e.tool_args_valid) == "boolean" then
                g.tav_n = g.tav_n + 1
                if e.tool_args_valid == false then g.tav_bad = g.tav_bad + 1 end
            end
            if type(e.repeated_call) == "boolean" then
                g.rep_n = g.rep_n + 1
                if e.repeated_call then g.rep_yes = g.rep_yes + 1 end
            end
            for _, p in ipairs({ { "task_calls", "task" }, { "experts_calls", "exp" }, { "tool_calls", "tc" } }) do
                local v = tonumber(e[p[1]])
                if v then g[p[2] .. "_n"] = g[p[2] .. "_n"] + 1; g[p[2] .. "_sum"] = g[p[2] .. "_sum"] + v end
            end
            if e.prefix_stable ~= nil or e.prefix_common_bytes ~= nil or e.attempt ~= nil then g.new_n = g.new_n + 1 end
            if e.cold_refused ~= nil then g.cold = g.cold + 1 end
            if e.classifier_absent == true then g.cls_absent = g.cls_absent + 1 end
            if (tonumber(e.attempt) or 1) > 1 then g.retried = g.retried + 1 end
            if type(e.conv) == "string" then
                g.conv_turns = g.conv_turns + 1
                local c = g.convs[e.conv]
                if not c or (t or 0) >= c.t then g.convs[e.conv] = { t = t or 0, ok = e.outcome == "ok" } end
            end
        elseif not ok then skipped = skipped + 1 end
    end
end

local PERIOD_RANK = { before = 1, after = 2, undated = 3 }
table.sort(order, function(a, b)
    local ga, gb = groups[a], groups[b]
    if ga.profile ~= gb.profile then return ga.profile < gb.profile end
    if ga.agent ~= gb.agent then return ga.agent < gb.agent end
    return PERIOD_RANK[ga.period] < PERIOD_RANK[gb.period]
end)

local function ratio(a, n) return n > 0 and string.format("%d/%d", a, n) or NA end
local function per(a, n) return n > 0 and string.format("%.2f", a / n) or NA end
local function sum(s, n) return n > 0 and s or NA end
local COLS = { "period", "profile", "agent", "spans", "tasks", "turns_per_task", "task_success", "turn_ok",
    "refusals", "tool_fail", "repeated_call", "delegations", "experts_calls", "tool_calls",
    "cold_refused", "classifier_absent", "retried" }
local rows = {}
for _, k in ipairs(order) do
    local g = groups[k]
    local tasks, succ = 0, 0
    for _, c in pairs(g.convs) do tasks = tasks + 1; if c.ok then succ = succ + 1 end end
    rows[#rows + 1] = { period = g.period, profile = g.profile, agent = g.agent, spans = g.spans,
        tasks = tasks > 0 and tasks or NA, turns_per_task = per(g.conv_turns, tasks), task_success = ratio(succ, tasks),
        turn_ok = ratio(g.ok, g.spans), refusals = g.refusals, tool_fail = ratio(g.tav_bad, g.tav_n),
        repeated_call = ratio(g.rep_yes, g.rep_n), delegations = sum(g.task_sum, g.task_n),
        experts_calls = sum(g.exp_sum, g.exp_n), tool_calls = sum(g.tc_sum, g.tc_n),
        cold_refused = sum(g.cold, g.new_n), classifier_absent = sum(g.cls_absent, g.new_n), retried = sum(g.retried, g.new_n) }
end

-- provenance: Model:/Lane: trailers before/after the cutoff
local prov = { implemented = "Model:/Lane: trailers (#2500, 2887-mgyj); telemetry join design-only (2886-qv5i slice 3)" }
if use_git then
    local r = git({ "log", "--format=%ct%x09%(trailers:key=Model,valueonly,separator=%x2C)%x09%(trailers:key=Lane,valueonly,separator=%x2C)", "HEAD" })
    if r.code == 0 then
        local c = { before = { commits = 0, local_ = 0, cloud = 0, mixed = 0 }, after = { commits = 0, local_ = 0, cloud = 0, mixed = 0 } }
        for _, l in ipairs(text.lines(r.stdout or "")) do
            local ct, model, lane = l:match("^(%d+)\t([^\t]*)\t?(.*)$")
            if ct and model ~= "" then
                local b = c[tonumber(ct) * 1000 < cutoff and "before" or "after"]
                b.commits = b.commits + 1
                for v in (lane or ""):gmatch("[^,]+") do
                    v = text.trim(v)
                    if v == "local" then b.local_ = b.local_ + 1 elseif v == "cloud" then b.cloud = b.cloud + 1 elseif v == "mixed" then b.mixed = b.mixed + 1 end
                end
            end
        end
        for _, p in ipairs({ "before", "after" }) do
            local b = c[p]
            prov[p] = b.commits > 0 and { model_commits = b.commits, lane_local = b.local_, lane_cloud = b.cloud, lane_mixed = b.mixed }
                or (NA .. " (no Model: trailer recorded)")
        end
    else
        prov.before, prov.after = NA .. " (git log failed)", NA .. " (git log failed)"
    end
else
    prov.before, prov.after = NA .. " (STT_NO_GIT)", NA .. " (STT_NO_GIT)"
end

local notes = {
    "n/a = not recorded on any span of the group: agent, tasks, turns_per_task, task_success, delegations, experts_calls and tool_calls are recorded from 2930-frvk on; tool_fail and repeated_call from 2917-tgbj on; cold_refused, classifier_absent and retried from 2935-w5e4/2938-qxq6 on",
    "call counts are the previous assistant message's (one turn late)",
}
local before_spans = 0
for _, r in ipairs(rows) do if r.period == "before" then before_spans = before_spans + r.spans end end
if before_spans < 30 then notes[#notes + 1] = "thin BEFORE baseline: " .. before_spans .. " span(s) before the cutoff" end

local report = { cutoff = ms_to_iso(cutoff), cutoff_source = cutoff_src, sources = files, spans = total,
    skipped_lines = skipped, columns = COLS, rows = rows, provenance = prov, notes = notes }
local encoded = json.encode(report)
if nonempty(env.get("STT_JSON")) then fs.write(env.get("STT_JSON"), encoded .. "\n") end
if env.get("STT_FORMAT") == "json" then
    out.line(encoded)
else
    out.line("# cutoff " .. report.cutoff .. " (" .. cutoff_src .. "); spans " .. total .. "; skipped lines " .. skipped)
    out.line(table.concat(COLS, "\t"))
    for _, r in ipairs(rows) do
        local cells = {}
        for i, c in ipairs(COLS) do cells[i] = tostring(r[c]) end
        out.line(table.concat(cells, "\t"))
    end
    local function pv(v) return type(v) == "table" and json.encode(v) or tostring(v) end
    out.line("# provenance before=" .. pv(prov.before) .. " after=" .. pv(prov.after))
    for _, n in ipairs(notes) do out.line("# " .. n) end
end
verdict.emit("ok:" .. NAME .. ":" .. #rows .. " groups spans=" .. total .. " cutoff=" .. report.cutoff, 0)
