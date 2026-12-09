-- @trace order:2723-zfsa, spec:ci-release
-- inputs: scripts/lua/check-bound-prebuild-litmus.lua scripts/litmus-covering-specs.sh openspec/litmus-tests/ openspec/litmus-bindings.yaml
--
-- test-check-bound-prebuild-litmus.lua — the selection the land queue runs
-- after a green gate (2723-zfsa), in list mode so no litmus runs here.
--
--   1 HISTORY   for #2161's merge (557a44917, pinned) the selection names
--               litmus:plan-only-push-lane-shape, the test that went red at the
--               v56.12.9.1 cut, and only pre-build tests
--   2 EMPTY     base == head selects nothing and answers ok:...:0 ran
--   3 NO BASE   no base ref is could-not-run, never an ok
--
-- Verdict: ok:check-bound-prebuild-litmus:<n> arms | violation:check-bound-prebuild-litmus:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("check-bound-prebuild-litmus")
local PLAN = fixture.plan_binary()
local D = "scripts/lua/check-bound-prebuild-litmus.lua"

local function run(args, list)
    local argv = { PLAN, "script", "run", D, "--" }
    for _, a in ipairs(args) do argv[#argv + 1] = a end
    argv.timeout_ms = 180000; argv.refusal_ok = true
    if list then argv.env = { TILLANDSIAS_BOUND_LITMUS_LIST = "1" } end
    local r = T:run(argv)
    return r.code, r.stdout or ""
end

local MERGE = "557a4491790cd6292bca44b2e0aa6a9d9a181e05"
local have = proc.run({ argv = { "git", "cat-file", "-e", MERGE .. "^{commit}" } })
if not have.ok then
    T:arm("1 HISTORY the pinned merge is reachable", false, MERGE .. " is not in this clone")
else
    local c1, o1 = run({ MERGE .. "^1", MERGE }, true)
    local nonpre = {}
    for _, l in ipairs(text.lines(o1)) do
        local t = l:match("\t(litmus:%S+)$")
        if t then
            local y = fs.read("openspec/litmus-tests/litmus-" .. t:gsub("^litmus:", "") .. ".yaml") or ""
            if not y:find("\nphase:%s*pre%-build") then nonpre[#nonpre + 1] = t end
        end
    end
    T:arm("1 HISTORY #2161's merge selects litmus:plan-only-push-lane-shape, pre-build tests only",
        c1 == 0 and o1:find("\tlitmus:plan-only-push-lane-shape\n", 1, true) ~= nil and #nonpre == 0,
        "rc=" .. tostring(c1) .. " non-pre-build=" .. table.concat(nonpre, ",") .. " " .. o1)
end

local c2, o2 = run({ "HEAD", "HEAD" }, false)
T:arm("2 EMPTY base == head runs nothing and answers ok:bound-prebuild-litmus:0 ran",
    c2 == 0 and o2:find("ok:bound-prebuild-litmus:0 ran", 1, true) ~= nil, "rc=" .. tostring(c2) .. " " .. o2)

local c3, o3 = run({}, false)
T:arm("3 NO BASE no base ref is could-not-run, never ok",
    c3 ~= 0 and o3:find("could-not-run:bound-prebuild-litmus", 1, true) ~= nil and not o3:find("\nok:", 1, true),
    "rc=" .. tostring(c3) .. " " .. o3)

T:finish()
