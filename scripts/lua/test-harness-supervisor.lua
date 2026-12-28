#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:767-nkkq, order:2312-d2gf, order:2952-5rcx, order:2965-g4cx, order:2957-d7vr, order:2980-spf4, spec:default-image
--
-- test-harness-supervisor.lua — hermetic arms for images/default/
-- harness-supervisor.sh. Each one runs the real script on this host with a
-- throwaway evidence dir. Ported from the .sh (2312-d2gf).
--
--   1 a clean exit passes through: rc 0, ZERO output, no evidence dir
--   2 an ordinary failure passes through: rc kept, silent
--   3 a fatal signal: the named verdict on stdout AND stderr, an evidence file
--     carrying signal/rc/pointer, the child ran EXACTLY ONCE, rc kept
--   4 SIGTERM is forwarded (bounded exit), and an ordered shutdown is no crash
--   5 an EXTERNAL kill of the child alone (the OOM-killer shape) is still loud
--   6 a missing command is refused with rc 2
--   8 (2952-5rcx) a recoverable exit 1 is continued (--continue), announced, bounded
--   8c/8d (2965-g4cx) a context overflow reseeds a fresh session; a transient still continues
--   8e (2957-d7vr) the reseed drops the prompt's completion suffix when a tail asks the same
--   9 (2957-d7vr) an exit 0 without DONE/BLOCKED continues (--continue <idle
--     prompt), then DONE stops it; BLOCKED: <reason> stops with the reason; the
--     cap ends in a named give-up; two idle continuations trip the stall guard;
--     any other exit stops; an unreadable store never continues; the exit-1
--     recovery still runs beside it on its own counter; (2980-spf4) the cap and
--     the stall exit 4, BLOCKED exits 5, DONE exits 0
--     9h/9i (3092-aurf) "DONE." and "DONE!" are the token; a sentence that
--     merely ends in DONE, or DONE with more after it, is not
--  10 the real reader (opencode-session-tail) reads a 1.19.6-shaped store, or
--     without sqlite3 refuses (exit 3) so nothing continues blind; (2980-spf4)
--     10b a newer child-session message is ignored, 10c several text parts print
--     in order (synthetic left out) so the token must end the last one, 10d no
--     sqlite3 on PATH exits 3, 10e no db exits 3
--   7 the entrypoints and the image are wired, and the matcher reds on a copy
--     with the supervisor stripped (634-39ik)
--
-- Verdict: ok:harness-supervisor:27 arms | violation:harness-supervisor:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("harness-supervisor")
local ROOT = fixture.repo_root()
-- Git's bin/bash.exe is a launcher that reports a child killed by a signal as 0.
local SH = fixture.direct_shell()
local SUP = ROOT .. "/images/default/harness-supervisor.sh"
local W = T:scratch()
-- A gate's (or a forge's) own TILLANDSIAS_* names would reach the supervisor.
local DROP = { "TILLANDSIAS_*" }

