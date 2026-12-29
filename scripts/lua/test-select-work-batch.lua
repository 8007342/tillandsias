#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2789-ecby, order:2792-7j8a
-- inputs: scripts/lua/select-work-batch.lua scripts/fixtures/select-work-batch-recorded.txt scripts/plan-binary-probe.sh scripts/agent-identity.sh lib/lua/common/ crates/tillandsias-plan/
-- @env PATH HOME TILLANDSIAS_PLAN_BIN
--
-- test-select-work-batch.lua — behaviour fixture for the batch selector,
-- scripts/lua/select-work-batch.lua (triage R9). It was the stage-1 PARITY
-- fixture (2789-ecby): the .sh and the Lua on the same worlds, compared line for
-- line. Stage 2 (2792-7j8a) recorded the .sh's answers and deleted it.
--
-- Each world is a recorded ledger: a stub plan binary replays fixed select-rows,
-- blocking-counts, capability-matrix and status answers from files, with every
-- host input pinned (seed, host tier, tool caps, route rotation, workstation) and
-- the cross-branch checker replaced by a stub. The Lua's stdout minus its final
-- verdict line, and its exit code, must equal the .sh's recorded answer in
-- scripts/fixtures/select-work-batch-recorded.txt. Arms 1 and 14 read the live
-- ledger, which moves, so they assert properties instead.
--
--   1  LIVE       20 role/seed/budget/topk sets: a batch of header-size within
--                 its budget, or refused:no-eligible-work; the same seed twice
--                 gives the same bytes
--   2  EPICS      several epics, scores tie-broken by name, an UNGROUPED bucket
--   3  UNGROUPED  every row ungrouped: the UNGROUPED bucket is the frontier
--   4  URGENT     a rank-0 row outside the chosen epic rides along (urgent=)
--   5  LOW-END    a low-end host takes only tier-tagged rows (route=tier:low-end)
--   6  MODEL TIER --tier sonnet falls back to haiku rows (tier_fallback=1)
--   7  CAPS       a nix-tagged row is dropped on a host without nix (caps_filtered)
--   8  ACCELS     a capability row: cuda usable, rocm present (accel_bringup), npu absent (accel_filtered)
--   9  ROUTED     the host is on the roster: rank routing (route=rank:...)
--  10  HELD       the cross-branch checker holds a batch row: it is dropped and replaced
--  11  SCOPED     exit criteria name another roster host: a host-scoped line
--  12  REFUSALS   bad role, bad budget, unknown argument, empty queue, tier refusal
--  13  LOCALE     NAMED INTENDED DIFFERENCE (coordinator ruling 2026-12-11): with
--                 two rank-0 rows "1-zz" and "10", the .sh under en_US.utf8 pulled (recorded)
--                 "10" (locale collation ignores "-") and the Lua pulls "1-zz"
--                 (byte order, the same on every host); under LC_ALL=C both pull "1-zz"
--  14  MUTANT     the Lua with its cksum's length step removed picks differently
--                 from the unmutated Lua for some live seed (the seed hash is exercised)
--
-- GRAMMAR ok:select-work-batch:<n> arms | violation:select-work-batch:<n>-failed
--       | skip:select-work-batch:no-plan-binary

local fixture = require "common.fixture"
local T = fixture.new("select-work-batch")
local ROOT = fixture.repo_root()

local PLAN = fixture.plan_binary()
if PLAN == "" then T:skip("no-plan-binary") end
local PATH = env.get("PATH") or "/usr/bin:/bin"
local LUA = "scripts/lua/select-work-batch.lua"

local function strip_verdict(o)
    local ls = text.lines(o)
    while #ls > 0 and ls[#ls] == "" do table.remove(ls) end
    if #ls > 0 and ls[#ls]:find("^ok:select%-work%-batch:") then table.remove(ls) end
    return table.concat(ls, "\n")
end
local function norm(o)
    local ls = text.lines(o)
    while #ls > 0 and ls[#ls] == "" do table.remove(ls) end
    return table.concat(ls, "\n")
