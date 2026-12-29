#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME XDG_RUNTIME_DIR TILLANDSIAS_TEARDOWN_BIN TILLANDSIAS_TEARDOWN_STOP_ALL TILLANDSIAS_TEARDOWN_LIVE
-- @trace spec:podman-orchestration, order:2753-6bg3
--
-- test-forge-teardown-leaves-nothing.lua: what litmus:mount-cleanup meant, judged
-- from the HOST after a REAL lane exit (2753-6bg3, filed by yoga).
--
-- litmus:mount-cleanup read the host `mount` table, where rootless podman binds never
-- appear, so it could not pass and was retired (2752-8ci7). The argv-level pins
-- (teardown-liveness-shared-scope-agreement, shared-containers-survive-per-project-cleanup)
-- check WHICH containers a teardown asks podman to remove, at a fake podman. Nothing
-- looked at the real host after a real teardown. This does.
--
-- NOT HERMETIC. Since the host-checkout refusal a lane launches only from the cloud, so
-- this needs network and the public octocat/Hello-World repository, and it starts the
-- product's own containers (a tray companion too, when no tray runs).
--
-- Arms:
--   1 LANE EXIT  launch `--cloud octocat/Hello-World --bash`; the lane's own shell
--                proves its launch record is mounted (the witness), then `exit`s, so
--                the lane leaves through the product's normal path.
--   2 JUDGE      nothing lane-scoped is left: no container of the lane (the forge in
--                any mode, its git mirror, browser, ssh sidecar), no launch record,
--                no push-event socket whose process is gone. SHARED containers (vault,
--                proxy, router, inference) are meant to survive a lane exit and are
--                not judged. Retained by design, also not judged: the lane mailbox
--                (msg/lanes), the CA, the model cache, the forge gitconfig cache, and
--                the lane's MCP directory (a tray adopts a marked lane there, 2003-stbf).
--   3 NEGATIVE   plant a launch record and a dead-pid socket for the project; the same
--                judge must name both, so a judge that sees nothing cannot pass arm 2.
--   4 STOP-ALL   opt-in (TILLANDSIAS_TEARDOWN_STOP_ALL=1): it stops the WHOLE enclave,
--                so it never runs by default; otherwise a named skip.
--
-- Verdict: ok:forge-teardown-leaves-nothing:<arms>  | violation:forge-teardown-leaves-nothing:<what>
--          | could-not-run:forge-teardown-leaves-nothing:<why>

-- OPT-IN, LIKE EVERY FIXTURE THAT ACTS ON THE HOST'S REAL ENCLAVE. Run without
-- TILLANDSIAS_TEARDOWN_LIVE=1 it touches nothing and says so (exit 3, a note to every
-- guard). Its litmus step sets the variable. Without this, the preflight guard that runs
-- every added fixture (preflight-fixtures-default-target, run294) launched a real lane,
-- and the tray companion that lane starts, twice, beside the operator's live forge.
if env.get("TILLANDSIAS_TEARDOWN_LIVE") ~= "1" then
    print("not-run:forge-teardown-leaves-nothing — launches a real lane; run it through "
        .. "litmus:forge-teardown-leaves-nothing-on-host, or with TILLANDSIAS_TEARDOWN_LIVE=1 on a host with no live forge")
    verdict.emit("could-not-run:forge-teardown-leaves-nothing:opt-in:TILLANDSIAS_TEARDOWN_LIVE=1", 3) return
end

local REPO = "octocat/Hello-World"
local P = "Hello-World"
local NAME = "forge-teardown-leaves-nothing"
local RUN = env.get("XDG_RUNTIME_DIR")
if not RUN or RUN == "" then verdict.emit("could-not-run:" .. NAME .. ":no-xdg-runtime-dir", 3) return end
local RECORDS = RUN .. "/tillandsias/forge-launch"
local SOCKETS = RUN .. "/tillandsias/push-events/" .. P

local function run(argv, ms, stdin)
    local r = proc.run{ argv = argv, timeout_ms = ms or 30000, stdin = stdin,
        env_unset = { "TILLANDSIAS_TEARDOWN_*" } }
    return r.status == "exited" and r.code == 0, (r.stdout or "") .. (r.stderr or ""), r
end

