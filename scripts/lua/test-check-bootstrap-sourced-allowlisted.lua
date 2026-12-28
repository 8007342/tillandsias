#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2790-cj6j
-- inputs: scripts/lua/check-bootstrap-sourced-allowlisted.lua build.sh scripts/portability/bootstrap-shell-allowlist.txt lib/lua/common/ crates/tillandsias-plan/
-- @env PATH HOME
--
-- test-check-bootstrap-sourced-allowlisted.lua — the decider that keeps the
-- bootstrap allowlist naming every file build.sh sources (triage R13).
--
--   1 REAL      the real build.sh against the real allowlist -> ok, nine sourced
--   2 OLD LIST  the allowlist as it was before 2790-cj6j -> violation naming all nine
--   3 FORMS     a scratch sourcer using `source "$D/scripts/a.sh"`, `. scripts/b.sh`,
--               `. ./scripts/c.sh` and `x="$(cd d && . scripts/d.sh && f)"`, with
--               an empty allowlist -> violation naming exactly a, b, c, d
--   4 IGNORED   a comment line, a variable path (`. "$step"`) and a non-scripts
--               path are not judged: listing only a-d passes
--   5 NOTHING   a sourcer that sources nothing -> could-not-run, never ok
--   6 MUTANT    the decider without the relative form misses b, c and d (arm 3 catches it)
--
-- GRAMMAR ok:check-bootstrap-sourced-allowlisted:<n> arms | violation:check-bootstrap-sourced-allowlisted:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("check-bootstrap-sourced-allowlisted")
local PLAN = fixture.plan_binary()
if PLAN == "" then T:skip("no-plan-binary") end
local D = "scripts/lua/check-bootstrap-sourced-allowlisted.lua"

local function run(decider, sourcer, allow)
    local argv = { PLAN, "script", "run", decider or D, refusal_ok = true, timeout_ms = 60000,
        env_unset = { "TILLANDSIAS_*" }, env = {} }
    if sourcer then argv.env.TILLANDSIAS_BOOTSTRAP_SOURCER = sourcer end
    if allow then argv.env.TILLANDSIAS_BOOTSTRAP_ALLOWLIST = allow end
    local r = T:run(argv)
    return r.code, text.trim(r.stdout or "")
end

-- 1
local c1, o1 = run()
T:arm("1 REAL the real build.sh and allowlist -> ok, nine sourced", c1 == 0 and o1 == "ok:bootstrap-sourced-allowlisted:9 sourced", o1)

-- 2
local S = T:scratch("w")
local before = proc.run({ argv = { "git", "show", "origin/linux-next:scripts/portability/bootstrap-shell-allowlist.txt" }, timeout_ms = 30000 })
local old = before.stdout or ""
if old:find("scripts/plan-binary-probe.sh", 1, true) then
    -- trunk already carries the fix: rebuild the pre-fix list by dropping the nine
    local nine = { "with-tillandsias-builder", "with-wsl2-builder", "with-nix-builder", "common", "timing-log",
                   "change-class", "shared-target", "plan-binary-probe", "remote-probe-judge" }
    for _, n in ipairs(nine) do old = old:gsub("\nscripts/" .. n:gsub("%-", "%%-") .. "%.sh\n", "\n") end
end
fs.write(S.rel .. "/old-allow.txt", old)
local c2, o2 = run(nil, nil, S.rel .. "/old-allow.txt")
local named = 0
for _ in o2:gmatch("scripts/[%w%-]+%.sh") do named = named + 1 end
T:arm("2 OLD LIST the pre-fix allowlist -> violation naming all nine", c2 == 1 and o2:find("^violation:bootstrap%-sourced%-allowlisted:") ~= nil and named == 9, o2)

-- 3, 4
fs.write(S.rel .. "/sourcer.sh", table.concat({
    "#!/usr/bin/env bash",
    'source "$DIR/scripts/a.sh"',
    "  . scripts/b.sh 2>/dev/null || true",
    "if true; then . ./scripts/c.sh; fi",
    'x="$(cd "$DIR" && . scripts/d.sh 2>/dev/null && f)" || x=""',
    "# . scripts/commented.sh",
    '. "$_step_file"',
    ". lib/not-scripts.sh",
    "echo source scripts/prose.sh is just words",
}, "\n") .. "\n")
fs.write(S.rel .. "/empty-allow.txt", "# nothing\n")
local c3, o3 = run(nil, S.rel .. "/sourcer.sh", S.rel .. "/empty-allow.txt")
T:arm("3 FORMS every source form is found: violation names exactly a, b, c, d",
    c3 == 1 and o3 == "violation:bootstrap-sourced-allowlisted:scripts/a.sh,scripts/b.sh,scripts/c.sh,scripts/d.sh", o3)
fs.write(S.rel .. "/abcd-allow.txt", "scripts/a.sh\nscripts/b.sh\nscripts/c.sh\nscripts/d.sh\n")
local c4, o4 = run(nil, S.rel .. "/sourcer.sh", S.rel .. "/abcd-allow.txt")
T:arm("4 IGNORED comments, variable paths and non-scripts paths are not judged: a-d listed passes",
    c4 == 0 and o4 == "ok:bootstrap-sourced-allowlisted:4 sourced", o4)

-- 5
fs.write(S.rel .. "/none.sh", "#!/usr/bin/env bash\necho hi\n")
local c5, o5 = run(nil, S.rel .. "/none.sh", S.rel .. "/empty-allow.txt")
T:arm("5 NOTHING a sourcer that sources nothing is could-not-run, never ok",
    c5 == 3 and o5:find("^could%-not%-run:bootstrap%-sourced%-allowlisted:") ~= nil, "rc=" .. tostring(c5) .. " " .. o5)

-- 6
local src = fs.read(D) or ""
local mutant, n = src:gsub('\n%s*or arg:match%("%^%%%./%(scripts/[^\n]*\n%s*or arg:match%("%^%(scripts/[^\n]*\n', "\n")
fs.write(S.rel .. "/mutant.lua", mutant)
local c6, o6 = run(S.rel .. "/mutant.lua", S.rel .. "/sourcer.sh", S.rel .. "/empty-allow.txt")
T:arm("6 MUTANT without the relative form the decider misses b, c and d (arm 3 catches it)",
    n == 1 and o6 ~= "violation:bootstrap-sourced-allowlisted:scripts/a.sh,scripts/b.sh,scripts/c.sh,scripts/d.sh",
    "replaced=" .. n .. " " .. o6)

T:finish()
