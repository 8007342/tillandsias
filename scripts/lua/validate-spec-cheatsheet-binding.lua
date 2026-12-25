#!/usr/bin/env -S tillandsias-plan script run
-- @trace spec:cheatsheet-tooling
--
-- validate-spec-cheatsheet-binding.lua — audit spec-to-cheatsheet binding completeness.
-- Lua port of scripts/validate-spec-cheatsheet-binding.sh and its -fast wrapper
-- (both deleted; the wrapper only ran the audit at --threshold 90, the default here).
--
-- Every openspec/specs/<name>/spec.md that has a "## Sources of Truth" section must cite at
-- least one EXISTING .md file there, in backticks. Coverage = specs with a valid citation over
-- specs with the section.
--
-- Usage:
--   tillandsias-plan script run scripts/lua/validate-spec-cheatsheet-binding.lua [-- --threshold N] [--root DIR]
--   --root is for fixtures: a tree holding openspec/specs/ and cheatsheets/, inside the checkout.
--
-- Verdict: ok:spec-cheatsheet-binding:coverage=N% | violation:spec-cheatsheet-binding:... | refused:...
-- Exits (unchanged from the .sh):
--   0 — coverage >= threshold (default 90) and no spec cites only missing files
--   1 — coverage below threshold, or a spec cites only missing files
--   2 — fatal: a bad option, a missing specs or cheatsheets dir, or no spec has the section
--     (the .sh divided by zero there; this names it instead)

local THRESHOLD, ROOT = 90, nil
local i = 1
while arg[i] do
    local a = arg[i]
    if a == "--threshold" then
        THRESHOLD = tonumber(arg[i + 1] or "")
        if not THRESHOLD then verdict.emit("refused:spec-cheatsheet-binding:bad-threshold", 2) end
        i = i + 2
    elseif a == "--root" then
        ROOT = arg[i + 1]
        if not ROOT or ROOT == "" then verdict.emit("refused:spec-cheatsheet-binding:bad-root", 2) end
        i = i + 2
    else
        verdict.emit("refused:spec-cheatsheet-binding:unknown-option:" .. a, 2)
    end
end
-- An absolute citation stays absolute, as the .sh's `[[ -f "$ref" ]]` read it; only relative
-- ones are placed under --root.
-- fixture.is_abs, not a "/" test: a Windows drive path (C:/...) is absolute too (2402-isab).
local IS_ABS = require("common.fixture").is_abs
local function at(p) return (ROOT and not IS_ABS(p)) and (ROOT .. "/" .. p) or p end
local SPECS, CHEATS = at("openspec/specs"), at("cheatsheets")
if not fs.exists(SPECS) then verdict.emit("refused:spec-cheatsheet-binding:no-specs-dir", 2) end
if not fs.exists(CHEATS) then verdict.emit("refused:spec-cheatsheet-binding:no-cheatsheets-dir", 2) end

io.stderr:write("Auditing spec-to-cheatsheet binding...\n")

-- find, not fs.list or fs.walk: fs.list yields no directories and fs.walk honours .gitignore,
-- which would hide a fixture tree under target/. `find -mindepth/-maxdepth` is GNU and BSD alike.
local names = {}
local fr = proc.run({ argv = { "find", SPECS, "-mindepth", "2", "-maxdepth", "2", "-name", "spec.md" }, timeout_ms = 30000 })
for p in (fr.stdout or ""):gmatch("[^\n]+") do
    local n = p:match("([^/]+)/spec%.md$")
    if n then names[#names + 1] = n end
end
table.sort(names)

local total, with_section, with_valid = 0, 0, 0
local empty, invalid_only = {}, {}
for _, name in ipairs(names) do
    local ok, body = pcall(fs.read, SPECS .. "/" .. name .. "/spec.md")
    if ok and body then
        total = total + 1
        -- The sections, exactly as the .sh's `sed -n '/^## Sources of Truth/,/^## /p' | sed '$d'`:
        -- the range REOPENS at every "## Sources of Truth" (observability-convergence has two, and
        -- its citations sit in the second), each range keeps its closing "## " line, and only the
        -- last line of the whole concatenation is dropped.
        local sources, on, seen = {}, false, false
        -- Lines as sed sees them: one trailing newline ends the last line, it does not add one.
        for line in ((body:gsub("\n$", "")) .. "\n"):gmatch("([^\n]*)\n") do
            if on then
                sources[#sources + 1] = line
                if line:sub(1, 3) == "## " then on = false end
            elseif line:sub(1, 19) == "## Sources of Truth" then
                on, seen = true, true
                sources[#sources + 1] = line
            end
        end
        sources[#sources] = nil
        if seen then
            with_section = with_section + 1
            local valid, cited = 0, 0
            for ref in table.concat(sources, "\n"):gmatch("`([^`]*%.md)`") do
                ref = ref:match("^%s*(.-)%s*$")
                if ref ~= "" then
                    cited = cited + 1
                    -- A path outside the checkout (one spec cites an absolute ~/.claude/plans/
                    -- file) is never a valid cheatsheet: fs refuses it, and that counts as missing.
                    local okx, there = pcall(fs.exists, at(ref))
                    if okx and there then valid = valid + 1 end
                end
            end
            if valid == 0 and cited == 0 then empty[#empty + 1] = name
            elseif valid == 0 then invalid_only[#invalid_only + 1] = name
            else with_valid = with_valid + 1 end
        end
    end
end

if with_section == 0 then
    verdict.emit("refused:spec-cheatsheet-binding:no-sources-section — no spec has a \"## Sources of Truth\" section, so coverage is undefined", 2)
end
local coverage = math.floor(with_valid * 100 / with_section)

out.line("")
out.line("CHEATSHEET BINDING AUDIT REPORT")
out.line("================================")
out.line("")
out.line("Coverage Metrics:")
out.line("  Total specs:                      " .. total)
out.line("  Specs with \"Sources of Truth\":    " .. with_section)
out.line("  Specs with valid citations:       " .. with_valid)
out.line("  Specs with empty section:         " .. #empty)
out.line("  Specs with invalid-only refs:     " .. #invalid_only)
out.line("")
out.line("Coverage: " .. coverage .. "% (threshold: " .. THRESHOLD .. "%)")
out.line("Status: " .. (coverage >= THRESHOLD and "PASS" or "FAIL"))
out.line("")

local function list(title, xs)
    if #xs == 0 then return end
    io.stderr:write(title .. " (" .. #xs .. "):\n")
    for _, s in ipairs(xs) do io.stderr:write("  - " .. s .. "\n") end
    io.stderr:write("\n")
end
list("Specs with empty \"## Sources of Truth\"", empty)
list("Specs with only invalid refs", invalid_only)

if coverage < THRESHOLD then
    io.stderr:write("FAILED: Coverage " .. coverage .. "% < threshold " .. THRESHOLD .. "%\n")
    verdict.emit("violation:spec-cheatsheet-binding:coverage=" .. coverage .. "%:threshold=" .. THRESHOLD .. "%", 1)
end
if #invalid_only > 0 then
    io.stderr:write("FAILED: " .. #invalid_only .. " specs have unresolved refs\n")
    verdict.emit("violation:spec-cheatsheet-binding:unresolved=" .. #invalid_only, 1)
end
out.line("OK: Cheatsheet binding complete (" .. coverage .. "%)")
verdict.emit("ok:spec-cheatsheet-binding:coverage=" .. coverage .. "%", 0)
