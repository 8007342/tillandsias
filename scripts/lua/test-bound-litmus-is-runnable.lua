#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME
-- @trace spec:ci-release, spec:methodology-accountability, order:958-b36m, order:660-ryhn, order:944-vim8, order:1096-p3tn, order:2362-2cfp, order:3002-25sw
--
-- test-bound-litmus-is-runnable.lua — a litmus file the runner extracts no step from is refused,
-- by `run-litmus-test.sh --parse-only` and by the bindings gate when it is newly bound. Ported
-- from the .sh of the same name (2362-2cfp). The timing log is a scratch file.
--
--   1 a file with a step is accepted        2 one with none is refused, saying so
--   3 --parse-only executes nothing         4 a missing file is named
--   5 naming no file is refused             6 the gate refuses a newly bound unrunnable file
--   7 CONTROL and accepts a runnable one   8 a relative and an absolute path get one answer (1334-vcf5)
--   9 an already bound file with no step is counted in the advisory, never refused
--  10 the gate asks the runner about all the bound files in one call
--
-- Usage: tillandsias-plan script run scripts/lua/test-bound-litmus-is-runnable.lua
-- Verdict: ok:bound-litmus-is-runnable:<n> arms | violation:...

local fixture = require "common.fixture"
local T = fixture.new("bound-litmus-is-runnable")
local SH, PLAN, ROOT = fixture.posix_shell(), fixture.plan_binary(), fixture.repo_root()
if PLAN == "" then T:refuse("no-plan-binary") end
local L, D = "lit" .. "mus:", T:scratch()
local E = { PATH = env.get("PATH"), HOME = env.get("HOME"), TILLANDSIAS_PLAN_BIN = PLAN, TILLANDSIAS_TIMING_LOG = D.abs .. "/timing.jsonl" }
local function litmus(name, command)
    return "name: " .. L .. name .. "\nspec: ci-release\nphase: pre-build\ndescription: fixture\nseverity: low\nsize: instant\ncritical_path:\n  - step: \"a step the runner can extract\"\n    command: \""
        .. command .. "\"\n    timeout_ms: 1000\n    expected_behavior: \"ok: fixture\"\n"
