#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME TILLANDSIAS_PLAN_BIN TILLANDSIAS_SCRIPT_RUNNER_BIN
-- @trace spec:ci-release, order:1307-kic6, order:787-f7dh
--
-- test-fragment-batch-never-collapses-verdicts.lua — the batched fragment
-- subcommands may not buy speed by losing a verdict. Lua port of the .sh fixture.
--
-- check-fragment-status-loss.lua batches three per-fragment plan-binary calls
-- (yolanda: ~523 s -> ~250 s -> 9 s once a second per-item spawn was hoisted).
-- One UNPARSEABLE fragment is planted among good ones; per subcommand
-- (fragment-terminal-events, fragment-event-packets, fragment-misplaced-definitions):
--   1 the bad file has its own `unparseable<TAB><path>` frame
--   2 each good file has its own `ok<TAB><path>` frame
--   3 at least one frame per input (a collapsed batch prints fewer)
-- and the single-path contract every legacy caller depends on:
--   4 an unparseable fragment exits 3 (787-f7dh)
--   5 a good fragment prints bare ids, no frames
-- Frames are matched per line, by status and path; the .sh matched substrings
-- across the whole output, so one good file's "ok" could vouch for another.
--
-- Usage: tillandsias-plan script run scripts/lua/test-fragment-batch-never-collapses-verdicts.lua
-- Verdict: ok:fragment-batch-never-collapses-verdicts:all | violation:fragment-batch-never-collapses-verdicts:<n>-failed

local NAME = "fragment-batch-never-collapses-verdicts"
local fixture = require("common.fixture")
local top = proc.run({ argv = { "git", "rev-parse", "--show-toplevel" }, timeout_ms = 30000 })
local ROOT = text.trim(top.stdout or "")
if top.code ~= 0 or ROOT == "" then verdict.could_not_run(NAME, "git rev-parse --show-toplevel did not answer") end

local PLAN = fixture.named_plan_binary()
if not PLAN or PLAN == "" then PLAN = env.get("TILLANDSIAS_SCRIPT_RUNNER_BIN") end
if not PLAN or PLAN == "" then PLAN = fixture.plan_binary() end
if not PLAN or PLAN == "" then verdict.could_not_run(NAME, "no plan binary resolved") end
if PLAN:sub(1, 2) == "./" then PLAN = ROOT .. "/" .. PLAN:sub(3) end

local passed, failed = 0, {}
local function arm(name, cond, got)
    if cond then passed = passed + 1; out.line("ok:   " .. name)
    else out.line("FAIL: " .. name .. (got and (" — got: " .. tostring(got)) or "")); failed[#failed + 1] = name end
end

local REL = "target/plan-scratch/fragment-batch-" .. tostring(time.now_ms())
local D = ROOT .. "/" .. REL
fs.mkdir(REL)
local function note(id, typ, sec)
    return "events:\n  - packet_id: " .. id .. "\n    event:\n      type: " .. typ ..
        "\n      ts: \"2026-09-20T00:00:0" .. sec .. "Z\"\n      host: fixture\n      summary: s\n"
end
-- Good fragments carry real payload (one terminal event) so a batch cannot pass by being empty.
fs.write(REL .. "/a-good.yaml", note("some-packet-that-exists", "note", 0))
fs.write(REL .. "/b-good.yaml", note("another-packet", "completed", 1))
-- THE PLANTED DEFECT: invalid YAML, between good files by sort order.
fs.write(REL .. "/m-broken.yaml", 'packets:\n  - packet_id: broken\n    bad: ": "unclosed\n')
fs.write(REL .. "/z-good.yaml", note("third-packet", "note", 2))
local FILES = { "a-good", "b-good", "m-broken", "z-good" }

local function plan(...)
    local r = proc.run({ argv = { PLAN, ... }, cwd = ROOT, timeout_ms = 120000,
        env = { PATH = env.get("PATH"), HOME = env.get("HOME") } })
    return r.stdout or "", r.code
end

for _, sub in ipairs({ "fragment-terminal-events", "fragment-event-packets", "fragment-misplaced-definitions" }) do
    local argv = { sub }
    for _, f in ipairs(FILES) do argv[#argv + 1] = D .. "/" .. f .. ".yaml" end
    local o = plan(table.unpack(argv))
    local status, frames = {}, 0
    for _, l in ipairs(text.lines(o)) do
        if l:match("%S") then
            frames = frames + 1
            local st, path = l:match("^([^\t]+)\t([^\t]+)")
            if st then
                local base = path:match("([^/]+)%.yaml$")
                if base then status[base] = st end
            end
        end
    end
    arm("1 " .. sub .. ": the unparseable fragment has its own frame", status["m-broken"] == "unparseable",
        tostring(status["m-broken"]))
    local missing = {}
    for _, g in ipairs({ "a-good", "b-good", "z-good" }) do
        if status[g] ~= "ok" then missing[#missing + 1] = g .. "=" .. tostring(status[g]) end
    end
    arm("2 " .. sub .. ": each good fragment has its own ok frame", #missing == 0, table.concat(missing, " "))
    arm("3 " .. sub .. ": " .. frames .. " frames for 4 inputs", frames >= 4, o:sub(1, 300))
end

local _, rc = plan("fragment-terminal-events", D .. "/m-broken.yaml")
arm("4 single-path mode still exits 3 on an unparseable fragment", rc == 3, "rc=" .. tostring(rc))
local legacy = plan("fragment-event-packets", D .. "/a-good.yaml")
arm("5 single-path mode still emits bare ids, no frames",
    not legacy:find("\t", 1, true) and legacy:find("some-packet-that-exists", 1, true) ~= nil, legacy)

proc.run({ argv = { "rm", "-rf", D } })
if #failed > 0 then verdict.emit("violation:" .. NAME .. ":" .. #failed .. "-failed", 1) end
verdict.emit("ok:" .. NAME .. ":all", 0)
