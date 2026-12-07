-- @env PATH
-- @trace order:1470-v67y, spec:methodology-accountability
--
-- test-refusal-affordance-added.lua — fixture for scripts/check-refusal-affordance-added.sh
-- (1470-v67y, the guard and per-site audit for 1247-amcu). PORTED from
-- scripts/test-refusal-affordance-added.sh, same 8 arms; history in
-- `git log -- scripts/test-refusal-affordance-added.sh`. Each arm builds a scratch
-- repo whose origin/linux-next is the base, copies the guard in, and runs it there:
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
--
-- The gate's frozen diff base (a sha of the gated checkout) is not these repos'
-- base, so it is never handed to the guard (1592-idmu).
--
-- Verdict: ok:refusal-affordance-added-fixture:<n> arms | violation:refusal-affordance-added-fixture:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("refusal-affordance-added-fixture")
local SH = fixture.posix_shell()
local GUARD = fs.read("scripts/check-refusal-affordance-added.sh")
local UNSET = { "TILLANDSIAS_GATE_DIFF_BASE", "TILLANDSIAS_GATE_DIFF_BASE_ROOT" }

local function put(R, body) fs.write(R.rel .. "/scripts/x.sh", body .. "\n") end
local function repo(name, base)
    local R = T:git_repo(name)
    fs.mkdir(R.rel .. "/scripts")
    fs.write(R.rel .. "/scripts/check-refusal-affordance-added.sh", GUARD)
    put(R, base or "#!/bin/bash")
    T:must{ "git", "-C", R.abs, "add", "-A" }
    T:must{ "git", "-C", R.abs, "commit", "-q", "-m", "base" }
    T:must{ "git", "-C", R.abs, "update-ref", "refs/remotes/origin/linux-next", "HEAD" }
    return R
end
local function run(R, ...)
    local r = T:run{ SH, "scripts/check-refusal-affordance-added.sh", ..., cwd = R.abs,
        env = { PATH = env.get("PATH") or "/usr/bin:/bin" }, env_unset = UNSET }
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

T:finish()
