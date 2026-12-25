#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:1081-gynk, order:632-retq, spec:meta-orchestration
-- @env PATH HOME
--
-- test-blocking-counts-epic.lua — order 1081-gynk criterion 1: a reader can
-- reproduce the selector's frontier `blocking=` for an epic with ONE command,
-- and the difference, if any, is named in that command's output.
--
-- The command: tillandsias-plan blocking-counts --epic <E> --claimable-by <role>
--              --release <V> --limit 400   (the options the selector itself uses)
--
-- This runs the REAL selector over the REAL ledger (a hermetic ledger would
-- test only the world it builds, and the defect lived in the live one), takes
-- every `frontier` line it prints and the release from its `batch:` line, and
-- for each epic asks the command. The selector may drop rows its host cannot
-- take after select-rows (tier floor, tools, accelerators), so the rule is:
--   selector packets <= command packets <= selector packets + what its triage
--   line says it dropped, selector blocking <= command blocking,
--   and EQUAL whenever packets are equal.
--
--   0 PREMISE the selector printed at least one frontier line and a release
--   1..n one arm per frontier epic, per role
--   last the command's output names the selector's post-filters (the difference)
--
-- Usage: tillandsias-plan script run scripts/lua/test-blocking-counts-epic.lua
-- Verdict: ok:blocking-counts-epic:<n> arms | violation:blocking-counts-epic:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("blocking-counts-epic")
local PLAN, ROOT = fixture.plan_binary(), fixture.repo_root()
if PLAN == "" then T:refuse("no-plan-binary") end
local SH = fixture.which("bash")
if not SH then T:skip("no-bash (the selector is bash)") end
local E = { PATH = env.get("PATH") or "/usr/bin:/bin", HOME = env.get("HOME") or "/tmp", TILLANDSIAS_PLAN_BIN = PLAN }

local function num(s, k) return tonumber((s or ""):match(k .. "=(%d+)") or "") end
local note_seen = false
for _, role in ipairs({ "linux", "any" }) do
    local sel = T:run{ PLAN, "script", "run", ROOT .. "/scripts/lua/select-work-batch.lua", "--", role, "--seed", "fixture-1081-gynk", cwd = ROOT, env = E, timeout_ms = 120000 }
    local out = sel.stdout or ""
    local release = out:match("\nbatch:[^\n]* release=(%S+)") or out:match("^batch:[^\n]* release=(%S+)")
    -- What the selector dropped after select-rows, by its own triage line: the
    -- packets gap may not exceed it, or the command counts rows the epic lacks.
    local tri = out:match("\ntriage:[^\n]*") or ""
    local dropped = (num(tri, "caps_filtered") or 0) + (num(tri, "tier_filtered") or 0) + (num(tri, "accel_filtered") or 0)
    local fronts = {}
    for line in (out .. "\n"):gmatch("([^\n]*)\n") do
        if line:sub(1, 9) == "frontier\t" then
            local cols = {}
            for c in line:gmatch("[^\t]+") do cols[#cols + 1] = c end
            fronts[#fronts + 1] = { epic = cols[3], packets = num(line, "packets"), blocking = num(line, "blocking") }
        end
    end
    T:arm("0 PREMISE " .. role .. ": the selector printed frontier lines and a release",
        #fronts > 0 and release ~= nil, "rc=" .. tostring(sel.code) .. " out=" .. out:sub(1, 300) .. (sel.stderr or ""):sub(1, 200))
    for _, f in ipairs(fronts) do
        local r = T:run{ PLAN, "blocking-counts", "--epic", f.epic, "--claimable-by", role, "--release", release or "?", "--limit", "400", cwd = ROOT, env = E, timeout_ms = 60000 }
        local o = r.stdout or ""
        local first = o:match("^[^\n]*") or ""
        local p, b = num(first, "packets"), num(first, "blocking")
        local okv = r.code == 0 and first:match("^epic\t" .. f.epic:gsub("%-", "%%-") .. "\t") ~= nil and p and b
            and f.packets <= p and p - f.packets <= dropped and f.blocking <= b and (f.packets ~= p or f.blocking == b)
        T:arm(role .. " " .. f.epic .. ": frontier packets=" .. tostring(f.packets) .. " blocking=" .. tostring(f.blocking)
            .. " reproduced by the one command", okv, "rc=" .. tostring(r.code) .. " " .. first .. " (selector dropped " .. dropped .. ")")
        if o:find("tier floor, a missing tool or accelerator", 1, true) then note_seen = true end
    end
end
T:arm("the command names the selector's post-filters as the difference", note_seen, "no note line seen")
T:finish()
