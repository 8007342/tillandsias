#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:1004-ynn8, order:380
-- @env PATH HOME
--
-- test-skill-argument-substitution.lua: fixture for check-skill-argument-substitution.lua and
-- release-ledger-row.lua. The smoke runbook is rendered the way the skill runtime does it, with every
-- dollar-digit replaced by the tag, and the blocks that used to break are run from that text.
--
--   1 NEGATIVE a dollar-digit in a skill or a command is refused with file and line; the safe forms pass
--   2 this repository's skills hold none
--   3 the ledger script: own row, span by version number, no row, bad tag, unreadable README
--   4 both ledger blocks of the rendered runbook print the real README row
--   5 the rendered checksum helper and shutdown verdict still work
--
-- Verdict: ok:skill-argument-substitution-fixture:<n> arms | violation:...:<n>-failed

local fixture = require "common.fixture"
local shell = require "common.shell"
local T = fixture.new("skill-argument-substitution-fixture")
local PLAN, ROOT = fixture.plan_binary(), fixture.repo_root()
if PLAN == "" then T:refuse("no-plan-binary") end
local W = T:scratch()
local function has(s, x) return s:find(x, 1, true) ~= nil end
local function lua(name, e, ...)
    local spec = { PLAN, "script", "run", ROOT .. "/scripts/lua/" .. name, "--", ... }
    spec.cwd, spec.env, spec.timeout_ms = ROOT, e, 60000
    local r = T:run(spec)
    return r.code, (r.stdout or ""), (r.stdout or "") .. (r.stderr or "")
end

T:must{ "git", "init", "-q", W.abs }
fs.mkdir(W.rel .. "/skills/a"); fs.mkdir(W.rel .. "/.claude/commands")
local function check(skill, cmd)
    fs.write(W.rel .. "/skills/a/SKILL.md", skill); fs.write(W.rel .. "/.claude/commands/c.md", cmd)
    T:must{ "git", "-C", W.abs, "add", "-A" }
    local c, _, o = lua("check-skill-argument-substitution.lua", { SKILLS_CHECK_ROOT = W.abs })
    return c, o
end
local D = "$"
local code, o = check("ok\nawk '{print " .. D .. "2}'\n", "f() { echo " .. D .. "1; }\n")
T:arm("1 NEGATIVE: both are refused, with file and line", code == 1 and has(o, "violation:skill-argument-substitution:2")
    and has(o, "skills/a/SKILL.md:2:") and has(o, ".claude/commands/c.md:1:"), o)
code, o = check("awk '{print $(2)}' \"${1}\" \"$TAG\" $ARGUMENTS\n", "fine\n")
T:arm("1 CONTROL: the safe forms pass", code == 0 and has(o, "ok:skill-argument-substitution"), o)
code, _, o = lua("check-skill-argument-substitution.lua", {})
T:arm("2 this repository's skills hold none", code == 0, o)

local R = W.rel .. "/README.md"
fs.write(R, "| RELEASE | X |\n| v56.12.5.1 (daily) | own |\n| v56.12.5.10 (daily) | other |\n"
    .. "| v56.10.30.1 … v56.11.7.1 (distilled) | span-b |\n| v0.3.260712.1 … v56.10.16.1 (distilled) | span-a |\n")
local function row(tag) local c, out, all = lua("release-ledger-row.lua", {}, tag, "--readme", R); return c, out, all end
for _, c in ipairs{ { "v56.12.5.1", "| own |", "ok:release-ledger-row:exact", "| other |" },
    { "v56.11.2.1", "| span-b |", "ok:release-ledger-row:span", "span-a" },
    { "v56.9.2.1", "| span-a |", "ok:release-ledger-row:span", "span-b" },
    { "v56.10.20.1", "NO LEDGER ROW for v56.10.20.1", "skip:release-ledger-row:no-row:v56.10.20.1", "span-" } } do
    local rc, out, all = row(c[1])
    T:arm("3 " .. c[1] .. ": " .. c[3], rc == 0 and has(out, c[2]) and has(out, c[3]) and not has(out, c[4]), all)
end
local rc, _, all = row("v56.12")
T:arm("3 NEGATIVE: a malformed tag is refused", rc == 2 and has(all, "refused:release-ledger-row:bad-tag"), all)
rc, _, all = lua("release-ledger-row.lua", {}, "v56.12.5.1", "--readme", W.rel .. "/none.md")
T:arm("3 NEGATIVE: an unreadable README is not an answer", rc == 2 and has(all, "could-not-run:release-ledger-row:no-readme"), all)

-- The runtime's view of the runbook, for the newest tag that has its own README row.
local tag = fs.read("README.md"):match("\n| (v%d+%.%d+%.%d+%.%d+) %(")
if not tag then T:refuse("no-tag-in-readme") end
local body = fs.read("skills/smoke-curl-install-and-test-e2e/SKILL.md"):gsub("\r", ""):gsub("%$%d", (tag:gsub("%%", "%%%%")))
local function sh(script, e)
    e = e or {}; e.PATH, e.HOME, e.TILLANDSIAS_PLAN_BIN = env.get("PATH"), env.get("HOME"), PLAN
    local r = shell.run("skill-argument-substitution", script, { cwd = ROOT, env = e, timeout_ms = 60000 })
    return r.code, (r.stdout or ""), (r.stdout or "") .. (r.stderr or "")
end
local blocks = 0
for b in body:gmatch("```bash\n(.-)\n%s*```") do
    if has(b, "00-ledger-row.txt") then
        blocks = blocks + 1
        local c, out, every = sh(b:gsub("target/smoke%-e2e", (W.rel:gsub("%%", "%%%%"))) .. "\n", { SMOKE_TAG = tag })
        T:arm("4 ledger block " .. blocks .. " prints the row of " .. tag, c == 0 and has(out, "| " .. tag .. " (")
            and has(out, "ok:release-ledger-row:exact"), every)
    end
end
T:arm("4 PREMISE: both ledger blocks were found", blocks == 2, "found " .. blocks)

fs.write(W.rel .. "/.sums", "aaa  other.sh\nbbb *install.sh\n")
local n = 0
for l in body:gmatch("sums_line%(%) [^\n]+") do
    n = n + 1
    local _, out, every = sh('E="' .. W.rel .. '"\n' .. l .. "\nsums_line install.sh\n")
    T:arm("5 checksum helper " .. n .. " finds its line", text.trim(out) == "bbb *install.sh", every)
end
T:arm("5 PREMISE: both helpers were found", n == 2, "found " .. n)
local verdict3b = body:match("(awk '{\n  split%(.-' \\\n)  target/smoke%-e2e/3b%-shutdown%.txt")
fs.write(W.rel .. "/3b", "good elapsed=1s grace=10s exit=0 oom=false\nslow elapsed=10s grace=10s exit=0 oom=false\nbad elapsed=1s grace=10s exit=137 oom=false\n")
local _, out, every = sh((verdict3b or "false") .. " " .. W.rel .. "/3b\n")
T:arm("5 the shutdown verdict names the slow and the killed container only", has(out, "FINDING: slow") and has(out, "FINDING: bad")
    and not has(out, "FINDING: good") and has(out, "3b: 2 container(s)"), every)
T:finish()
