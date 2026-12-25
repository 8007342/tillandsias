#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:1189-7yvu, order:2598-5zid
-- @env PATH HOME
--
-- test-smoke-evidence-dir-is-fresh.lua — order 1189-7yvu. Port of
-- scripts/test-smoke-evidence-dir-is-fresh.sh (shell-to-lua debt).
--
-- The smoke runbook's §0.4 used to be `mkdir -p target/smoke-e2e` and nothing
-- else, so a run inherited every evidence file from every previous run: a step
-- that never reaches its write leaves the PREVIOUS run's file under the exact
-- name the report opens (pirria 2026-09-14: a day-old init_exit=0 read as this
-- run's result).
--
-- WHAT CHANGED IN THE PORT. The shell fixture ran its OWN COPY of the block,
-- "kept byte-compatible with the runbook" — and it was not: the copy named the
-- archive `_archived-<ts>-$$`, the runbook `_archived-<ts>`. Two runs inside
-- one second therefore shared an archive dir in the runbook, and the second mv
-- overwrote the first run's evidence; the copy (and its `sleep 1`) could not
-- see it. This fixture EXTRACTS the bash block from the runbook and runs that,
-- so the thing tested is the thing operators paste. Arm 7 is the same-second
-- rerun.
--
--   1 the runbook still carries the block (SMOKE_EVIDENCE_DIR, _archived-, 00-run-start.txt)
--   2 NC on the OLD code: `mkdir -p` alone leaves the stale exit file
--   3 after the block, an out-of-band read finds NO exit file
--   4 NC: the evidence is archived with its content, not deleted
--   5 the run start is recorded in 00-run-start.txt
--   6 a later run archives side by side, never nested, both copies kept
--   7 two runs in the SAME second keep both copies (needs a per-run suffix)
--
-- GRAMMAR ok:smoke-evidence-dir-is-fresh:<n> arms | violation:smoke-evidence-dir-is-fresh:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("smoke-evidence-dir-is-fresh")
local SH = fixture.posix_shell()
local RUNBOOK = "skills/smoke-curl-install-and-test-e2e/SKILL.md"

-- The fenced bash block that sets SMOKE_EVIDENCE_DIR, de-indented.
local rb = fs.read(RUNBOOK) or ""
local block
for body in rb:gmatch("```bash\n(.-)\n%s*```") do
    if body:find("SMOKE_EVIDENCE_DIR=target/smoke-e2e", 1, true) then block = body; break end
end
T:arm("1 the runbook carries the archive block", block ~= nil and block:find("_archived-", 1, true) ~= nil
    and block:find("00-run-start.txt", 1, true) ~= nil, "no bash block with SMOKE_EVIDENCE_DIR/_archived-/00-run-start.txt in " .. RUNBOOK)
if not block then T:finish() end
local indent = block:match("^(%s*)") or ""
local lines = {}
for l in (block .. "\n"):gmatch("([^\n]*)\n") do
    lines[#lines + 1] = (l:sub(1, #indent) == indent) and l:sub(#indent + 1) or l
end
local BLOCK = table.concat(lines, "\n") .. "\n"

local d = T:scratch()
local EV = d.rel .. "/target/smoke-e2e"
local function sh(body)
    local r = T:run{ SH, "-s", cwd = d.abs, stdin = body .. "\n", timeout_ms = 30000 }
    return r.code, r.stdout or ""
end
local function exists(rel) return (pcall(fs.read, rel)) end
local function find(args)
    local argv = { "find", d.abs .. "/target/smoke-e2e" }
    for _, a in ipairs(args) do argv[#argv + 1] = a end
    local out = {}
    for l in ((T:run(argv).stdout) or ""):gmatch("[^\n]+") do out[#out + 1] = l end
    return out
end

-- 2 the pre-fix failure is real
sh("mkdir -p target/smoke-e2e\necho init_exit=0 > target/smoke-e2e/03-init-exit.txt\nmkdir -p target/smoke-e2e")
T:arm("2 NC PRE-FIX mkdir -p leaves the stale exit file", exists(EV .. "/03-init-exit.txt"), "the premise did not reproduce")

-- 3, 4, 5 one run of the runbook block
local rc = sh(BLOCK)
T:arm("3 after the block an out-of-band read finds no exit file", rc == 0 and not exists(EV .. "/03-init-exit.txt"), "rc=" .. tostring(rc))
local arch = find({ "-name", "03-init-exit.txt", "-path", "*_archived-*" })
local ok4 = #arch == 1 and (T:run{ "grep", "-q", "init_exit=0", arch[1] }).code == 0
T:arm("4 NC the archived copy is preserved with its content", ok4, "archived copies=" .. #arch)
local start = exists(EV .. "/00-run-start.txt") and fs.read(EV .. "/00-run-start.txt") or ""
T:arm("5 run start recorded", start:match("^run_start=%d%d%d%d%-%d%d%-%d%dT%d%d:%d%d:%d%dZ\n$") ~= nil, "00-run-start.txt=" .. start)

-- 6 a later run archives side by side
sh("echo init_exit=1 > target/smoke-e2e/03-init-exit.txt\nsleep 1")
sh(BLOCK)
local nested = find({ "-name", "_archived-*", "-path", "*_archived-*/_archived-*" })
local copies = find({ "-name", "03-init-exit.txt" })
T:arm("6 a later run archives side by side, both kept", #nested == 0 and #copies == 2, "nested=" .. #nested .. " copies=" .. #copies)

-- 7 two runs in the same second, each its own shell (as two operators' pastes are)
T:must{ "rm", "-rf", d.abs .. "/target" }
sh("mkdir -p target/smoke-e2e\necho init_exit=A > target/smoke-e2e/03-init-exit.txt")
local t0 = time.now_ms()
sh(BLOCK)
sh("echo init_exit=B > target/smoke-e2e/03-init-exit.txt")
sh(BLOCK)
local same_second = time.now_ms() - t0 < 1000
local kept = find({ "-name", "03-init-exit.txt" })
T:arm("7 two runs in the same second keep both copies", #kept == 2,
    "copies kept=" .. #kept .. (same_second and " (both runs inside 1s)" or " (runs took >=1s: premise may not be exercised)"))
T:finish()
