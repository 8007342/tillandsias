#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:1404-4x3r, order:2207-vswc
--
-- test-drain-queue-bare-refuses.lua — PORTED from
-- test-drain-queue-bare-refuses.sh (2207-vswc), same arms, same lines.
--
-- drain-queue.sh claims a packet and launches a PAID agent session per ready
-- row. Run with no arguments it used to drain the whole queue: on yoga,
-- 2026-09-26, a bare run claimed packet 278 and ran codex for ~6 minutes.
--
-- NEVER run the real script bare to reproduce that. Every arm here runs a
-- COPY inside a scratch repo (under target/plan-scratch) whose ./repeat,
-- scripts/lua/claim-ledger-node.lua and plan binary are stubs that only RECORD
-- being called. The script reaches both by relative path, so the copy cannot
-- touch the real ones.
--
-- ARM 1  a bare invocation is REFUSED, exits non-zero, names --drain, and the
--        record is EMPTY (no claim, no launch).
-- ARM 2  --dry-run alone still prints the plan and records nothing.
-- ARM 3  POSITIVE CONTROL: --drain --limit 1 claims and launches exactly once.
--        Without it, ARM 1 could pass because the stubs were unreachable.
-- ARM 4  no claim, no launch.
-- ARM 5  (2928-7dzt) two packets, the first agent FAILS and both agents read
--        their stdin: both are drained, the summary says 2 processed, 1 failed,
--        and the exit is 1.
-- ARM 6  (2928-7dzt) no plan binary, or a query that fails, is refused (rc 2)
--        and never read as a packet or as an empty queue.
--
-- Verdict: ok:drain-queue-bare-refuses:9 | violation:drain-queue-bare-refuses:<pass>/<total>

local DQ = "scripts/drain-queue.sh"
if not fs.exists(DQ) then verdict.skip("drain-queue-bare-fixture:script-absent") end

local root = text.trim(proc.run{ argv = { "pwd", "-P" } }.stdout or "")
local relW = "target/plan-scratch/drain-queue-" .. tostring(time.now_ms())
local W = root .. "/" .. relW
local pass, fail = 0, 0
local function ok(m) out.line("ok:   " .. m); pass = pass + 1 end
local function bad(m) out.line("FAIL: " .. m); fail = fail + 1 end
local function oneline(s) return ((s or ""):gsub("\n+$", ""):gsub("\n", ";")) end

local function sandbox(name, claim)
    local rel = relW .. "/" .. name
    local r, rec = W .. "/" .. name, W .. "/" .. name .. ".calls"
    proc.run{ argv = { "mkdir", "-p", r .. "/scripts", r .. "/plan" } }
    proc.run{ argv = { "cp", DQ, r .. "/scripts/drain-queue.sh" } }
    fs.write(relW .. "/" .. name .. ".calls", "")
    fs.write(rel .. "/repeat", '#!/bin/sh\necho "repeat $*" >> "' .. rec .. '"\nexit 0\n')
    -- The plan binary answers the query the script makes with one ready row, and
    -- stands in for the claim, which it runs.
    fs.write(rel .. "/fake-plan", '#!/bin/sh\nif [ "$1" = script ]; then shift 4; echo "claim-ledger-node $*" >> "' .. rec .. '"; echo "'
        .. (claim or "ok:ledger-claim:claimed:fixture-packet") .. '"; exit 0; fi\nprintf "278\\tfixture-packet\\tv0.5\\tlinux\\n"\n')
    proc.run{ argv = { "chmod", "+x", r .. "/repeat", r .. "/fake-plan" } }
    proc.run{ argv = { "git", "init", "-q", r } }
    return r, relW .. "/" .. name .. ".calls"
