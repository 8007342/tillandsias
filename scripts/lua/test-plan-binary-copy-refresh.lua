#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH
-- @trace order:1060-wxdh, order:2217-ab8h
--
-- test-plan-binary-copy-refresh.lua — a plan binary that does not RUN is never
-- installed over a canonical copy. PORTED from scripts/test-plan-binary-copy-refresh.sh
-- (a shell-to-lua item; history in `git log -- scripts/test-plan-binary-copy-refresh.sh`).
--
-- HOW THIS WAS FOUND: by causing it, on yoga, 2026-09-05. Proving the 1058-fenk
-- skew detector meant running cycle-preflight with TILLANDSIAS_PLAN_BIN = a stub
-- exiting 127; preflight's expert refresh then installed the stub over
-- ~/.local/bin/tillandsias-plan and the next call answered
-- `/lib64/libm.so.6: version GLIBC_2.44 not found`.
--
-- WHY THIS PINS THE FUNCTION AND NOT A PREFLIGHT RUN: running cycle-preflight
-- with HOME redirected also redirects the podman store, and the builder
-- provisioned a whole second toolbox inside the scratch dir (an image pull, a
-- live container, root-owned overlay mounts). So the decision lives in
-- refresh_plan_binary_copy (scripts/plan-binary-probe.sh, bootstrap shell),
-- exercised here in milliseconds through `bash -s`, and arms 5 and 8 pin that
-- cycle-preflight refreshes ONLY through it.
--
--   1  the incident: an unrunnable source leaves the copy byte-identical, by name
--   2  CONTROL: a runnable source still refreshes a stale copy
--   3  an identical copy reports current
--   4  an absent destination is not created
--   5  cycle-preflight refreshes through the guarded function, never a direct install
--   6  2217-ab8h: off trunk the copy is left alone, by name
--   7  CONTROL for 6: on trunk it is still refreshed
--   8  cycle-preflight hands the guard its checkout
--
-- Every path is absolute (T:scratch().abs): the function is handed paths that
-- outlive any cwd (lenovinha, 2217-ab8h).
--
-- Usage: tillandsias-plan script run scripts/lua/test-plan-binary-copy-refresh.lua
-- Verdict: ok:plan-binary-copy-refresh:<n> arms | violation:plan-binary-copy-refresh:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("plan-binary-copy-refresh")
local ROOT = fixture.repo_root()
local SH = fixture.posix_shell()
-- A gate exports its frozen diff base, a sha the scratch repo does not have;
-- inherited, the refresh reads every scratch checkout as off-trunk (run 32 evicted
-- #1330 on the CONTROL arm; the 2242-u39b class). Never hand it to the function.
local UNSET = { "TILLANDSIAS_GATE_DIFF_BASE", "TILLANDSIAS_GATE_DIFF_BASE_ROOT" }

local W = T:scratch("w")
local function abs(name) return W.abs .. "/" .. name end
local function rel(name) return W.rel .. "/" .. name end

-- A runnable binary answers `capabilities` 0, the evidence the probe itself uses.
fs.write(rel("good"), "#!/usr/bin/env bash\n[ \"${1:-}\" = \"capabilities\" ] && { echo fixture-capability; exit 0; }\nexit 0\n")
fs.write(rel("stub"), "#!/usr/bin/env bash\necho \"$0: /lib64/libm.so.6: version \\`GLIBC_2.44' not found\" >&2\nexit 127\n")
T:must{ "chmod", "755", abs("good"), abs("stub") }
local GOOD = fs.read(rel("good"))
local DEST = abs("canonical")

-- refresh_plan_binary_copy <src> <dest> [checkout] -> its verdict word.
local CALL = ". \"$1/scripts/plan-binary-probe.sh\"\nshift\nrefresh_plan_binary_copy \"$@\"\n"
local function refresh(src, root)
    -- Built first and given its named fields after: in a table constructor
    -- table.unpack expands only as the LAST field, and named fields count, so
    -- `{ table.unpack(argv), stdin = ... }` would pass the shell alone.
    local spec = { SH, "-s", "--", ROOT, src, DEST }
    if root then spec[#spec + 1] = root end
    spec.stdin = CALL
    spec.env = { PATH = env.get("PATH") or "/usr/bin:/bin" }
    spec.env_unset = UNSET
    local r = T:run(spec)
    return text.trim(r.stdout or ""), r
end
local function dest() return fs.exists(rel("canonical")) and fs.read(rel("canonical")) or nil end
local function put_dest(body) fs.write(rel("canonical"), body); T:must{ "chmod", "755", DEST } end

-- 1. THE INCIDENT
put_dest(GOOD)
local v = refresh(abs("stub"))
T:arm("1 an unrunnable source leaves the canonical copy byte-identical", dest() == GOOD, "the copy was REPLACED")
T:arm("1b and it says so by name", v == "refresh-refused-not-runnable", v)

-- 2. CONTROL: without it "never install anything" passes arm 1.
put_dest("stale\n")
v = refresh(abs("good"))
T:arm("2 CONTROL: a runnable source still refreshes a stale copy", v == "refreshed" and dest() == GOOD, v)

-- 3.
v = refresh(abs("good"))
T:arm("3 an identical copy reports current", v == "current", v)

-- 4. The step refreshes a path that exists and never creates one.
T:must{ "rm", "-f", DEST }
v = refresh(abs("good"))
T:arm("4 an absent canonical copy is not created", v == "absent" and dest() == nil, v)

-- 5 and 8. The caller, with comments stripped.
local pf = {}
for line in (fs.read("scripts/cycle-preflight.sh") .. "\n"):gmatch("([^\n]*)\n") do pf[#pf + 1] = line:gsub("#.*", "") end
pf = table.concat(pf, "\n")
T:arm("5 cycle-preflight refreshes through the guarded function", pf:find("refresh_plan_binary_copy", 1, true) ~= nil, "no call")
T:arm("5b cycle-preflight has no direct install over the expert copy", not pf:find("install %-m0755 [^\n]*expert_bin"), "a direct install")
T:arm("8 cycle-preflight hands the guard its checkout",
    pf:find('refresh_plan_binary_copy "$plan_bin" "$expert_bin" "$ROOT"', 1, true) ~= nil, "called without $ROOT")

-- 6. 2217-ab8h: a HEAD not contained in the trunk ref is not installed.
local R = T:git_repo("checkout")
T:must{ "git", "-C", R.abs, "update-ref", "refs/remotes/origin/linux-next", "HEAD" }
T:must{ "git", "-C", R.abs, "commit", "-q", "--allow-empty", "-m", "a work-branch commit" }
put_dest("stale\n")
v = refresh(abs("good"), R.abs)
T:arm("6 OFF TRUNK: a work-branch build is not installed, and the answer says why",
    v == "refresh-skipped-off-trunk" and dest() == "stale\n", v)

-- 7. CONTROL for 6: without it "never refresh when a root is named" passes arm 6.
T:must{ "git", "-C", R.abs, "update-ref", "refs/remotes/origin/linux-next", "HEAD" }
v = refresh(abs("good"), R.abs)
T:arm("7 CONTROL: on trunk the copy is still refreshed", v == "refreshed" and dest() == GOOD, v)

T:finish()
