#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2930-frvk, spec:inference-policy-router
-- @env PATH HOME
-- inputs: scripts/lua/slim-tool-tradeoff-report.lua scripts/lua/testdata/slim-tool-tradeoff/ lib/lua/common/
--
-- test-slim-tool-tradeoff-report.lua — the before/after report of the slim-8k
-- tool trade-off (#2510, 2916-irmp) over a fixture corpus of router.decision
-- spans (scripts/lua/testdata/slim-tool-tradeoff: a tray digest, three days,
-- cutoff 2026-12-17T18:00:00Z). Each arm runs the real report.
--   1 GROUP    windows-small groups are exactly before/-, after/orchestrator,
--              after/worker and undated/-, with the fixture's counts
--   2 SPLIT    the cutoff moved to 2026-12-19: every dated span is before; the
--              span without ts_ms in curated-2026-12-17 is undated at the
--              default cutoff and before at the moved one
--   3 NA       a field no span of the group recorded is n/a, never 0; a
--              recorded zero (the workers' delegations) stays 0; cold_refused,
--              classifier_absent and retried (2935-w5e4) are n/a for a group
--              with no 2935/2938-era span
--   4 CONTROL  linux spans never leak into windows-small (its tool_fail stays
--              1/2 though linux holds two failures; delegations 2, not 9), and
--              STT_PROFILE=windows-small drops linux rows and changes none
--   5 EXCLUDE  expert-lane spans, other kinds and bad lines are not turns
--   6 JSON     STT_FORMAT=json carries the same rows and the provenance note
--   7 NOCUT    STT_NO_GIT=1 with no STT_CUTOFF is could-not-run naming STT_CUTOFF
--
-- Verdict: ok:slim-tool-tradeoff-report-fixture:<n> arms | violation:...

local fixture = require "common.fixture"
local T = fixture.new("slim-tool-tradeoff-report-fixture")
local PLAN = fixture.plan_binary()
if PLAN == "" then T:refuse("no-plan-binary") end
local ROOT = fixture.repo_root()
local SUBJECT = "scripts/lua/slim-tool-tradeoff-report.lua"
local CORPUS = ROOT .. "/scripts/lua/testdata/slim-tool-tradeoff"
local CUT = "2026-12-17T18:00:00Z"

local function run(e)
    local env = { STT_LOG = CORPUS, STT_NO_GIT = "1" }
    for k, v in pairs(e or {}) do env[k] = v end
    local r = T:run{ PLAN, "script", "run", SUBJECT, env = env, env_unset = { "TILLANDSIAS_*", "STT_*" }, timeout_ms = 30000 }
    local o = text.trim((r.stdout or "") .. "\n" .. (r.stderr or ""))
    local lines = text.lines(o)
    local rows, cols = {}, nil
    for _, l in ipairs(lines) do
        if l:sub(1, 1) ~= "#" and l:find("\t", 1, true) then
            local cells = {}
            for c in (l .. "\t"):gmatch("([^\t]*)\t") do cells[#cells + 1] = c end
            if not cols then cols = cells else
                local row = {}
                for i, c in ipairs(cols) do row[c] = cells[i] end
                rows[row.period .. "/" .. row.profile .. "/" .. row.agent] = row
            end
        end
    end
    return rows, lines[#lines] or "", o, r.code
end
local function has(rows, pfx)
    local n = 0
    for k in pairs(rows) do if k:find(pfx, 1, true) then n = n + 1 end end
    return n
end

-- 1 GROUP
local rows, v, o = run{ STT_CUTOFF = CUT }
local b, orc, wk, ud = rows["before/windows-small/-"] or {}, rows["after/windows-small/orchestrator"] or {},
    rows["after/windows-small/worker"] or {}, rows["undated/windows-small/-"] or {}
T:arm("1 GROUP windows-small: before/-, after/orchestrator, after/worker, undated/- with the fixture's counts",
    has(rows, "/windows-small/") == 4 and b.spans == "3" and b.turn_ok == "2/3" and b.refusals == "1"
        and orc.spans == "3" and orc.tasks == "1" and orc.turns_per_task == "3.00" and orc.task_success == "1/1"
        and orc.delegations == "2" and orc.experts_calls == "1" and orc.repeated_call == "1/3"
        and wk.spans == "3" and wk.tasks == "2" and wk.turns_per_task == "1.50" and wk.task_success == "1/2"
        and wk.tool_fail == "1/1" and ud.spans == "1"
        and orc.cold_refused == "1" and orc.classifier_absent == "1" and orc.retried == "1", o)

-- 2 SPLIT
local moved = run{ STT_CUTOFF = "2026-12-19T00:00:00Z" }
local mb = moved["before/windows-small/-"] or {}
T:arm("2 SPLIT a later cutoff puts every span before; the undated day file is placed by its day only when wholly on one side",
    has(moved, "after/") == 0 and has(moved, "undated/") == 0 and mb.spans == "4"
        and (moved["before/windows-small/orchestrator"] or {}).spans == "3" and ud.spans == "1", json.encode(moved))

-- 3 NA
T:arm("3 NA an unrecorded field is n/a, never 0; a recorded zero stays 0",
    b.delegations == "n/a" and b.experts_calls == "n/a" and b.tasks == "n/a" and b.turns_per_task == "n/a"
        and b.task_success == "n/a" and ud.tool_fail == "n/a" and wk.delegations == "0"
        and wk.cold_refused == "n/a" and b.classifier_absent == "n/a", json.encode(b) .. json.encode(wk))

-- 4 CONTROL
local only = run{ STT_CUTOFF = CUT, STT_PROFILE = "windows-small" }
local same = has(only, "/linux/") == 0 and has(only, "/windows-small/") == 4
for k, r in pairs(only) do
    for c, x in pairs(r) do if (rows[k] or {})[c] ~= x then same = false end end
end
T:arm("4 CONTROL other profiles never leak into windows-small; STT_PROFILE drops them and changes nothing",
    b.tool_fail == "1/2" and orc.delegations == "2" and orc.cold_refused == "1" and orc.tool_fail == "0/3" and has(rows, "/linux/") == 2 and same,
    json.encode(only))

-- 5 EXCLUDE
T:arm("5 EXCLUDE expert-lane spans, other kinds and bad lines are not turns",
    v == "ok:slim-tool-tradeoff-report:6 groups spans=13 cutoff=" .. CUT and text.contains(o, "skipped lines 1"), v)

-- 6 JSON
local _, jv, jo = run{ STT_CUTOFF = CUT, STT_FORMAT = "json" }
local okj, rep = pcall(json.parse, text.lines(jo)[1] or "")
local jrow
for _, r in ipairs(okj and type(rep) == "table" and rep.rows or {}) do
    if r.period == "after" and r.profile == "windows-small" and r.agent == "orchestrator" then jrow = r end
end
T:arm("6 JSON carries the same rows, the cutoff and the provenance",
    okj and rep.cutoff == CUT and jrow and tostring(jrow.delegations) == "2" and #rep.rows == 6
        and type(rep.provenance) == "table" and text.contains(tostring(rep.provenance.before), "n/a"), jv)

-- 7 NOCUT
local _, _, no, nc = run{}
T:arm("7 NOCUT no cutoff and no git: could-not-run naming STT_CUTOFF",
    nc ~= 0 and text.contains(no, "could-not-run:slim-tool-tradeoff-report") and text.contains(no, "STT_CUTOFF"), no)

T:finish()
