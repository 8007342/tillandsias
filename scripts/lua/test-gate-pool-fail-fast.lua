#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME XDG_RUNTIME_DIR TOOLBOX_PATH container
-- @trace order:2430-ffst, order:2785-22yi
--
-- test-gate-pool-fail-fast.lua — under the gate-step POOL, a red ends the gate without paying for the
-- rest of the pool, and TILLANDSIAS_GATE_STEP_ORDER starts the likeliest reds first.
-- The real build.sh step loop runs over a scratch root: one fast red step (a) and six slow green steps,
-- each sleeping SLOW seconds, at jobs=2.
--
--   1 ORDERED   with the order file naming the red first: rc 1, a named, well under the pool's
--               green pool's time less one slow step (before 2430 the pool waited for every worker)
--   2 UNORDERED filename order still fails fast: the red is named before the whole pool ran
--   3 GREEN     an all-green pool is unchanged: rc 0, every step ran
--   4 KEEP-GOING --keep-going still runs every step and names the red
--   5 WIDTH     the real gate's default pool width, derived from cores and MemAvailable (2785-22yi)
--
-- Usage: tillandsias-plan script run scripts/lua/test-gate-pool-fail-fast.lua
-- Verdict: ok:gate-pool-fail-fast:<n> arms | violation:gate-pool-fail-fast:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("gate-pool-fail-fast")
local ROOT = fixture.repo_root()
local U = text.trim((proc.run({ argv = { "uname", "-s" }, timeout_ms = 10000 }).stdout) or "")
if U ~= "Linux" and U ~= "Darwin" then
    verdict.emit("skip:gate-pool-fail-fast:" .. U .. "-re-execs-build-sh-into-wsl", 0)
end
local S = T:scratch()
local SLOW = 4

local function step(dir, n, name, rc, secs)
    fs.write(dir.rel .. "/scripts/s-" .. name .. ".sh",
        "#!/usr/bin/env bash\nsleep " .. secs .. "\necho step-" .. name .. "-ran\nexit " .. rc .. "\n")
    fs.write(dir.rel .. "/scripts/gate-steps.d/" .. n .. "-" .. name .. ".step", table.concat({
        'STEP_DESC="pool fail-fast fixture step ' .. name .. '"',
        'STEP_SCRIPT="scripts/s-' .. name .. '.sh"',
        'STEP_ERROR="step ' .. name .. ' failed"',
        'STEP_OK="step ' .. name .. ' passed"',
    }, "\n") .. "\n")
end
local function mkroot(name, red)
    local d = { rel = S.rel .. "/" .. name, abs = S.abs .. "/" .. name }
    fs.mkdir(d.rel .. "/scripts/gate-steps.d")
    for i, s in ipairs{ "b", "c", "d", "e", "f", "g" } do step(d, tostring(100 * i), s, 0, SLOW) end
    if red then step(d, "900", "a", 1, 0) end  -- LAST by filename: only the order file starts it first
    return d
end
local mixed, green = mkroot("mixed", true), mkroot("green", false)
local ORDER = S.rel .. "/order"
fs.write(ORDER, "900-a.step\n")

