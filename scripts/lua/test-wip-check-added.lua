#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME TILLANDSIAS_SCRIPT_RUNNER_BIN
-- @trace order:2806-gfdp, order:1367-2sbc
-- inputs: crates/tillandsias-plan/src/main.rs scripts/lua/check-wip-added-fragments.lua scripts/hooks/pre-push-local-gate.sh scripts/gate-stamp.sh scripts/plan-lane-paths.txt scripts/plan-binary-probe.sh lib/lua/common/
--
-- test-wip-check-added.lua — a fragment that FILES a row at status in_progress meets the WIP
-- limit set-field enforces, on both sides: the plan-only push lane and the gate's decider.
--
-- Each world is a scratch repo with a bare origin, the real pre-push hook, a methodology whose
-- packet_discipline.wip_limit is 2, and held claims made by the REAL `set-field ... status
-- in_progress --host`, so the leases are the fold's own. Then a fragment files a new row at
-- in_progress claimed by h1.
--
--   1 VERB OVER   h1 holds 2, the fragment files a 3rd: wip-check-added refuses, naming 3/2 and the orders
--   2 VERB AT     h1 holds 1, the fragment files a 2nd: ok
--   3 VERB OTHER  h1 holds 2, the fragment files a row claimed by h2: ok (the limit is per host)
--   4 LANE OVER   pushing the over-limit fragment through the plan-only lane is refused, origin unmoved
--   5 LANE AT     pushing the at-limit fragment passes and origin advances
--   6 GATE OVER   check-wip-added-fragments against the base refuses the over-limit fragment
--   7 GATE AT     and passes the at-limit one
--
-- Verdict: ok:wip-check-added:<n> arms | violation:wip-check-added:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("wip-check-added")
-- 3062-vbnw: the binary running this script always exists, so prefer it; otherwise
-- resolve inside the checkout and make it absolute before any cwd change.
local ROOT = fixture.repo_root()
local PLAN = env.get("TILLANDSIAS_SCRIPT_RUNNER_BIN") or ""
if PLAN == "" then PLAN = fixture.plan_binary() end
if PLAN ~= "" and not PLAN:find("^/") and not PLAN:find("^%a:[/\\]") then PLAN = ROOT .. "/" .. PLAN:gsub("^%./", "") end
if PLAN == "" or not (T:run{ PLAN, "capabilities", timeout_ms = 30000 }.stdout or ""):find("wip-check-added", 1, true) then verdict.could_not_run("wip-check-added", "no tillandsias-plan resolves (build one: cargo build --release -p tillandsias-plan)") end
if not fixture.which("bash") then T:skip("no-bash (the hook is bash)") end
local W = T:scratch("wip")

local METHOD = "distributed_work:\n  packet_discipline:\n    wip_limit: 2\n    fleet_hosts:\n      - h1\n      - h2\n"
local function row(order, status)
    return "  - packet_id: p-" .. order .. "\n    order: " .. order .. "\n    title: t " .. order .. "\n    status: " .. status .. "\n    priority: p3\n"
end

