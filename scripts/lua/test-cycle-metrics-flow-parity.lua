-- @env PATH HOME TMPDIR
-- @trace order:2796-cetj, order:2803-4h9j, order:2791-iwvg
-- inputs: scripts/lua/cycle-metrics.lua lib/lua/common/metrics_flow.lua lib/lua/common/metrics_experts.lua scripts/cycle-metrics.sh scripts/metrics-log-path.sh scripts/plan-binary-probe.sh scripts/lua/check-centicolon-ratchet.lua lib/lua/common/ crates/tillandsias-plan/
--
-- test-cycle-metrics-flow-parity.lua — slice 2 of the cycle-metrics port (R7):
-- the Lua prints the flow:, timing:, centicolon:, tokens:, token_recur: and
-- token_max: lines byte-identical to scripts/cycle-metrics.sh over recorded logs,
-- and differs only where named.
--
--   1 BASIC     flow, timing (forced + memoised build-check, a fine step), tokens in and out of the window -> identical
--   2 ABSENT    no logs at all -> identical defaults
--   3 EMPTY     every log present and empty -> identical (tokens gains main_ctx_cumulative=0)
--   4 BADFLOW   a string `completed` makes jq's add fail -> identical defaults
--   5 TIMING    no fine steps, out-of-range and float durations, a numeric step, a tie for slowest -> identical
--   6 TOKENS    a blank last record, rows without cycle, unlabelled and zero rows -> identical
--   7 WINDOW    --recur-window-days 07 normalises to 7, and the env knob 1 drops yesterday -> identical
--   8 T1        a tie in label totals: the Lua lists the byte-smaller label first (named difference)
--   9 MUTANT    the Lua without the window cut counts a row from 2000 (arm 1 catches it)
--  10 BSD       (2803-4h9j) a `date` that refuses -d and takes -v, as on darwin: arm 1's world -> identical
--  11 MUTANT-BSD the Lua without the -v fallback counts the 2000 row under that date (arm 10 catches it)
--  12 SPLIT     (2798-sws2) a second timing log refuses on both sides with the same violation
--               (named difference G1: the .sh prints it on stderr, the Lua as its verdict line)
--  13 NO-SPLIT  no second log: neither refuses
--  14 NAMED     TILLANDSIAS_TIMING_LOG set stands the guard down on both sides
--  15 SHORT     (2798-sws2) --experts-only and --no-repo-scan end both reports after the tokens lines
--
-- GRAMMAR ok:cycle-metrics-flow-parity:<n> arms | violation:cycle-metrics-flow-parity:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("cycle-metrics-flow-parity")
local PLAN = fixture.plan_binary()
if PLAN == "" then T:skip("no-plan-binary") end
local SH = fixture.posix_shell()
local LUA = "scripts/lua/cycle-metrics.lua"
local S = T:scratch("w")

