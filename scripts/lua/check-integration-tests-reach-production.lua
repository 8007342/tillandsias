#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:1138-qvjf, order:803-rbqf
--
-- check-integration-tests-reach-production.lua — order 1138-qvjf: an
-- integration test under crates/tillandsias-headless/tests/ that reaches
-- NOTHING outside its own file can only test mocks it declares itself, and it
-- compiles and passes forever. tillandsias-headless is binary-only (no [lib]),
-- so a file there has only these honest routes out, and must use one:
--   * subprocess the built binary (CARGO_BIN_EXE_*) or any tool (Command::new)
--   * import a real crate (a `use` that is not std/core/super/self/crate)
--   * read a shipped file (fs::read*, read_to_string, include_str!/include_bytes!)
-- A file with #[test]s and none of these is SEALED.
--
-- KNOWN lists files sealed today that a cheatsheet still cites; it may only
-- shrink: a listed file that is no longer sealed (or gone) is a violation too,
-- so the entry cannot outlive its reason. Never add to it to pass.
--
-- Verdict: ok:integration-tests-reach-production:<n> files
--        | violation:integration-tests-reach-production:sealed:<files>
--        | violation:integration-tests-reach-production:stale-known:<files>

local DIR = "crates/tillandsias-headless/tests"
local KNOWN = {
    ["rapid_project_switch.rs"] = "cited by docs/cheatsheets/tray-rapid-switch.md (1138-qvjf)",
    ["rapid_project_switch_v2.rs"] = "cited by docs/cheatsheets/tray-rapid-switch.md (1138-qvjf)",
}

local function sealed(src)
    if not src:find("#%[test%]") and not src:find("#%[tokio::test") then return false end
    if src:find("CARGO_BIN_EXE", 1, true) or src:find("Command::new", 1, true) then return false end
    if src:find("fs::read", 1, true) or src:find("read_to_string", 1, true)
        or src:find("include_str!", 1, true) or src:find("include_bytes!", 1, true) then return false end
    for line in (src .. "\n"):gmatch("([^\n]*)\n") do
        local root = line:match("^%s*use%s+([%w_]+)")
        if root and root ~= "std" and root ~= "core" and root ~= "super" and root ~= "self" and root ~= "crate" then
            return false
        end
    end
    return true
end

local names = fs.list(DIR)
if not names then verdict.emit("unavailable:integration-tests-reach-production:cannot-list-" .. DIR, 2) end
table.sort(names)
local bad, stale, n = {}, {}, 0
local seen = {}
for _, name in ipairs(names) do
    if name:match("%.rs$") then
        n = n + 1
        seen[name] = true
        local s = sealed(fs.read(DIR .. "/" .. name) or "")
        if s and not KNOWN[name] then bad[#bad + 1] = name end
        if not s and KNOWN[name] then stale[#stale + 1] = name end
    end
end
for name in pairs(KNOWN) do if not seen[name] then stale[#stale + 1] = name end end
table.sort(stale)
if #bad > 0 then
    log.raw("  why: these test files reach nothing outside themselves, so they can only test their own mocks")
    log.raw("  remedy: subprocess the binary, import the crate that holds the logic, or delete the file")
    verdict.emit("violation:integration-tests-reach-production:sealed:" .. table.concat(bad, ","), 1)
end
if #stale > 0 then
    log.raw("  remedy: drop these from KNOWN in this script; the list only shrinks")
    verdict.emit("violation:integration-tests-reach-production:stale-known:" .. table.concat(stale, ","), 1)
end
verdict.emit("ok:integration-tests-reach-production:" .. n .. " files", 0)
