#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:1275-ngrc, spec:meta-orchestration, order:2360-psb8, order:2883-iwap
-- @env PATH HOME
--
-- test-smoke-agent-watch.lua — the smoke forge lane detects the agent-dead-process-idling
-- state from the AGENT'S log, and never from a clock.
--
--   1  classify: the pirria 2026-09-19 shape (a retried rate limit, then AI_RetryError
--      "Failed after 3 attempts", then only hourly `cleanup prune=7.days` ticks) is
--      state:agent-error-idle naming the RetryError line
--   2  NEGATIVE CONTROLS for classify: a working log, an error FOLLOWED by agent activity,
--      and a lone retrying AI_APICallError are state:working; an empty log is state:no-log
--   3  watch --log: the pirria shape yields, within grace + poll, exit 3, 04-agent-watch.txt
--      carrying refused:smoke-forge-lane:agent-dead-process-idling and the error line, and
--      04-opencode-agent.log copied host-side
--   4  NEGATIVE CONTROL for watch, the row's own: a log with an OLD terminal error that keeps
--      getting agent activity is never killed (it is still running when stopped), and a
--      second error starts the grace over
--   5  watch --container through a fake podman: the newest log is read with two argv calls
--      (no shell string) and the container is STOPPED on the verdict
--   6  with no --container the one `*-forge` container is found; two candidates are not
--      guessed between
--   7  a log over the runner's 8 MiB default capture is still classified; bad usage is 2
--
-- GRAMMAR ok:smoke-agent-watch:<n> arms | violation:smoke-agent-watch:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("smoke-agent-watch")
local ROOT, SH, PLAN = fixture.repo_root(), fixture.posix_shell(), fixture.plan_binary()
local S = "scripts/lua/smoke-agent-watch.lua"
if PLAN == "" then T:refuse("no-plan-binary") end
if not fs.exists(S) then T:refuse("subject-missing", S) end
local function cmd(...) return { PLAN, "script", "run", S, "--", ... } end
local W = T:scratch()

local RETRY = "ERROR 2026-09-19T17:19:38 +2ms service=session.prompt error=AI_RetryError: Failed after 3 attempts. Last error: Rate limit exceeded. stream error"
local PIRRIA = table.concat({
    "INFO  2026-09-19T17:19:20 +0ms service=session id=ses_1 created",
    "INFO  2026-09-19T17:19:30 +5ms service=session.prompt step=1 tool=bash",
    "ERROR 2026-09-19T17:19:36 +3ms service=session.prompt error=AI_APICallError: Rate limit exceeded. Please try again later. stream error",
    RETRY,
    "INFO  2026-09-19T17:20:00 +0ms service=storage cleanup prune=7.days",
    "INFO  2026-09-19T18:20:00 +0ms service=storage cleanup prune=7.days",
    "INFO  2026-09-19T19:20:00 +0ms service=storage cleanup prune=7.days",
}, "\n") .. "\n"
fs.write(W.rel .. "/pirria.log", PIRRIA)
fs.write(W.rel .. "/working.log", "INFO  2026-09-28T10:00:00 +0ms service=session.prompt step=1 tool=read\nINFO  2026-09-28T10:00:05 +1ms service=session.prompt step=2 tool=bash\n")
fs.write(W.rel .. "/recovered.log", PIRRIA .. "INFO  2026-09-19T19:21:00 +4ms service=session.prompt step=2 tool=edit\n")
fs.write(W.rel .. "/retrying.log", "INFO  2026-09-28T10:00:00 +0ms service=session.prompt step=1\nERROR 2026-09-28T10:00:01 +3ms service=session.prompt error=AI_APICallError: Rate limit exceeded. stream error\n")
fs.write(W.rel .. "/empty.log", "")

local function classify(name)
    local c = cmd("classify", W.abs .. "/" .. name)
    c.cwd, c.timeout_ms = ROOT, 60000
    return ((T:run(c).stdout or ""):gsub("\nok:smoke%-agent%-watch:classified\n$", ""))
end
local function lines(s)
    local t = {}
    for l in (s or ""):gmatch("[^\n]+") do t[l] = true end
    return t
