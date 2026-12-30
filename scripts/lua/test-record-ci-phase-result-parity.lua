#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME
-- @trace spec:ci-release, order:2741-u47a, order:1185-9qx6
--
-- test-record-ci-phase-result-parity.lua — the Lua recorder
-- (scripts/lua/record-ci-phase-result.lua) against the shell original it
-- replaced (scripts/record-ci-phase-result.sh, read from git history at the
-- pre-port commit), SIDE BY SIDE on the same inputs:
--   1 PARITY   the record each writes for 4 valid calls (a log, no log, a
--              missing log, a non-numeric duration) is the same, field by field
--   2 REFUSALS a bad run id, an unknown phase and an unknown status are refused
--              with exit 2 by both, and nothing is appended
--   3 APPEND   a second call appends one record (the index is JSONL)
--   4 MUTANT   a recorder that drops the log's sha256 fails arm 1's comparison
-- The original needs jq; without jq (or without the pre-port commit in a
-- shallow clone) arms 1-2 are a named skip, not a pass.
--
-- Verdict: ok:record-ci-phase-parity:<n> arms | violation:...:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("record-ci-phase-parity")
local SH, PLAN, ROOT = fixture.posix_shell(), fixture.plan_binary(), fixture.repo_root()
if PLAN == "" then T:refuse("no-plan-binary") end
local PORT = "scripts/lua/record-ci-phase-result.lua"
local PRE = "04a64b1c0f53"  -- trunk at the port's claim (2741-u47a), the last commit with the .sh

local S = T:scratch("rcp")
local old = proc.run{ argv = { "git", "show", PRE .. ":scripts/record-ci-phase-result.sh" }, cwd = ROOT, timeout_ms = 10000 }
local have_old = old.code == 0 and (old.stdout or "") ~= "" and fixture.which("jq") ~= nil
if have_old then
    -- The original resolved its index through convergence-log-path.sh beside it.
    fs.mkdir(S.rel .. "/scripts")
    fs.write(S.rel .. "/scripts/record-ci-phase-result.sh", old.stdout)
    local res = proc.run{ argv = { "git", "show", PRE .. ":scripts/convergence-log-path.sh" }, cwd = ROOT, timeout_ms = 10000 }
    fs.write(S.rel .. "/scripts/convergence-log-path.sh", res.stdout or "")
    T:must{ "chmod", "+x", S.abs .. "/scripts/record-ci-phase-result.sh", S.abs .. "/scripts/convergence-log-path.sh" }
end
fs.write(S.rel .. "/log.txt", "a phase log\n")

local function run_port(index, a, port)
    local argv = { PLAN, "script", "run", port or PORT, "--" }
    for _, v in ipairs(a) do argv[#argv + 1] = v end
    argv[#argv + 1] = "--root"; argv[#argv + 1] = S.abs
    argv.cwd = ROOT
    argv.env = { PATH = env.get("PATH"), HOME = env.get("HOME"), TILLANDSIAS_CHECK_LOG_INDEX = index }
    argv.env_unset = { "TILLANDSIAS_*" }
    argv.timeout_ms = 60000
    return T:run(argv)
end
local function run_old(index, a)
    local argv = { SH, S.abs .. "/scripts/record-ci-phase-result.sh" }
    for _, v in ipairs(a) do argv[#argv + 1] = v end
    argv.cwd = S.abs
    argv.env = { PATH = env.get("PATH"), HOME = env.get("HOME"), TILLANDSIAS_CHECK_LOG_INDEX = index }
    argv.env_unset = { "TILLANDSIAS_*" }
    argv.timeout_ms = 60000
    return T:run(argv)
end
local function records(index)
    local out = {}
    for l in ((fs.exists(index) and fs.read(index)) or ""):gmatch("[^\n]+") do
        local ok, v = pcall(json.parse, l)
        out[#out + 1] = ok and v or { unparsable = l }
    end
    return out
end
local FIELDS = { "ci_run_id", "ci_phase", "check_id", "status", "source_log", "archived_log", "sha256", "duration_ms" }
local function same(a, b)
    if not a or not b then return false, "missing record" end
    for _, f in ipairs(FIELDS) do
        if tostring(a[f]) ~= tostring(b[f]) then return false, f .. ": " .. tostring(a[f]) .. " vs " .. tostring(b[f]) end
    end
    return true, ""
end

local RUN = "local-ci-20261209T120000Z"
local LOG = S.abs .. "/log.txt"
local CASES = {
    { RUN, "build", "fmt", "pass", LOG, "42" },
    { RUN, "pre-build", "lint", "fail" },
    { RUN, "runtime", "smoke", "skipped", S.abs .. "/no-such.log", "7" },
    { RUN, "all", "x", "pass", LOG, "12ms" },
}

local function parity(port, tag)
    -- Each pass gets its OWN index files: a second pass appending to the first's
    -- would compare the first pass's records and could never fail.
    local bad = {}
    for i, c in ipairs(CASES) do
        local pi, oi = S.abs .. "/" .. tag .. "-port-" .. i .. ".jsonl", S.abs .. "/" .. tag .. "-old-" .. i .. ".jsonl"
        local rp, ro = run_port(pi, c, port), run_old(oi, c)
        local ok, why = same(records(pi)[1], records(oi)[1])
        if rp.code ~= 0 or ro.code ~= 0 or not ok then
            bad[#bad + 1] = "#" .. i .. " rc=" .. rp.code .. "/" .. ro.code .. " " .. why
        end
    end
    return bad
end

if have_old then
    local bad = parity(nil, "real")
    T:arm("1 PARITY the port writes the original's record for 4 calls", #bad == 0, table.concat(bad, " | "))
    local rbad = {}
    for _, c in ipairs{ { "nope", "build", "x", "pass" }, { RUN, "nonphase", "x", "pass" }, { RUN, "build", "x", "maybe" } } do
        local pi, oi = S.abs .. "/rp.jsonl", S.abs .. "/ro.jsonl"
        local rp, ro = run_port(pi, c), run_old(oi, c)
        if rp.code ~= 2 or ro.code ~= 2 or fs.exists(pi) or fs.exists(oi) then
            rbad[#rbad + 1] = c[1] .. "/" .. c[2] .. "/" .. c[4] .. " rc=" .. rp.code .. "/" .. ro.code
        end
    end
    T:arm("2 REFUSALS both refuse bad input with exit 2 and append nothing", #rbad == 0, table.concat(rbad, " | "))
    -- 4 MUTANT: the port with the sha256 dropped must fail the parity comparison.
    local src = fs.read(PORT)
    local mut = src:gsub("if body then sha = hash%.sha256%(body%) end", "if body then sha = \"\" end")
    if mut == src then
        T:arm("4 MUTANT applied (the sha256 line was found)", false, "the mutant did not apply")
    else
        fs.write(S.rel .. "/mutant.lua", mut)
        local mbad = parity(S.abs .. "/mutant.lua", "mutant")
        T:arm("4 MUTANT a recorder that drops the sha256 fails the parity", #mbad > 0, "mutant passed parity")
    end
else
    out.line("skip: 1 2 4 the pre-port original (git " .. PRE .. ") or jq is unavailable here; named, not passed")
end

local idx = S.abs .. "/twice.jsonl"
run_port(idx, CASES[1]); run_port(idx, CASES[2])
local r = records(idx)
T:arm("3 APPEND a second call appends one record", #r == 2 and r[2].check_id == "lint", tostring(#r))
T:finish()