end
local function run(r, args, plan)
    local a = { "bash", "scripts/drain-queue.sh" }
    for _, x in ipairs(args) do a[#a + 1] = x end
    local p = proc.run{ argv = a, cwd = r, env = { TILLANDSIAS_PLAN_BIN = plan or (r .. "/fake-plan") }, stdin = "",
        timeout_ms = 120000 }
    return (p.stdout or "") .. (p.stderr or ""), p.code
end

-- --- ARM 1: bare is refused and spends nothing ----------------------------
local r1, c1 = sandbox("bare")
local out1, rc1 = run(r1, {})
local rec1 = fs.read(c1) or ""
if rc1 ~= 0 and rec1 == "" and out1:find("refused:drain-queue:bare-invocation", 1, true)
    and out1:find("--drain", 1, true) then
    ok("ARM 1 a bare invocation is refused (rc=" .. tostring(rc1) .. "), names --drain, and records no claim or launch")
else
    bad("ARM 1 a bare invocation was not refused (rc=" .. tostring(rc1) .. "); it would have run: " .. oneline(rec1))
end

-- --- ARM 2: --dry-run still prints the plan, spends nothing ---------------
local r2, c2 = sandbox("dry")
local out2, rc2 = run(r2, { "--dry-run" })
local rec2 = fs.read(c2) or ""
if rc2 == 0 and rec2 == "" and out2:find("[278] fixture-packet", 1, true) then
    ok("ARM 2 --dry-run prints the plan and records nothing")
else
    bad("ARM 2 --dry-run rc=" .. tostring(rc2) .. " record='" .. oneline(rec2) .. "'")
end

-- --- ARM 3: POSITIVE CONTROL, an explicit --drain reaches the stubs -------
local r3, c3 = sandbox("drain")
local _, rc3 = run(r3, { "--drain", "--limit", "1" })
local n_claim, n_repeat = 0, 0
for _, l in ipairs(text.lines(fs.read(c3) or "")) do
    if l:sub(1, 24) == "claim-ledger-node claim " then n_claim = n_claim + 1 end
    if l:sub(1, 7) == "repeat " then n_repeat = n_repeat + 1 end
end
if rc3 == 0 and n_claim == 1 and n_repeat == 1 then
    ok("ARM 3 --drain --limit 1 claims once and launches once")
else
    bad("ARM 3 --drain --limit 1 rc=" .. tostring(rc3) .. " claims=" .. n_claim .. " launches=" .. n_repeat)
end

-- --- ARM 4: no claim, no launch -------------------------------------------
for _, answer in ipairs{ "blocked:ledger-claim:in-flight:fixture-packet", "refused:ledger-claim:unknown:fixture-packet", "" } do
    local r4, c4 = sandbox("refused-" .. #answer, answer)
    local _, rc4 = run(r4, { "--drain", "--limit", "1" })
    local rec4 = fs.read(c4) or ""
    local what = answer == "" and "a claim that says nothing" or answer
    if rc4 == 0 and rec4:find("claim-ledger-node claim ", 1, true) and not rec4:find("repeat ", 1, true) then
        ok("ARM 4 " .. what .. " launches nothing")
    else
        bad("ARM 4 " .. what .. " rc=" .. tostring(rc4) .. " record='" .. oneline(rec4) .. "'")
    end
end

-- --- ARM 5: a failed packet is counted, and the next one still runs --------
do
    local r5, c5 = sandbox("fails")
    local rel = relW .. "/fails"
    local plan = fs.read(rel .. "/fake-plan")
    local row = '278\\tfixture-packet\\tv0.5\\tlinux\\n'
    local at, to = plan:find(row, 1, true)
    if not at then
        bad("ARM 5 premise: the stub plan prints one row to double")
    else
        fs.write(rel .. "/fake-plan", plan:sub(1, to) .. '279\\tsecond-packet\\tv0.5\\tlinux\\n' .. plan:sub(to + 1))
        fs.write(rel .. "/repeat", '#!/bin/sh\necho "repeat $*" >> "' .. r5 .. '.calls"\ncat >/dev/null\ncase "$*" in *fixture-packet*) exit 1 ;; esac\n')
        proc.run{ argv = { "chmod", "+x", r5 .. "/fake-plan", r5 .. "/repeat" } }
        local o5, rc5 = run(r5, { "--drain" })
        local _, launched = (fs.read(c5) or ""):gsub("repeat %-%-prompt", "")
        if rc5 == 1 and launched == 2 and o5:find("2 packets processed, 1 failed", 1, true) and o5:find("COMPLETE: [279]", 1, true) then
            ok("ARM 5 a failed packet exits 1 and is counted; the next packet still runs")
        else
            bad("ARM 5 rc=" .. tostring(rc5) .. " launched=" .. launched .. " [" .. oneline(o5):sub(-300) .. "]")
        end
    end
end

-- --- ARM 6: a ledger that cannot be read is not an empty queue ------------
do
    local r6, c6 = sandbox("query")
    fs.write(relW .. "/query/fake-plan", '#!/bin/sh\necho "ledger is broken" >&2\nexit 1\n')
    proc.run{ argv = { "chmod", "+x", r6 .. "/fake-plan" } }
    local o6, rc6 = run(r6, { "--drain" })
    if rc6 == 2 and o6:find("refused:drain-queue:query-failed", 1, true) and o6:find("ledger is broken", 1, true) and (fs.read(c6) or "") == "" then
        ok("ARM 6 a failing query is refused and its message is shown")
    else
        bad("ARM 6 query rc=" .. tostring(rc6) .. " [" .. oneline(o6):sub(-300) .. "]")
    end
    -- The probe is a stub that finds nothing: this host's own binary must not answer.
    local r7 = sandbox("nobin")
    fs.write(relW .. "/nobin/scripts/plan-binary-probe.sh", "resolve_plan_binary() { return 1; }\n")
    local o7, rc7 = run(r7, { "--dry-run" }, "/nonexistent/plan")
    if rc7 == 2 and o7:find("refused:drain-queue:no-plan-binary", 1, true) and not o7:find("Ready packets found", 1, true) then
        ok("ARM 6b no plan binary is refused, not read as a packet")
    else
        bad("ARM 6b no binary rc=" .. tostring(rc7) .. " [" .. oneline(o7):sub(-300) .. "]")
    end
end

proc.run{ argv = { "find", W, "-delete" }, timeout_ms = 60000 }
local total = pass + fail
if fail == 0 then verdict.emit("ok:drain-queue-bare-refuses:" .. pass, 0) end
verdict.emit("violation:drain-queue-bare-refuses:" .. pass .. "/" .. total, 1)
