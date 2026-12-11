-- @trace order:2796-cetj, order:2803-4h9j, order:2791-iwvg, order:682-epud, order:682-emvg, order:1119-6wn6
--
-- common.metrics_flow — slice 2 of the cycle-metrics port (2796-cetj, R7): the
-- flow:, timing:, centicolon:, tokens:, token_recur: and token_max: lines of
-- scripts/cycle-metrics.sh, as a module the last slice (2798-sws2) composes.
-- The .sh keeps the rationale for every rule until that slice deletes it.
--
-- Logs may live outside the checkout, so every read goes through a child.
--
-- Named differences from the .sh (pinned by test-cycle-metrics-flow-parity.lua):
--   T1 token_recur: top3 breaks a tie in total tokens by label, byte order; the
--      .sh takes whichever label awk's for-in visits first (unspecified order).

local M = {}

local function getenv(k) local v = env.get(k); if v == nil or v == "" then return nil end; return v end
local function sh(argv, timeout) return proc.run{ argv = argv, timeout_ms = timeout or 30000 } end
local function exists(p, flag) return p ~= nil and p ~= "" and sh({ "test", flag, p }).code == 0 end
local function slurp(p) local r = sh({ "cat", "--", p }, 60000); return r.code == 0 and (r.stdout or "") or "" end

