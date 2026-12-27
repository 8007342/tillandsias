#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:766-7zqf, order:2708-itkj
-- @env PATH HOME
-- inputs: scripts/lua/generate-dashboard.lua scripts/build-image.sh scripts/plan-binary-probe.sh lib/lua/common/
--
-- test-generate-dashboard.lua — fixture for scripts/lua/generate-dashboard.lua
-- (the .sh until 2708-itkj). Each arm writes a scratch metrics JSONL.
--
--   1 RENDER    the last 20 forge rows become the charts and the latest table;
--               other images are ignored; a missing field prints as the .sh did
--   2 EMPTY     no forge rows still renders one point (`echo "" | wc -l`)
--   3 REFUSE    NEGATIVE: a poorer series never overwrites a richer dashboard
--               (766-7zqf), and says so on stderr with exit 0
--   4 NO-INPUT  a missing metrics file is a named skip, nothing written
--   5 USAGE     a missing argument is refused
--   6 MUTANT    a generator without the 766-7zqf refusal destroys arm 3's file
--   7 CALLER    build-image.sh's marked block, run from a root with no plan binary,
--               says skip:generate-dashboard:no-plan-binary by name and leaves
--               the dashboard untouched; with a runnable binary it regenerates
--
-- Verdict: ok:generate-dashboard-fixture:<n> arms | violation:...

local fixture = require "common.fixture"
local T = fixture.new("generate-dashboard-fixture")
local PLAN = fixture.plan_binary()
if PLAN == "" then T:refuse("no-plan-binary") end
local SUBJECT = "scripts/lua/generate-dashboard.lua"

