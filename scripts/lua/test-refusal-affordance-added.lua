#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME TILLANDSIAS_AFFORDANCE_RUNNER
-- @trace order:1470-v67y, order:2754-yygq, spec:methodology-accountability
--
-- test-refusal-affordance-added.lua — fixture for scripts/lua/check-refusal-affordance-added.lua
-- (1470-v67y, the guard and per-site audit for 1247-amcu), ported from
-- scripts/check-refusal-affordance-added.sh by 2754-yygq. Each arm builds a scratch
-- repo whose origin/linux-next is the base, with BOTH guards committed in it, and
-- runs the Lua guard there.
--
-- PARITY (2754-yygq): every run ALSO runs the pre-port .sh on the same repo (read
-- from the checkout while it exists, else from the parent of the commit that
-- deleted it). Arm 9 requires the two to agree, every time, on exit code and on
-- stdout (less the Lua --audit's closing ok: line, which the .sh never printed).
--
--   1 an ADDED bare `echo "refused:…"` is REFUSED, naming file:line
--   2 the same verdict followed by `_afford "<why>" "<remedy>"` is admitted
--   3 affordance printed first, the bare token repeated after: admitted (look-back)
--   4 why/remedy written as text is admitted
--   5 `# affordance-ok: <reason>` admits a program-only token; an EMPTY marker does not
--   6 a comment, a case arm, a grep pattern match a verdict without emitting it
--   7 NEGATIVE CONTROL: a verdict already in the base is not re-litigated, and a
--     fixture file (scripts/test-*.sh) is skipped
--   8 --audit counts PER SITE: covered=1 bare=2 for one file, naming file:line
--   9 PARITY over arms 1-8 plus two LINE-BOUNDARY cases a joined-window regex
--     would admit and grep refuses: an empty `affordance-ok:` and a bare `_afford`,
--     each at a line end with a word on the next line
--
-- The gate's frozen diff base (a sha of the gated checkout) is not these repos'
-- base, so it is never handed to either guard (1592-idmu).
--
-- Verdict: ok:refusal-affordance-added-fixture:<n> arms | violation:refusal-affordance-added-fixture:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("refusal-affordance-added-fixture")
local SH = fixture.posix_shell()
local PB = env.get("TILLANDSIAS_AFFORDANCE_RUNNER")
if PB == nil or PB == "" then PB = fixture.plan_binary() end
if PB == "" then verdict.emit("could-not-run:refusal-affordance-added-fixture:no-plan-binary", 3) end
local LUA_PATH, SH_PATH = "scripts/lua/check-refusal-affordance-added.lua", "scripts/check-refusal-affordance-added.sh"
local GUARD = fs.read(LUA_PATH)
local OLD
if fs.exists(SH_PATH) then OLD = fs.read(SH_PATH) else
    local del = text.trim(T:run{ "git", "log", "-n", "1", "--format=%H", "--diff-filter=D", "--", SH_PATH }.stdout or "")
    local r = del ~= "" and T:run{ "git", "show", del .. "^:" .. SH_PATH } or { code = 1 }
    if r.code ~= 0 then T:skip("no-pre-port-sh (shallow clone?)") end
    OLD = r.stdout
end
local UNSET = { "TILLANDSIAS_GATE_DIFF_BASE", "TILLANDSIAS_GATE_DIFF_BASE_ROOT", "TILLANDSIAS_AFFORDANCE_BASE" }

local function put(R, body) fs.write(R.rel .. "/scripts/x.sh", body .. "\n") end
local function repo(name, base)
    local R = T:git_repo(name)
    fs.mkdir(R.rel .. "/scripts/lua")
    fs.write(R.rel .. "/" .. LUA_PATH, GUARD)
    fs.write(R.rel .. "/" .. SH_PATH, OLD)
    put(R, base or "#!/bin/bash")
    T:must{ "git", "-C", R.abs, "add", "-A" }
    T:must{ "git", "-C", R.abs, "commit", "-q", "-m", "base" }
    T:must{ "git", "-C", R.abs, "update-ref", "refs/remotes/origin/linux-next", "HEAD" }
    return R
end
local ENV = { PATH = env.get("PATH") or "/usr/bin:/bin", HOME = env.get("HOME") }
local parity, mismatches = 0, {}
local function strip_audit_ok(s)
    return (s:gsub("ok:refusal%-affordance%-audit:%d+ sites\n?$", ""))
end
local function run(R, ...)
    local argv = { PB, "script", "run", R.abs .. "/" .. LUA_PATH }
    if select("#", ...) > 0 then argv[#argv + 1] = "--"; for _, a in ipairs({ ... }) do argv[#argv + 1] = a end end
    argv.cwd, argv.env, argv.env_unset = R.abs, ENV, UNSET
    local r = T:run(argv)
    local o = T:run{ SH, SH_PATH, ..., cwd = R.abs, env = ENV, env_unset = UNSET }
    parity = parity + 1
    if strip_audit_ok(r.stdout or "") ~= (o.stdout or "") or r.code ~= o.code then
        mismatches[#mismatches + 1] = R.rel .. ": lua rc=" .. tostring(r.code) .. " [" .. (r.stdout or "") .. "] sh rc="
            .. tostring(o.code) .. " [" .. (o.stdout or "") .. "]"
    end
    return (r.stdout or "") .. (r.stderr or ""), r.code
end
local function has(o, line) for l in (o .. "\n"):gmatch("([^\n]*)\n") do if l == line then return true end end return false end
local function count(o, prefix)
    local n = 0
    for l in (o .. "\n"):gmatch("([^\n]*)\n") do if l:sub(1, #prefix) == prefix then n = n + 1 end end
    return n
end

-- 1 — bare.
local R = repo("one")
put(R, '#!/bin/bash\nif [ -z "$X" ]; then\n    echo "refused:thing:no-x" >&2\n    exit 1\nfi')
local o, rc = run(R)
T:arm("1 an added bare refusal is refused, naming scripts/x.sh:3",
    rc == 1 and has(o, "violation:refusal-affordance-added:1") and o:find("scripts/x.sh:3", 1, true) ~= nil, o)

-- 2 — _afford after.
R = repo("two")
put(R, '#!/bin/bash\n_afford() { printf "  why: %s\\n  remedy: %s\\n" "$1" "$2" >&2; }\nif [ -z "$X" ]; then\n    echo "refused:thing:no-x" >&2\n    _afford "X names the target and is unset" "export X=<target>, then re-run"\n    exit 1\nfi')
o, rc = run(R)
T:arm("2 a refusal followed by _afford is admitted", rc == 0, o)

-- 3 — affordance first, token repeated after.
R = repo("three")
put(R, '#!/bin/bash\n_afford() { printf "  why: %s\\n  remedy: %s\\n" "$1" "$2" >&2; }\nif [ -z "$X" ]; then\n    _afford "X names the target and is unset" "export X=<target>, then re-run"\n    echo "blocked:no-x"\n    exit 2\nfi')
o, rc = run(R)
T:arm("3 affordance printed first, token repeated for the caller: admitted", rc == 0, o)

-- 4 — why/remedy as text.
R = repo("four")
put(R, '#!/bin/bash\necho "violation:thing:bad-shape" >&2\necho "  why: the file must parse as YAML" >&2\necho "  remedy: fix the line named above, then re-run" >&2')
o, rc = run(R)
T:arm("4 why/remedy written as text is admitted", rc == 0, o)

-- 5 — affordance-ok with a reason; an empty marker does not count.
R = repo("five")
put(R, '#!/bin/bash\n# affordance-ok: land-queue.sh reads this token and prints the remedy\necho "blocked:queue-empty"')
local _, rc_reason = run(R)
put(R, '#!/bin/bash\n# affordance-ok:\necho "blocked:queue-empty"')
local _, rc_empty = run(R)
T:arm("5 affordance-ok with a reason admits a program-only token; an empty marker does not",
    rc_reason == 0 and rc_empty == 1, "with-reason rc=" .. tostring(rc_reason) .. ", empty rc=" .. tostring(rc_empty))

-- 6 — matching is not emitting.
R = repo("six")
put(R, '#!/bin/bash\n# a comment mentioning echo "refused:thing:x"\ncase "$out" in\n    refused:*) handle ;;\nesac\ngrep -q "^violation:thing:" "$log" && handle')
o, rc = run(R)
T:arm("6 a comment, a case arm and a grep pattern are not refusals", rc == 0, o)

-- 7 — NEGATIVE CONTROL.
R = repo("seven", '#!/bin/bash\necho "refused:old:bare" >&2')
put(R, '#!/bin/bash\necho "refused:old:bare" >&2\necho "an unrelated addition"')
fs.write(R.rel .. "/scripts/test-y.sh", '#!/bin/bash\necho "refused:expected:by-a-fixture"\n')
o, rc = run(R)
T:arm("7 a pre-existing bare verdict and a fixture's expected verdict are not refused", rc == 0, o)

-- 8 — --audit is per SITE.
R = repo("eight")
local lines = { "#!/bin/bash", '_afford() { printf "  why: %s\\n  remedy: %s\\n" "$1" "$2" >&2; }',
    'echo "refused:a:covered" >&2', '_afford "why a" "remedy a"', "exit 1" }
for _, w in ipairs({ "one", "two", "three", "four", "five" }) do lines[#lines + 1] = 'echo "unrelated line ' .. w .. '"' end
lines[#lines + 1] = 'echo "refused:b:bare" >&2'; lines[#lines + 1] = "exit 1"
for _, w in ipairs({ "six", "seven", "eight", "nine", "ten" }) do lines[#lines + 1] = 'echo "unrelated line ' .. w .. '"' end
lines[#lines + 1] = 'echo "violation:c:bare"'
put(R, table.concat(lines, "\n"))
T:must{ "git", "-C", R.abs, "commit", "-qam", "audit" }
o, rc = run(R, "--audit")
-- Count only this file's sites: the scratch repo also holds the guard itself.
local summary = false
for l in (o .. "\n"):gmatch("([^\n]*)\n") do
    if l:match("^audit:refusal%-affordance:covered=%d+ bare=%d+ sites=%d+$") then summary = true end
end
T:arm("8 --audit counts per site (covered=1 bare=2), naming file:line",
    count(o, "covered scripts/x.sh:") == 1 and count(o, "bare scripts/x.sh:") == 2 and summary
        and has(o, "covered scripts/x.sh:3 refused:a:covered") and has(o, "bare scripts/x.sh:11 refused:b:bare"), o)


-- 9 — PARITY, plus two line-boundary cases (each must be REFUSED by both).
R = repo("nine")
put(R, '#!/bin/bash\n# affordance-ok:\nreason_on_next_line\necho "blocked:queue-empty"')
local _, rc9a = run(R)
R = repo("ten")
put(R, '#!/bin/bash\necho "refused:thing:no-x" >&2\nnot_a_helper_afford\nnext')
local _, rc9b = run(R)
T:arm("9 PARITY the Lua guard and the .sh agree on " .. parity .. " runs (rc and stdout), and both refuse the two line-boundary cases",
    #mismatches == 0 and parity >= 11 and rc9a == 1 and rc9b == 1,
    table.concat(mismatches, "\n") .. " rc9a=" .. tostring(rc9a) .. " rc9b=" .. tostring(rc9b))

T:finish()
