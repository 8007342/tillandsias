#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:709-in2f, order:905-97xh, order:906-qi89, order:2758-9rdv, spec:meta-orchestration
-- @env PATH
--
-- test-build-cache-sweep.lua — check-build-cache-sweep.lua against the
-- scenarios litmus:build-cache-sweep-trigger pins, each run SIDE BY SIDE with
-- the pre-port scripts/check-build-cache-sweep.sh (read from git: HEAD while
-- it exists, else the parent of the commit that deleted it). Every scenario
-- must give the same exit code, the same stdout and the same marker left
-- behind (its utc= field normalised: the two runs are seconds apart).
--
-- The one designed difference (the port's header names it): an actionless
-- `stamp` printed blocked:stamp-needs-action on the .sh's STDERR; the Lua
-- prints it as its verdict on stdout. That scenario compares exit code,
-- "wrote nothing" and the word, not the stream.
--
-- HERMETIC: every run gets its own target dir and marker under a scratch dir,
-- and HOME points into scratch too, so the host's real marker is never read or
-- written (the litmus's own "real marker untouched" step).
--
-- Usage: tillandsias-plan script run scripts/lua/test-build-cache-sweep.lua
-- Verdict: ok:build-cache-sweep-fixture:<n> arms | violation:...

local fixture = require "common.fixture"
local T = fixture.new("build-cache-sweep-fixture")
local PLAN, ROOT = fixture.plan_binary(), fixture.repo_root()
if PLAN == "" then T:refuse("no-plan-binary") end
local SH = fixture.which("bash")
if not SH then T:skip("no-bash (the pre-port .sh is bash)") end
local LUA = ROOT .. "/scripts/lua/check-build-cache-sweep.lua"
local SH_REL = "scripts/check-build-cache-sweep.sh"

-- The pre-port .sh: the live file while it exists, else from git.
local old_src = fs.exists(SH_REL) and fs.read(SH_REL) or nil
local old_from = "worktree"
if not old_src then
    local del = text.trim(T:run{ "git", "log", "-1", "--format=%H", "--diff-filter=D", "--", SH_REL, cwd = ROOT }.stdout or "")
    if del == "" then T:skip("no .sh and no commit deleting it (shallow clone?)") end
    local r = T:run{ "git", "show", del .. "^:" .. SH_REL, cwd = ROOT }
    if r.code ~= 0 then T:skip("cannot read " .. SH_REL .. " at " .. del:sub(1, 9) .. "^ (shallow clone?)") end
    old_src, old_from = r.stdout, del:sub(1, 9) .. "^"
end
local W = T:scratch("sweep")
fs.write(W.rel .. "/old.sh", old_src)

-- A date N days from today, UTC, GNU or BSD date (the litmus's own form).
local function day(n)
    if n == 0 then return text.trim(T:run{ "date", "-u", "+%Y-%m-%d" }.stdout or "") end
    local bsd = T:run{ "date", "-u", "-v" .. (n > 0 and "+" or "") .. n .. "d", "+%Y-%m-%d" }
    if bsd.code == 0 then return text.trim(bsd.stdout or "") end
    return text.trim(T:run{ "date", "-u", "-d", n .. " days", "+%Y-%m-%d" }.stdout or "")
end

local seq = 0
-- One scenario, one side. s = { bytes=, no_target=, marker=, env=, args=, prestamp= }
local function side(which, s)
    seq = seq + 1
    local d = W.rel .. "/" .. which .. seq
    fs.mkdir(d); fs.mkdir(d .. "/c"); fs.mkdir(d .. "/home")
    local tdir = W.abs .. "/" .. which .. seq .. "/t"
    if not s.no_target then
        fs.mkdir(d .. "/t")
        fs.write(d .. "/t/x", string.rep("\0", s.bytes or 1000))
    end
    local mrel, mabs = d .. "/c/m", W.abs .. "/" .. which .. seq .. "/c/m"
    if s.marker then fs.write(mrel, s.marker) end
    local e = { PATH = env.get("PATH") or "/usr/bin:/bin", HOME = W.abs .. "/" .. which .. seq .. "/home",
        TILLANDSIAS_BUILD_CACHE_DIR = tdir, TILLANDSIAS_BUILD_CACHE_SWEEP_MARKER = mabs, TILLANDSIAS_HOST_KIND = "" }
    for k, v in pairs(s.env or {}) do e[k] = v end
    local function invoke(args)
        local argv
        if which == "sh" then argv = { SH, W.abs .. "/old.sh" }
        else argv = { PLAN, "script", "run", LUA }; if #args > 0 then argv[#argv + 1] = "--" end end
        for _, a in ipairs(args) do argv[#argv + 1] = a end
        local spec = { cwd = ROOT, env = e, timeout_ms = 60000 }
        for k, v in ipairs(argv) do spec[k] = v end
        return T:run(spec)
    end
    if s.prestamp then invoke({ "stamp", "--host", "t", "--action", "cargo-clean:done" }) end
    local r = invoke(s.args or {})
    local m = fs.exists(mrel) and fs.read(mrel) or nil
    if m then m = m:gsub("utc=%S+", "utc=<t>") end
    local o = text.trim(r.stdout or "")
    -- `show`: the Lua adds a verdict line after the dump (its designed difference).
    if which == "lua" and (s.args or {})[1] == "show" then o = o:gsub("\nok:build%-cache%-sweep%-show$", "") end
    return { code = r.code, out = o, err = r.stderr or "", marker = m }
end

local SCEN = {
    { "fresh and small is a no-op", { marker = "date=" .. day(0) .. " utc=x host=t action=cargo-clean:done\n" },
        function(r) return r.code == 0 and r.out:find("^ok:build%-cache%-sweep%-not%-due:") end },
    { "size wins over a fresh marker", { marker = "date=" .. day(0) .. " utc=x host=t action=cargo-clean:done\n", env = { TILLANDSIAS_BUILD_CACHE_MAX_GIB = "0" } },
        function(r) return r.code == 1 and r.out:find(":reason=over%-size$") end },
    { "the byte count tracks real content", { bytes = 2097152 },
        function(r) local b = tonumber(r.out:match(":bytes=(%d+):") or "") return b and b >= 1048576 end },
    { "staleness fires on its own", { marker = "date=" .. day(-30) .. " utc=x host=t action=cargo-clean:done\n" },
        function(r) return r.code == 1 and r.out:find(":reason=stale%-%d+d$") end },
    { "corrupt marker is due and named", { marker = "garbage\n" },
        function(r) return r.code == 1 and r.out:find(":marker=unreadable:reason=unreadable%-marker$") end },
    { "initialised, not swept, and the marker says so", {},
        function(r) return r.code == 0 and r.out:find(":reason=no%-marker%-initialised%-under%-threshold$") and (r.marker or ""):find("NO-SWEEP-PERFORMED", 1, true) end },
    { "bloat still fires and no clock was started", { env = { TILLANDSIAS_BUILD_CACHE_MAX_GIB = "0" } },
        function(r) return r.code == 1 and r.out:find(":reason=over%-size$") and r.marker == nil end },
    { "legacy one-day-ahead marker is fresh", { marker = "date=" .. day(1) .. " utc=x host=legacy action=cargo-clean:done\n" },
        function(r) return r.code == 0 and r.out:find("^ok:build%-cache%-sweep%-not%-due:") end },
    { "a far-future marker is still refused", { marker = "date=" .. day(10) .. " utc=x host=bad action=cargo-clean:done\n" },
        function(r) return r.code == 1 and r.out:find(":reason=unreadable%-marker$") end },
    { "forge exempt", { env = { TILLANDSIAS_HOST_KIND = "forge" } },
        function(r) return r.code == 0 and r.out == "skip:forge-exempt" end },
    { "stamp round-trips", { prestamp = true },
        function(r) return r.code == 0 and r.out:find("^ok:build%-cache%-sweep%-not%-due:") end },
    { "a stamp's date= is UTC and matches utc= (TZ=Pacific/Kiritimati)", { args = { "stamp", "--host", "t", "--action", "cargo-clean:done" }, env = { TZ = "Pacific/Kiritimati" } },
        function(r) return r.code == 0 and (r.marker or ""):find("^date=" .. day(0):gsub("%-", "%%-") .. " ") end },
    { "a missing target dir is 0 bytes", { no_target = true, marker = "date=" .. day(0) .. " utc=x host=t action=cargo-clean:done\n" },
        function(r) return r.code == 0 and r.out:find(":bytes=0:gib=0:") end },
    { "show prints the marker", { marker = "date=" .. day(0) .. " utc=x host=t action=a\n", args = { "show" } },
        function(r) return r.code == 0 and r.out:find("^date=") end },
    { "an unknown subcommand is blocked", { args = { "bogus" } },
        function(r) return r.code == 2 and r.out == "blocked:unknown-subcommand:bogus" end },
}

for i, sc in ipairs(SCEN) do
    local name, s, prop = sc[1], sc[2], sc[3]
    local a, b = side("sh", s), side("lua", s)
    T:arm(i .. " " .. name .. " (lua)", prop(b) and true or false, "rc=" .. tostring(b.code) .. " out=" .. b.out .. " err=" .. b.err:sub(1, 200))
    T:arm(i .. " " .. name .. " (parity with the .sh at " .. old_from .. ")",
        a.code == b.code and a.out == b.out and a.marker == b.marker,
        "sh rc=" .. tostring(a.code) .. " [" .. a.out .. "] marker=[" .. tostring(a.marker) .. "] | lua rc=" .. tostring(b.code)
            .. " [" .. b.out .. "] marker=[" .. tostring(b.marker) .. "]")
end

-- The designed difference: an actionless stamp. Same exit, nothing written,
-- same word; the .sh said it on stderr, the Lua says it as its verdict.
local na = { args = { "stamp", "--host", "t" } }
local a, b = side("sh", na), side("lua", na)
T:arm((#SCEN + 1) .. " an actionless stamp is refused and writes nothing (both)",
    a.code == 2 and b.code == 2 and a.marker == nil and b.marker == nil
        and a.err:find("blocked:stamp-needs-action", 1, true) ~= nil and b.out == "blocked:stamp-needs-action",
    "sh rc=" .. tostring(a.code) .. " err=" .. a.err:sub(1, 120) .. " | lua rc=" .. tostring(b.code) .. " out=" .. b.out)

T:finish()