local function lines(s)
    local t = {}
    for l in s:gmatch("[^\n]+") do t[#t + 1] = l end
    return t
end

-- The lane-scoped container names of project P (any mode or instance of its forge).
local function lane_scoped(name)
    return name:find("tillandsias-" .. P .. "-forge", 1, true) == 1
        or name == "tillandsias-git-" .. P
        or name == "tillandsias-browser-" .. P
        or name:find("tillandsias-" .. P .. "-ssh", 1, true) == 1
end

-- Everything lane-scoped of P still on the host. Pure on its inputs, so arm 3 can
-- drive it over planted state.
local function judge()
    local left = {}
    local ok, names = run({ "podman", "ps", "-a", "--format", "{{.Names}}" })
    if not ok then return nil, "podman-ps" end
    for _, n in ipairs(lines(names)) do
        if lane_scoped(n) then left[#left + 1] = "container:" .. n end
    end
    local _, recs = run({ "find", RECORDS, "-maxdepth", "1", "-name", "tillandsias-" .. P .. "-forge*.record" })
    for _, f in ipairs(lines(recs)) do left[#left + 1] = "record:" .. f end
    local _, socks = run({ "find", SOCKETS, "-maxdepth", "1", "-name", "*.sock" })
    for _, f in ipairs(lines(socks)) do
        local pid = f:match("/(%d+)%.sock$")
        if pid and not run({ "test", "-d", "/proc/" .. pid }, 5000) then left[#left + 1] = "dead-socket:" .. f end
    end
    return left
end

-- Arm 0: refuse to run over a live lane of P; the launch would remove it.
local ok, before = run({ "podman", "ps", "--format", "{{.Names}}" })
if not ok then verdict.emit("could-not-run:" .. NAME .. ":podman-unavailable", 3) return end
for _, n in ipairs(lines(before)) do
    if lane_scoped(n) then
        verdict.emit("could-not-run:" .. NAME .. ":live-lane-of-" .. P .. ":" .. n, 3) return
    end
end

-- WHAT THIS RUN CREATED, AND ONLY THAT, IS REMOVED ON EVERY EXIT PATH (2753-6bg3, run294:
-- a tillandsias-git-Hello-World mirror outlived the red train's run on macuahuitl). The
-- snapshot is every container name before the launch, running or not; on exit, a
-- lane-scoped name of P that was not in it is this run's own and is removed AFTER the
-- judge has read it, so a leftover still fails arm 2. Nothing that predates the run, and
-- nothing outside P's lane scope, is touched.
local pre = {}
do
    local okp, names = run({ "podman", "ps", "-a", "--format", "{{.Names}}" })
    if not okp then verdict.emit("could-not-run:" .. NAME .. ":podman-ps-snapshot", 3) return end
    for _, n in ipairs(lines(names)) do pre[n] = true end
end
local function finish(line, code)
    local _, names = run({ "podman", "ps", "-a", "--format", "{{.Names}}" })
    for _, n in ipairs(lines(names or "")) do
        if lane_scoped(n) and not pre[n] then
            local rm_ok = run({ "podman", "rm", "-f", "--", n }, 60000)
            print((rm_ok and "cleanup:removed:" or "cleanup:remove-failed:") .. n)
        end
    end
    verdict.emit(line, code)
end

local BIN = env.get("TILLANDSIAS_TEARDOWN_BIN")
if not BIN or BIN == "" then BIN = "tillandsias" end
local fail = {}

-- Arm 1: a real lane, left through its own shell.
local witness = "test -r /run/tillandsias/forge-launch && echo WITNESS-2753-RECORD-MOUNTED\nexit\n"
local _, out, r = run({ BIN, "--cloud", REPO, "--bash" }, 1500000, witness)
if r.status ~= "exited" then
    finish("could-not-run:" .. NAME .. ":lane-" .. tostring(r.status), 3) return
end
if not out:find("WITNESS-2753-RECORD-MOUNTED", 1, true) then
    print(out:sub(-2000))
    finish("could-not-run:" .. NAME .. ":lane-never-reached-its-shell:rc=" .. tostring(r.code), 3) return
end

-- Arm 2: nothing lane-scoped is left. Container removal can trail the CLI's exit by a
-- moment (the forge runs --rm), so look again for up to ~20 s before judging.
local left
for _ = 1, 10 do
    left = judge()
    if left and #left == 0 then break end
    run({ "sleep", "2" }, 5000)
end
if not left then finish("could-not-run:" .. NAME .. ":judge-podman", 3) return end
for _, l in ipairs(left) do fail[#fail + 1] = "after-lane-exit:" .. l end

-- Arm 3: the judge sees planted leftovers (a record, and a socket of a pid that cannot run).
local planted_rec = RECORDS .. "/tillandsias-" .. P .. "-forge-negctl2753.record"
local planted_sock = SOCKETS .. "/4294967.sock"
run({ "mkdir", "-p", RECORDS, SOCKETS })
run({ "touch", planted_rec, planted_sock })
local seen = judge() or {}
run({ "rm", "-f", planted_rec, planted_sock })
local got_rec, got_sock = false, false
for _, l in ipairs(seen) do
    if l == "record:" .. planted_rec then got_rec = true end
    if l == "dead-socket:" .. planted_sock then got_sock = true end
end
if not (got_rec and got_sock) then fail[#fail + 1] = "negative-control-blind" end

-- Arm 4: --stop-all, opt-in.
local arms = 3
if env.get("TILLANDSIAS_TEARDOWN_STOP_ALL") == "1" then
    run({ BIN, "--stop-all" }, 300000)
    local after = judge() or { "judge-failed" }
    for _, l in ipairs(after) do fail[#fail + 1] = "after-stop-all:" .. l end
    arms = 4
else
    print("skip:" .. NAME .. ":stop-all-arm:opt-in:TILLANDSIAS_TEARDOWN_STOP_ALL=1 stops the whole enclave")
end

if #fail > 0 then
    for _, f in ipairs(fail) do print(f) end
    finish("violation:" .. NAME .. ":" .. #fail, 1) return
end
finish("ok:" .. NAME .. ":" .. arms, 0)
