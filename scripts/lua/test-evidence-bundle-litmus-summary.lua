-- @trace spec:dev-build, order:1596-ivhr, order:2708-itkj, order:2894-nn6s
-- @env TILLANDSIAS_PLAN_BIN TILLANDSIAS_SCRIPT_RUNNER_BIN
--
-- test-evidence-bundle-litmus-summary.lua — PORTED from
-- test-evidence-bundle-litmus-summary.sh (1596-ivhr). The evidence bundle's
-- litmus totals come from each phase log's summary lines (`PASS:  <n>` and
-- `FAIL:  <n>`), so a phase whose prose names "FAIL" is not counted as a
-- failure, and a phase that really failed is.
--
--   1 ALL PASS  three phase logs, one with an explanatory FAIL token in its
--               prose: passed=140 failed=0
--   2 FAILURE   a post-build phase with FAIL: 1: passed=134 failed=1
--   3 READERS   the .sh's retired FAIL: line has no reader in scripts/, the
--               gate steps or the litmus specs; the count searched is printed
--
--   4 MUTANT    a generator that never reads the `FIELD: n` summary counts the
--               prose FAIL token, so arm 1's logs report a failure
--   5 DASHBOARD the evidence keys of an existing dashboard are rewritten in place,
--               its other keys and their order untouched (2708-itkj)
--   6 TRACES    the bundle's traces-coverage.json carries the error and warning
--               counts the validator itself reports (2894-nn6s)
--   7 NO RUN    a validator that cannot run fails the bundle with exit 2 and no
--               tarball, instead of being recorded as a PASS
--
-- The parser arms ask scripts/lua/generate-evidence-bundle.lua itself (the .sh
-- until 2708-itkj), through its --litmus-count-fixture=<log:log:...> mode; its
-- first stdout line is the count, the runner's verdict line follows it.
--
-- Terminal line, unchanged because the litmus expects it byte for byte:
-- ok: evidence bundle litmus summary parser, or
-- refused:evidence-bundle-litmus-summary:<failed>.
--
-- Usage: tillandsias-plan script run scripts/lua/test-evidence-bundle-litmus-summary.lua

local ROOT = text.trim(proc.run({ argv = { "git", "rev-parse", "--show-toplevel" } }).stdout or "")
local REL = "target/plan-scratch/evidence-bundle-" .. tostring(math.random(100000, 999999)) .. tostring(math.random(100000, 999999))
local S = ROOT .. "/" .. REL
fs.mkdir(REL)
local PLAN = require("common.fixture").named_plan_binary() or ""
if PLAN == "" then PLAN = ROOT .. "/target/release/tillandsias-plan" end
local SUBJECT = ROOT .. "/scripts/lua/generate-evidence-bundle.lua"
local passed, failed = 0, 0
local function ok(m) out.line("ok   " .. m); passed = passed + 1 end
local function bad(m) out.line("FAIL " .. m); failed = failed + 1 end
local function has(s, sub) return s:find(sub, 1, true) ~= nil end

