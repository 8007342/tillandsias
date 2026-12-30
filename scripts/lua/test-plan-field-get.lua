#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:1261-bn7v, order:2635-8in4, spec:ci-release
--
-- test-plan-field-get.lua — the folded-long-form-field primitive. Ported from
-- scripts/test-plan-field-get.sh (2635-8in4): the same four arms and verdict.
--
-- WHY IT EXISTS: `query --json --limit 0` carries NO long-form field (measured:
-- zero rows of 1058 carry next_action, notes, context, verifiable_closure,
-- unscoreable or provenance), so 1261-bn7v's lane check had nothing to fold
-- origin's copy with.
--
-- THE TERNARY IS THE POINT (1260-2qgi). set / unset / no-such-packet are THREE
-- outcomes and a caller must be able to tell them apart: a field that is unset
-- is not a field that is empty, and neither is a packet that does not exist.
-- Collapsing them is how a lane ends up comparing "" against "" and admitting a
-- push that drops a peer's lines.
--
-- Verdict: ok:plan-field-get:<n> | skip:field-get:<why> | violation:plan-field-get:<n>

local fixture = require "common.fixture"
local T = fixture.new("plan-field-get")
local P = fixture.plan_binary()
if P == "" then verdict.emit("skip:field-get:no-plan-binary", 0) end
local root = fixture.repo_root()

-- The limit covers a first read of the ~9,600 files arm 4 extracts: 70 s on doris.
local function fg(ref, field, cwd)
    local r = T:run{ P, "field-get", ref, field, cwd = cwd or root, timeout_ms = 240000 }
    return r.stdout or "", r.code, r.stderr or ""
end

-- An older binary without the subcommand answers neither unset: nor error:.
local o, _, e = fg("9999-nosuch", "next_action")
local probe = o .. e
if not (probe:find("unset:field-get", 1, true) or probe:find("error:", 1, true)) then
    verdict.emit("skip:field-get:subcommand-absent-in-this-binary", 0)
end

-- A packet that certainly exists, with a field that certainly does.
local REF = "1261-bn7v"

local got, rc = fg(REF, "next_action")
T:arm("ARM 1 a set field prints its value and exits 0", rc == 0 and got ~= "", "rc=" .. tostring(rc) .. " len=" .. #got)

got, rc = fg(REF, "progress_summary")
T:arm("ARM 2 an unset field exits 3 with empty stdout (not conflated with empty)", rc == 3 and got == "", "rc=" .. tostring(rc) .. " out='" .. got .. "'")

_, rc = fg("9999-nosuch", "next_action")
T:arm("ARM 3 an unresolvable packet exits 1, distinct from unset's 3", rc == 1, "rc=" .. tostring(rc))

-- ARM 4: THE ONE THE LANE NEEDS — the binary reads the CWD's ledger. 1261-bn7v's
-- fix folds ORIGIN's copy by extracting it and running there, which only works if
-- the binary resolves its ledger from the working directory rather than from its
-- own path. The extracted tree holds plan/ only, so it cannot be this checkout.
local has_origin = T:run{ "git", "-C", root, "rev-parse", "--verify", "--quiet", "refs/remotes/origin/linux-next" }.code == 0
if has_origin then
    local d = T:scratch("origin")
    local tar = d.abs .. "/plan.tar"
    if T:run{ "git", "-C", root, "archive", "-o", tar, "origin/linux-next", "plan/" }.code == 0
        and T:run{ "tar", "-xf", "plan.tar", cwd = d.abs }.code == 0 then -- relative: Git's tar reads C:/ as a host
        local here = fg(REF, "next_action")
        local there = fg(REF, "next_action", d.abs)
        T:arm("ARM 4 the binary reads the ledger in its CWD, so an extracted origin tree can be folded", there ~= "",
            "got nothing from the extracted tree — the lane's fold approach will not work")
        T:arm("ARM 4 control: the live tree returns the field", here ~= "", "the live tree returned nothing")
    else
        out.line("skip: ARM 4 — git archive unavailable")
    end
else
    out.line("skip: ARM 4 — no origin/linux-next ref in this clone")
end

T:finish({ ok = function(n) return "ok:plan-field-get:" .. n end })