local function world(name, held)
    local d = W.abs .. "/" .. name
    local base = { PATH = env.get("PATH") or "/usr/bin:/bin", HOME = W.abs, GIT_CONFIG_NOSYSTEM = "1",
        GIT_AUTHOR_NAME = "l", GIT_AUTHOR_EMAIL = "l@t", GIT_COMMITTER_NAME = "l", GIT_COMMITTER_EMAIL = "l@t",
        TILLANDSIAS_PLAN_BIN = PLAN, TILLANDSIAS_SCRIPT_RUNNER_BIN = PLAN }
    local function g(...)
        local spec = { "git", ... }
        spec.cwd, spec.env, spec.timeout_ms = d .. "/work", base, 60000
        local r = T:run(spec)
        if r.code ~= 0 then T:refuse("setup-failed", name .. ": git " .. table.concat({ ... }, " ") .. ": " .. tostring(r.stderr)) end
        return r
    end
    T:run{ "git", "init", "-q", "-b", "main", d .. "/work", env = base }
    T:run{ "git", "init", "-q", "--bare", d .. "/origin.git", env = base }
    local rel = W.rel .. "/" .. name .. "/work"
    for _, p in ipairs({ "scripts", "scripts/hooks", "scripts/lua", "lib", "lib/lua", "lib/lua/common", "plan", "plan/index.d", "methodology" }) do
        fs.mkdir(rel .. "/" .. p)
    end
    local rows = {}
    for i = 1, 3 do rows[#rows + 1] = row("1000-aaa" .. i, "ready") end
    fs.write(rel .. "/plan/index.yaml", "packets:\n" .. table.concat(rows))
    fs.write(rel .. "/methodology/distributed-work.yaml", METHOD)
    for _, f in ipairs({ "scripts/gate-stamp.sh", "scripts/hooks/pre-push-local-gate.sh", "scripts/plan-lane-paths.txt",
        "scripts/plan-binary-probe.sh", "scripts/lua/check-wip-added-fragments.lua",
        "lib/lua/common/git.lua", "lib/lua/common/proc.lua", "lib/lua/common/shell.lua" }) do
        fs.write(rel .. "/" .. f, fs.read(f))
    end
    -- the held claims, through the real claim path
    for i = 1, held do
        local r = T:run{ PLAN, "set-field", "1000-aaa" .. i, "status", "in_progress", "--host", "h1", "--reason", "held",
            cwd = d .. "/work", env = base, timeout_ms = 60000 }
        if r.code ~= 0 then T:refuse("setup-failed", name .. ": set-field claim " .. i .. ": " .. tostring(r.stderr) .. tostring(r.stdout)) end
    end
    g("config", "core.hooksPath", d .. "/work/.git/hooks")
    g("add", "-A"); g("commit", "-qm", "base")
    g("remote", "add", "origin", d .. "/origin.git"); g("push", "-q", "origin", "main")
    fs.write(rel .. "/.git/hooks/pre-push",
        "#!/usr/bin/env bash\nexec bash \"$(git rev-parse --show-toplevel)/scripts/hooks/pre-push-local-gate.sh\" \"$@\"\n")
    T:run{ "chmod", "+x", d .. "/work/.git/hooks/pre-push", env = base }
    return { d = d, rel = rel, env = base, g = g }
end

-- a NEW fragment filing a row at in_progress, claimed by `host`
local function file_row(w, order, host)
    local f = "plan/index.d/20261211t000000z-" .. order .. "-wip-probe.yaml"
    fs.write(w.rel .. "/" .. f, "packets:\n" .. row(order, "in_progress")
        .. "    events:\n    - {type: claimed, ts: \"2026-12-11T00:00:00Z\", host: " .. host .. ", summary: \"filed in progress\"}\n")
    w.g("add", "-A"); w.g("commit", "-qm", "file " .. order)
    return w.d .. "/work/" .. f
end
local function verb(w, frag)
    return T:run{ PLAN, "wip-check-added", frag, cwd = w.d .. "/work", env = w.env, timeout_ms = 60000 }
end
local function push(w)
    local r = T:run{ "git", "push", "origin", "main", cwd = w.d .. "/work", env = w.env, timeout_ms = 180000 }
    local head = text.trim(T:run{ "git", "rev-parse", "HEAD", cwd = w.d .. "/work", env = w.env }.stdout or "")
    local remote = text.trim(T:run{ "git", "rev-parse", "main", cwd = w.d .. "/origin.git", env = w.env }.stdout or "")
    return r.code, (r.stdout or "") .. (r.stderr or ""), remote == head
end
local function gate(w)
    local e = {}
    for k, v in pairs(w.env) do e[k] = v end
    e.TILLANDSIAS_GATE_DIFF_BASE = "origin/main"
    T:run{ "git", "fetch", "-q", "origin", cwd = w.d .. "/work", env = w.env, timeout_ms = 60000 }
    return T:run{ PLAN, "script", "run", "scripts/lua/check-wip-added-fragments.lua", cwd = w.d .. "/work", env = e, timeout_ms = 120000 }
end

-- 1, 4, 6: h1 holds 2 (the limit) and files a 3rd
local over = world("over", 2)
local frag = file_row(over, "1000-bbb1", "h1")
local r = verb(over, frag)
T:arm("1 VERB OVER a 3rd claim filed past the limit 2 is refused, naming the orders",
    r.code == 1 and (r.stdout or ""):find("wip-limit:3/2", 1, true) ~= nil and (r.stdout or ""):find("1000-aaa1", 1, true) ~= nil
        and (r.stdout or ""):find("1000-bbb1", 1, true) ~= nil, "rc=" .. tostring(r.code) .. " " .. (r.stdout or "") .. (r.stderr or ""))
local g = gate(over)
T:arm("6 GATE OVER the decider refuses the over-limit fragment against its base",
    g.code == 1 and (g.stdout or ""):find("^violation:wip%-added%-fragments:refused:wip%-check%-added:wip%-limit:3/2") ~= nil,
    "rc=" .. tostring(g.code) .. " " .. (g.stdout or "") .. (g.stderr or ""))
local rc, out, moved = push(over)
T:arm("4 LANE OVER the plan-only lane refuses the push, origin unmoved",
    rc ~= 0 and not moved and out:find("wip-limit:3/2", 1, true) ~= nil, "rc=" .. rc .. " moved=" .. tostring(moved) .. " " .. out:sub(-500))

-- 3: same holder, a row claimed by another host
local other = world("other", 2)
r = verb(other, file_row(other, "1000-ccc1", "h2"))
T:arm("3 VERB OTHER a claim by another host is not counted against h1", r.code == 0, "rc=" .. tostring(r.code) .. " " .. (r.stdout or ""))

-- 2, 5, 7: h1 holds 1 and files a 2nd (at the limit)
local at = world("at", 1)
frag = file_row(at, "1000-ddd1", "h1")
r = verb(at, frag)
T:arm("2 VERB AT a 2nd claim at the limit 2 passes", r.code == 0 and (r.stdout or ""):find("^ok:wip%-check%-added:1 ") ~= nil,
    "rc=" .. tostring(r.code) .. " " .. (r.stdout or "") .. (r.stderr or ""))
g = gate(at)
T:arm("7 GATE AT the decider passes the at-limit fragment", g.code == 0 and (g.stdout or ""):find("^ok:wip%-added%-fragments:1 checked") ~= nil,
    "rc=" .. tostring(g.code) .. " " .. (g.stdout or "") .. (g.stderr or ""))
rc, out, moved = push(at)
T:arm("5 LANE AT the plan-only lane passes the push and origin advances", rc == 0 and moved,
    "rc=" .. rc .. " moved=" .. tostring(moved) .. " " .. out:sub(-500))

T:finish()