end
-- A watcher that was still watching when killed. Windows has no signals: a killed process reads
-- exited, code 1, so there its run time says that it lasted until the kill.
local WINDOWS = fixture.posix_shell() ~= "bash"
local function was_watching(w, ms)
    return w.status ~= "exited" or (WINDOWS and w.code == 1 and (w.wall_ms or 0) >= ms)
end
local function read(rel) return fs.exists(rel) and fs.read(rel) or "" end

-- 1
local o1 = classify("pirria.log")
T:arm("1 the pirria shape is state:agent-error-idle naming the AI_RetryError line (housekeeping ticks ignored)",
    o1 == "state:agent-error-idle\t" .. RETRY, "[" .. o1 .. "]")

-- 2
local r2 = classify("working.log") .. "|" .. classify("recovered.log") .. "|" .. classify("retrying.log") .. "|" .. classify("empty.log")
T:arm("2 working, error-then-activity and a lone retrying APICallError are state:working; an empty log is state:no-log",
    r2 == "state:working|state:working|state:working|state:no-log", "[" .. r2 .. "]")

-- 3
local t0 = time.now_ms()
local c3 = cmd("watch", "--log", W.abs .. "/pirria.log", "--grace", "2", "--poll", "1", "--out", W.abs .. "/out3")
c3.cwd, c3.timeout_ms = ROOT, 30000
local r3 = T:run(c3)
local dt = (time.now_ms() - t0) / 1000
local v3 = read(W.rel .. "/out3/04-agent-watch.txt")
T:arm("3 watch issues the named verdict within 10s (grace 2s), naming the error, with the agent log copied host-side",
    r3.code == 3 and dt <= 10 and lines(v3)["refused:smoke-forge-lane:agent-dead-process-idling"]
        and text.contains(v3, "error: " .. RETRY) and read(W.rel .. "/out3/04-opencode-agent.log") == PIRRIA,
    "rc=" .. tostring(r3.code) .. " dt=" .. dt .. "s [" .. v3 .. "]")

-- 4 — the row's negative control: an agent that keeps working after an old error.
fs.write(W.rel .. "/live.log", PIRRIA)
local writer = proc.spawn{ argv = { SH, "-s", "--", W.abs .. "/live.log" }, timeout_ms = 30000, stdin = [[
i=0; while [ "$i" -lt 12 ]; do
  echo "INFO  2026-09-19T19:3$i:00 +1ms service=session.prompt step=$i tool=bash" >>"$1"; i=$((i + 1)); sleep 0.5
done]] }
local watcher = proc.spawn{ argv = cmd("watch", "--log", W.abs .. "/live.log", "--grace", "2", "--poll", "1", "--out", W.abs .. "/out4"),
    cwd = ROOT, timeout_ms = 30000 }
T:run{ "sleep", "6", timeout_ms = 10000 }
local verdict4 = read(W.rel .. "/out4/04-agent-watch.txt")
local w4 = watcher:kill()
writer:kill()
T:arm("4 a lane whose agent keeps working after an old terminal error is NOT killed (still watching after 6s, grace 2s)",
    verdict4 == "" and was_watching(w4, 6000), "watcher " .. tostring(w4.status) .. " code=" .. tostring(w4.code) .. " [" .. verdict4 .. "]")

-- 4b — a SECOND terminal error starts the quiet window over.
fs.write(W.rel .. "/second.log", PIRRIA)
local again = proc.spawn{ argv = cmd("watch", "--log", W.abs .. "/second.log", "--grace", "5", "--poll", "1", "--out", W.abs .. "/out4b"),
    cwd = ROOT, timeout_ms = 30000 }
T:run{ "sleep", "3", timeout_ms = 10000 }
fs.write(W.rel .. "/second.log", PIRRIA .. "ERROR 2026-09-19T19:30:00 +1ms service=provider error=ProviderInitError\n")
T:run{ "sleep", "4", timeout_ms = 10000 }
local verdict4b = read(W.rel .. "/out4b/04-agent-watch.txt")
local w4b = again:kill()
T:arm("4 a new terminal error restarts the grace: 7s after the first and 4s after the second, grace 5s, still watching",
    verdict4b == "" and was_watching(w4b, 7000), "watcher " .. tostring(w4b.status) .. " [" .. verdict4b .. "]")