end

-- Scratch paths differ per run: compare with them replaced by one token.
local function unscratch(o) return (o:gsub("[^%s:'\"]*/plan%-scratch/[^%s:'\"/]*", "@SCRATCH@")) end

-- THE RECORDED .sh OUTPUT. In stage 2 (2792-7j8a), while the .sh still existed,
-- this fixture ran it on every recorded world, with the same pinned env and the
-- same stub plan, and wrote its stdout and exit code to this file. That run was
-- also the last parity check (all 14 arms green on linux). The .sh is deleted, so
-- these bytes are what the Lua must still produce. A deliberate behaviour change
-- edits the matching entry, and the PR says why.
local RECORDED = "scripts/fixtures/select-work-batch-recorded.txt"
local rec = {}
do
    local key, buf, code = nil, {}, nil
    local function flush() if key then rec[key] = { out = norm(table.concat(buf, "\n")), code = code } end end
    for l in ((fs.read(RECORDED) or "") .. "\n"):gmatch("([^\n]*)\n") do
        local k, c = l:match("^@@@@ (.-) rc=(%-?%d+)$")
        if k then flush(); key, buf, code = k, {}, tonumber(c) elseif key then buf[#buf + 1] = l end
    end
    flush()
end

local function base_env(envx, locale)
    local e = { PATH = PATH, HOME = env.get("HOME") or "", LC_ALL = locale or "C",
        TILLANDSIAS_HOST_TIER = "general", TILLANDSIAS_HOST_CAPS = "", TILLANDSIAS_ROUTE_ROT = "0",
        TILLANDSIAS_WORKSTATION = "lenovinha", TILLANDSIAS_XBRANCH_CHECK = "/nonexistent", TILLANDSIAS_PLAN_BIN = PLAN }
    for k, v in pairs(envx or {}) do e[k] = v end
    return e
end
-- the Lua alone; returns stdout minus its verdict, exit code
local function lua(args, envx, lua_path, locale)
    local l = { PLAN, "script", "run", lua_path or LUA, "--" }
    for _, x in ipairs(args) do l[#l + 1] = x end
    l.cwd = ROOT; l.env = base_env(envx, locale); l.env_unset = { "TILLANDSIAS_*", "GIT_*" }; l.timeout_ms = 300000; l.refusal_ok = true
    local r = T:run(l)
    return unscratch(strip_verdict(r.stdout or "")), r.code
end
-- the recorded .sh answer for <key> and the Lua's; returns sh_out, lua_out, sh_code, lua_code
local function both(key, args, envx, lua_path, locale)
    local g = rec[key] or { out = "", code = -1 }
    local lo, lc = lua(args, envx, lua_path, locale)
    return g.out, lo, g.code, lc
end
local function same(tag, args, envx, extra_ok)
    -- the UTC date (the selector's own TODAY expression) read on both sides of the run,
    -- so a run that spans midnight accepts either day (macuahuitl, 2026-12-11)
    local function utc_day() return (time.iso_utc():gsub("%D", "")):sub(1, 8) end
    local day0 = utc_day()
    local so, lo, sc, lc = both(tag, args, envx)
    local day1 = utc_day()
    -- With no --seed (arm 9: an explicit seed turns routing off), the selector derives
    -- the seed from THIS host's identity and today's date, so the recorded seed is
    -- the recording host's (yoga, 2026-12-11). doris caught it on msys. Compare
    -- everything but that value, and require the Lua's own seed to be a derived one
    -- ending in the run's UTC date.
    local seeded = false
    for _, a in ipairs(args) do if a == "--seed" or a:find("^%-%-seed=") then seeded = true end end
    local seed_ok = true
    if not seeded then
        local ls = lo:match(" seed=(%S+)") or ""
        seed_ok = ls == "" or ls:find("%-" .. day0 .. "$") ~= nil or ls:find("%-" .. day1 .. "$") ~= nil  -- a refusal prints no seed
        so = so:gsub(" seed=%S+", " seed=@HOST-DERIVED@")
        lo = lo:gsub(" seed=%S+", " seed=@HOST-DERIVED@")
        if not seed_ok then lo = "(derived seed " .. ls .. " ends in neither -" .. day0 .. " nor -" .. day1 .. ")\n" .. lo end
    end
    local ok = so == lo and sc == lc and so ~= "" and seed_ok and (extra_ok == nil or extra_ok(so))
    return ok, tag .. " recorded_rc=" .. tostring(sc) .. " lua_rc=" .. tostring(lc) .. "\n--recorded .sh--\n" .. so:sub(1, 700) .. "\n--lua--\n" .. lo:sub(1, 700)
end

-- 1 LIVE
do
    local sets = {}
    local seeds = { "a", "b", "c", "lenovinha-20261211", "yoga-20261211" }
    for _, role in ipairs({ "linux", "macos", "windows", "any" }) do
        for i, sd in ipairs(seeds) do
            local args = { role, "--seed", sd }
            if i == 2 then args[#args + 1] = "--budget"; args[#args + 1] = "2" end
            if i == 3 then args[#args + 1] = "--topk"; args[#args + 1] = "5" end
            sets[#sets + 1] = args
        end
    end
    -- The live ledger moves, so nothing can be recorded for it: each set must be
    -- a batch within its budget or a named refusal, and the same seed must give
    -- the same bytes twice (the seed is the whole of the choice).
    local bad = {}
    for _, a in ipairs(sets) do
        local o1, c1 = lua(a)
        local o2, c2 = lua(a)
        local n = 0
        for _ in ("\n" .. o1):gmatch("\npacket\t") do n = n + 1 end
        -- size and budget come from the header: the default budget is the host's, not ours
        local size, budget = tonumber(o1:match("^batch: [^\n]* size=(%d+)")), tonumber(o1:match("^batch: [^\n]* budget=(%d+)"))
        local want = nil
        for i = 1, #a - 1 do if a[i] == "--budget" then want = tonumber(a[i + 1]) end end
        local shaped = (c1 == 0 and size and budget and n == size and n >= 1 and size <= budget and (want == nil or budget == want))
            or (c1 == 1 and o1:find("^refused:no%-eligible%-work:") ~= nil)
        if not (shaped and o1 == o2 and c1 == c2) then
            bad[#bad + 1] = table.concat(a, " ") .. " rc=" .. tostring(c1) .. "/" .. tostring(c2) .. " packets=" .. n
                .. " same=" .. tostring(o1 == o2) .. "\n" .. o1:sub(1, 400)
        end
    end
    T:arm("1 LIVE 20 role/seed/budget/topk sets over this checkout's ledger: a batch within budget or a named refusal, repeatable",
        #bad == 0 and #sets == 20, (bad[1] or "") .. " (" .. #bad .. " of " .. #sets .. " bad)")
end

-- the stub plan binary for recorded worlds
local W = T:scratch("worlds")
fs.write(W.rel .. "/plan", [==[#!/usr/bin/env bash
d="$TILLANDSIAS_SWB_WORLD"
case "$1" in
  capabilities) printf 'select-rows\nblocking-counts\n'; exit 0 ;;
  next) printf "next: 1 packet in desired_release 'v0.5'\n"; exit 0 ;;
  blocking-counts) cat "$d/depcounts" 2>/dev/null; exit 0 ;;
  capability-matrix) cat "$d/hosts" 2>/dev/null; exit 0 ;;
  status) f="$d/crit-$2"; [ -f "$f" ] && cat "$f"; exit 0 ;;
  script) shift 2; exec "$TILLANDSIAS_SWB_REAL_PLAN" script run "$@" ;;
  select-rows) ;;
  *) echo "stub: unknown $1" >&2; exit 2 ;;
esac
file="rows"
while [ $# -gt 0 ]; do
  case "$1" in
    --tag) file="tag-$2"; shift 2 ;;
    --implementer-tier) file="tier-$2"; shift 2 ;;
    *) shift ;;
  esac
done
[ -f "$d/$file" ] && cat "$d/$file"
exit 0
]==])
T:must{ "chmod", "+x", W.abs .. "/plan" }