local function sup(ev, argv, extra)
    local a = { SH, SUP, env_unset = DROP, timeout_ms = 30000,
        env = { TILLANDSIAS_CRASH_EVIDENCE_DIR = W.abs .. "/" .. ev } }
    for k, v in pairs(extra or {}) do a.env[k] = v end
    for _, x in ipairs(argv) do a[#a + 1] = x end
    return T:run(a)
end
local function said(r) return (r.stdout or "") .. (r.stderr or "") end
local function line(s, l) return ("\n" .. (s or "") .. "\n"):find("\n" .. l .. "\n", 1, true) ~= nil end

local r = sup("ev1", { "testh", "true" })
T:arm("1 a clean exit passes through silently", r.code == 0 and said(r) == "" and not fs.exists(W.rel .. "/ev1"), "rc=" .. tostring(r.code) .. " " .. said(r))

fs.write(W.rel .. "/three.sh", "exit 3\n")
r = sup("ev2", { "testh", SH, W.abs .. "/three.sh" })
T:arm("2 an ordinary failure passes through untouched", r.code == 3 and said(r) == "", "rc=" .. tostring(r.code) .. " " .. said(r))

fs.write(W.rel .. "/crash.sh", 'echo x >> "$1"\nkill -SEGV $$\n')
fs.write(W.rel .. "/launches", "")
r = sup("ev3", { "testh", SH, W.abs .. "/crash.sh", W.abs .. "/launches" }, { TILLANDSIAS_CRASH_LAST_OUTPUT = W.abs .. "/lifecycle.log" })
local verdict_line = "fail:harness-crashed:harness=testh:signal=11:rc=139"
local names = T:run{ "ls", W.abs .. "/ev3", timeout_ms = 10000 }.stdout or ""
local report = names:match("crash%-testh%-[^\n]*%.txt")
local body = report and fs.read(W.rel .. "/ev3/" .. report) or ""
T:arm("3 SIGSEGV: verdict on both streams, evidence kept, one launch, rc 139",
    r.code == 139 and line(r.stdout, verdict_line) and line(r.stderr, verdict_line)
    and fs.read(W.rel .. "/launches") == "x\n" and line(body, "signal: 11") and line(body, "rc: 139")
    and body:find("last_output_pointer: " .. W.abs .. "/lifecycle.log", 1, true) ~= nil
    and body:find("no restart attempted", 1, true) ~= nil,
    "rc=" .. tostring(r.code) .. " launches=" .. fs.read(W.rel .. "/launches") .. " report=" .. tostring(report) .. " " .. said(r) .. body)

-- $1 the supervisor, $2 its output file, $3 who is signalled. Waits for the
-- child, then a moment more: the supervisor records its pid just after the fork.
fs.write(W.rel .. "/signal.sh", [[
"$BASH" "$1" testh sleep 30 >"$2" 2>&1 & sup=$!
child=""; i=0
while [ -z "$child" ] && [ "$i" -lt 100 ]; do sleep 0.1; i=$((i + 1)); child="$(pgrep -P "$sup" | head -1)"; done
sleep 0.5
if [ -z "$child" ]; then echo "no-child"; kill -KILL "$sup"; exit 1; fi
if [ "$3" = child ]; then kill -KILL "$child"; else kill -TERM "$sup"; fi
i=0
while kill -0 "$sup" 2>/dev/null && [ "$i" -lt 50 ]; do sleep 0.1; i=$((i + 1)); done
if kill -0 "$sup" 2>/dev/null; then echo "alive"; kill -KILL "$child" "$sup" 2>/dev/null; wait "$sup" 2>/dev/null; exit 0; fi
wait "$sup" 2>/dev/null
echo "rc=$?"
]])
local function signalled(ev, who)
    local s = T:run{ SH, W.abs .. "/signal.sh", SUP, W.abs .. "/" .. ev .. ".out", who, env_unset = DROP, timeout_ms = 60000,
        env = { TILLANDSIAS_CRASH_EVIDENCE_DIR = W.abs .. "/" .. ev } }
    return text.trim(s.stdout or ""), fs.exists(W.rel .. "/" .. ev .. ".out") and fs.read(W.rel .. "/" .. ev .. ".out") or ""
end
if not fixture.which("pgrep") then
    out.line("skip: 4 5 no pgrep on this host to find the supervised child (Git Bash has none)")
else
local how, text4 = signalled("ev4", "supervisor")
T:arm("4 SIGTERM is forwarded, the exit is bounded, and an ordered shutdown is no crash",
    how:find("^rc=") ~= nil and not text4:find("harness-crashed", 1, true) and not fs.exists(W.rel .. "/ev4"), how .. " " .. text4)
local how5, text5 = signalled("ev4b", "child")
T:arm("5 an external SIGKILL of the child alone is still loud (rc 137)",
    how5 == "rc=137" and text5:find("fail:harness-crashed:harness=testh:signal=9:rc=137", 1, true) ~= nil, how5 .. " " .. text5)
end

-- 8 (2952-5rcx) a recoverable exit 1 (the router's marker is newer than the run)
--   is continued with --continue <prompt>, announced on both streams, at most
--   HARNESS_CONTINUE_MAX times, then a named give-up; with no marker an exit 1
--   stays one launch, silent (arm 2's pass-through).
fs.write(W.rel .. "/recover.sh", 'echo "$*" >> "$1"\necho "$(date -u +%FT%TZ) context-overflow" > "$2"\nexit 1\n')
fs.write(W.rel .. "/runs", "")
local CONT = { HARNESS_CONTINUE_MAX = "2", HARNESS_CONTINUE_MARKER = W.abs .. "/marker", HARNESS_CONTINUE_PROMPT = "go on" }
r = sup("ev8", { "testh", SH, W.abs .. "/recover.sh", W.abs .. "/runs", W.abs .. "/marker", "first prompt" }, CONT)
local runs = fs.read(W.rel .. "/runs")
local note1 = "note:harness-continue:harness=testh:attempt=1/2:reason=context-overflow:rc=1"
local gave = "fail:harness-continue-exhausted:harness=testh:attempts=2:reason=context-overflow:rc=1"
fs.write(W.rel .. "/one.sh", "exit 1\n")
local r8b = sup("ev8b", { "testh", SH, W.abs .. "/one.sh", "a prompt" },
    { HARNESS_CONTINUE_MAX = "2", HARNESS_CONTINUE_MARKER = W.abs .. "/no-marker", HARNESS_CONTINUE_PROMPT = "go on" })
T:arm("8 a recoverable exit 1 continues the session (--continue <prompt>), announced, bounded, then a named give-up; no marker: untouched",
    r.code == 1 and #text.lines(runs) == 3 and runs:find("--continue go on", 1, true) ~= nil
    and line(r.stdout, note1) and line(r.stderr, note1) and line(r.stdout, gave) and r8b.code == 1 and said(r8b) == "",
    "rc=" .. tostring(r.code) .. " runs=" .. runs .. " " .. said(r) .. " | " .. said(r8b))

-- 9 (2957-d7vr). The stub opencode plays one line of <plan> per launch:
--   rc|tools|final text  (rc "rec" = exit 1 with the router's recoverable marker)
-- and leaves the final text and tool count where the stub reader finds them.
fs.write(W.rel .. "/idle-oc.sh", [[
echo "$*" >> "$1/runs"
n=$(wc -l < "$1/runs")
l=$(sed -n "${n}p" "$1/plan")
rc=${l%%|*}; rest=${l#*|}; tools=${rest%%|*}; txt=${rest#*|}
printf '%b\n' "$txt" > "$1/text"; echo "$tools" > "$1/tools"
if [ "$rc" = rec ]; then echo "x context-overflow" > "$1/marker"; exit 1; fi
exit "$rc"
]])
local IDLE_PROMPT = "keep going"
local function idle(name, plan, extra, reader_rc)
    local d = W.rel .. "/" .. name
    fs.mkdir(d)
    fs.write(d .. "/plan", table.concat(plan, "\n") .. "\n")
    fs.write(d .. "/runs", "")
    local D = W.abs .. "/" .. name
    fs.write(d .. "/reader", "#!/usr/bin/env bash\n" .. (reader_rc and ("exit " .. reader_rc .. "\n") or "")
        .. 'case "$1" in text) cat "' .. D .. '/text" ;; tools) cat "' .. D .. '/tools" ;; *) exit 2 ;; esac\n')
    T:run{ "chmod", "+x", D .. "/reader", timeout_ms = 10000 }
    local e = { HARNESS_IDLE_CONTINUE_MAX = "5", HARNESS_IDLE_CONTINUE_PROMPT = IDLE_PROMPT, HARNESS_IDLE_READER = D .. "/reader" }
    for k, v in pairs(extra or {}) do e[k] = v end
    local res = sup("ev-" .. name, { "testh", SH, W.abs .. "/idle-oc.sh", D, "the task" }, e)
    return res, text.lines(fs.read(d .. "/runs")), said(res) .. " runs=" .. fs.read(d .. "/runs")
end
local function count_runs_with(runs, s)
    local n = 0
    for _, l in ipairs(runs) do if l:find(s, 1, true) then n = n + 1 end end
    return n
end
local r9, runs9, why9 = idle("i1", { "0|3|| a | results | table |", "0|2|step 5 pushed\\n**DONE**" })
T:arm("9a an exit 0 without a token continues with --continue <idle prompt>, announced, then DONE stops it",
    r9.code == 0 and #runs9 == 2 and count_runs_with(runs9, "--continue " .. IDLE_PROMPT) == 1
    and line(r9.stdout, "note:harness-idle-continue:1/5:harness=testh") and line(r9.stderr, "note:harness-idle-continue:1/5:harness=testh")
    and line(r9.stdout, "note:harness-done:harness=testh"), why9)
r9, runs9, why9 = idle("i2", { "0|1|tried twice\\n> **BLOCKED:** no GH_TOKEN in the vault" })
T:arm("9b BLOCKED: <reason> stops at once with the reason, exit 5",
    r9.code == 5 and #runs9 == 1 and line(r9.stdout, "note:harness-blocked:no GH_TOKEN in the vault")
    and not said(r9):find("idle-continue", 1, true), why9)
r9, runs9, why9 = idle("i3", { "0|1|a", "0|1|b", "0|1|c", "0|1|d" }, { HARNESS_IDLE_CONTINUE_MAX = "2" })
T:arm("9c the cap ends it with a named give-up, exit 4 (2 continues, 3 runs, never a 4th)",
    r9.code == 4 and #runs9 == 3 and line(r9.stdout, "note:harness-idle-continue:2/2:harness=testh")
    and line(r9.stdout, "fail:harness-idle-continue-exhausted:harness=testh:attempts=2")
    and line(r9.stderr, "fail:harness-idle-continue-exhausted:harness=testh:attempts=2"), why9)
r9, runs9, why9 = idle("i4", { "0|4|half way", "0|0|half way", "0|0|half way", "0|0|half way", "0|1|DONE" })
local r9n, runs9n, why9n = idle("i4n", { "0|4|half way", "0|0|half way", "0|3|half way", "0|0|step 3 done", "0|1|DONE" })
T:arm("9d the stall guard: two continuations in a row with no tool call and no new text stop it; one with either does not",
    r9.code == 4 and #runs9 == 3 and line(r9.stdout, "fail:harness-idle-continue-stalled:harness=testh:attempts=2")
    and r9n.code == 0 and #runs9n == 5 and line(r9n.stdout, "note:harness-done:harness=testh") and not said(r9n):find("stalled", 1, true),
    why9 .. " | " .. why9n)
r9, runs9, why9 = idle("i5", { "0|1|a", "3|0|b", "0|1|DONE" })
local r9u, runs9u, why9u = idle("i5u", { "0|1|a", "0|1|DONE" }, nil, 3)
T:arm("9e a non-recoverable exit stops (rc kept), and an unreadable store never continues",
    r9.code == 3 and #runs9 == 2 and #runs9u == 1 and r9u.code == 0
    and line(r9u.stdout, "note:harness-idle-unreadable:harness=testh:rc=0"), why9 .. " | " .. why9u)
r9, runs9, why9 = idle("i6", { "rec|1|a", "0|1|b", "0|1|DONE" },
    { HARNESS_CONTINUE_MAX = "2", HARNESS_CONTINUE_PROMPT = "go on", HARNESS_CONTINUE_MARKER = W.abs .. "/i6/marker" })
T:arm("9f the exit-1 recovery still runs beside it, each on its own counter",
    r9.code == 0 and #runs9 == 3 and count_runs_with(runs9, "--continue go on") == 1 and count_runs_with(runs9, "--continue " .. IDLE_PROMPT) == 1
    and line(r9.stdout, "note:harness-continue:harness=testh:attempt=1/2:reason=context-overflow:rc=1")
    and line(r9.stdout, "note:harness-idle-continue:1/5:harness=testh") and line(r9.stdout, "note:harness-done:harness=testh"), why9)
r9, runs9, why9 = idle("i7", { "0|1|a", "0|1|DONE" }, { HARNESS_IDLE_CONTINUE_MAX = "0" })
T:arm("9g off (max 0): an exit 0 is one launch and silent", r9.code == 0 and #runs9 == 1 and said(r9) == "", why9)
local r9b, runs9b, why9b
r9, runs9, why9 = idle("i8", { "0|1|It is a forge project.\\n\\nDONE." })
r9b, runs9b, why9b = idle("i8b", { "0|1|answer\\n**DONE!**" })
T:arm("9h DONE with one closing full stop or exclamation mark stops at once, exit 0 (3092-aurf)",
    r9.code == 0 and #runs9 == 1 and line(r9.stdout, "note:harness-done:harness=testh")
    and r9b.code == 0 and #runs9b == 1 and line(r9b.stdout, "note:harness-done:harness=testh"), why9 .. " | " .. why9b)
r9, runs9, why9 = idle("i9", { "0|1|All DONE.", "0|1|NOT DONE.", "0|1|DONE. Next I will push", "0|1|DONE..." , "0|1|DONE" })
T:arm("9i CONTROL a last line that is more than the token still continues",
    r9.code == 0 and #runs9 == 5 and count_runs_with(runs9, "--continue " .. IDLE_PROMPT) == 4, why9)

-- 10 the real reader.
local READER = ROOT .. "/images/default/opencode-session-tail.sh"
local function rd(mode, since, db, extra)
    local e = { TILLANDSIAS_OPENCODE_DB = db or (W.abs .. "/oc.db") }
    for k, v in pairs(extra or {}) do e[k] = v end
    local rr = T:run{ SH, READER, mode, since, env_unset = DROP, timeout_ms = 10000, env = e }
    return rr.code, rr.stdout or ""
end
-- 10d/10e run everywhere: PATH is an empty dir, then a db path that is not there.
-- nobin holds only the shell (and env), so the run starts but sqlite3 is not found.
fs.write(W.rel .. "/mknobin.sh", 'mkdir -p "$1" && for b in bash sh env; do p=$(command -v "$b") && ln -sf "$p" "$1/$b"; done\n')
T:run{ SH, W.abs .. "/mknobin.sh", W.abs .. "/nobin", timeout_ms = 10000 }
local cd, _ = rd("text", "0", nil, { PATH = W.abs .. "/nobin" })
local ce, _ = rd("text", "0", W.abs .. "/none.db")
local ce2, _ = rd("tools", "0", W.abs .. "/none.db")
fs.write(W.rel .. "/has-sqlite.sh", "command -v sqlite3 >/dev/null\n")
if T:run{ SH, W.abs .. "/has-sqlite.sh", timeout_ms = 10000 }.code ~= 0 then
    local rr = T:run{ SH, READER, "text", "0", env_unset = DROP, timeout_ms = 10000, env = { TILLANDSIAS_OPENCODE_DB = W.abs .. "/none.db" } }
    T:arm("10 the reader without sqlite3 refuses (exit 3), so nothing continues blind", rr.code == 3, "rc=" .. tostring(rr.code))
    T:arm("10b (no sqlite3 on this host) the child-session arm refuses too (exit 3)", rr.code == 3, "rc=" .. tostring(rr.code))
    T:arm("10c (no sqlite3 on this host) the multi-text-part arm refuses too (exit 3)", rr.code == 3, "rc=" .. tostring(rr.code))
else
    fs.write(W.rel .. "/oc.sql", table.concat({
        "CREATE TABLE session(id text, parent_id text);",
        "CREATE TABLE message(id text, session_id text, time_created integer, data text);",
        "CREATE TABLE part(id text, message_id text, session_id text, time_created integer, data text);",
        "INSERT INTO session VALUES('s1', NULL), ('s2', 's1'), ('s3', NULL);",
        [[INSERT INTO message VALUES('m0','s1',500,'{"role":"assistant"}'), ('m1','s1',2000,'{"role":"user"}'), ('m2','s1',3000,'{"role":"assistant"}'), ('m3','s2',4000,'{"role":"assistant"}');]],
        [[INSERT INTO part VALUES('p0','m0','s1',500,'{"type":"text","text":"old DONE"}'), ('p1','m2','s1',3001,'{"type":"text","text":"table"}'), ('p2','m2','s1',3002,'{"type":"tool","tool":"bash"}'), ('p3','m2','s1',3003,'{"type":"text","text":"BLOCKED: x"}'), ('p4','m3','s2',4001,'{"type":"text","text":"subagent DONE"}'), ('p5','m3','s2',4002,'{"type":"tool","tool":"read"}');]],
    }, "\n") .. "\n")
    -- 10c, its own store: one root message, three text parts (the middle one synthetic), DONE not last.
    fs.write(W.rel .. "/oc2.sql", fs.read(W.rel .. "/oc.sql") .. table.concat({
        [[INSERT INTO message VALUES('m5','s3',6000,'{"role":"assistant"}');]],
        [[INSERT INTO part VALUES('q2','m5','s3',6003,'{"type":"text","text":"wrap up"}'), ('q1','m5','s3',6001,'{"type":"text","text":"DONE"}'), ('qs','m5','s3',6002,'{"type":"text","text":"injected","synthetic":true}');]],
    }, "\n") .. "\n")
    fs.write(W.rel .. "/mkdb.sh", 'sqlite3 "$1" < "$2"\n')
    T:run{ SH, W.abs .. "/mkdb.sh", W.abs .. "/oc.db", W.abs .. "/oc.sql", timeout_ms = 10000 }
    T:run{ SH, W.abs .. "/mkdb.sh", W.abs .. "/oc2.db", W.abs .. "/oc2.sql", timeout_ms = 10000 }
    local c1, t1 = rd("text", "1000")
    local c2, n2 = rd("tools", "1000")
    local c3, t3 = rd("text", "5000")
    T:arm("10 the reader returns the newest ROOT-session assistant text since <ms>, and counts tool parts",
        c1 == 0 and t1 == "table\nBLOCKED: x\n" and c2 == 0 and text.trim(n2) == "2" and c3 == 0 and t3 == "",
        ("%s[%s] %s[%s] %s[%s]"):format(c1, t1, c2, n2, c3, t3))
    local c4, t4 = rd("text", "3500")
    T:arm("10b a newer child-session (parent_id set) message never supplies the text",
        c4 == 0 and t4 == "" and not t1:find("subagent", 1, true), ("%s[%s]"):format(c4, t4))
    local c5, t5 = rd("text", "5500", W.abs .. "/oc2.db")
    T:arm("10c several text parts print in order, synthetic left out, so DONE before the last part is no token",
        c5 == 0 and t5 == "DONE\nwrap up\n", ("%s[%s]"):format(c5, t5))
end
T:arm("10d no sqlite3 on PATH: exit 3", cd == 3, "rc=" .. tostring(cd))
T:arm("10e no db: exit 3 (text and tools)", ce == 3 and ce2 == 3, "rc=" .. tostring(ce) .. "/" .. tostring(ce2))
-- 8c (2965-g4cx) after a context overflow the session is NOT continued: the
--   same command runs in a FRESH session (no --continue) with the handoff, the
--   ORIGINAL prompt and the tail, announced as a reseed; the overflowed context
--   is never resent. 8d control: a transient exit with the same env still
--   continues (--continue <prompt>).
fs.write(W.rel .. "/recover2.sh", 'printf "%s" "$*" | tr "\\n" "~" >> "$1"; echo >> "$1"\necho "$(date -u +%FT%TZ) $3" > "$2"\nexit 1\n')
local OVF = { HARNESS_CONTINUE_MAX = "2", HARNESS_CONTINUE_MARKER = W.abs .. "/marker2", HARNESS_CONTINUE_PROMPT = "go on",
    HARNESS_CONTINUE_OVERFLOW_PROMPT = "HANDOFF", HARNESS_CONTINUE_OVERFLOW_TAIL = "TAIL" }
fs.write(W.rel .. "/runs2", "")
local r8c = sup("ev8c", { "testh", SH, W.abs .. "/recover2.sh", W.abs .. "/runs2", W.abs .. "/marker2", "context-overflow", "first prompt" }, OVF)
local runs2 = text.lines(fs.read(W.rel .. "/runs2"))
local reseed = "note:harness-continue-reseed:harness=testh:attempt=1:mode=fresh-session"
local want = W.abs .. "/runs2 " .. W.abs .. "/marker2 context-overflow HANDOFF~~first prompt~~TAIL"
local fresh = #runs2 == 3 and runs2[2] == want and runs2[3] == want and runs2[1] ~= runs2[2]
for _, l in ipairs(runs2) do if l:find("--continue", 1, true) or l:find("go on", 1, true) then fresh = false end end
T:arm("8c a context-overflow continue reseeds a fresh session (handoff + original prompt + tail), never --continue, announced",
    r8c.code == 1 and fresh and line(r8c.stdout, reseed) and line(r8c.stderr, reseed),
    "rc=" .. tostring(r8c.code) .. " runs=" .. table.concat(runs2, " | ") .. " " .. said(r8c))
fs.write(W.rel .. "/runs3", "")
local r8d = sup("ev8d", { "testh", SH, W.abs .. "/recover2.sh", W.abs .. "/runs3", W.abs .. "/marker3", "transient", "first prompt" },
    { HARNESS_CONTINUE_MAX = "1", HARNESS_CONTINUE_MARKER = W.abs .. "/marker3", HARNESS_CONTINUE_PROMPT = "go on",
      HARNESS_CONTINUE_OVERFLOW_PROMPT = "HANDOFF", HARNESS_CONTINUE_OVERFLOW_TAIL = "TAIL" })
local runs3 = text.lines(fs.read(W.rel .. "/runs3"))
T:arm("8d control: a transient exit still continues the session (--continue go on), no reseed",
    r8d.code == 1 and #runs3 == 2 and runs3[2]:find("transient --continue go on", 1, true) ~= nil and not said(r8d):find("reseed", 1, true),
    "rc=" .. tostring(r8d.code) .. " runs=" .. table.concat(runs3, " | ") .. " " .. said(r8d))
-- 8e (2957-d7vr) the reseed asks for DONE/BLOCKED once: the prompt's completion
--   suffix is dropped when the tail is appended.
fs.write(W.rel .. "/runs4", "")
local OVF4 = { HARNESS_CONTINUE_MAX = "1", HARNESS_CONTINUE_MARKER = W.abs .. "/marker4", HARNESS_CONTINUE_PROMPT = "go on",
    HARNESS_CONTINUE_OVERFLOW_PROMPT = "HANDOFF", HARNESS_CONTINUE_OVERFLOW_TAIL = "TAIL", HARNESS_COMPLETION_SUFFIX = "SUF" }
local r8e = sup("ev8e", { "testh", SH, W.abs .. "/recover2.sh", W.abs .. "/runs4", W.abs .. "/marker4", "context-overflow", "first prompt\n\nSUF" }, OVF4)
local runs4 = text.lines(fs.read(W.rel .. "/runs4"))
T:arm("8e a reseed drops the completion suffix when the tail is appended (one DONE/BLOCKED request)",
    #runs4 == 2 and runs4[2] == W.abs .. "/runs4 " .. W.abs .. "/marker4 context-overflow HANDOFF~~first prompt~~TAIL",
    "runs=" .. table.concat(runs4, " | ") .. " " .. said(r8e))

r = sup("ev5", { "only-one-arg" })
T:arm("6 a missing command is refused with rc 2", r.code == 2, "rc=" .. tostring(r.code))

local function count(s, want)
    local n = 0
    for _, l in ipairs(text.lines(s)) do if l:find(want, 1, true) then n = n + 1 end end
    return n
end
local OC = "exec /usr/local/bin/harness-supervisor opencode"
-- The interactive lane execs OpenCode DIRECTLY, with or without lane arguments between
-- the binary and "$@" (2573-lmlb added "${oc_tui_args[@]}" for Local Models). A line
-- that routes through harness-supervisor is not direct.
local function direct_execs(s)
    local n = 0
    for _, l in ipairs(text.lines(s)) do
        if l:match('^%s*exec "%$OC_BIN"') and l:find('"$@"', 1, true) and not l:find("harness-supervisor", 1, true) then
            n = n + 1
        end
    end
    return n
end
local oc = fs.read("images/default/entrypoint-forge-opencode.sh")
local cx = fs.read("images/default/entrypoint-forge-codex.sh")
local stripped = {}
for _, l in ipairs(text.lines(oc)) do
    if not l:find("harness-supervisor", 1, true) then stripped[#stripped + 1] = l end
end
local w = { oc = count(oc, OC), cx = count(cx, "exec /usr/local/bin/harness-supervisor codex"),
    copied = count(fs.read("images/default/Containerfile"), "/usr/local/bin/harness-supervisor"),
    direct = direct_execs(oc), neg = count(table.concat(stripped, "\n"), OC) }
T:arm("7 wiring: 2 opencode + 1 codex supervised lanes, image COPY+chmod, interactive lane direct; red on a stripped copy",
    w.oc == 2 and w.cx == 1 and w.copied >= 2 and w.direct == 1 and w.neg == 0,
    ("oc=%d cx=%d copied=%d direct=%d neg=%d"):format(w.oc, w.cx, w.copied, w.direct, w.neg))
-- 7c (2957-d7vr) the idle-continue wiring lives inside the --prompt branch only:
--    after its `if`, before the unattended /startup `elif` (so neither that lane nor
--    the TUI gets it), and the image installs the reader.
local p_if = oc:find('if [ -n "${TILLANDSIAS_OPENCODE_PROMPT:-}" ]; then', 1, true)
local p_elif = oc:find('elif [ "$IS_DIAGNOSTICS" = "true" ]; then', 1, true)
local function within(s)
    local a = oc:find(s, 1, true)
    return a ~= nil and p_if ~= nil and p_elif ~= nil and a > p_if and a < p_elif and oc:find(s, a + 1, true) == nil
end
T:arm("7c idle-continue exports and the reader are wired into the --prompt lane only; the image installs the reader",
    within("export HARNESS_IDLE_CONTINUE_MAX=") and within("export HARNESS_IDLE_READER=") and within("OC_COMPLETION_SUFFIX=")
    and count(fs.read("images/default/Containerfile"), "/usr/local/bin/opencode-session-tail") >= 2,
    ("if=%s elif=%s"):format(tostring(p_if), tostring(p_elif)))
-- 7b the direct-exec matcher, over in-memory lines: the bare and the lane-argument forms
--    count, a supervised interactive exec and a commented one do not.
local probe = table.concat({
    '    exec "$OC_BIN" "$@"',
    '    exec "$OC_BIN" "${oc_tui_args[@]}" "$@"',
    '    exec /usr/local/bin/harness-supervisor opencode "$OC_BIN" "$@"',
    '    # exec "$OC_BIN" "$@"',
}, "\n")
T:arm("7b the interactive-lane matcher counts direct execs with or without lane args, never a supervised or commented one",
    direct_execs(probe) == 2, "counted " .. direct_execs(probe) .. " of 4 probe lines (want 2)")
T:finish()
