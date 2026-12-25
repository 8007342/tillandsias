#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:1924-dcoy, order:1384-bqhy
-- @env TILLANDSIAS_HOST_KIND TILLANDSIAS_SKIP_TOOLBOX container HOME PATH TMPDIR CARGO_TARGET_DIR
--
-- test-gate-step-pipe-holder.lua — the gate step runner refuses a step that
-- leaves a background job holding its stdout pipe, instead of waiting for it.
-- Four fixtures did (a `sleep 60 &` decoy, the sleep under a killed flock) and
-- cost ~248 s of waiting per gate for ~11 s of work.
--
-- Every arm EXECUTES the real loop through `./build.sh --gate-steps <root>`
-- over a scratch root with one stub step:
--   1 LEAK     the stub backgrounds `sleep 30` on its own stdout and prints ok:
--              the gate is red, says refused:gate-step:background-job-holds-pipe,
--              names the sleep, and returns well before the sleep would end
--   2 CLEAN    the same stub with </dev/null >/dev/null 2>&1 on the job: green
--              (NEGATIVE CONTROL — a background job is fine off the pipe)
--   3 PLAIN    no background job: green
--
-- 3062-s6sc: "well before" is SLEEP_S - 5 s, not a fixed 7 s. A run measures
-- all of build.sh, whose startup alone was ~4 s on yoga; with an 8 s sleep and
-- a 7 s bound, LEAK went red at 7.4 s with the refusal correct. A gate that
-- waited for the job still takes at least SLEEP_S. PLAIN runs first, untimed,
-- so a staging rebuild after trunk moved (60 s timeouts on yoga) lands there.
-- Each stub records its sleep's PID, and the fixture kills it after the arm.
--
-- Usage: tillandsias-plan script run scripts/lua/test-gate-step-pipe-holder.lua

-- build.sh asks these where it runs (forge, toolbox); proc.run scrubs them.
local BENV = {}
for _, k in ipairs({ "TILLANDSIAS_HOST_KIND", "TILLANDSIAS_SKIP_TOOLBOX", "container", "HOME", "PATH", "TMPDIR", "CARGO_TARGET_DIR" }) do
    local v = env.get(k)
    if v and v ~= "" then BENV[k] = v end
end
local function run(argv, opts)
    local spec = { argv = argv, timeout_ms = 120000 }
    for k, v in pairs(opts or {}) do spec[k] = v end
    return proc.run(spec)
end
local ROOT = text.trim(run({ "git", "rev-parse", "--show-toplevel" }).stdout or "")
if ROOT == "" then verdict.could_not_run("gate-step-pipe-holder", "not inside a git checkout") end
local u = text.trim(run({ "uname", "-s" }).stdout or "")
if u ~= "Linux" and u ~= "Darwin" then
    verdict.emit("skip:gate-step-pipe-holder:" .. u .. "-re-execs-build-sh-into-wsl", 0,
        "runs inside the builder distro's gate")
end

local REL = "target/plan-scratch/gate-pipe-holder-" .. time.iso_utc() .. "-" .. tostring(math.random(100000, 999999))
local W = ROOT .. "/" .. REL

local function root(name, body, timeout_ms)
    local r = REL .. "/" .. name
    fs.mkdir(r .. "/scripts/gate-steps.d")
    fs.write(r .. "/scripts/stub.sh", "#!/usr/bin/env bash\n" .. body .. "echo ok:stub-pipe:" .. name .. "\n")
    fs.write(r .. "/scripts/gate-steps.d/500-stub.step",
        'STEP_DESC="Stub pipe-holder step (1924-dcoy fixture)"\n' ..
        'STEP_SCRIPT="scripts/stub.sh"\n' ..
        'STEP_ERROR="stub pipe-holder step failed"\n' ..
        'STEP_OK="Stub pipe-holder step passed"\n')
    local t0 = time.now_ms()
    -- native-argv: non-Linux/Darwin hosts emit skip above, before any arm runs
    local res = run({ "bash", ROOT .. "/build.sh", "--gate-steps", W .. "/" .. name }, { env = BENV, stdin = "", timeout_ms = timeout_ms or 120000 })
    local ms = time.now_ms() - t0
    -- The stub's job outlives the step by design; end it here.
    local pid = text.trim(fs.exists(r .. "/sleep.pid") and fs.read(r .. "/sleep.pid") or "")
    if pid:match("^%d+$") then run({ "kill", pid }) end
    return res, ms, (res.stdout or "") .. (res.stderr or "")
end

local passed, failed = 0, 0
local function check(name, cond, why)
    if cond then passed = passed + 1; out.line("ok:   " .. name)
    else failed = failed + 1; out.line("FAIL: " .. name .. " — " .. why) end
end
local function green(res) return res.status == "exited" and res.code == 0 end

local SLEEP_S = 30
local WAITED_MS = (SLEEP_S - 5) * 1000
local function job(name, redirect)
    return "sleep " .. SLEEP_S .. redirect .. " &\necho $! > " .. W .. "/" .. name .. "/sleep.pid\n"
end

-- PLAIN first and untimed: it absorbs any staging rebuild.
local res, ms, o = root("plain", "", 300000)
check("3 PLAIN a step with no background job is green",
    green(res) and not o:find("background-job-holds-pipe", 1, true),
    "code=" .. tostring(res.code) .. "\n" .. o)

res, ms, o = root("leak", job("leak", ""))
check("1 LEAK a job left on the step's stdout is refused, named, and not waited for",
    not green(res) and o:find("refused:gate-step:background-job-holds-pipe", 1, true)
        and o:find("sleep " .. SLEEP_S, 1, true) and ms < WAITED_MS,
    "code=" .. tostring(res.code) .. " ms=" .. ms .. "\n" .. o)

res, ms, o = root("clean", job("clean", " </dev/null >/dev/null 2>&1"))
check("2 CLEAN a job off the pipe does not refuse (negative control)",
    green(res) and not o:find("background-job-holds-pipe", 1, true) and ms < WAITED_MS,
    "code=" .. tostring(res.code) .. " ms=" .. ms .. "\n" .. o)

run({ "rm", "-rf", W })
if failed == 0 then
    verdict.emit("ok:gate-step-pipe-holder:" .. passed .. "/" .. passed, 0)
end
verdict.emit("refused:gate-step-pipe-holder:" .. failed .. "-failed", 1)
