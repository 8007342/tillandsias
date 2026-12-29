#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:1500-gu5r, order:1518-8p5k, order:2181-dlcp, order:2672-nn9p, spec:ci-release
-- @env PATH HOME TILLANDSIAS_PREFLIGHT_TIMEOUT TILLANDSIAS_DOOR_DECIDER_DIR TILLANDSIAS_PLAN_BIN TILLANDSIAS_SCRIPT_RUNNER_BIN
--
-- test-deciders-within-door-deadline.lua — the push deciders that used to
-- outlive the preflight door's 5 s deadline each finish inside it, run exactly
-- as the door runs a guard: its own session (setsid), stdin closed, a 5 s
-- bound. Ported from the .sh of the same name (order 2181-dlcp); same
-- population, same per-decider lines, same outcome.
--
-- Measured on yoga 2026-09-29 before -> after: check-bash-dialect 14.5 -> 3.7 s,
-- check-terminology 19 -> 0.1 s, check-all-fragments-intact 14.3 -> 0.6 s,
-- check-carry-forward 13 -> <1 s, check-plan-binary-probe-usage 6.0 -> 0.5 s.
-- A decider that hits the bound fails BY NAME with its measured time, so a
-- regression names the guard that grew instead of reddening the door's budget.
--
-- ORDER 1518-8p5k (coordinator ruling 2026-09-30): check-groundtruth-regime-
-- invariance is DECLARED, not timed. Its floor is one live synthesis, a host
-- property, and it carries `# preflight: gate-only-decider — <reason>` so the
-- door names it instead of deadline-skipping it. It must not drop out of this
-- list in silence: its declaration is ASSERTED, and removing it turns this red.
--
-- Usage: tillandsias-plan script run scripts/lua/test-deciders-within-door-deadline.lua
-- Verdicts:
--   ok:deciders-within-door-deadline:<n>/<n>                     exit 0
--   violation:deciders-within-door-deadline:<ok>/<n>             exit 1
--   could-not-run:deciders-within-door-deadline:no-timeout-binary exit 2
--
-- A GUARD MUST ASSERT ITS POPULATION (coordinator, 2026-12-08). Without a
-- runnable plan binary every decider exited 127 in 0 s and each line read
-- "finished inside the door deadline": a decider that never ran was counted
-- as fast. Now rc 126/127 fails BY NAME, the runner resolves to the checkout's
-- target/release build before PATH, and a host with neither `timeout` nor
-- `gtimeout` answers could-not-run instead of timing nothing.

local NAME = "deciders-within-door-deadline"
local function fixture_abs(p)
    return text.trim(proc.run({ argv = { "pwd" }, timeout_ms = 5000 }).stdout or "") .. "/" .. p
end
local DEADLINE = env.get("TILLANDSIAS_PREFLIGHT_TIMEOUT")
if DEADLINE == nil or DEADLINE == "" then DEADLINE = "5" end
local DECIDERS = { "check-bash-dialect", "check-terminology", "check-all-fragments-intact",
    "check-carry-forward", "check-plan-binary-probe-usage" }
local DECLARED = { "check-groundtruth-regime-invariance" }
local DIR = env.get("TILLANDSIAS_DOOR_DECIDER_DIR")
if DIR == nil or DIR == "" then DIR = "scripts" end

local PLAN = env.get("TILLANDSIAS_SCRIPT_RUNNER_BIN")
if PLAN == nil or PLAN == "" then PLAN = require("common.fixture").named_plan_binary() end
if (PLAN == nil or PLAN == "") and fs.exists("target/release/tillandsias-plan") then
    PLAN = fixture_abs("target/release/tillandsias-plan")
end
if PLAN == nil or PLAN == "" then PLAN = require("common.fixture").plan_binary() end
if PLAN == "" then verdict.emit("could-not-run:deciders-within-door-deadline:no-plan-binary", 3) end
local E = { PATH = env.get("PATH"), HOME = env.get("HOME") }
local function run(argv, ms) return proc.run({ argv = argv, env = E, timeout_ms = ms or 60000 }) end
-- The bound the door applies: GNU `timeout`, or Homebrew's `gtimeout`. Probed
-- by RUNNING it. Neither present means nothing below can be timed.
local TIMEOUT = nil
for _, t in ipairs({ "timeout", "gtimeout" }) do
    if run({ t, "1", "true" }).code == 0 then TIMEOUT = t; break end
end
if not TIMEOUT then
    log.raw("  why: neither timeout nor gtimeout runs on this host, so no decider can be bounded the way the door bounds it")
    log.raw("  remedy: install coreutils (brew install coreutils provides gtimeout), then re-run")
    verdict.emit("could-not-run:" .. NAME .. ":no-timeout-binary", 2)
end
out.line("note: timeout=" .. TIMEOUT .. " runner=" .. PLAN)
-- Probe setsid by running it: proc.run denies `sh -c`, so a `command -v`
-- probe through sh reads "absent" on every host and silently drops the
-- session the door runs each guard in.
local setsid = run({ "setsid", "--version" }).status == "exited"
out.line("note: setsid=" .. tostring(setsid))

