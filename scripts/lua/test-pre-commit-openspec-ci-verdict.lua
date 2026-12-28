#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2788-ruqk
-- inputs: scripts/hooks/pre-commit-openspec.sh lib/lua/common/ crates/tillandsias-plan/
-- @env PATH HOME
--
-- test-pre-commit-openspec-ci-verdict.lua — in CI mode the hook prints
-- "FAILING CI MODE" exactly when it exits 1 (2788-ruqk). yoga found it printing
-- "0 blocking error(s) — FAILING CI MODE" over an exit 0 when the only warnings
-- were notices (a stale change).
--
-- Each arm runs a COPY of the hook in a scratch git repo. The repo's
-- scripts/plan-binary-probe.sh resolves a stub plan binary that answers every
-- `script run` with one stale-change notice, so the staleness phase always adds
-- one notice; openspec/specs/real exists, openspec/specs/nope does not.
--
--   1 NOTICES CI    notices only, --ci-mode -> rc 0, "not blocking", never FAILING
--   2 GHOST CI      a staged .sh tracing spec:nope, --ci-mode -> rc 1, "1 blocking error(s)", FAILING
--   3 NOTICES       notices only, no --ci-mode -> rc 0, "not blocking"
--   4 MUTANT        the old condition (CI mode alone) is caught by arm 1
--
-- GRAMMAR ok:pre-commit-openspec-ci-verdict:<n> arms | violation:pre-commit-openspec-ci-verdict:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("pre-commit-openspec-ci-verdict")
local HOOK = "scripts/hooks/pre-commit-openspec.sh"
local SH = fixture.posix_shell()
local PATH = env.get("PATH") or "/usr/bin:/bin"
local src = fs.read(HOOK) or ""

local function repo(tag, hook_src, ghost)
    local D = T:scratch(tag)
    local R = D.rel .. "/repo"
    for _, d in ipairs({ "/scripts/hooks", "/scripts/lua", "/openspec/changes/x", "/openspec/specs/real" }) do fs.mkdir(R .. d) end
    fs.write(R .. "/" .. HOOK, hook_src)
    fs.write(R .. "/scripts/plan-binary-probe.sh", "resolve_plan_binary() { echo ./stubplan; }\n")
    fs.write(R .. "/scripts/lua/check-openspec-stale-changes.lua", "-- stub\n")
    fs.write(R .. "/stubplan", "#!/usr/bin/env bash\necho \"  ⚠ OpenSpec: change 'x' untouched for 99 days\"\n")
    fs.write(R .. "/openspec/changes/x/tasks.md", "- [ ] x\n")
    fs.write(R .. "/openspec/specs/real/spec.md", "# real\n")
    fs.write(R .. "/scripts/uses-real.sh", "# @trace spec:real\n")  -- so real is not a zero-trace spec
    T:must{ "chmod", "+x", D.abs .. "/repo/stubplan" }
    local function git(...)
        local argv = { "git", "-C", D.abs .. "/repo", ... }
        argv.env_unset = { "GIT_*" }
        return T:run(argv)
    end
    T:must{ "git", "init", "-q", D.abs .. "/repo", env_unset = { "GIT_*" } }
    if ghost then
        fs.write(R .. "/a.sh", "# @trace spec:nope\necho hi\n")
        git("add", "a.sh")
    end
    return D
end

local function hook(D, ci)
    local argv = { SH, D.abs .. "/repo/" .. HOOK }
    if ci then argv[#argv + 1] = "--ci-mode" end
    argv.cwd = D.abs .. "/repo"
    argv.env_unset = { "GIT_*", "TILLANDSIAS_*" }
    argv.env = { PATH = PATH, HOME = D.abs }
    argv.timeout_ms = 60000
    local r = T:run(argv)
    return r.code, (r.stdout or "") .. (r.stderr or "")
end

local c1, o1 = hook(repo("notices-ci", src, false), true)
T:arm("1 NOTICES CI notices only in CI mode -> rc 0, not blocking, never FAILING",
    c1 == 0 and o1:find("notice(s) — not blocking", 1, true) ~= nil and not o1:find("FAILING", 1, true)
        and o1:find("untouched for 99 days", 1, true) ~= nil,
    "rc=" .. tostring(c1) .. " " .. o1:sub(1, 500))

local c2, o2 = hook(repo("ghost-ci", src, true), true)
T:arm("2 GHOST CI a staged ghost trace in CI mode -> rc 1, 1 blocking error(s), FAILING",
    c2 == 1 and o2:find("1 blocking error(s)", 1, true) ~= nil and o2:find("FAILING CI MODE", 1, true) ~= nil,
    "rc=" .. tostring(c2) .. " " .. o2:sub(1, 500))

local c3, o3 = hook(repo("notices", src, false), false)
T:arm("3 NOTICES notices only outside CI mode -> rc 0, not blocking",
    c3 == 0 and o3:find("notice(s) — not blocking", 1, true) ~= nil, "rc=" .. tostring(c3) .. " " .. o3:sub(1, 500))

local mutant, n = src:gsub('if %[%[ "%$CI_MODE" == "true" && %$%(%(ghost_warnings %+ zero_trace_warnings%)%) %-gt 0 %]%]; then\n        if %[%[ "%$ghost_warnings"',
    'if [[ "$CI_MODE" == "true" ]]; then\n        if [[ "$ghost_warnings"')
local c4, o4 = hook(repo("mutant", mutant, false), true)
T:arm("4 MUTANT the old CI-mode-alone condition prints FAILING over rc 0 (arm 1 catches it)",
    n == 1 and c4 == 0 and o4:find("0 blocking error(s) — FAILING CI MODE", 1, true) ~= nil,
    "replaced=" .. n .. " rc=" .. tostring(c4) .. " " .. o4:sub(1, 300))

T:finish()