local function world(tag, files)
    local D = T:scratch("w-" .. tag)
    for name, body in pairs(files) do fs.write(D.rel .. "/" .. name, body) end
    return D.abs
end
local function row(rank, epic, order, pid, prio) return table.concat({ rank, epic, order, pid, prio or "p2", "v0.5" }, "\t") end
local function rows(t) return table.concat(t, "\n") .. "\n" end
local function wsame(tag, d, args, envx, check)
    local e = { TILLANDSIAS_PLAN_BIN = W.abs .. "/plan", TILLANDSIAS_SWB_WORLD = d, TILLANDSIAS_SWB_REAL_PLAN = PLAN, TILLANDSIAS_CAP_HOSTS = "" }
    for k, v in pairs(envx or {}) do e[k] = v end
    return same(tag, args, e, check)
end

local BASE = {
    row(1, "epic-a", "100-aaaa", "a-one"), row(2, "epic-a", "101-bbbb", "a-two"), row(3, "epic-a", "50-cccc", "a-three"),
    row(1, "epic-b", "200-dddd", "b-one"), row(99, "epic-b", "20-eeee", "b-two"),
    row(2, "UNGROUPED", "300-ffff", "u-one"), row(3, "UNGROUPED", "5-gggg", "u-two"),
}
local DEPS = "a-one\t4\nb-one\t12\n"

