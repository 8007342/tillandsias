#!/usr/bin/env -S tillandsias-plan script run
-- @trace gap:OBS-004, spec:spec-trace-coverage-threshold, order:1077-vzwq, order:1069-c9w6, order:2367-d5gx
--
-- test-trace-coverage.lua — scripts/lua/validate-traces.lua --coverage-threshold. Every arm about the
-- VALIDATOR runs on a synthetic root, one spec traced of two (50%), so no arm pins a coverage floor on
-- this checkout. The one live arm uses threshold 0 and a relation: the denominator is the number of
-- spec directories. Ported from the .sh of the same name.
--
-- The trace marker for a synthetic spec is assembled, never written: a literal one is a ghost trace.
--
-- Usage: tillandsias-plan script run scripts/lua/test-trace-coverage.lua
-- Verdict: ok:trace-coverage:<n> arms | violation:trace-coverage:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("trace-coverage")
local SH, ROOT = fixture.posix_shell(), fixture.repo_root()
local PLAN = fixture.plan_binary()
if PLAN == "" then T:skip("no-plan-binary") end
-- The Lua port (coordinator ruling on #1948); it prints the .sh's JSON, then one verdict line.
local SUBJECT = "scripts/lua/validate-traces.lua"
if not fs.exists(SUBJECT) then T:refuse("subject-missing") end
local src = fs.read(SUBJECT):gsub("\r\n", "\n")
local MARK = "@" .. "trace " .. "spec" .. ":"

-- Every search root the validator greps exists: a missing one answers "uncovered" by grep's error path.
local function synth(tag, body)
    local d = T:scratch(tag)
    for _, p in ipairs{ "scripts", "crates", "images", "methodology", "openspec/specs/covered-spec", "openspec/specs/uncovered-spec" } do
        fs.mkdir(d.rel .. "/" .. p)
    end
    fs.write(d.rel .. "/root.sh", "")
    fs.write(d.rel .. "/scripts/validate-traces.lua", body)
    fs.write(d.rel .. "/openspec/specs/covered-spec/spec.md", "# spec\n")
    fs.write(d.rel .. "/openspec/specs/uncovered-spec/spec.md", "# spec\n")
    fs.write(d.rel .. "/scripts/traced.sh", "# " .. MARK .. "covered-spec\n")
    return d.abs
end
local S = synth("synth", src)
local function coverage(threshold, root)
    -- A synthetic root runs its own (possibly mutated) copy; the live arm runs the checkout's.
    local script = (root == ROOT) and (ROOT .. "/" .. SUBJECT) or ((root or S) .. "/scripts/validate-traces.lua")
    local argv = { PLAN, "script", "run", script, "--", "--coverage-threshold", threshold, "--root", root or S }
    if threshold == nil then argv = { PLAN, "script", "run", script, "--", "--coverage-threshold", "--root", root or S } end
    argv.cwd, argv.env_unset, argv.timeout_ms = ROOT, { "TILLANDSIAS_*" }, 300000
    local r = T:run(argv)
    -- The JSON object, without the verdict line that follows it.
    local ok, j = pcall(json.parse, (r.stdout or ""):match("^(.-}\n)") or "")
    return r.code, (r.stdout or "") .. (r.stderr or ""), ok and type(j) == "table" and j or {}
end

local rc, o, j = coverage("0")
T:arm("0 the synthetic tree is one traced of two", j.coverage_percentage == 50 and j.total_active_specs == 2 and j.specs_with_traces == 1, o)
T:arm("1 threshold 0 is accepted", rc == 0, o)
local function invalid(name, t)
    rc, o = coverage(t)
    T:arm(name, rc == 1 and text.contains(o, "Invalid threshold: " .. t), "rc=" .. tostring(rc) .. " " .. o)
end
invalid("2 a negative threshold is refused as invalid", "-1")
invalid("2 a threshold over 100 is refused as invalid", "101")
invalid("2 a non-number is refused as invalid", "abc")
rc, o, j = coverage("50")
T:arm("3 a met threshold is PASS and exits 0", rc == 0 and j.status == "PASS", "rc=" .. tostring(rc) .. " " .. o)
rc, o, j = coverage(nil)
T:arm("4 the default threshold is 90", j.threshold == 90, o)
rc, o, j = coverage("90")
T:arm("5 below the threshold exits exactly 1", rc == 1, "rc=" .. tostring(rc))
local function listing(s)
    local t = "\n" .. s
    return t:find("\n%s*%-%s*uncovered%-spec%s*\n") ~= nil and not t:find("\n%s*%-%s*covered%-spec%s*\n")
        and text.contains(t, "Action: Add " .. MARK .. "uncovered-spec")
end
T:arm("5 and names the uncovered spec, not the covered one, to the end", listing(o), o)

-- 6 the only live arm.
rc, o, j = coverage("0", ROOT)
local on_disk = tonumber(text.trim(T:must{ SH, "-s", cwd = ROOT,
    stdin = "find openspec/specs -mindepth 1 -maxdepth 1 -type d | wc -l\n" }.stdout)) or 0
T:arm("6 on this checkout it completes and its denominator is the spec directories", rc == 0 and on_disk > 0
    and j.total_active_specs == on_disk and j.coverage_percentage ~= nil, "on disk " .. on_disk .. " rc=" .. tostring(rc) .. " " .. o:sub(1, 400))

-- 8 (2907-tdwy) annotations in Lua: a comment counts, a quoted string is data.
local function lua_tree(tag, files)
    local abs = synth(tag, src)
    local rel = abs:sub(#ROOT + 2)
    fs.mkdir(rel .. "/scripts/lua"); fs.mkdir(rel .. "/lib/lua/common")
    for path, body in pairs(files) do fs.write(rel .. "/" .. path, body) end
    return abs
end
local function phase1(root)
    local r = T:run({ PLAN, "script", "run", root .. "/scripts/validate-traces.lua", "--", "--root", root,
        cwd = ROOT, env_unset = { "TILLANDSIAS_*" }, timeout_ms = 300000 })
    return (r.stdout or "") .. (r.stderr or "")
end
local ORPHAN = "orphaned spec 'uncovered-spec'"
for i, path in ipairs{ "scripts/lua/tool.lua", "lib/lua/common/tool.lua" } do
    local root = lua_tree("lua" .. i, { [path] = "-- " .. MARK:gsub("spec:$", "") .. "order:1-aaaa, spec" .. ":uncovered-spec\nreturn 1\n" })
    rc, o, j = coverage("90", root)
    T:arm("8 a spec annotated only in " .. path .. " is covered", rc == 0 and j.specs_with_traces == 2, o)
    o = phase1(root)
    T:arm("8 and is not orphaned", text.contains(o, "validate-traces: ") and not text.contains(o, ORPHAN), o)
end
do
    local root = lua_tree("quoted", { ["scripts/lua/test-x.lua"] = 'local a = "# ' .. MARK .. 'uncovered-spec"\nlocal b = "# ' .. MARK .. 'invented-spec"\n' })
    rc, o, j = coverage("50", root)
    T:arm("9 a name quoted in a Lua string does not cover its spec", rc == 0 and j.specs_with_traces == 1, o)
    o = phase1(root)
    T:arm("9 and is neither an annotation nor a ghost", text.contains(o, ORPHAN) and not text.contains(o, "invented-spec"), o)
    root = lua_tree("found", { ["scripts/lua/x.lua"] = "-- " .. MARK .. "invented-spec\n-- " .. MARK .. "covered-spec — why\n-- " .. MARK .. "uncovered-spec-two\n" })
    o = phase1(root)
    T:arm("10 a ghost in a Lua comment is an error", text.contains(o, "ERROR: ghost trace 'spec:invented-spec'"), o)
    T:arm("10 and a malformed one is reported by line", o:find("em%-dash note: [^\n]*scripts/lua/x%.lua:2") ~= nil, o)
    T:arm("10 and a longer name does not cover a shorter one", text.contains(o, ORPHAN), o)
end

-- MUTATION
local function mutant(name, from, to)
    local a, b = src:find(from, 1, true)
    if not a then T:refuse("mutation-anchor-missing", name) end
    return synth(name, src:sub(1, a - 1) .. to .. src:sub(b + 1))
end
rc, o = coverage("101", mutant("norange", "if not n or n < 0 or n > 100 then", "if not n then"))
T:arm("7 MUTATION without the range check 101 fails as low coverage, unnamed", rc == 1 and not text.contains(o, "Invalid threshold"), o)
rc, o = coverage("90", mutant("nolist", "uncovered[#uncovered + 1] = name", 'uncovered[#uncovered + 1] = "covered-spec"'))
T:arm("7 MUTATION a listing that names the wrong spec fails arm 5", not listing(o), o)

T:finish()