local function metrics(rows)
    local d = T:scratch()
    local t = {}
    for _, r in ipairs(rows) do t[#t + 1] = json.encode(r) end
    fs.write(d.rel .. "/m.jsonl", table.concat(t, "\n") .. "\n")
    return d
end
local function run(args, subject)
    local argv = { PLAN, "script", "run", subject or SUBJECT, "--" }
    for _, a in ipairs(args) do argv[#argv + 1] = a end
    argv.env_unset = { "TILLANDSIAS_*" }; argv.timeout_ms = 60000
    local r = T:run(argv)
    local ls = text.lines(text.trim(r.stdout or ""))
    return ls[#ls] or "", r.code, r.stderr or ""
end

local rows = {}
for i = 1, 22 do
    rows[#rows + 1] = { image = "forge", duration_s = 100 + i, size_bytes = i * 1048576 * 10,
        bytes_downloaded = i * 1048576, cache_hits = i }
    rows[#rows + 1] = { image = "proxy", duration_s = 1 }
end
rows[#rows + 1] = { image = "forge", size_bytes = 3145728 } -- no duration_s, no downloads
local d = metrics(rows)
local v, c = run({ d.abs .. "/m.jsonl", d.abs .. "/dash.md" })
local o = fs.read(d.rel .. "/dash.md") or ""
T:arm("1 RENDER the last 20 forge rows render, other images ignored, a missing field as the .sh printed it",
    c == 0 and v == "ok:generate-dashboard:20-points"
        and text.contains(o, '    x-axis "Builds" 1 -> 20\n')
        and text.contains(o, "    line [104,105,106,107,108,109,110,111,112,113,114,115,116,117,118,119,120,121,122,null]")
        and text.contains(o, "| Duration | nulls |") and text.contains(o, "| Image Size | 3 MB |")
        and text.contains(o, "| Bytes Downloaded | 0 MB |") and text.contains(o, "| Cache Hits (steps) | 0 |"), v .. "\n" .. o:sub(1, 400))

local e = metrics({ { image = "proxy", duration_s = 1 } })
v, c = run({ e.abs .. "/m.jsonl", e.abs .. "/dash.md" })
local oe = fs.read(e.rel .. "/dash.md") or ""
T:arm("2 EMPTY no forge rows still renders one point", c == 0 and v == "ok:generate-dashboard:1-points"
    and text.contains(oe, "    line []") and text.contains(oe, "    bar [0]"), v)

local R = metrics({ { image = "proxy", duration_s = 1 } })
fs.write(R.rel .. "/dash.md", o)
local err
v, c, err = run({ R.abs .. "/m.jsonl", R.abs .. "/dash.md" })
T:arm("3 REFUSE a poorer series never overwrites a richer dashboard",
    c == 0 and v == "skip:generate-dashboard:refused-poorer:0<20" and fs.read(R.rel .. "/dash.md") == o
        and text.contains(err, "REFUSED: local telemetry carries 0 forge build point(s)"), v)

local N = T:scratch()
v, c = run({ N.abs .. "/absent.jsonl", N.abs .. "/dash.md" })
T:arm("4 NO-INPUT a missing metrics file is a named skip, nothing written",
    c == 0 and v == "skip:generate-dashboard:no-metrics-file" and not fs.exists(N.rel .. "/dash.md"), v)

v, c = run({})
T:arm("5 USAGE a missing argument is refused", c == 3 and v == "refused:generate-dashboard:usage", v)

local src = fs.read(SUBJECT) or ""
local mut = src:gsub("if new_points < old_points then", "if false then", 1)
local M = T:scratch("mutant")
fs.write(M.rel .. "/gd.lua", mut)
fs.write(R.rel .. "/dash.md", o)
v, c = run({ R.abs .. "/m.jsonl", R.abs .. "/dash.md" }, M.rel .. "/gd.lua")
T:arm("6 MUTANT a generator without the 766-7zqf refusal destroys arm 3's richer file",
    mut ~= src and fs.read(R.rel .. "/dash.md") ~= o, v)

-- 7: the caller's block, extracted between its markers and run as the image build runs it.
local bi = fs.read("scripts/build-image.sh") or ""
local block = bi:match("# >>> generate%-dashboard[^\n]*\n(.-)\n# <<< generate%-dashboard")
local function caller(root, plan)
    local env = { PATH = "/usr/bin:/bin" }
    if plan then env.TILLANDSIAS_PLAN_BIN = plan end
    local r = T:run{ fixture.posix_shell(), "-s", stdin = table.concat({
        "ROOT=" .. root, "METRICS_FILE=" .. root .. "/m.jsonl", "DASHBOARD_FILE=" .. root .. "/dash.md", block or "exit 9" }, "\n") .. "\n",
        env_unset = { "TILLANDSIAS_*", "CARGO_TARGET_DIR" }, env = env, timeout_ms = 60000 }
    return r.code, (r.stdout or "") .. (r.stderr or "")
end
local C = metrics(rows)
fs.mkdir(C.rel .. "/scripts/lua")
fs.write(C.rel .. "/scripts/lua/generate-dashboard.lua", src)
fs.write(C.rel .. "/scripts/plan-binary-probe.sh", fs.read("scripts/plan-binary-probe.sh"))
fs.write(C.rel .. "/dash.md", "committed\n")
local c1, o1 = caller(C.abs, nil)
local kept = fs.read(C.rel .. "/dash.md") == "committed\n"
local c2, o2 = caller(C.abs, PLAN)
local regen = text.contains(fs.read(C.rel .. "/dash.md") or "", '    x-axis "Builds" 1 -> 20')
T:arm("7 CALLER with no plan binary the image build names the skip and keeps the dashboard; with one it regenerates",
    block ~= nil and c1 == 0 and text.contains(o1, "skip:generate-dashboard:no-plan-binary") and kept and c2 == 0 and regen,
    "block=" .. tostring(block ~= nil) .. " c1=" .. tostring(c1) .. " kept=" .. tostring(kept) .. " c2=" .. tostring(c2)
        .. " regen=" .. tostring(regen) .. " " .. o1:sub(1, 200) .. " | " .. o2:sub(1, 200))

T:finish()