-- The parser's answer for the named phase logs.
local function counts(logs, subject)
    local paths = {}
    for _, name in ipairs(logs.order) do
        fs.write(REL .. "/" .. name, logs[name])
        paths[#paths + 1] = S .. "/" .. name
    end
    local r = proc.run({ argv = { PLAN, "script", "run", subject or SUBJECT, "--", "--litmus-count-fixture=" .. table.concat(paths, ":") }, timeout_ms = 60000 })
    return text.lines(text.trim(r.stdout or ""))[1] or "", (r.status == "exited" and r.code or -1)
end

local got, rc = counts({
    order = { "pre.log", "post.log", "runtime.log" },
    ["pre.log"] = "running pre-build litmus\nPASS:  129\nFAIL:  0\nnote: previous implementation counted this explanatory FAIL token incorrectly\n",
    ["post.log"] = "running post-build litmus\nPASS:  6\nFAIL:  0\n",
    ["runtime.log"] = "running runtime litmus\nPASS:  5\nFAIL:  0\n",
})
if rc == 0 and got == "passed=140 failed=0" then ok("all-pass phases, prose naming FAIL not counted: " .. got)
else bad("all-pass phases: expected \"passed=140 failed=0\", got \"" .. got .. "\" (rc=" .. rc .. ")") end

got, rc = counts({
    order = { "pre.log", "post.log" },
    ["pre.log"] = "PASS:  129\nFAIL:  0\n",
    ["post.log"] = "PASS:  5\nFAIL:  1\n",
})
if rc == 0 and got == "passed=134 failed=1" then ok("a failing phase is counted: " .. got)
else bad("failing phase: expected \"passed=134 failed=1\", got \"" .. got .. "\" (rc=" .. rc .. ")") end

-- 3: the retired FAIL: line, assembled so this file cannot match itself.
local NEEDLE = "FA" .. "IL: expected \"%s\", got"
local SELF = "scripts/lua/test-evidence-bundle-litmus-summary.lua"
local R = require("common.listed_read").reader("evidence-bundle-litmus-summary-census")
local searched, hits = 0, {}
for _, root in ipairs({ "scripts", "openspec/litmus-tests" }) do
    for _, f in ipairs(fs.walk(root)) do
        if f ~= SELF and (f:sub(-3) == ".sh" or f:sub(-4) == ".lua" or f:sub(-5) == ".step" or f:sub(-5) == ".yaml") then
            searched = searched + 1
            local body = R:read(f); local okr = body ~= nil
            if okr and body and has(body, NEEDLE) then hits[#hits + 1] = f end
        end
    end
end
R:done()
if #hits == 0 and searched > 100 then
    ok("the retired FAIL: line has 0 readers (" .. searched .. " files searched: scripts/, gate steps, litmus specs)")
else
    bad("readers of the retired FAIL: line: " .. #hits .. " in " .. searched .. " files: " .. table.concat(hits, ", "))
end

-- 4 MUTANT
local ARM1 = {
    order = { "pre.log", "post.log", "runtime.log" },
    ["pre.log"] = "running pre-build litmus\nPASS:  129\nFAIL:  0\nnote: previous implementation counted this explanatory FAIL token incorrectly\n",
    ["post.log"] = "running post-build litmus\nPASS:  6\nFAIL:  0\n",
    ["runtime.log"] = "running runtime litmus\nPASS:  5\nFAIL:  0\n",
}
local src = fs.read("scripts/lua/generate-evidence-bundle.lua") or ""
local mut = src:gsub("return sum_field%(status, body%) or count_status%(status, body%)", "return count_status(status, body)", 1)
fs.write(REL .. "/mutant.lua", mut)
got, rc = counts(ARM1, S .. "/mutant.lua")
if mut ~= src and got ~= "passed=140 failed=0" then ok("MUTANT a generator ignoring the summary miscounts arm 1: " .. got)
else bad("MUTANT not caught (applied=" .. tostring(mut ~= src) .. "): " .. got) end

-- 5 DASHBOARD: the reuse path, against synthetic CI logs in a scratch output dir.
local DASH = S .. "/dash.json"
fs.write(REL .. "/dash.json", '{\n  "zeta": 1,\n  "evidence_bundle_path": "old",\n  "alpha": [1, 2]\n}\n')
local W = { "/tmp/test-check.log", "/tmp/litmus-pre-build.log", "/tmp/litmus-post-build.log" }
local present = {}
for _, f in ipairs(W) do present[f] = proc.run({ argv = { "test", "-e", f } }).code == 0 end
if present[W[1]] or present[W[2]] or present[W[3]] then
    out.line("skip DASHBOARD: real CI phase logs are present in /tmp; this arm does not overwrite them")
else
    proc.run({ argv = { "tee", W[1] }, stdin = "test result: ok. 1 passed\n" })
    proc.run({ argv = { "tee", W[2] }, stdin = "PASS:  1\nFAIL:  0\n" })
    proc.run({ argv = { "tee", W[3] }, stdin = "PASS:  1\nFAIL:  0\n" })
    local r = proc.run({ argv = { PLAN, "script", "run", SUBJECT, "--", "--reuse-ci-results", S .. "/out" },
        env = { DASHBOARD_FILE = DASH }, timeout_ms = 1800000 })
    local nosub, n7 = src:gsub("/scripts/lua/validate%-traces%.lua", "/scripts/lua/no-such-validator.lua")
    fs.write(REL .. "/norun.lua", nosub)
    local r7 = proc.run({ argv = { PLAN, "script", "run", S .. "/norun.lua", "--", "--reuse-ci-results", S .. "/out7" }, timeout_ms = 1800000 })
    for _, f in ipairs(W) do proc.run({ argv = { "rm", "-f", f } }) end
    local d = fs.read(REL .. "/dash.json") or ""
    local okp, v = pcall(json.parse, d)
    local zi, pi, ai = d:find('"zeta"', 1, true), d:find('"evidence_bundle_path"', 1, true), d:find('"alpha"', 1, true)
    if r.code == 0 and okp and type(v) == "table" and type(v.evidence_bundle_path) == "string"
        and v.evidence_bundle_path:find("/out/evidence%-bundle%-") and type(v.evidence_bundle_generated) == "string"
        and v.zeta == 1 and zi and pi and ai and zi < pi and pi < ai then
        ok("DASHBOARD the evidence keys are rewritten in place, other keys and their order kept")
    else bad("DASHBOARD rc=" .. tostring(r.code) .. " " .. d:sub(1, 300)) end

    local v6 = proc.run({ argv = { PLAN, "script", "run", "scripts/lua/validate-traces.lua" }, timeout_ms = 1800000 })
    local we, ww = (v6.stdout or ""):match("validate%-traces:errors=(%d+),warnings=(%d+)")
    local tj = proc.run({ argv = { "tar", "xzOf", okp and type(v) == "table" and v.evidence_bundle_path or "/none", "traces-coverage.json" } })
    local okt, t = pcall(json.parse, tj.stdout or "")
    if we and okt and type(t) == "table" and t.errors == tonumber(we) and t.warnings == tonumber(ww)
        and t.status == (we == "0" and "PASS" or "FAIL") and t.validator == "validate-traces.lua" then
        ok("TRACES recorded as the validator reports them: errors=" .. we .. " warnings=" .. ww)
    else bad("TRACES want errors=" .. tostring(we) .. " warnings=" .. tostring(ww) .. ", got " .. (tj.stdout or ""):sub(1, 200)) end

    local left = #text.lines(text.trim(proc.run({ argv = { "ls", "-1", S .. "/out7" } }).stdout or ""))
    if n7 == 1 and r7.code == 2 and has(r7.stdout or "", "could-not-run:evidence-bundle:validate-traces") and left == 0 then
        ok("NO RUN a validator that cannot run fails the bundle (exit 2, no tarball)")
    else bad("NO RUN applied=" .. n7 .. " rc=" .. tostring(r7.code) .. " files=" .. left .. " " .. (r7.stdout or ""):sub(-200)) end
end

proc.run({ argv = { "rm", "-rf", S } })
if failed == 0 then verdict.emit("ok: evidence bundle litmus summary parser", 0) end
verdict.emit("refused:evidence-bundle-litmus-summary:" .. failed, 1)
