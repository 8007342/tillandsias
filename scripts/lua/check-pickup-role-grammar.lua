#!/usr/bin/env -S tillandsias-plan script run
-- @trace spec:ci-release, order:632-retq, order:635-qpx8
-- @env PATH HOME TILLANDSIAS_PLAN_BIN TILLANDSIAS_PICKUP_ROLE_INPUT TILLANDSIAS_SCRIPT_RUNNER_BIN
--
-- check-pickup-role-grammar.lua — report how far `pickup_role` has drifted from
-- a token into free prose, and how many packets that drift misroutes. Ported
-- from scripts/check-pickup-role-grammar.sh.
--
-- THE TWO HALVES OF ONE DEFECT. `pickup_role` is consumed by two matchers that
-- disagree: lib.rs `pr == r || pr == "any"` (exact, UNDER-matches) and main.rs
-- case-insensitive substring (OVER-matches). 632-39p3 records the under-match
-- half. This measures the OVER-match half, the more dangerous one: instead of
-- hiding work it hands a host work that belongs to a different lane. Live
-- example, 2026-08-09: packet 513's pickup_role "linux (litmus harness);
-- Windows/macOS replicate later" is returned by `query --role windows`.
--
-- A SEPARATE CHECKER, NOT A MATCHER FIX: which semantics `query --role` should
-- have is 632-39p3's open decision. Measuring the damage does not preempt it.
--
-- CO-OWNED IS NOT MISROUTED. "linux (XDNA2 lane) + macos (Metal lane)" means
-- both hosts own a half. The unambiguous mis-routes are the SEQUENCED forms — a
-- second lane named only to say it comes later, verifies, or supports. Only
-- those count as damage and set a non-zero exit.
--
-- READS THE FOLD (635-qpx8): the population is `tillandsias-plan query --limit
-- 0 --json`, never the raw ledger text. A correction through the LWW channel
-- changes what every reader sees while leaving the overridden base line on
-- disk, so a raw grep reports values no consumer has seen for hours.
--
-- TILLANDSIAS_PICKUP_ROLE_INPUT names a file of raw values, one per line, used
-- INSTEAD of the ledger, so a fixture can assert the classifier against known
-- answers including a negative control.
--
-- OUTPUT. With --detail, one line per multi-lane value first:
--   (sequenced|co-owned)\t<value>\towner=<role>\tclaimable-as=<role,role>
-- then the report line the .sh printed (unchanged, so grep readers keep working):
--   pickup-role: total=N canonical=N prose=N multi_host=N sequenced=N verdict=(ok:canonical-roles|attention:sequenced-prose)
--   pickup-role: refused:<why>
-- then the verdict line the Lua runner requires:
--   ok:pickup-role:canonical-roles                        0
--   violation:pickup-role:sequenced-prose:<n>             1
--   could-not-run:pickup-role:<why>                       2
--
-- The plan binary is TILLANDSIAS_PLAN_BIN, else target/release/tillandsias-plan.

local DETAIL = arg[1] == "--detail"

local CANON = { linux = true, macos = true, windows = true, any = true, forge = true, linux_mutable = true,
    linux_immutable = true, coordinator = true, tlatoani = true }
-- Only these name a concrete host lane, so only these can be mis-claimed.
local HOSTS = { "linux", "macos", "windows" }
-- Words that demote a named lane from owner to follower.
local SEQ_WORDS = { "later", "verif", "replicate", "support", "afterward", "follow", "then" }

local function refuse(why, detail)
    print("pickup-role: refused:" .. why .. (detail and (":" .. detail) or ""))
    verdict.emit("could-not-run:pickup-role:" .. why, 2)
end

local values = {}
local input = env.get("TILLANDSIAS_PICKUP_ROLE_INPUT") or ""
if input ~= "" then
    local r = proc.run{ argv = { "cat", input }, timeout_ms = 10000 }
    if r.status ~= "exited" or r.code ~= 0 then refuse("no-such-input", input) end
    for line in ((r.stdout or "") .. "\n"):gmatch("([^\n]*)\n") do
        if not line:match("^ *$") then values[#values + 1] = line end
    end
else
    local PLAN = (function() local ok, fx = pcall(require, "common.fixture"); return ok and fx.named_plan_binary() or nil end)() or ""
    if PLAN == "" then PLAN = "target/release/tillandsias-plan" end
    -- Refuse rather than fall back to a raw grep: a fallback that silently
    -- measures a different population is what this checker exists to catch.
    local r = proc.run{ argv = { PLAN, "query", "--limit", "0", "--json" }, timeout_ms = 120000 }
    if r.status ~= "exited" or r.code ~= 0 then
        refuse("no-plan-binary", "cannot read the folded ledger (build with cargo build --release -p tillandsias-plan)")
    end
    local ok, rows = pcall(json.parse, r.stdout or "")
    if not ok or type(rows) ~= "table" then refuse("unparseable-projection", "the plan binary's query --json did not parse") end
    for _, row in ipairs(rows) do
        local v = type(row) == "table" and row.pickup_role or nil
        if type(v) == "string" and not v:match("^ *$") then values[#values + 1] = v end
    end
end

-- An empty set is NOT a clean ledger: "no problems found" when nothing was
-- inspected converts every future breakage of the input into a passing run.
if #values == 0 then refuse("empty-projection", "no pickup_role values to inspect") end

local total, canonical, multi_host, sequenced = #values, 0, 0, 0
local detail = {}
for _, v in ipairs(values) do
    local lower = v:lower()
    if CANON[lower] then
        canonical = canonical + 1
    else
        -- A value is MISROUTED when it names more than one concrete host lane:
        -- the earliest-appearing one is the owner, every other one a role the
        -- substring matcher will hand this packet to.
        local owner, first_pos, named = nil, math.huge, 0
        for _, h in ipairs(HOSTS) do
            local p = lower:find(h, 1, true)
            if p then
                named = named + 1
                if p < first_pos then first_pos = p; owner = h end
            end
        end
        if named > 1 then
            local claim = {}
            for _, h in ipairs(HOSTS) do
                if h ~= owner and lower:find(h, 1, true) then claim[#claim + 1] = h end
            end
            multi_host = multi_host + 1
            local kind = "co-owned"
            for _, w in ipairs(SEQ_WORDS) do
                if lower:find(w, 1, true) then kind = "sequenced"; break end
            end
            if kind == "sequenced" then sequenced = sequenced + 1 end
            detail[#detail + 1] = kind .. "\t" .. v .. "\towner=" .. owner .. "\tclaimable-as=" .. table.concat(claim, ",")
        end
    end
end

if DETAIL then for _, l in ipairs(detail) do print(l) end end
local prose = total - canonical
local head = string.format("pickup-role: total=%d canonical=%d prose=%d multi_host=%d sequenced=%d", total, canonical, prose,
    multi_host, sequenced)
if sequenced == 0 then
    print(head .. " verdict=ok:canonical-roles")
    verdict.emit("ok:pickup-role:canonical-roles", 0)
end
print(head .. " verdict=attention:sequenced-prose")
verdict.emit("violation:pickup-role:sequenced-prose:" .. sequenced, 1)
