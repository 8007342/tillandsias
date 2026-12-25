#!/usr/bin/env -S tillandsias-plan script run
-- @env TILLANDSIAS_PLAN_BIN TILLANDSIAS_SCRIPT_RUNNER_BIN PATH HOME
-- @trace order:2743-hqkg, order:856-s56y
--
-- test-install-cycle-timer.lua: scripts/lua/install-cycle-timer.lua agrees
-- with the shell it replaced (scripts/install-cycle-timer.sh at 2743-hqkg's
-- base, read from git history, never from the tree) on every arm, against
-- STUB systemctl/loginctl and a scratch XDG_CONFIG_HOME. It never touches the
-- live user session: both commands on PATH are the stubs, which only log.
--   1 install, linger already yes      ok:...:linger=already, units rendered
--   2 install, linger enabled now      ok:...:linger=yes
--   3 install, linger refused          ok:...:linger=failed, exit 1
--   4 no user session                  fail:install:no-user-session
--   5 enable refused                   fail:install:enable-timer
--   6 template missing                 fail:install:template-missing
--   7 uninstall                        ok:cycle-timer-uninstalled, units gone
-- For each arm: same verdict line, same exit code, same rendered unit bytes,
-- same systemctl/loginctl call log. Mutants (each must redden an arm):
--   M1 drop the @INTERVAL@ substitution   M2 linger "yes" read as "failed"
--   M3 skip daemon-reload on install
-- Verdict: ok:install-cycle-timer-parity:7-arms:3-mutants (0) | violation:install-cycle-timer-parity:<arm>:<why> (1)
local fixture = require "common.fixture"
local SH = fixture.posix_shell()
local BIN = fixture.named_plan_binary()
if BIN == nil or BIN == "" then BIN = env.get("TILLANDSIAS_SCRIPT_RUNNER_BIN") end
local function run(argv, ms, e) return proc.run{ argv = argv, timeout_ms = ms or 60000, env = e } end
local root = text.trim(run({ "git", "rev-parse", "--show-toplevel" }, 5000).stdout or "")
if (BIN == nil or BIN == "") and root ~= "" and run({ "test", "-x", root .. "/target/release/tillandsias-plan" }, 5000).ok then
    BIN = root .. "/target/release/tillandsias-plan"
end
if BIN == nil or BIN == "" then verdict.could_not_run("install-cycle-timer-parity", "no-plan-binary — set TILLANDSIAS_PLAN_BIN") end

-- The original, pinned by sha (a fixture must not encode a moment).
local ORIG_REF = "ceda9cc7e98b2a980190bbb27b3cb33c94e2a993:scripts/install-cycle-timer.sh"
local orig = run({ "git", "-C", root, "show", ORIG_REF }, 15000)
if not orig.ok or (orig.stdout or "") == "" then verdict.could_not_run("install-cycle-timer-parity", "original-not-in-history:" .. ORIG_REF) end
local LUA_SRC = fs.read(root .. "/scripts/lua/install-cycle-timer.lua") or ""

local stamp = time.iso_utc():gsub("%W", "") .. "-" .. tostring(math.random(100000, 999999))
local S = root .. "/target/plan-scratch/install-cycle-timer-" .. stamp
local function fail(arm, why) run({ "rm", "-rf", S }); verdict.emit("violation:install-cycle-timer-parity:" .. arm .. ":" .. why, 1) end

-- A scratch checkout (templates + both implementations) and a stub bin dir.
local CO = S .. "/co"
fs.mkdir(CO .. "/scripts/lua"); fs.mkdir(CO .. "/packaging/systemd/user"); fs.mkdir(S .. "/bin")
fs.write(CO .. "/scripts/install-cycle-timer.sh", orig.stdout)
for _, u in ipairs({ "service", "timer" }) do
    fs.write(CO .. "/packaging/systemd/user/tillandsias-cycle." .. u .. ".in",
        fs.read(root .. "/packaging/systemd/user/tillandsias-cycle." .. u .. ".in") or "")
end
-- Stubs log every call, and fail a call whose name is listed in $S/bin/fail.
local stub = "#!/usr/bin/env bash\nD=\"$(cd \"$(dirname \"$0\")\" && pwd)\"\n"
    .. "echo \"$(basename \"$0\") $*\" >> \"$D/calls\"\n"
    .. "key=\"$(basename \"$0\") $1 $2\"\n"
    .. "if [ -f \"$D/fail\" ] && grep -qxF \"$key\" \"$D/fail\"; then exit 1; fi\n"
    .. "if [ \"$(basename \"$0\")\" = loginctl ] && [ \"$1\" = show-user ]; then cat \"$D/linger\" 2>/dev/null; fi\n"
    .. "exit 0\n"
for _, n in ipairs({ "systemctl", "loginctl" }) do
    fs.write(S .. "/bin/" .. n, stub)
    run({ "chmod", "+x", S .. "/bin/" .. n }, 5000)
end

local function ENV(cfg)
    return { PATH = S .. "/bin:" .. (env.get("PATH") or "/usr/bin:/bin"), HOME = S .. "/home", USER = "fixture",
             XDG_CONFIG_HOME = cfg, XDG_RUNTIME_DIR = S .. "/run", TILLANDSIAS_REPO_ROOT = CO }
