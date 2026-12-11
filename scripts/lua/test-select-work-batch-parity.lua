-- @trace order:2789-ecby
-- inputs: scripts/select-work-batch.sh scripts/lua/select-work-batch.lua scripts/plan-binary-probe.sh scripts/agent-identity.sh lib/lua/common/ crates/tillandsias-plan/
-- @env PATH HOME
--
-- test-select-work-batch-parity.lua — stage 1 of the select-work-batch port
-- (triage R9): the Lua must pick the SAME batch as the .sh it will replace.
--
-- Each world is a recorded ledger: a stub plan binary replays fixed select-rows,
-- blocking-counts, capability-matrix and status answers from files, so the .sh
-- and the .lua read identical input. Both run with every host input pinned
-- (seed, host tier, tool caps, route rotation, workstation) and the cross-branch
-- checker replaced by a stub. Parity is the .sh's whole stdout, exit code, and
-- the refusal class, against the Lua's stdout minus its final verdict line.
--
--   1  LIVE       the real ledger of this checkout, 20 role/seed/budget/topk sets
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
--                 two rank-0 rows "1-zz" and "10", the .sh under en_US.utf8 pulls
--                 "10" (locale collation ignores "-") and the Lua pulls "1-zz"
--                 (byte order, the same on every host); under LC_ALL=C both pull "1-zz"
--  14  MUTANT     the Lua with its cksum's length step removed picks differently
--                 somewhere in arm 1 (the seed hash is exercised)
--
-- GRAMMAR ok:select-work-batch-parity:<n> arms | violation:select-work-batch-parity:<n>-failed
--       | skip:select-work-batch-parity:no-plan-binary

local fixture = require "common.fixture"
local T = fixture.new("select-work-batch-parity")
local ROOT = fixture.repo_root()
local SH = fixture.posix_shell()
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

-- both implementations, one world; returns sh_out, lua_out, sh_code, lua_code
local function both(args, envx, lua_path, locale)
    local e = { PATH = PATH, HOME = env.get("HOME") or "", LC_ALL = locale or "C",
        TILLANDSIAS_HOST_TIER = "general", TILLANDSIAS_HOST_CAPS = "", TILLANDSIAS_ROUTE_ROT = "0",
        TILLANDSIAS_WORKSTATION = "lenovinha", TILLANDSIAS_XBRANCH_CHECK = "/nonexistent", TILLANDSIAS_PLAN_BIN = PLAN }
    for k, v in pairs(envx or {}) do e[k] = v end
    local a = { SH, ROOT .. "/scripts/select-work-batch.sh" }
    for _, x in ipairs(args) do a[#a + 1] = x end
    a.cwd = ROOT; a.env = e; a.env_unset = { "TILLANDSIAS_*", "GIT_*" }; a.timeout_ms = 300000
    local s = T:run(a)
    local l = { PLAN, "script", "run", lua_path or LUA, "--" }
    for _, x in ipairs(args) do l[#l + 1] = x end
    local le = {}
    for k, v in pairs(e) do le[k] = v end
    l.cwd = ROOT; l.env = le; l.env_unset = { "TILLANDSIAS_*", "GIT_*" }; l.timeout_ms = 300000; l.refusal_ok = true
    local r = T:run(l)
    return norm(s.stdout or ""), strip_verdict(r.stdout or ""), s.code, r.code
end
local function same(tag, args, envx, extra_ok)
    local so, lo, sc, lc = both(args, envx)
    local ok = so == lo and sc == lc and so ~= "" and (extra_ok == nil or extra_ok(so))
    return ok, tag .. " sh_rc=" .. tostring(sc) .. " lua_rc=" .. tostring(lc) .. "\n--sh--\n" .. so:sub(1, 700) .. "\n--lua--\n" .. lo:sub(1, 700)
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
    local bad = {}
    for _, a in ipairs(sets) do
        local ok, why = same(table.concat(a, " "), a)
        if not ok then bad[#bad + 1] = why end
    end
    T:arm("1 LIVE 20 role/seed/budget/topk sets over this checkout's ledger agree", #bad == 0 and #sets == 20,
        (bad[1] or "") .. " (" .. #bad .. " of " .. #sets .. " differ)")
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
    local so_us, lo_us = both(args, e, nil, "en_US.utf8")
    local so_c, lo_c = both(args, e, nil, "C")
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
        local so, lo = both({ "linux", "--seed", sd, "--topk", "5" }, nil, M.rel .. "/swb-mutant.lua")
        if so ~= lo then differs = true; break end
    end
    T:arm("14 MUTANT the Lua without cksum's length step picks differently for some seed", n == 1 and differs, "replaced=" .. n)
end

T:finish()
