-- @env PATH HOME
-- @trace order:1445-7u63, order:2410-g5vq, spec:forge-hot-cold-split
--
-- test-forge-src-budget-report.lua — when /home/forge/src (a kernel-capped tmpfs, 997-e4v2) is
-- full, the forge NAMES the exhausted source budget instead of git dying with a bare write error
-- and the clone path blaming the mirror. Ported from the .sh of the same name (2410-g5vq).
--
-- WHY. Measured 2026-09-27: lenovinha-forge's 256M tmpfs filled with a 167M .git and git died
-- mid-write; the clone-failure path's only words were "the git mirror service is unreachable or
-- has not finished initialising". forge_src_budget_report is cut from the real lib-common.sh
-- (never the whole file) and run against a stubbed `df`: a rootless host cannot fill a tmpfs.
--   1 FULL       df reports 97% used: one line naming the source budget, rc 0
--   2 NOT FULL   df reports 40% used: no output, rc 1 (a caller's generic message is left alone)
--   3 UNREADABLE df fails: no output, rc 1 (never a guess)
--   4 WIRED      both clone-failure paths call the report on the line before their FATAL line
--
-- Usage: tillandsias-plan script run scripts/lua/test-forge-src-budget-report.lua
-- Verdict: ok:forge-src-budget-report:<n> arms | violation:...

local fixture = require "common.fixture"
local T = fixture.new("forge-src-budget-report")
local SH = fixture.posix_shell()
local LIB = fs.read("images/default/lib-common.sh"):gsub("\r", "")
local fn = ("\n" .. LIB):match("\n(forge_src_budget_report%(%) {\n.-\n})\n")
T:arm("0 forge_src_budget_report is in lib-common.sh", fn ~= nil)
if not fn then T:finish() end
local d = T:scratch()
fs.write(d.rel .. "/fn.sh", fn .. "\n")
fs.mkdir(d.rel .. "/bin"); fs.mkdir(d.rel .. "/src")
local function report(used)
    local df = used == "fail" and "#!/bin/sh\nexit 1\n"
        or ('#!/bin/sh\necho "Filesystem Size Used Avail Use%% Mounted on"\necho "tmpfs 256M 249M 7M ' .. used .. '%% /home/forge/src"\n'):gsub("%%%%", "%%")
    fs.write(d.rel .. "/bin/df", df)
    T:run{ "chmod", "+x", d.abs .. "/bin/df" }
    local r = T:run{ SH, "-s", "--", d.abs, stdin = '. "$1/fn.sh"\nPATH="$1/bin:$PATH" forge_src_budget_report "$1/src"\n', timeout_ms = 30000, refusal_ok = true }
    return r.code, text.trim(r.stdout or "")
end
local c, o = report("97")
T:arm("1 a full source tmpfs is named, with its numbers",
    c == 0 and text.contains(o, "FULL: 249M of 256M (97%)") and text.contains(o, "not a mirror or network fault"), "rc=" .. tostring(c) .. " " .. o)
c, o = report("40")
T:arm("2 a source tmpfs with room says nothing", c == 1 and o == "", "rc=" .. tostring(c) .. " " .. o)
c, o = report("fail")
T:arm("3 an unreadable df reports nothing rather than guessing", c == 1 and o == "", "rc=" .. tostring(c) .. " " .. o)
local n, w, prev = 0, 0, ""
for l in (LIB .. "\n"):gmatch("([^\n]*)\n") do
    if l:find('echo "[forge] FATAL: filesystem clone failed', 1, true) or l:find('echo "[forge] FATAL: git clone failed from git:', 1, true) then
        n = n + 1
        if prev:find("forge_src_budget_report", 1, true) then w = w + 1 end
    end
    prev = l
end
T:arm("4 both clone-failure paths name the budget before failing", n == 2 and w == 2, w .. "/" .. n)
T:finish()