-- 2 EPICS
do
    local d = world("epics", { rows = rows(BASE), depcounts = DEPS })
    local bad = {}
    for _, sd in ipairs({ "s1", "s2", "s3", "s4", "s5", "s6" }) do
        local ok, why = wsame("epics " .. sd, d, { "linux", "--seed", sd })
        if not ok then bad[#bad + 1] = why end
    end
    T:arm("2 EPICS several epics, ties by name, an UNGROUPED bucket: six seeds agree", #bad == 0, bad[1] or "")
end

-- 3 UNGROUPED
do
    local d = world("ungrouped", { rows = rows({ row(1, "UNGROUPED", "10-a", "x1"), row(2, "UNGROUPED", "9-b", "x2") }) })
    local ok, why = wsame("ungrouped", d, { "any", "--seed", "z" }, nil, function(o) return o:find("epic=UNGROUPED", 1, true) ~= nil end)
    T:arm("3 UNGROUPED all rows ungrouped: the UNGROUPED bucket is chosen, both agree", ok, why)
end

-- 4 URGENT
do
    local t = {}
    for _, r in ipairs(BASE) do t[#t + 1] = r end
    t[#t + 1] = row(0, "epic-z", "999-zzzz", "z-urgent", "p0")
    local d = world("urgent", { rows = rows(t), depcounts = DEPS })
    local ok, why = wsame("urgent", d, { "linux", "--seed", "s1", "--topk", "2" }, nil,
        function(o) return o:find("urgent=z-urgent", 1, true) ~= nil end)
    T:arm("4 URGENT a rank-0 row outside the chosen epic rides along (urgent=), both agree", ok, why)
end

-- 5 LOW-END
do
    local d = world("lowend", { rows = rows(BASE), ["tag-low-end"] = rows({ row(2, "epic-a", "101-bbbb", "a-two") }) })
    local ok, why = wsame("lowend", d, { "linux", "--seed", "s1" }, { TILLANDSIAS_HOST_TIER = "low-end" },
        function(o) return o:find("route=tier:low-end", 1, true) ~= nil end)
    local ok2, why2 = wsame("general-drops-tier", d, { "linux", "--seed", "s1" }, nil,
        function(o) return o:find("tier_filtered=1", 1, true) ~= nil end)
    T:arm("5 LOW-END a low-end host takes only tier rows; a general host drops them (tier_filtered)", ok and ok2, ok and why2 or why)
end

-- 6 MODEL TIER
do
    local d = world("tier", { rows = rows(BASE), depcounts = DEPS, ["tier-sonnet"] = "", ["tier-haiku"] = rows({ row(1, "epic-b", "200-dddd", "b-one") }) })
    local ok, why = wsame("tier", d, { "linux", "--seed", "s1", "--tier", "sonnet" }, nil,
        function(o) return o:find("tier=sonnet tier_fallback=1", 1, true) ~= nil end)
    local ok2, why2 = wsame("tier-none", world("tier0", { rows = rows(BASE) }), { "linux", "--seed", "s1", "--tier", "haiku" })
    T:arm("6 MODEL TIER sonnet falls back to haiku rows; no tier rows refuses the same way", ok and ok2, ok and why2 or why)
end

-- 7 CAPS
do
    local d = world("caps", { rows = rows(BASE), depcounts = DEPS, ["tag-nix"] = rows({ row(1, "epic-a", "100-aaaa", "a-one") }) })
    local ok, why = wsame("caps", d, { "linux", "--seed", "s1" }, nil, function(o) return o:find("caps_filtered=1", 1, true) ~= nil end)
    T:arm("7 CAPS a nix-tagged row is dropped on a host without nix, both agree", ok, why)
end

-- 8 ACCELS
do
    local hosts = "lenovinha\tlinux\tgpu:nvidia:usable,gpu:amd:present\n"
    local d = world("accels", { rows = rows(BASE), depcounts = DEPS, hosts = hosts,
        ["tag-npu"] = rows({ row(2, "epic-a", "101-bbbb", "a-two") }), ["tag-rocm"] = rows({ row(3, "epic-a", "50-cccc", "a-three") }) })
    local ok, why = wsame("accels", d, { "linux", "--seed", "s1" }, { TILLANDSIAS_CAP_HOSTS = hosts },
        function(o) return o:find("accel_filtered=1(npu:1)", 1, true) ~= nil and o:find("accel_bringup=rocm", 1, true) ~= nil end)
    T:arm("8 ACCELS cuda usable, rocm present (bring-up), npu absent (filtered), both agree", ok, why)
end

-- 9 ROUTED
do
    local hosts = "alpha\tlinux\t\nlenovinha\tlinux\t\nzeta\tlinux\t\n"
    local d = world("routed", { rows = rows(BASE), depcounts = DEPS, hosts = hosts })
    local bad = {}
    for _, rot in ipairs({ "0", "1", "2", "7" }) do
        -- no --seed: an explicit seed turns routing off by design
        local ok, why = wsame("routed rot=" .. rot, d, { "linux" }, { TILLANDSIAS_CAP_HOSTS = hosts, TILLANDSIAS_ROUTE_ROT = rot },
            function(o) return o:find("route=rank:2/3", 1, true) ~= nil end)
        if not ok then bad[#bad + 1] = why end
    end
    T:arm("9 ROUTED a rostered host routes by rank over four rotations, both agree", #bad == 0, bad[1] or "")
end

-- 10 HELD
do
    local xb = T:scratch("xb")
    fs.write(xb.rel .. "/xb.sh", "#!/usr/bin/env bash\nfor a in \"$@\"; do [ \"$a\" = 100-aaaa ] && { echo 'claimed-elsewhere:100-aaaa:osx-next'; exit 1; }; done\nexit 0\n")
    T:must{ "chmod", "+x", xb.abs .. "/xb.sh" }
    local t = {}
    for _, r in ipairs(BASE) do t[#t + 1] = r end
    local d = world("held", { rows = rows(t), depcounts = DEPS })
    local ok, why = wsame("held", d, { "linux", "--seed", "s1", "--topk", "1" }, { TILLANDSIAS_XBRANCH_CHECK = xb.abs .. "/xb.sh" },
        function(o) return not o:find("\ta-one\t", 1, true) end)
    T:arm("10 HELD a row held on a sibling branch is dropped and a candidate pulled in, both agree", ok, why)
end

-- 11 SCOPED
do
    local hosts = "lenovinha\tlinux\t\nyoga\tlinux\t\n"
    local d = world("scoped", { rows = rows(BASE), depcounts = DEPS, hosts = hosts,
        ["crit-b-one"] = "[\"measured on yoga with its own gpu\"]\n" })
    local ok, why = wsame("scoped", d, { "linux", "--seed", "s1", "--topk", "1" }, { TILLANDSIAS_CAP_HOSTS = hosts },
        function(o) return o:find("host-scoped\t200-dddd\tits exit criteria name yoga and not lenovinha", 1, true) ~= nil end)
    T:arm("11 SCOPED exit criteria naming another roster host print a host-scoped line, both agree", ok, why)
end

-- 12 REFUSALS
do
    local d = world("refusals", { rows = rows(BASE), depcounts = DEPS })
    local empty = world("empty", { rows = "" })
    local cases = {
        { d, { "solaris" } }, { d, { "linux", "--budget", "0" } }, { d, { "linux", "--budget", "x" } },
        { d, { "linux", "--bogus" } }, { empty, { "linux", "--seed", "s" } }, { d, { "linux", "--tier", "gpt" } },
    }
    local bad = {}
    for _, c in ipairs(cases) do
        local ok, why = wsame("refuse " .. table.concat(c[2], " "), c[1], c[2], nil, function(o) return o:find("^refused:") ~= nil end)
        if not ok then bad[#bad + 1] = why end
    end
    T:arm("12 REFUSALS six refusals: same class, same text, same exit code", #bad == 0, bad[1] or "")
end

-- 13 LOCALE: the named intended difference
do
    local t = { row(5, "epic-a", "100-aaaa", "a-one"), row(5, "epic-a", "2-xx", "a-old"),
                row(0, "epic-z", "1-zz", "z-dash"), row(0, "epic-z", "10", "z-ten") }
    -- epic-a outscores epic-z on blocking, so the rank-0 rows can only ride along as urgent
    local d = world("locale", { rows = rows(t), depcounts = "a-one\t10\n" })
    local e = { TILLANDSIAS_PLAN_BIN = W.abs .. "/plan", TILLANDSIAS_SWB_WORLD = d, TILLANDSIAS_SWB_REAL_PLAN = PLAN, TILLANDSIAS_CAP_HOSTS = "" }
    local args = { "linux", "--seed", "s1", "--topk", "1" }
    local so_us, lo_us = both("locale en_US", args, e, nil, "en_US.utf8")
    local so_c, lo_c = both("locale C", args, e, nil, "C")
    local function urgent(o) return o:match("urgent=(%S+)") or "" end
    T:arm("13 LOCALE named intended difference: en_US .sh pulls z-ten, the Lua pulls z-dash (byte order) in every locale",
        urgent(so_us) == "z-ten" and urgent(lo_us) == "z-dash" and urgent(so_c) == "z-dash" and urgent(lo_c) == "z-dash",
        "sh(en_US)=" .. urgent(so_us) .. " lua(en_US)=" .. urgent(lo_us) .. " sh(C)=" .. urgent(so_c) .. " lua(C)=" .. urgent(lo_c)
            .. "\n" .. so_us:sub(1, 300))
end

-- 14 MUTANT: drop cksum's length step
do
    local src = fs.read(LUA) or ""
    local mutant, n = src:gsub("    while n > 0 do byte%(n & 0xFF%); n = n >> 8 end\n", "")
    local M = T:scratch("mutant")
    fs.write(M.rel .. "/swb-mutant.lua", mutant)
    local differs = false
    for _, sd in ipairs({ "a", "b", "c", "d", "e", "f", "g", "h" }) do
        local so = lua({ "linux", "--seed", sd, "--topk", "5" })
        local lo = lua({ "linux", "--seed", sd, "--topk", "5" }, nil, M.rel .. "/swb-mutant.lua")
        if so ~= lo then differs = true; break end
    end
    T:arm("14 MUTANT the Lua without cksum's length step picks differently for some seed", n == 1 and differs, "replaced=" .. n)
end

T:finish()