local function gate(r, extra)
    extra = extra or {}
    local argv = { fixture.posix_shell(), ROOT .. "/build.sh", "--gate-steps", r.abs }
    if extra.kg then argv[#argv + 1] = "--keep-going" end
    local t0 = time.now_ms()
    local res = proc.run({ argv = argv, timeout_ms = 300000, cwd = ROOT,
        env = { PATH = env.get("PATH"), HOME = env.get("HOME"), XDG_RUNTIME_DIR = env.get("XDG_RUNTIME_DIR"),
                TOOLBOX_PATH = env.get("TOOLBOX_PATH"), container = env.get("container"),
                TILLANDSIAS_GATE_STEP_JOBS = "2", TILLANDSIAS_GATE_STEP_ORDER = extra.order } })
    local o = (res.stdout or "") .. (res.stderr or "")
    local ran = 0
    for _ in o:gmatch("step%-[a-g]%-ran") do ran = ran + 1 end
    return res.code, o, (time.now_ms() - t0) / 1000, ran
end
local function has(o, s) return o:find(s, 1, true) ~= nil end
local function why(rc, s, ran, o) return ("rc=%s %.1fs ran=%d\n%s"):format(tostring(rc), s, ran, o:sub(-1500)) end

-- green first: the first build.sh run pays its cold preamble, which is not the pool's cost
local rc, o, s, ran = gate(green)
local green_s = s
out.line(("measure: green %.1fs, %d step(s) ran"):format(s, ran))
T:arm("3 GREEN an all-green pool runs every step, rc 0", rc == 0 and ran == 6, why(rc, s, ran, o))

rc, o, s, ran = gate(mixed, { order = S.abs .. "/order" })
out.line(("measure: ordered red %.1fs, %d step(s) ran"):format(s, ran))
T:arm("1 ORDERED the red dispatched first ends the gate before the pool's slow steps all ran",
    rc == 1 and has(o, "step a failed") and ran < 7 and s < green_s - SLOW, why(rc, s, ran, o))

rc, o, s, ran = gate(mixed)
out.line(("measure: unordered red %.1fs, %d step(s) ran"):format(s, ran))
T:arm("2 UNORDERED the red is still named, rc 1", rc == 1 and has(o, "step a failed"), why(rc, s, ran, o))

rc, o, s, ran = gate(mixed, { kg = true, order = S.abs .. "/order" })
T:arm("4 KEEP-GOING every step still runs and the red is named",
    rc == 1 and ran == 7 and has(o, "red-step:900-a.step:"), why(rc, s, ran, o))

-- 5 WIDTH (2785-22yi): the real gate's default pool width is DERIVED from this
-- host, never a flat number. build.sh's own _gs_derive_jobs, cut from the file
-- (not a copy), is run against fake hosts: min(nproc-1, MemAvailable/floor-1),
-- clamped to 1..4, and 1 whenever an input cannot be read.
local src = fs.read("build.sh") or ""
local fn = src:match("\n(_gs_derive_jobs%(%) {\n.-\n}\n)")
local W = T:scratch("width")
local function mi(name, kb)
    fs.write(W.rel .. "/" .. name, kb and ("MemTotal: 1 kB\nMemAvailable:    " .. kb .. " kB\n") or "MemTotal: 1 kB\n")
    return W.abs .. "/" .. name
end
local cases = {  -- nproc, meminfo, floor MB, expected width
    { "12", mi("yoga", 9675288), "1024", "4", "cores and memory both allow more: capped at 4" },
    { "2",  mi("floor", 2097152), "1024", "1", "a 2-core 2 GiB floor host runs serially" },
    { "8",  mi("mem", 2097152),   "512",  "3", "memory, not cores, is the limit" },
    { "3",  mi("cpu", 9675288),   "1024", "2", "cores, not memory, is the limit" },
    { "1",  mi("one", 1048576),   "1024", "1", "below every limit still floors at 1" },
    { "12", mi("none", nil),      "1024", "1", "no MemAvailable line gives 1" },
    { "",   mi("yoga2", 9675288), "1024", "1", "an unreadable nproc gives 1" },
    { "12", mi("yoga3", 9675288), "0",    "1", "a zero floor gives 1, not a division" },
}
local script = (fn or "") .. "\n"
for _, c in ipairs(cases) do
    script = script .. ("_gs_derive_jobs '%s' '%s' '%s'\n"):format(c[1], c[2], c[3])
end
fs.write(W.rel .. "/derive.sh", script)
local dr = proc.run({ argv = { fixture.posix_shell(), W.abs .. "/derive.sh" }, timeout_ms = 30000 })
local lines = text.lines(dr.stdout or "")
local bad = {}
for i, c in ipairs(cases) do
    local w = (lines[i] or ""):match("^(%d+) ")
    if w ~= c[4] then bad[#bad + 1] = c[5] .. ": want " .. c[4] .. " got [" .. tostring(lines[i]) .. "]" end
end
T:arm("5 WIDTH the default pool width is derived from cores and memory, 1..4, and 1 on any unreadable input",
    fn ~= nil and #lines >= #cases and #bad == 0,
    fn == nil and "build.sh has no _gs_derive_jobs() block" or table.concat(bad, " ; "))

T:finish()
