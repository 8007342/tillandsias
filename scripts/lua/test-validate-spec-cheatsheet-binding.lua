#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME TILLANDSIAS_PLAN_BIN TILLANDSIAS_SCRIPT_RUNNER_BIN
-- @trace spec:cheatsheet-tooling
--
-- test-validate-spec-cheatsheet-binding.lua — the binding audit, driven over scratch trees
-- (--root) so every branch can fail: pass, coverage below threshold, a spec that cites only
-- missing files, the second "## Sources of Truth" section (the .sh's sed range reopened there,
-- and observability-convergence's citations live in its second one), a path outside the
-- checkout, and the two fatal refusals.
--
-- Usage: tillandsias-plan script run scripts/lua/test-validate-spec-cheatsheet-binding.lua
-- Verdict: ok:validate-spec-cheatsheet-binding-fixture:<n> arms | violation:...

local fixture = require "common.fixture"
local T = fixture.new("validate-spec-cheatsheet-binding-fixture")
local PLAN = fixture.named_plan_binary()
if not PLAN or PLAN == "" then PLAN = fixture.plan_binary() end
if not PLAN or PLAN == "" then T:refuse("no-plan-binary", "no tillandsias-plan to run the audit with") end
if PLAN:sub(1, 2) == "./" then PLAN = fixture.repo_root() .. "/" .. PLAN:sub(3) end
local AUDIT = "scripts/lua/validate-spec-cheatsheet-binding.lua"

-- A tree under the checkout: <rel>/openspec/specs/<name>/spec.md and <rel>/cheatsheets/.
local function tree(specs)
    local d = T:scratch()
    fs.mkdir(d.rel .. "/cheatsheets/x")
    fs.write(d.rel .. "/cheatsheets/x/real.md", "# real\n")
    for name, body in pairs(specs) do
        fs.mkdir(d.rel .. "/openspec/specs/" .. name)
        fs.write(d.rel .. "/openspec/specs/" .. name .. "/spec.md", body)
    end
    return d
end
local function audit(d, ...)
    local argv = { PLAN, "script", "run", AUDIT, "--", "--root", d.rel }
    for _, a in ipairs({ ... }) do argv[#argv + 1] = a end
    local r = T:run{ table.unpack(argv) }
    local o = (r.stdout or "") .. (r.stderr or "")
    return r.code, o
end
local GOOD = "# s\n\n## Sources of Truth\n\n- `cheatsheets/x/real.md` — real\n\n## Next\n"
local EMPTY = "# s\n\n## Sources of Truth\n\nnone yet\n\n## Next\n"
local MISSING = "# s\n\n## Sources of Truth\n\n- `cheatsheets/x/gone.md` — gone\n\n## Next\n"

-- 1 PASS
local rc, o = audit(tree({ a = GOOD, b = GOOD }))
T:arm("1 every spec cites a real cheatsheet: ok at 100%, exit 0",
    rc == 0 and o:find("ok:spec-cheatsheet-binding:coverage=100%", 1, true) ~= nil, "rc=" .. tostring(rc) .. " " .. o)

-- 2 BELOW THRESHOLD
rc, o = audit(tree({ a = GOOD, b = EMPTY }))
T:arm("2 an empty section drags coverage to 50% < 90%: violation, exit 1, the spec named",
    rc == 1 and o:find("violation:spec-cheatsheet-binding:coverage=50%:threshold=90%", 1, true) ~= nil
        and o:find("  - b", 1, true) ~= nil, "rc=" .. tostring(rc) .. " " .. o)

-- 3 UNRESOLVED (threshold 0, so only the unresolved rule can fail it)
rc, o = audit(tree({ a = GOOD, b = MISSING }), "--threshold", "0")
T:arm("3 a spec citing only missing files fails even at threshold 0",
    rc == 1 and o:find("violation:spec-cheatsheet-binding:unresolved=1", 1, true) ~= nil, "rc=" .. tostring(rc) .. " " .. o)

-- 4 SECOND SECTION
local TWO = "# s\n\n## Sources of Truth\nnothing here\n\n## Middle\n\n## Sources of Truth\n\n- `cheatsheets/x/real.md` — real\n\n## End\n"
rc, o = audit(tree({ a = TWO }))
T:arm("4 a citation in a SECOND \"Sources of Truth\" section counts (the .sh's sed range reopens)",
    rc == 0 and o:find("coverage=100%", 1, true) ~= nil, "rc=" .. tostring(rc) .. " " .. o)

-- 5 OUTSIDE THE CHECKOUT
local OUT = "# s\n\n## Sources of Truth\n\n- `/etc/outside-the-checkout.md` — absolute\n- `cheatsheets/x/real.md` — real\n\n## Next\n"
rc, o = audit(tree({ a = OUT }))
T:arm("5 a path outside the checkout is a missing citation, never a crash",
    rc == 0 and o:find("coverage=100%", 1, true) ~= nil and not o:find("script-error", 1, true), "rc=" .. tostring(rc) .. " " .. o)

-- 6 FATAL
local d = tree({ a = GOOD })
rc, o = audit(d, "--bogus")
local rc2, o2 = audit({ rel = d.rel .. "/does-not-exist" })
T:arm("6 an unknown option and a missing specs dir both refuse with exit 2",
    rc == 2 and o:find("refused:spec-cheatsheet-binding:unknown-option:--bogus", 1, true) ~= nil
        and rc2 == 2 and o2:find("refused:spec-cheatsheet-binding:no-specs-dir", 1, true) ~= nil,
    "rc=" .. tostring(rc) .. "/" .. tostring(rc2) .. " " .. o .. " | " .. o2)

T:finish()