end
local GOOD = litmus("fixture-one", "echo 'ok: fixture'")
local BAD = (GOOD:gsub("\ncritical_path:\n", "\nsteps:\n"))
fs.write(D.rel .. "/good.yaml", GOOD); fs.write(D.rel .. "/bad.yaml", BAD)
fs.write(D.rel .. "/side.yaml", litmus("fixture-side", "touch " .. D.abs .. "/executed; echo 'ok: fixture'"))
local function parse(...)
    local argv = { SH, ROOT .. "/scripts/run-litmus-test.sh", "--parse-only" }
    for _, f in ipairs{ ... } do argv[#argv + 1] = f:find("/", 1, true) and f or D.abs .. "/" .. f end
    local r = proc.run{ argv = argv, cwd = ROOT, env = E, env_unset = { "TILLANDSIAS_*" }, timeout_ms = 60000 }
    local o = (r.stdout or "") .. (r.stderr or "")
    return r.code, o, "rc=" .. tostring(r.code) .. " " .. o:sub(1, 400)
end
local rc, o, why = parse("good.yaml")
T:arm("1 a file with a step is accepted, with its count", rc == 0 and o:find("ok:litmus%-parseable:[^\n]*1 step") ~= nil, why)
for name, body in pairs{ good = "ok:litmus%-parseable:[^\n]*1 step", bad = "no parseable critical_path steps" } do
    local arc, ao, awhy = parse(D.abs .. "/" .. name .. ".yaml")
    local rrc, ro, rwhy = parse(D.rel .. "/" .. name .. ".yaml")
    T:arm("8 " .. name .. ".yaml gets the same answer by relative and absolute path", arc == rrc and (arc == 0) == (name == "good")
        and ao:find(body) ~= nil and ro:find(body) ~= nil, "absolute " .. awhy .. " relative " .. rwhy)
end
rc, o, why = parse("bad.yaml")
T:arm("2 a file with no extractable step is refused, saying so", rc ~= 0 and text.contains(o, "no parseable critical_path steps"), why)
rc, o, why = parse("side.yaml")
T:arm("3 --parse-only accepts a file and executes nothing", rc == 0 and not fs.exists(D.rel .. "/executed"), why)
rc, o, why = parse("absent.yaml")
T:arm("4 a missing file is named", rc ~= 0 and text.contains(o, "blocked:parse-only:missing"), why)
rc, o, why = parse()
T:arm("5 naming no file is refused", rc ~= 0 and text.contains(o, "blocked:parse-only:no files named"), why)

local g = T:git_repo()
for _, p in ipairs{ "openspec/litmus-tests", "openspec/specs/ci-release", "scripts" } do fs.mkdir(g.rel .. "/" .. p) end
fs.write(g.rel .. "/scripts/run-litmus-test.sh", fs.read("scripts/run-litmus-test.sh"))
T:must{ "chmod", "+x", g.abs .. "/scripts/run-litmus-test.sh" }
T:must{ "cp", "-r", ROOT .. "/scripts/lib", g.abs .. "/scripts/lib" }
local BIND = "version: \"1.0\"\nspecs:\n- spec_id: ci-release\n  status: active\n  litmus_tests:"
fs.write(g.rel .. "/openspec/litmus-bindings.yaml", BIND .. " []\n")
fs.write(g.rel .. "/openspec/specs/ci-release/spec.md", "# spec: ci-release\n")
fs.write(g.rel .. "/openspec/litmus-tests/unbound-grandfathered.txt", "")
T:must{ "git", "-C", g.abs, "add", "-A" }; T:must{ "git", "-C", g.abs, "commit", "-qm", "base" }; T:must{ "git", "-C", g.abs, "branch", "-f", "base-ref" }
fs.write(g.rel .. "/openspec/litmus-bindings.yaml", BIND .. "\n  - " .. L .. "fixture-one\n")
local function gate(body)
    fs.write(g.rel .. "/openspec/litmus-tests/litmus-fixture-one.yaml", body)
    local e = { LITMUS_BINDINGS_ROOT = g.abs, TILLANDSIAS_LITMUS_BIND_BASE = "base-ref" }
    for k, v in pairs(E) do e[k] = v end
    local r = proc.run{ argv = { PLAN, "script", "run", ROOT .. "/scripts/lua/check-litmus-bindings.lua" }, cwd = g.abs, env = e, env_unset = { "TILLANDSIAS_*" }, timeout_ms = 60000 }
    local out = (r.stdout or "") .. (r.stderr or "")
    return r.code, out, "rc=" .. tostring(r.code) .. " " .. out:sub(1, 400)
end
rc, o, why = gate(BAD)
T:arm("6 the gate refuses a newly bound file with no step", rc ~= 0 and text.contains(o, "violation:bound-but-unrunnable"), why)
rc, o, why = gate(GOOD)
T:arm("7 CONTROL and accepts a runnable one", rc == 0, why)

-- Three files bound at the base, one with no step; the change touches another one.
local three = { "\n  - " .. L .. "fixture-one", "\n  - " .. L .. "fixture-three", "\n  - " .. L .. "fixture-two" }
fs.write(g.rel .. "/openspec/litmus-bindings.yaml", BIND .. table.concat(three) .. "\n")
fs.write(g.rel .. "/openspec/litmus-tests/litmus-fixture-two.yaml", (BAD:gsub("fixture%-one", "fixture-two")))
fs.write(g.rel .. "/openspec/litmus-tests/litmus-fixture-three.yaml", litmus("fixture-three", "echo 'ok: fixture'"))
fs.write(g.rel .. "/scripts/run-litmus-test.sh", "#!/bin/bash\necho call >> '" .. D.abs .. "/calls'\n" .. fs.read("scripts/run-litmus-test.sh"))
T:must{ "chmod", "+x", g.abs .. "/scripts/run-litmus-test.sh" }
T:must{ "git", "-C", g.abs, "add", "-A" }; T:must{ "git", "-C", g.abs, "commit", "-qm", "three" }; T:must{ "git", "-C", g.abs, "branch", "-f", "base-ref" }
rc, o, why = gate(GOOD .. "# touched\n")
T:arm("9 an already bound file with no step is counted, not refused", rc == 0 and text.contains(o, "advisory:bound-but-unrunnable-existing=1 "), why)
local calls = fs.exists(D.rel .. "/calls") and #text.lines(text.trim(fs.read(D.rel .. "/calls"))) or 0
T:arm("10 the gate asks the runner about all bound files in one call", calls == 1, calls)
T:finish()