local LINE = { "^flow:", "^timing:", "^centicolon:", "^tokens:", "^token_recur:", "^token_max:" }
local function keep(o)
    local t = {}
    for l in ((o or "") .. "\n"):gmatch("([^\n]*)\n") do
        for _, p in ipairs(LINE) do if l:match(p) then t[#t + 1] = l; break end end
    end
    return table.concat(t, "\n")
end

local function J(t) return table.concat(t, "\n") .. "\n" end

local SEED = {}
local function world(tag, logs)
    local d, da = S.rel .. "/" .. tag, S.abs .. "/" .. tag
    SEED[da .. "/t.jsonl"] = { rel = d .. "/t.jsonl", body = logs.t }
    fs.mkdir(d)
    for k, v in pairs(logs) do fs.write(d .. "/" .. k .. ".jsonl", v) end
    return {
        TILLANDSIAS_CYCLE_FLOW_LOG = da .. "/f.jsonl",
        TILLANDSIAS_TIMING_LOG = da .. "/t.jsonl",
        TILLANDSIAS_TOKENS_LOG = da .. "/k.jsonl",
        TILLANDSIAS_EXPERT_USAGE_LOG = da .. "/u.jsonl",
        TILLANDSIAS_EXPERT_HEALTH_LOG = da .. "/h.jsonl",
        TILLANDSIAS_MCP_SURFACE_STAMP = da .. "/no-stamp",
        TILLANDSIAS_CYCLE_METRICS_SKIP_GRADE = "1",
    }
end

local function both(e, extra, script)
    local unset = { "TILLANDSIAS_*", "GIT_*" }
    local sargv = { SH, "scripts/cycle-metrics.sh", "--experts-only" }
    local largv = { PLAN, "script", "run", script or LUA }
    if extra then
        largv[#largv + 1] = "--"
        for _, a in ipairs(extra) do sargv[#sargv + 1] = a; largv[#largv + 1] = a end
    end
    sargv.env = e; sargv.env_unset = unset; sargv.timeout_ms = 180000
    largv.env = e; largv.env_unset = unset; largv.timeout_ms = 180000
    -- every `script run` appends its own record to TILLANDSIAS_TIMING_LOG, so each side
    -- starts from the seeded timing log, never from what the other side left behind
    local function reset()
        local sd = SEED[e.TILLANDSIAS_TIMING_LOG]
        if sd and sd.body then fs.write(sd.rel, sd.body)
        else proc.run{ argv = { "rm", "-f", "--", e.TILLANDSIAS_TIMING_LOG }, timeout_ms = 10000 } end
    end
    reset()
    local r = T:run(largv)
    reset()
    local s = T:run(sargv)
    return keep(s.stdout), keep(r.stdout)
end

local NOW = J{ '{"ts":"2099-01-01T00:00:00Z","cycle":"c1","main_ctx":100,"main_ctx_cumulative":900,"subagent_tokens":500,"label":"a","agents":2,"by_model":"opus:1"}',
    '{"ts":"2099-01-01T00:00:00Z","cycle":"c2","subagent_tokens":300,"label":"a"}',
    '{"ts":"2000-01-01T00:00:00Z","cycle":"c0","subagent_tokens":9999,"label":"b"}',
    '{"ts":"2099-01-02T00:00:00Z","cycle":"c3","subagent_tokens":700,"label":"b"}',
    '{"ts":"2099-01-02T00:00:00Z","cycle":"c4","subagent_tokens":200,"label":"b"}' }

-- 1
local e1 = world("basic", {
    f = J{ '{"completed":2,"commits":5}', '{"completed":1,"commits":2}', 'junk', '[1]', '{"completed":0}' },
    t = J{ '{"step":"build-check","duration_ms":1000}', '{"step":"build-check","duration_ms":2001}',
        '{"step":"litmus-suite","duration_ms":333}', '{"step":"check:x","duration_ms":50,"phase":"build-span"}',
        '{"step":"build-check-memoized","duration_ms":5}', '{"step":"step:y","duration_ms":40}' },
    k = NOW })
local s1, l1 = both(e1)
T:arm("1 BASIC flow, timing, tokens in and out of the window -> identical",
    s1:find("token_max: window=7d tokens=700 label=b cycle=c3", 1, true) ~= nil and s1 == l1, l1)

-- 2
local e2 = world("absent", {})
local s2, l2 = both(e2)
T:arm("2 ABSENT no logs -> identical defaults", s2:find("flow: cycles=0", 1, true) ~= nil and s2 == l2, l2)

-- 3
local e3 = world("empty", { f = "", t = "", k = "" })
local s3, l3 = both(e3)
T:arm("3 EMPTY empty logs -> identical", s3:find("main_ctx_cumulative=0", 1, true) ~= nil and s3 == l3, l3)

-- 4
local e4 = world("badflow", { f = J{ '{"completed":1,"commits":2}', '{"completed":"x","commits":1}' } })
local s4, l4 = both(e4)
T:arm("4 BADFLOW a string completed -> identical defaults", s4:find("flow: cycles=0 ", 1, true) ~= nil and s4 == l4, l4)

-- 5
local e5 = world("timing", { t = J{ '{"step":"a","duration_ms":12.5}', '{"step":"b","duration_ms":-1}',
    '{"step":"c","duration_ms":90000000}', '{"step":7,"duration_ms":30}', '{"step":"d","duration_ms":30,"phase":"build-span"}',
    '{"duration_ms":"9"}', '{"step":"litmus-suite","duration_ms":1}', '{"step":"litmus-suite","duration_ms":2}' } })
local s5, l5 = both(e5)
T:arm("5 TIMING no fine steps, odd durations, a numeric step, a slowest tie -> identical",
    s5:find("slowest=d~span:30", 1, true) ~= nil and s5 == l5, l5)

-- 6
local e6 = world("tokens", { k = '{"ts":"2099-01-01T00:00:00Z","subagent_tokens":40,"label":"x"}\n'
    .. '{"ts":"2099-01-01T00:00:00Z","cycle":"k2","subagent_tokens":0,"label":"x"}\n'
    .. '{"ts":"2099-01-01T00:00:00Z","cycle":"k3","subagent_tokens":10,"label":"-"}\n'
    .. '{"ts":"2099-01-01T00:00:00Z","cycle":"k4","subagent_tokens":10,"label":"x"}\n\n' })
local s6, l6 = both(e6)
T:arm("6 TOKENS a blank last record, rows without cycle, unlabelled and zero rows -> identical",
    s6:find("tokens: cycle=- ", 1, true) ~= nil and s6 == l6, l6)

-- 7
local yday = proc.run{ argv = { "date", "-u", "-d", "-1 days -2 hours", "+%Y-%m-%dT%H:%M:%SZ" }, timeout_ms = 10000 }
if yday.code ~= 0 then -- BSD date (darwin)
    yday = proc.run{ argv = { "date", "-u", "-v-1d", "-v-2H", "+%Y-%m-%dT%H:%M:%SZ" }, timeout_ms = 10000 }
end
local y = text.trim(yday.stdout or "")
local e7 = world("window", { k = J{ '{"ts":"' .. y .. '","cycle":"y1","subagent_tokens":50,"label":"q"}',
    '{"ts":"' .. y .. '","cycle":"y2","subagent_tokens":60,"label":"q"}' } })
local s7a, l7a = both(e7, { "--recur-window-days", "07" })
e7.TILLANDSIAS_RECUR_WINDOW_DAYS = "1"
local s7b, l7b = both(e7)
T:arm("7 WINDOW 07 normalises to 7, and a 1-day window drops yesterday -> identical",
    s7a:find("window=7d labels=1", 1, true) ~= nil and s7b:find("window=1d labels=0", 1, true) ~= nil
    and s7a == l7a and s7b == l7b, l7a .. " || " .. l7b)

-- 8
local e8 = world("tie", { k = J{ '{"ts":"2099-01-01T00:00:00Z","cycle":"t1","subagent_tokens":5,"label":"zed"}',
    '{"ts":"2099-01-01T00:00:00Z","cycle":"t2","subagent_tokens":5,"label":"zed"}',
    '{"ts":"2099-01-01T00:00:00Z","cycle":"t3","subagent_tokens":5,"label":"abe"}',
    '{"ts":"2099-01-01T00:00:00Z","cycle":"t4","subagent_tokens":5,"label":"abe"}' } })
local s8, l8 = both(e8)
local function sans_top(s) return (s:gsub("top3=%S+", "top3=*")) end
T:arm("8 T1 a label tie: byte order in the Lua, otherwise identical",
    l8:find("top3=abe:tokens=10:runs=2,zed:tokens=10:runs=2 ", 1, true) ~= nil and sans_top(s8) == sans_top(l8), l8)

-- 9
local src = fs.read("lib/lua/common/metrics_flow.lua") or ""
local mutant, n = src:gsub('local inwin = cut == "" or ts >= cut', "local inwin = true", 1)
fs.write(S.rel .. "/metrics_flow_mutant.lua", mutant)
local drv = (fs.read(LUA) or ""):gsub('require "common.metrics_flow"',
    'assert(load(fs.read("' .. S.rel .. '/metrics_flow_mutant.lua"), "mutant"))()', 1)
fs.write(S.rel .. "/driver-mutant.lua", drv)
local s9, l9 = both(e1, nil, S.rel .. "/driver-mutant.lua")
T:arm("9 MUTANT without the window cut the 2000 row wins token_max (arm 1 catches it)",
    n == 1 and l9:find("token_max: window=7d tokens=9999", 1, true) ~= nil and s9 ~= l9, "replaced=" .. n .. " " .. l9)

-- 10, 11 (2803-4h9j): BSD date. The stub refuses -d and answers -v-<N>d through the real date.
local B = T:scratch("bsd")
local REAL_DATE = fixture.which("date") or "/usr/bin/date"
fs.write(B.rel .. "/date", "#!/bin/sh\nfor a in \"$@\"; do case \"$a\" in -d) exit 1 ;; esac; done\n"
    .. "for a in \"$@\"; do case \"$a\" in -v-*d) n=\"${a#-v-}\"; n=\"${n%d}\" ;; +*) f=\"$a\" ;; esac; done\n"
    .. "[ -n \"$n\" ] || exec \"" .. REAL_DATE .. "\" \"$@\"\nexec \"" .. REAL_DATE .. "\" -u -d \"-$n days\" \"$f\"\n")
T:must{ "chmod", "+x", B.abs .. "/date" }
local eb = {}
for k, v in pairs(e1) do eb[k] = v end
-- On a host whose own date IS BSD (darwin) the stub cannot emulate -v through it, and need
-- not: the real date already refuses -d and takes -v, so these arms run against it as is.
local gnu = proc.run{ argv = { REAL_DATE, "-u", "-d", "-1 days", "+%Y" }, timeout_ms = 10000 }
local REGIME = gnu.code == 0 and "stubbed BSD date" or "the host's own BSD date"
if gnu.code == 0 then eb.PATH = B.abs .. ":" .. (env.get("PATH") or "/usr/bin:/bin") end
local s10, l10 = both(eb)
T:arm("10 BSD a date without -d: the -v fallback cuts the window, identical to the .sh (" .. REGIME .. ")",
    s10:find("token_max: window=7d tokens=700 label=b cycle=c3", 1, true) ~= nil and s10 == l10, "sh: " .. s10 .. " || lua: " .. l10)
local msrc = fs.read("lib/lua/common/metrics_flow.lua") or ""
local mb, nb = msrc:gsub("        if dr.code ~= 0 then dr = sh%(%{ \"date\", \"%-u\", \"%-v%-\" .. days .. \"d\", \"%+%%Y%-%%m%-%%dT%%H:%%M:%%SZ\" %}%) end\n", "", 1)
fs.write(S.rel .. "/metrics_flow_nobsd.lua", mb)
local drvb = (fs.read(LUA) or ""):gsub('require "common.metrics_flow"',
    'assert(load(fs.read("' .. S.rel .. '/metrics_flow_nobsd.lua"), "mutant"))()', 1)
fs.write(S.rel .. "/driver-nobsd.lua", drvb)
local s11, l11 = both(eb, nil, S.rel .. "/driver-nobsd.lua")
T:arm("11 MUTANT-BSD without the -v fallback the 2000 row counts under BSD date (arm 10 catches it)",
    nb == 1 and l11:find("tokens=9999", 1, true) ~= nil and s11 ~= l11, "replaced=" .. nb .. " " .. l11)

-- 12-14 (2798-sws2): the timing-log split guard, through the TILLANDSIAS_METRICS_SPLIT_TMP seam
-- so the host's real /tmp log is never read or written. The .sh prints the violation on stderr
-- and nothing on stdout; the Lua prints it as its verdict line (named difference G1).
local G = T:scratch("split")
local function guard_run(split_dir, timing)
    local e = { TILLANDSIAS_METRICS_SPLIT_TMP = split_dir, TILLANDSIAS_CYCLE_METRICS_SKIP_GRADE = "1",
        TILLANDSIAS_EXPERT_USAGE_LOG = G.abs .. "/u", TILLANDSIAS_EXPERT_HEALTH_LOG = G.abs .. "/h",
        TILLANDSIAS_CYCLE_FLOW_LOG = G.abs .. "/f", TILLANDSIAS_TOKENS_LOG = G.abs .. "/k",
        TILLANDSIAS_MCP_SURFACE_STAMP = G.abs .. "/no-stamp", TILLANDSIAS_TIMING_LOG = timing }
    local unset = { "TILLANDSIAS_*", "GIT_*" }
    local r = T:run{ PLAN, "script", "run", LUA, env = e, env_unset = unset, timeout_ms = 180000 }
    local s = T:run{ SH, "scripts/cycle-metrics.sh", "--experts-only", env = e, env_unset = unset, timeout_ms = 180000 }
    local last = ""
    for l in ((r.stdout or "") .. "\n"):gmatch("([^\n]*)\n") do if l ~= "" then last = l end end
    local sv = ((s.stderr or ""):match("(violation:metrics%-log%-split:[^\n]*)")) or ""
    return s.code, s.stdout or "", sv, r.code, last
end
fs.mkdir(G.rel .. "/full"); fs.write(G.rel .. "/full/tillandsias-timing.jsonl", "{\"step\":\"x\",\"duration_ms\":1}\n{\"step\":\"y\",\"duration_ms\":2}\n")
fs.mkdir(G.rel .. "/empty")
local sc, so, sv, lc, lv = guard_run(G.abs .. "/full")
T:arm("12 SPLIT a non-empty second log refuses on both sides, rc 2, the same violation (G1: stderr vs verdict line)",
    sc == 2 and lc == 2 and so == "" and sv ~= "" and sv == lv and sv:sub(-#(G.abs .. "/full/tillandsias-timing.jsonl=2") - 1) == ":" .. G.abs .. "/full/tillandsias-timing.jsonl=2",
    "sh=" .. sc .. " " .. sv .. " || lua=" .. lc .. " " .. lv)
local sc2, _, sv2, lc2, lv2 = guard_run(G.abs .. "/empty")
T:arm("13 NO-SPLIT no second log: neither side refuses", sc2 == 0 and lc2 == 0 and sv2 == "" and not lv2:find("metrics%-log%-split"), "sh=" .. sc2 .. " lua=" .. lc2 .. " " .. lv2)
local sc3, _, sv3, lc3, lv3 = guard_run(G.abs .. "/full", G.abs .. "/named.jsonl")
T:arm("14 NAMED TILLANDSIAS_TIMING_LOG set stands the guard down on both sides", sc3 == 0 and lc3 == 0 and sv3 == "", "sh=" .. sc3 .. " lua=" .. lc3 .. " " .. lv3)

-- 15 (2798-sws2): --experts-only and --no-repo-scan end the report after the tokens lines on both
-- sides; before the fix the Lua went on to print repeat:, recur: and skippable:.
do
    local unset = { "TILLANDSIAS_*", "GIT_*" }
    local whole = {}
    for _, flag in ipairs{ "--experts-only", "--no-repo-scan" } do
        local r = T:run{ PLAN, "script", "run", LUA, "--", flag, env = e1, env_unset = unset, timeout_ms = 180000 }
        local s = T:run{ SH, "scripts/cycle-metrics.sh", flag, env = e1, env_unset = unset, timeout_ms = 180000 }
        local lua = (r.stdout or ""):gsub("[^\n]*\n?$", "")
        whole[#whole + 1] = { flag = flag, same = lua == (s.stdout or ""), tail = not (r.stdout or ""):find("\nrepeat:", 1, true) }
    end
    T:arm("15 SHORT --experts-only and --no-repo-scan stop after the tokens lines, whole stdout identical",
        whole[1].same and whole[2].same and whole[1].tail and whole[2].tail,
        whole[1].flag .. "=" .. tostring(whole[1].same) .. " " .. whole[2].flag .. "=" .. tostring(whole[2].same))
end

T:finish()
