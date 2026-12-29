#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2808-zm4k, spec:expert-serve-grounded-pipeline
-- @env HOME TILLANDSIAS_PLAN_BIN TILLANDSIAS_SCRIPT_RUNNER_BIN
--
-- experts-retrieval-b-run.lua — run ONE named retrieval-B scoring
-- (experts-acceptance-a-retrieval.lua score --set B --config <name>) under the
-- shared bench lock and a memory cap. One config per invocation.
--
--   flock -n -E 75 <lock>  systemd-run --user --scope -p MemoryMax=<mem>  \
--     <plan-bin> script run scripts/lua/experts-acceptance-a-retrieval.lua -- score --set B --config <name>
--
-- The lock is the Lemonade bench flock bench-warm-model-scorecard.lua holds
-- (~/.cache/tillandsias-lemonade-bench/tools/bench.lock): both scorers drive the
-- same router, so they serialize on one file. It never waits forever: by
-- default a held lock is refused at once (refused:...:gpu-lock-held:<lock>);
-- --wait <secs> waits at most that long. The memory cap uses the
-- `systemd-run --user --scope` pattern the image builds use.
--
-- It NEVER loads, unloads or pulls a model, and never picks a device: the router
-- owns load and pull. The config's `device` (cpu first) is what the operator is
-- expected to have served; it is recorded with the reading.
--
-- Usage:
--   tillandsias-plan script run scripts/lua/experts-retrieval-b-run.lua -- \
--       --config <name> [--lock <path>] [--mem 8G] [--wait <secs>] [--plan-bin <path>] [--dry-run]
--   ... -- lock-control [--plan-bin <path>]
--        NEGATIVE CONTROL: holds a scratch lock and checks a run is refused
--        with gpu-lock-held, without waiting and without starting the scorer.
-- Verdict: the scorer's own line on success, else
--   refused:experts-retrieval-b-run:<reason>      exit 1
--   could-not-run:experts-retrieval-b-run:<reason> exit 3

local NAME = "experts-retrieval-b-run"
local SCORER = "scripts/lua/experts-acceptance-a-retrieval.lua"
local SCRATCH = "target/plan-scratch/" .. NAME

local function say(line) io.stderr:write(line .. "\n") end
local function done(line, code) verdict.emit(line, code) end
local function refuse(reason, why)
    if why then say("  why: " .. why) end
    done("refused:" .. NAME .. ":" .. reason, 1)
end
local function cannot(reason, why)
    if why then say("  why: " .. why) end
    done("could-not-run:" .. NAME .. ":" .. reason, 3)
end

local args = arg or {}
local mode = "run"
local o = {
    lock = (env.get("HOME") or "") .. "/.cache/tillandsias-lemonade-bench/tools/bench.lock",
    mem = "8G",
}
do
    local i = 1
    if args[1] == "lock-control" then mode = "lock-control"; i = 2 end
    while i <= #args do
        local a = args[i]
        if a == "--dry-run" then o.dry = true; i = i + 1
        else
            local k = a:match("^%-%-(.+)$")
            if not k or args[i + 1] == nil then refuse("usage", "unexpected argument " .. a) end
            o[k] = args[i + 1]; i = i + 2
        end
    end
end
local PLAN = o["plan-bin"] or require("common.fixture").named_plan_binary()
if not PLAN or PLAN == "" then cannot("no-plan-binary", "pass --plan-bin <path> or set TILLANDSIAS_PLAN_BIN") end

local function first_line(s) return (s or ""):match("^([^\n]*)") or "" end
local function last_line(s)
    local l = ""
    for x in (s or ""):gmatch("[^\n]+") do l = x end
    return l
end