local fail, n = 0, 0
for _, d in ipairs(DECIDERS) do
    n = n + 1
    -- 1384-ddua: a ported decider is scripts/lua/<d>.lua on the one runner.
    local argv = { TIMEOUT, "-k", "1", DEADLINE }
    if setsid then argv[#argv + 1] = "setsid" end
    if fs.exists("scripts/lua/" .. d .. ".lua") then
        for _, a in ipairs({ PLAN, "script", "run", "scripts/lua/" .. d .. ".lua" }) do argv[#argv + 1] = a end
    else
        for _, a in ipairs({ "bash", "scripts/" .. d .. ".sh" }) do argv[#argv + 1] = a end
    end
    local t0 = time.now_ms()
    local r = run(argv, (tonumber(DEADLINE) + 5) * 1000)
    local took = math.floor((time.now_ms() - t0) / 1000)
    if r.code == 126 or r.code == 127 or r.status ~= "exited" then
        log.raw("FAIL: " .. d .. " never ran (rc=" .. tostring(r.code) .. ", " .. tostring(r.status) .. ") — a decider that did not start is not one that finished inside the deadline")
        fail = fail + 1
    elseif r.code == 124 or r.code == 137 then
        log.raw("FAIL: " .. d .. " outlived the " .. DEADLINE .. "s door deadline (" .. took .. "s) — the door would skip it, not refuse")
        fail = fail + 1
    else
        out.line("ok:   " .. d .. " finished inside the door deadline (" .. took .. "s, rc=" .. tostring(r.code) .. ")")
    end
end

local hooks = ""
for _, h in ipairs(fs.list("scripts/hooks") or {}) do hooks = hooks .. (fs.read("scripts/hooks/" .. h) or "") end
for _, d in ipairs(DECLARED) do
    n = n + 1
    local decl = nil
    -- ORDER 2672-nn9p: a ported decider is scripts/lua/<d>.lua and comments with `--`.
    local path, file = DIR .. "/" .. d .. ".sh", d .. ".sh"
    if fs.exists(DIR .. "/lua/" .. d .. ".lua") then path, file = DIR .. "/lua/" .. d .. ".lua", d .. ".lua" end
    local lines = text.lines(fs.read(path) or "")
    for i = 1, math.min(40, #lines) do
        local m = lines[i]:match("^# preflight: gate%-only%-decider%s*(.*)$") or lines[i]:match("^%-%- preflight: gate%-only%-decider%s*(.*)$")
        if m then decl = m:gsub("^—%s*", ""):gsub("^%-%s*", ""); break end
    end
    if decl == nil or decl == "" then
        log.raw("FAIL: " .. d .. " is neither timed nor declared — it lost its 'preflight: gate-only-decider — <reason>' line, so the door would deadline-skip it in silence (1518-8p5k)")
        fail = fail + 1
    elseif text.contains(hooks, file) then
        log.raw("FAIL: " .. d .. " declares gate-only-decider but a pre-push hook runs it; the door ignores the declaration and deadline-skips it (1518-8p5k)")
        fail = fail + 1
    else
        out.line("ok:   " .. d .. " is declared gate-only-decider (the door names it; the gate runs it): " .. decl)
    end
end

-- NEGATIVE CONTROL (2672-nn9p, coordinator ruling 2026-12-07): the timing arm
-- above must catch a .lua decider over the deadline BY NAME. A planted decider
-- that busy-waits past a 1 s bound, run exactly as the loop runs one, must come
-- back 124/137; anything else means an over-deadline .lua decider would be
-- skipped in silence rather than fail loudly.
n = n + 1
local rel = "target/plan-scratch/door-deadline-" .. tostring(time.now_ms())
proc.run({ argv = { "mkdir", "-p", rel } })
fs.write(rel .. "/check-zz-slow.lua", "local t = time.now_ms()\nwhile time.now_ms() < t + 4000 do end\nverdict.ok(\"zz\", \"slow\")\n")
local slow = { TIMEOUT, "-k", "1", "1" }
if setsid then slow[#slow + 1] = "setsid" end
for _, a in ipairs({ PLAN, "script", "run", rel .. "/check-zz-slow.lua" }) do slow[#slow + 1] = a end
local rs = run(slow, 10000)
proc.run({ argv = { "rm", "-r", rel } })
if rs.code == 124 or rs.code == 137 then
    out.line("ok:   CONTROL: a planted .lua decider over a 1s bound is caught by the timing arm (rc=" .. tostring(rs.code) .. ")")
else
    log.raw("FAIL: CONTROL: a planted .lua decider over a 1s bound came back rc=" .. tostring(rs.code) .. " — the timing arm cannot see an over-deadline .lua decider")
    fail = fail + 1
end
if fail > 0 then verdict.emit("violation:" .. NAME .. ":" .. (n - fail) .. "/" .. n, 1) end
verdict.ok(NAME, n .. "/" .. n)