end
local function setup(linger, fails)
    fs.write(S .. "/bin/linger", linger .. "\n")
    fs.write(S .. "/bin/fail", table.concat(fails or {}, "\n") .. "\n")
    fs.write(S .. "/bin/calls", "")
end
local function units(cfg)
    local d = cfg .. "/systemd/user/tillandsias-cycle."
    return (fs.exists(d .. "service") and fs.read(d .. "service") or "<none>") .. "\0"
        .. (fs.exists(d .. "timer") and fs.read(d .. "timer") or "<none>")
end
local function last(s) return text.trim(s or ""):match("([^\n]*)$") or "" end

-- One implementation, one arm: verdict, exit code, units, call log.
local function shell(cfg, args)
    local a = { SH, CO .. "/scripts/install-cycle-timer.sh" }
    for _, x in ipairs(args) do a[#a + 1] = x end
    local r = run(a, 60000, ENV(cfg))
    return last(r.stdout), r.code, units(cfg), fs.read(S .. "/bin/calls") or ""
end
local function lua(cfg, args, src)
    fs.write(CO .. "/scripts/lua/install-cycle-timer.lua", src or LUA_SRC)
    local a = { BIN, "script", "run", CO .. "/scripts/lua/install-cycle-timer.lua", "--" }
    for _, x in ipairs(args) do a[#a + 1] = x end
    local r = run(a, 60000, ENV(cfg))
    return last(r.stdout), r.code, units(cfg), fs.read(S .. "/bin/calls") or ""
end

local ARMS = {
    { n = 1, linger = "yes", args = { "--interval", "2h" }, want = "ok:cycle-timer-installed:interval=2h:linger=already" },
    { n = 2, linger = "no", args = { "--interval", "4h", "--boot-delay", "5min" }, want = "ok:cycle-timer-installed:interval=4h:linger=yes" },
    { n = 3, linger = "no", fails = { "loginctl enable-linger fixture" }, args = {}, want = "ok:cycle-timer-installed:interval=1h:linger=failed" },
    { n = 4, linger = "yes", fails = { "systemctl --user show-environment" }, args = {}, want = "fail:install:no-user-session" },
    { n = 5, linger = "yes", fails = { "systemctl --user enable" }, args = {}, want = "fail:install:enable-timer" },
    { n = 6, linger = "yes", args = {}, want = "fail:install:template-missing", hide = true },
    { n = 7, linger = "yes", args = { "--uninstall" }, want = "ok:cycle-timer-uninstalled", preinstall = true },
}
local TPL = CO .. "/packaging/systemd/user/tillandsias-cycle.timer.in"
local TPL_BODY = fs.read(TPL)

-- Run every arm under one Lua source; return the first disagreement, or nil.
local function judge(src)
    for _, A in ipairs(ARMS) do
        local res = {}
        for side = 1, 2 do
            local cfg = S .. "/cfg-" .. A.n .. "-" .. side
            run({ "rm", "-rf", cfg }, 5000)
            if A.preinstall then
                fs.mkdir(cfg .. "/systemd/user")
                fs.write(cfg .. "/systemd/user/tillandsias-cycle.service", "x\n")
                fs.write(cfg .. "/systemd/user/tillandsias-cycle.timer", "x\n")
            end
            if A.hide then run({ "rm", "-f", TPL }, 5000) end
            setup(A.linger, A.fails)
            local v, c, u, calls
            if side == 1 then v, c, u, calls = shell(cfg, A.args) else v, c, u, calls = lua(cfg, A.args, src) end
            if A.hide then fs.write(TPL, TPL_BODY) end
            res[side] = { v = v, c = c, u = u, calls = calls }
        end
        local sh_, lu = res[1], res[2]
        if sh_.v ~= A.want then return A.n, "shell-original-said:" .. sh_.v end
        if lu.v ~= sh_.v then return A.n, "verdict:" .. lu.v end
        if lu.c ~= sh_.c then return A.n, "exit:" .. tostring(lu.c) .. "~=" .. tostring(sh_.c) end
        if lu.u ~= sh_.u then return A.n, "units-differ" end
        -- systemctl --version is the Lua's form of `command -v systemctl`; drop it before comparing.
        local lcalls = lu.calls:gsub("systemctl %-%-version\n", "")
        if lcalls ~= sh_.calls then return A.n, "calls-differ" end
    end
    return nil
end

local arm, why = judge(nil)
if arm then fail(arm, why) end

local function mutate(from, to)
    local a, b = LUA_SRC:find(from, 1, true)
    if not a then return nil end
    return LUA_SRC:sub(1, a - 1) .. to .. LUA_SRC:sub(b + 1)
end
local MUTANTS = {
    { "M1", ', "@INTERVAL@", interval)', ', "@INTERVAL@", "1h")' },
    { "M2", 'if linger == "yes" then state = "already"', 'if linger == "yes" then state = "failed"' },
    { "M3", 'if not sh({ "systemctl", "--user", "daemon-reload" }) then fail("daemon-reload") end', '' },
}
for _, m in ipairs(MUTANTS) do
    local src = mutate(m[2], m[3])
    if src == nil then fail(m[1], "sabotage-changed-nothing") end
    if judge(src) == nil then fail(m[1], "mutant-survived") end
end

run({ "rm", "-rf", S })
verdict.emit("ok:install-cycle-timer-parity:7-arms:3-mutants", 0)