-- 5 — the container path, through a fake podman that records its argv.
fs.mkdir(W.rel .. "/bin")
fs.write(W.rel .. "/bin/podman", "#!/bin/sh\necho \"$*\" >> \"" .. W.abs .. "/podman-calls\"\n"
    .. "case \"$1 $3\" in\n  \"exec ls\") printf 'opencode-2026-09-19T171900.log\\nopencode-2026-09-18T090000.log\\n' ;;\n"
    .. "  \"exec cat\") cat \"" .. W.abs .. "/pirria.log\" ;;\n"
    .. "  \"ps {{.Names}}\") cat \"" .. W.abs .. "/names\" ;;\nesac\nexit 0\n")
T:must{ "chmod", "+x", W.abs .. "/bin/podman" }
local FAKE = { PATH = W.abs .. "/bin:" .. (env.get("PATH") or "/usr/bin:/bin") }
local c5 = cmd("watch", "--container", "tillandsias-x-forge", "--grace", "1", "--poll", "1", "--out", W.abs .. "/out5")
c5.cwd, c5.env, c5.timeout_ms = ROOT, FAKE, 30000
local r5 = T:run(c5)
local calls = read(W.rel .. "/podman-calls")
local c = lines(calls)
T:arm("5 the container's NEWEST log is read by two argv calls and the forge container is stopped on the verdict",
    r5.code == 3 and c["exec tillandsias-x-forge ls -t /home/forge/.local/share/opencode/log"]
        and c["exec tillandsias-x-forge cat /home/forge/.local/share/opencode/log/opencode-2026-09-19T171900.log"]
        and c["stop tillandsias-x-forge"] and not text.contains(calls, "sh -c"),
    "rc=" .. tostring(r5.code) .. " calls=[" .. calls .. "]")

-- 6 — no --container: the name comes from `podman ps`.
fs.write(W.rel .. "/podman-calls", "")
fs.write(W.rel .. "/names", "tillandsias-proxy\ntillandsias-y-forge\ntillandsias-forge-helper\n")
local c6 = cmd("watch", "--grace", "1", "--poll", "1", "--out", W.abs .. "/out6")
c6.cwd, c6.env, c6.timeout_ms = ROOT, FAKE, 30000
local r6 = T:run(c6)
T:arm("6 with no --container the one *-forge container is found and stopped",
    r6.code == 3 and lines(read(W.rel .. "/podman-calls"))["stop tillandsias-y-forge"],
    "rc=" .. tostring(r6.code) .. " calls=[" .. read(W.rel .. "/podman-calls") .. "]")
fs.write(W.rel .. "/podman-calls", "")
fs.write(W.rel .. "/names", "tillandsias-a-forge\ntillandsias-b-forge\n")
local two = proc.spawn{ argv = cmd("watch", "--grace", "0", "--poll", "1", "--out", W.abs .. "/out6b"), cwd = ROOT, env = FAKE, timeout_ms = 30000 }
T:run{ "sleep", "4", timeout_ms = 10000 }
local w6 = two:kill()
local calls6 = read(W.rel .. "/podman-calls")
T:arm("6 two *-forge containers: neither is read or stopped",
    was_watching(w6, 4000) and text.contains(calls6, "ps --format") and not text.contains(calls6, "exec") and not text.contains(calls6, "stop"),
    tostring(w6.status) .. " calls=[" .. calls6 .. "]")

-- 7
fs.write(W.rel .. "/big.log", ("INFO  2026-09-19T17:19:20 +0ms service=session.prompt step=1 tool=bash padding padding\n"):rep(110000) .. PIRRIA)
local big = classify("big.log")
T:arm("7 a 9 MiB log is classified, not read as absent", big == "state:agent-error-idle\t" .. RETRY, "[" .. big:sub(1, 200) .. "]")
local u1, u2, u3 = T:run(cmd("watch", "--grace")).code, T:run(cmd("watch", "--poll", "soon")).code, T:run(cmd("bogus")).code
T:arm("7 a missing value, a non-number and an unknown verb are refused with 2", u1 == 2 and u2 == 2 and u3 == 2,
    tostring(u1) .. " " .. tostring(u2) .. " " .. tostring(u3))

T:finish()
