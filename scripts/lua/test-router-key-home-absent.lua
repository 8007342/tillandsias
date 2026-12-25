#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2007-rtky
-- @env PATH HOME XDG_RUNTIME_DIR
--
-- test-router-key-home-absent.lua — against the REAL running tillandsias-router:
--   1 MOUNTS  no bind source is $XDG_RUNTIME_DIR/tillandsias or an ancestor of it,
--             and the router's /run/host/tillandsias source is the control/ subdir
--   2 INSIDE  /run/host/tillandsias holds no keys/, secrets/ or ca-key-pass entry
--   3 SOCKET  /run/host/tillandsias/control.sock is present (the router still works)
-- Reads names only (podman inspect, ls); never reads a file's contents.
-- A named skip (2707-whr2) when no router container runs, or when no tray serves
-- the control socket on the host; could-not-run when exec into a running router
-- fails. control.sock exists only while a tray runs, and the router outlives it.
-- Pre-fix: arms 1 and 2 FAIL, the router bound the whole runtime dir rw.
--
-- Usage: tillandsias-plan script run scripts/lua/test-router-key-home-absent.lua

local function base_env()
    return {
        PATH = env.get("PATH") or "/usr/bin:/bin",
        HOME = env.get("HOME") or "",
        XDG_RUNTIME_DIR = env.get("XDG_RUNTIME_DIR") or "",
    }
end
local RT = (env.get("XDG_RUNTIME_DIR") or "") .. "/tillandsias"
local function podman(argv)
    local a = { "podman" }
    for _, x in ipairs(argv) do a[#a + 1] = x end
    local r = proc.run({ argv = a, env = base_env(), timeout_ms = 60000 })
    return r.code, r.stdout or "", r.stderr or ""
end

local c, o = podman({ "inspect", "-f", "{{.State.Running}}", "tillandsias-router" })
if c ~= 0 or text.trim(o) ~= "true" then
    -- 2707-whr2: an absent precondition is a NAMED SKIP (last line, exit 0), which
    -- run-litmus-test.sh scores as skip; could-not-run (exit 3) is scored FAIL.
    verdict.emit("skip:router-key-home-absent:no-running-router", 0)
end

local failed, passed = {}, 0
local function arm(name, cond, got)
    if cond then
        passed = passed + 1
        out.line("ok:   " .. name)
    else
        out.line("FAIL: " .. name .. " — got: " .. tostring(got):gsub("\n", " | "))
        failed[#failed + 1] = name
    end
end

local _, mounts = podman({ "inspect", "-f", "{{range .Mounts}}{{.Source}}|{{.Destination}}\n{{end}}", "tillandsias-router" })
local bad, host_src = {}, nil
for line in mounts:gmatch("[^\n]+") do
    local src, dst = line:match("^(.-)|(.*)$")
    if src then
        local s = src:gsub("/+$", "")
        if s == RT or RT:sub(1, #s + 1) == s .. "/" or s:find(RT .. "/keys", 1, true) then
            bad[#bad + 1] = src
        end
        if dst == "/run/host/tillandsias" then host_src = s end
    end
end
arm("1 MOUNTS no bind of the runtime dir or its ancestors; host dir is control/",
    #bad == 0 and host_src == RT .. "/control", "bad=" .. table.concat(bad, ",") .. " host=" .. tostring(host_src))

local lsr = proc.run({ argv = { "podman", "exec", "tillandsias-router", "ls", "-A", "/run/host/tillandsias" }, env = base_env(), timeout_ms = 60000 })
-- 2707-whr2: an exec that failed lists nothing, and "nothing" would pass arm 2
-- vacuously and fail arm 3 for a reason that is not the router's.
if lsr.code ~= 0 then
    verdict.could_not_run("router-key-home-absent", "podman exec ls in tillandsias-router failed (rc=" .. tostring(lsr.code) .. "): " .. text.trim(lsr.stderr or ""))
end
local ls = lsr.stdout or ""
local names = {}
for n in ls:gmatch("[^\n]+") do names[n] = true end
arm("2 INSIDE no keys/, secrets/ or ca-key-pass under /run/host/tillandsias",
    not names["keys"] and not names["secrets"] and not names["ca-key-pass"], ls)

-- 2707-whr2: control.sock exists only while a TRAY serves it, and the router
-- container outlives the tray. So arm 3's premise is read on the HOST: with no
-- socket there, arm 3 cannot be decided (could-not-run, after arms 1 and 2 have
-- had their say). With the host socket present, the router must see it: that
-- FAIL is the real one, a bind of the wrong directory.
local host_sock = RT .. "/control/control.sock"
local st = proc.run({ argv = { "test", "-S", host_sock }, env = base_env(), timeout_ms = 10000 })
if st.code ~= 0 then
    if #failed > 0 then
        verdict.emit("violation:router-key-home-absent:" .. table.concat(failed, ","), 1, passed .. " passed")
    end
    out.line("note: arm 3 needs a tray serving " .. host_sock .. "; arms 1-2 passed")
    verdict.emit("skip:router-key-home-absent:no-tray-serving-control-socket", 0)
end
arm("3 SOCKET control.sock is present", names["control.sock"] == true, ls)

if #failed > 0 then
    verdict.emit("violation:router-key-home-absent:" .. table.concat(failed, ","), 1, passed .. " passed")
end
verdict.ok("router-key-home-absent", passed .. " arms")