if mode == "lock-control" then
    fs.mkdir(SCRATCH)
    local lock = SCRATCH .. "/held-" .. tostring(time.now_ms()) .. ".lock"
    local mark = lock .. ".held"
    local holder = proc.spawn({ argv = { "flock", "-n", lock, "sh", "-c", ': > "$1"; exec sleep 60', "sh", mark },
        timeout_ms = 60000 })
    local held = false
    for _ = 1, 50 do
        if proc.run({ argv = { "test", "-e", mark } }).code == 0 then held = true; break end
        proc.run({ argv = { "sleep", "0.1" } })
    end
    if not held then holder:kill(); cannot("lock-control:could-not-hold", "the control could not take " .. lock) end
    local t0 = time.now_ms()
    local r = proc.run { argv = { PLAN, "script", "run", "scripts/lua/" .. NAME .. ".lua", "--",
        "--config", "qwen3-embed-raw", "--lock", lock, "--plan-bin", PLAN }, timeout_ms = 60000 }
    local ms = time.now_ms() - t0
    holder:kill()
    proc.run({ argv = { "rm", "-f", mark, lock } })
    local line = first_line(r.stdout)
    if r.status == "exited" and r.code == 1 and line == "refused:" .. NAME .. ":gpu-lock-held:" .. lock
        and not (r.stdout or ""):find("experts-acceptance-a-retrieval", 1, true) then
        done(string.format("ok:%s:lock-control:a held lock is refused in %dms; no scoring was started", NAME, ms), 0)
    end
    refuse("lock-control:not-refused", "a run under a held lock was not refused (" .. line .. ", exit " .. tostring(r.code) .. ")")
end

-- run ------------------------------------------------------------------------
if not o.config or o.config == "" then refuse("usage", "--config <name> is required (one config per run)") end
if not o.mem:match("^%d+[KMGT]?$") then refuse("bad-mem:" .. o.mem, "--mem takes a size such as 8G") end
local wait = nil
if o.wait then
    wait = tonumber(o.wait)
    if not wait or wait < 0 or wait > 86400 then refuse("bad-wait:" .. o.wait, "--wait takes seconds, 0..86400") end
end

local lock_dir = o.lock:match("^(.*)/[^/]+$")
if lock_dir and lock_dir ~= "" then proc.run({ argv = { "mkdir", "-p", lock_dir } }) end

local argv = { "flock" }
if wait then argv[#argv + 1] = "-w"; argv[#argv + 1] = tostring(wait) else argv[#argv + 1] = "-n" end
for _, a in ipairs({ "-E", "75", o.lock, "systemd-run", "--user", "--scope", "--quiet",
    "-p", "MemoryMax=" .. o.mem, PLAN, "script", "run", SCORER, "--",
    "score", "--set", "B", "--config", o.config }) do argv[#argv + 1] = a end
if o.configs then argv[#argv + 1] = "--configs"; argv[#argv + 1] = o.configs end

if o.dry then
    done("ok:" .. NAME .. ":dry:" .. table.concat(argv, " "), 0)
end

-- Resolve the config first (dry, no request) so a bad name is refused before
-- the lock is taken.
local pre = { PLAN, "script", "run", SCORER, "--", "dry", "--set", "B", "--config", o.config }
if o.configs then pre[#pre + 1] = "--configs"; pre[#pre + 1] = o.configs end
local d = proc.run { argv = pre, timeout_ms = 60000 }
if d.status ~= "exited" or d.code ~= 0 then
    refuse("config-refused:" .. first_line(d.stdout), "the scorer refused config " .. o.config .. " in dry mode")
end
local sr = proc.run({ argv = { "systemd-run", "--version" }, timeout_ms = 10000 })
if sr.status ~= "exited" or sr.code ~= 0 then
    cannot("no-memory-cap", "systemd-run is not on PATH; this wrapper never runs a scoring without a memory cap")
end

say("  " .. NAME .. ": " .. table.concat(argv, " "))
local r = proc.run { argv = argv, timeout_ms = 86400 * 1000 }
if r.status ~= "exited" then cannot("scoring-" .. tostring(r.status), "the scoring did not finish") end
if r.code == 75 then
    refuse("gpu-lock-held:" .. o.lock, "another bench holds " .. o.lock .. (wait and (" (waited " .. wait .. "s)") or "")
        .. "; nothing was started. Retry when the queue is idle, or pass --wait <secs>")
end
if r.stderr and r.stderr ~= "" then io.stderr:write(r.stderr) end
local line = last_line(r.stdout)
done(line ~= "" and line or ("could-not-run:" .. NAME .. ":no-verdict-exit-" .. tostring(r.code)), r.code)