local function records(s)
    local out = {}
    if s == "" then return out end
    if s:sub(-1) ~= "\n" then s = s .. "\n" end
    for l in s:gmatch("([^\n]*)\n") do out[#out + 1] = l end
    return out
end

local function is_null(v) return v == nil or v == json.null end
local function is_num(v) return type(v) == "number" end

-- jq 1.8 number output: integers plainly, otherwise the shortest text that reads back
-- to the same double, with an upper-case exponent
function M.jqnum(x)
    if math.type(x) == "integer" then return tostring(x) end
    if x == math.floor(x) and math.abs(x) < 1e17 then return string.format("%d", x) end
    local s
    for p = 1, 17 do
        s = string.format("%." .. p .. "g", x)
        if tonumber(s) == x then break end
    end
    s = s:gsub("e%+0*(%d)", "E+%1"):gsub("e%-0*(%d)", "E-%1")
    return s
end

local function jround(x) if x >= 0 then return math.floor(x + 0.5) else return -math.floor(-x + 0.5) end end

-- `fromjson?` per line, then keep the objects
local function objects(text_)
    local out = {}
    for _, l in ipairs(records(text_)) do
        local ok, v = pcall(json.parse, l)
        if ok and type(v) == "table" and v ~= json.null and #v == 0 then out[#out + 1] = v end
    end
    return out
end

-- the recur window in days, normalised exactly as the .sh does
function M.window_days(argv)
    local v = getenv("TILLANDSIAS_RECUR_WINDOW_DAYS") or "7"
    for i, a in ipairs(argv or {}) do
        if a == "--recur-window-days" and argv[i + 1] then v = argv[i + 1] end
        local eq = a:match("^%-%-recur%-window%-days=(.*)$"); if eq then v = eq end
    end
    if not v:match("^%d+$") or #v > 9 then v = "7" end
    return tonumber(v)
end

function M.flow_line(log)
    local cycles, ac, am, ov, src = "0", "-", "-", "-", "absent"
    if exists(log, "-r") then
        src = log
        local r = objects(slurp(log))
        local n = #r
        if n > 0 then
            local c, m, bad = 0, 0, false
            for _, o in ipairs(r) do
                local cv = (is_null(o.completed) or o.completed == false) and 0 or o.completed
                local mv = (is_null(o.commits) or o.commits == false) and 0 or o.commits
                if not is_num(cv) or not is_num(mv) then bad = true; break end
                c = c + cv; m = m + mv
            end
            if not bad then
                cycles = tostring(n)
                ac = M.jqnum(jround((c / n) * 100) / 100)
                am = M.jqnum(jround((m / n) * 100) / 100)
                ov = c > 0 and M.jqnum(jround((m / c) * 100) / 100) or "-"
            end
        end
    end
    return string.format("flow: cycles=%s avg_completed_per_cycle=%s avg_commits_per_cycle=%s overhead_ratio=%s source=%s",
        cycles, ac, am, ov, src)
end

local function jtostring(v)
    if is_null(v) then return "null" end
    if type(v) == "number" then return M.jqnum(v) end
    if type(v) == "boolean" then return tostring(v) end
    if type(v) == "string" then return v end
    return json.encode(v)
end

function M.timing_line(log)
    local steps, bca, lma, slowest, src, mix = "0", "-", "-", "-:-", "absent", ""
    if exists(log, "-r") then
        src = log
        local r = {}
        for _, o in ipairs(objects(slurp(log))) do
            local d = o.duration_ms
            if is_num(d) and d >= 0 and d < 86400000 then r[#r + 1] = o end
        end
        if #r > 0 then
            local bc, lm, fine, memo = {}, {}, {}, 0
            for _, o in ipairs(r) do
                if o.step == "build-check" then bc[#bc + 1] = o.duration_ms end
                if o.step == "litmus-suite" then lm[#lm + 1] = o.duration_ms end
                local s = jtostring(o.step)
                if s:match("^step:") or s:match("^check:") or s:match("^litmus:") then fine[#fine + 1] = o end
                if o.step == "build-check-memoized" then memo = memo + 1 end
            end
            local pool = #fine > 0 and fine or r
            local slow = pool[1]
            for _, o in ipairs(pool) do if o.duration_ms >= slow.duration_ms then slow = o end end
            local function avg(t) local s = 0; for _, x in ipairs(t) do s = s + x end; return M.jqnum(jround(s / #t)) end
            steps = tostring(#r)
            bca = #bc > 0 and avg(bc) or "-"
            lma = #lm > 0 and avg(lm) or "-"
            local name = (is_null(slow.step) or slow.step == false) and "-" or jtostring(slow.step)
            local prov = (slow.phase == "build-span") and "~span" or ""
            slowest = name .. prov .. ":" .. M.jqnum(slow.duration_ms)
            if memo > 0 then mix = " build_check_mix=mixed:forced=" .. #bc .. ",memoised=" .. memo end
        end
    end
    return string.format("timing: steps=%s build_check_ms_avg=%s%s litmus_ms_avg=%s slowest=%s source=%s",
        steps, bca, mix, lma, slowest, src)
end

-- the centicolon ratchet prints its own line; run it as the .sh does
function M.centicolon_lines(plan, root)
    if plan == "" or not fs.exists("scripts/lua/check-centicolon-ratchet.lua") then return {} end
    local r = proc.run{ argv = { plan, "script", "run", root .. "/scripts/lua/check-centicolon-ratchet.lua", "--", "--no-snapshot" },
        env = { TILLANDSIAS_REPO_ROOT = root }, timeout_ms = 120000 }
    local out = {}
    for _, l in ipairs(records(r.stdout or "")) do if l:match("^centicolon:") then out[#out + 1] = l end end
    return out
end

-- awk's field(): the first "key":"text" or "key":digits on the line
local function field(line, key)
    local q = '"' .. key:gsub("%p", "%%%0") .. '":'
    local a, b = line:find(q .. '"[^"]*"')
    local c, d = line:find(q .. "%d+")
    if a and (not c or a <= c) then return line:sub(a, b):match(':"([^"]*)"$') end
    if c then return line:sub(c, d):match(":(%d+)$") end
    return ""
end

function M.token_lines(log, days)
    local src = "absent"
    local line = "cycle=- main_ctx=0 subagent_tokens=0 agents=0 by_model=- avg_subagent_tokens=0 cycles=0"
    local recur = "window=" .. days .. "d labels=0 top3=-"
    local maxl = "window=" .. days .. "d tokens=0 label=- cycle=-"
    if exists(log, "-f") then
        src = log
        -- GNU date first, then BSD date (darwin), exactly as the .sh does (2803-4h9j: on darwin
        -- the -d form fails, and without the -v fallback the cut was empty, so every row counted)
        local dr = sh({ "date", "-u", "-d", "-" .. days .. " days", "+%Y-%m-%dT%H:%M:%SZ" })
        if dr.code ~= 0 then dr = sh({ "date", "-u", "-v-" .. days .. "d", "+%Y-%m-%dT%H:%M:%SZ" }) end
        local cut = dr.code == 0 and text.trim(dr.stdout or "") or ""
        local n, sum = 0, 0
        local last = {}
        local maxv, maxlab, maxcyc = 0, "", ""
        local tot, runs, labs = {}, {}, {}
        for _, l in ipairs(records(slurp(log))) do
            local ts = field(l, "ts")
            local st = tonumber(field(l, "subagent_tokens")) or 0
            n = n + 1; sum = sum + st
            last.cycle = field(l, "cycle"); last.main = field(l, "main_ctx"); last.cum = field(l, "main_ctx_cumulative")
            local inwin = cut == "" or ts >= cut
            if inwin and (st > maxv or maxcyc == "") then maxv = st; maxlab = field(l, "label"); maxcyc = field(l, "cycle") end
            last.sub = st; last.agents = field(l, "agents"); last.bm = field(l, "by_model")
            if inwin then
                local lab = field(l, "label")
                if lab ~= "" and lab ~= "-" and st > 0 then
                    if not tot[lab] then tot[lab] = 0; runs[lab] = 0; labs[#labs + 1] = lab end
                    tot[lab] = tot[lab] + st; runs[lab] = runs[lab] + 1
                end
            end
        end
        local function z(v, d) return (v == nil or v == "") and d or v end
        line = string.format("cycle=%s main_ctx=%s main_ctx_cumulative=%s subagent_tokens=%s agents=%s by_model=%s avg_subagent_tokens=%d cycles=%d",
            z(last.cycle, "-"), z(last.main, "0"), z(last.cum, "0"), last.sub and tostring(math.tointeger(last.sub) or last.sub) or "0",
            z(last.agents, "0"), z(last.bm, "-"), n > 0 and math.floor(sum / n) or 0, n)
        table.sort(labs)
        local nlab = 0
        for _, lab in ipairs(labs) do if runs[lab] > 1 then nlab = nlab + 1 end end
        local parts, used = {}, {}
        for _ = 1, 3 do
            local best, bestv = nil, -1
            for _, lab in ipairs(labs) do
                if runs[lab] > 1 and not used[lab] and tot[lab] > bestv then best = lab; bestv = tot[lab] end
            end
            if not best then break end
            used[best] = true
            parts[#parts + 1] = best .. ":tokens=" .. string.format("%d", tot[best]) .. ":runs=" .. runs[best]
        end
        recur = "window=" .. days .. "d labels=" .. nlab .. " top3=" .. (#parts > 0 and table.concat(parts, ",") or "-")
        maxl = "window=" .. days .. "d tokens=" .. string.format("%d", maxv) .. " label=" .. z(maxlab, "-") .. " cycle=" .. z(maxcyc, "-")
    end
    return {
        "tokens: " .. line .. " source=" .. src,
        "token_recur: " .. recur .. " source=" .. src,
        "token_max: " .. maxl .. " source=" .. src,
    }
end

-- THE SPLIT GUARD (ported in 2798-sws2; 2796-cetj named it and missed it). Two timing logs on
-- one host, <root>/.cache/metrics and /tmp, make every runs= a partition presenting as a total,
-- so a report that did not name its log refuses. TILLANDSIAS_TIMING_LOG set stands it down;
-- TILLANDSIAS_METRICS_SPLIT_TMP (default /tmp) is the same fixture seam the .sh has.
-- Returns nil, or the violation line (the caller refuses with it, rc 2).
function M.split_guard(root)
    if getenv("TILLANDSIAS_TIMING_LOG") then return nil end
    local tmp = getenv("TILLANDSIAS_METRICS_SPLIT_TMP") or "/tmp"
    local here = root .. "/.cache/metrics/tillandsias-timing.jsonl"
    local other = (here:sub(1, #tmp + 1) == tmp .. "/") and (root .. "/.cache/metrics/tillandsias-timing.jsonl")
        or (tmp .. "/tillandsias-timing.jsonl")
    if other == here or not exists(other, "-s") then return nil end
    local function count(p)
        local r = sh({ "wc", "-l", p })
        return r.code == 0 and (((r.stdout or ""):match("(%d+)")) or "0") or "0"
    end
    for _, l in ipairs{
        "  TWO timing logs on this host. Every runs= and skippable: computed from either one",
        "  is a PARTITION presenting as a TOTAL. The second is usually an archive plus fixture",
        "  debris. MOVE IT ASIDE, NEVER DELETE: mv " .. other .. " " .. other .. ".<yyyymmdd>.<host>",
        "  To read one deliberately, name it: TILLANDSIAS_TIMING_LOG=" .. here,
    } do log.raw(l) end
    return "violation:metrics-log-split:" .. here .. "=" .. count(here) .. ":" .. other .. "=" .. count(other)
end

function M.lines(opts)
    opts = opts or {}
    local root = opts.root
    local function log(var, base)
        return getenv(var) or (pcall(fs.mkdir, ".cache/metrics") and nil) or (root .. "/.cache/metrics/" .. base)
    end
    local out = {}
    out[#out + 1] = M.flow_line(log("TILLANDSIAS_CYCLE_FLOW_LOG", "tillandsias-cycle-flow.jsonl"))
    out[#out + 1] = M.timing_line(log("TILLANDSIAS_TIMING_LOG", "tillandsias-timing.jsonl"))
    for _, l in ipairs(M.centicolon_lines(opts.plan or "", root)) do out[#out + 1] = l end
    for _, l in ipairs(M.token_lines(log("TILLANDSIAS_TOKENS_LOG", "tillandsias-tokens.jsonl"), M.window_days(opts.argv))) do out[#out + 1] = l end
    return out
end

return M
