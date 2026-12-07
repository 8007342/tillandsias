-- @env PATH HOME
-- @trace spec:ci-release, order:622-rmit, order:2657-t7fb
--
-- test-scan-litmus-expression-pinning.lua — the 622-rmit ranking names the steps
-- that pin an expression, scores them by their signals, and leaves the rest
-- alone. The scanner had no test while it was shell; this one came with its Lua
-- port (2657-t7fb). A planted litmus dir, never the real corpus:
--   pinned.yaml   a literal grep of a .rs path with a 40+ char literal  -> score 5
--   exec.yaml     runs a script, greps nothing                          -> not a candidate
--   guarded.yaml  a literal grep of a .sh path in a file that names a negative control
--                 -> a candidate WITHOUT no-negative, score 3
--   1 the pinned step is a candidate with all five signals
--   2 a step that executes and does not grep is not a candidate
--   3 a negative control in the file drops no-negative
--   4 highest score first        5 the summary counts steps, candidates, files
--   6 a missing dir answers a zero summary, never an error
--   7 a literal grep of a non-source file is not a candidate (log.yaml)
--   8 a candidate that also executes a script drops no-exec (ran.yaml)
--
-- Usage: tillandsias-plan script run scripts/lua/test-scan-litmus-expression-pinning.lua
-- Verdict: ok:scan-litmus-expression-pinning:<n> arms | violation:...

local fixture = require "common.fixture"
local T = fixture.new("scan-litmus-expression-pinning")
local BIN = fixture.plan_binary()
if BIN == "" then T:refuse("no-plan-binary", "scripts/plan-binary-probe.sh resolved nothing; build tillandsias-plan") end
local d = T:scratch()

local LONG = string.rep("x", 44)
fs.write(d.rel .. "/litmus-pinned.yaml", "name: litmus:pin-a\ncritical_path:\n"
    .. '  - step: "the source still says it"\n'
    .. "    command: \"grep -qF '" .. LONG .. "' crates/foo/src/lib.rs\"\n")
fs.write(d.rel .. "/litmus-exec.yaml", "name: litmus:exec-b\ncritical_path:\n"
    .. '  - step: "the tool answers"\n'
    .. '    command: "bash scripts/do-thing.sh --check"\n')
fs.write(d.rel .. "/litmus-guarded.yaml", "name: litmus:guard-c\n# negative control: the mutant below must FAIL\ncritical_path:\n"
    .. '  - step: "the header is present"\n'
    .. '    command: "grep -qF HEADER lib/thing.sh"\n')
fs.write(d.rel .. "/litmus-log.yaml", "name: litmus:log-d\ncritical_path:\n"
    .. '  - step: "the run printed its verdict"\n'
    .. '    command: "grep -qF DONE out/run.log"\n')
fs.write(d.rel .. "/litmus-ran.yaml", "name: litmus:ran-e\ncritical_path:\n"
    .. '  - step: "the generator ran and wrote it"\n'
    .. '    command: "bash scripts/gen.sh && grep -qF DONE out/report.rs"\n')

local function scan(dir)
    local r = T:run{ BIN, "script", "run", "scripts/lua/scan-litmus-expression-pinning.lua", "--", dir, timeout_ms = 60000 }
    return (r.stdout or ""):gsub("\r", ""), r.code
end
local o, rc = scan(d.rel)
local function row(name)
    for l in o:gmatch("[^\n]+") do
        local s, n, sig = l:match("^candidate\t(%d+)\t([^\t]+)\t%d+\t([^\t]*)\t")
        if n == name then return tonumber(s), sig end
    end
end

local s1, sig1 = row("litmus:pin-a")
T:arm("1 the pinned step is a candidate with all five signals",
    s1 == 5 and sig1 == "literal-grep,no-exec,no-negative,src-pinned,long-literal", o)
T:arm("2 a step that executes and does not grep is not a candidate", row("litmus:exec-b") == nil, o)
local s3, sig3 = row("litmus:guard-c")
T:arm("3 a negative control in the file drops no-negative",
    s3 == 3 and sig3 == "literal-grep,no-exec,src-pinned", tostring(s3) .. " " .. tostring(sig3) .. "\n" .. o)
local first = o:match("^candidate\t%d+\t([^\t]+)")
T:arm("4 the highest score comes first", first == "litmus:pin-a", o)
T:arm("5 the summary counts steps, candidates and files",
    rc == 0 and o:find("\nsummary\tsteps=5\tcandidates=3\tfiles=5\n", 1, true) ~= nil, o)
T:arm("7 a literal grep of a log, not a source file, is not a candidate", row("litmus:log-d") == nil, o)
local s8, sig8 = row("litmus:ran-e")
T:arm("8 a step that also executes a script drops no-exec",
    s8 == 3 and sig8 == "literal-grep,no-negative,src-pinned", tostring(s8) .. " " .. tostring(sig8) .. "\n" .. o)
local z, zrc = scan(d.rel .. "/absent")
T:arm("6 a missing dir answers a zero summary", zrc == 0 and z:find("^summary\tsteps=0\tcandidates=0\tfiles=0\n") ~= nil, z)
T:finish()
