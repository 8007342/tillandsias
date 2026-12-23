#!/usr/bin/env -S tillandsias-plan script run
-- @trace spec:methodology-accountability, order:2531-skmg
-- @env PATH HOME
--
-- test-skills-script-paths.lua — fixture for check-skills-script-paths.lua.
--
--   1 tracked paths pass, in each spelling a skill uses
--   2 NEGATIVE a path that is not tracked is refused, with its file and line
--   3 a scratch dot-name, another directory's scripts/ and a glob are not paths to check
--   4 after `cd <dir> &&` a path is read from that directory, and NEGATIVE: refused when dead there
--   5 this repository's own skills pass
--
-- Verdict: ok:skills-script-paths-fixture:<n> arms | violation:...:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("skills-script-paths-fixture")
local ROOT, PLAN = fixture.repo_root(), fixture.plan_binary()
if PLAN == "" then T:refuse("no-plan-binary") end
local W = T:scratch()

local function check(root)
    local r = T:run{ PLAN, "script", "run", ROOT .. "/scripts/lua/check-skills-script-paths.lua", cwd = ROOT, timeout_ms = 60000,
        env = { SKILLS_CHECK_ROOT = root } }
    return r.code, (r.stdout or "") .. (r.stderr or "")
end
local function skill(body)
    fs.write(W.rel .. "/skills/a/SKILL.md", body)
    T:must{ "git", "-C", W.abs, "add", "-A" }
    return check(W.abs)
end

T:must{ "git", "init", "-q", W.abs }
fs.mkdir(W.rel .. "/skills/a"); fs.mkdir(W.rel .. "/scripts/lua")
fs.write(W.rel .. "/scripts/a.sh", "\n"); fs.write(W.rel .. "/scripts/lua/b.lua", "\n")

local code, o = skill("Run `scripts/a.sh`, ./scripts/a.sh, \"$ROOT/scripts/a.sh\" or scripts/lua/b.lua.\n")
T:arm("1 tracked paths pass in every spelling", code == 0 and o:find("ok:skills-script-paths:2", 1, true), o)

code, o = skill("ok\nRun \"$ROOT/scripts/gone.sh\" first, then scripts/lua/gone.lua.\n")
T:arm("2 NEGATIVE: dead paths are refused, with file and line", code == 1 and o:find("violation:skills-script-paths:2", 1, true)
    and o:find("skills/a/SKILL.md:2: scripts/gone.sh", 1, true) and o:find("skills/a/SKILL.md:2: scripts/lua/gone.lua", 1, true), o)

code, o = skill("scripts/.scratch.sh cloud/x/scripts/build.mjs scripts/test-*.sh scripts/<name>.sh\n")
T:arm("3 a scratch name, another scripts/ and a pattern are left alone", code == 0 and o:find("ok:skills-script-paths:0", 1, true), o)

fs.mkdir(W.rel .. "/sub/scripts"); fs.write(W.rel .. "/sub/scripts/c.mjs", "\n")
code, o = skill("(cd sub && node scripts/c.mjs)\n")
T:arm("4 a path after cd is read from that directory", code == 0 and o:find("ok:skills-script-paths:1", 1, true), o)
code, o = skill("(cd sub && sh scripts/a.sh)\n")
T:arm("4 NEGATIVE: and is refused when that directory has none", code == 1 and o:find("SKILL.md:1: sub/scripts/a.sh", 1, true), o)

code, o = check(ROOT)
T:arm("5 this repository's skills name only tracked scripts", code == 0 and o:find("ok:skills-script-paths:", 1, true), o)

T:finish()
