#!/usr/bin/env -S tillandsias-plan script run
-- @trace spec:meta-orchestration, order:442, order:723-fndi, order:769-g2wr, order:1202-jpzy, order:2903-3qtg
-- @env PATH TEMP TMPDIR HOME XDG_RUNTIME_DIR TILLANDSIAS_SMOKE_LOCK_ROOT TILLANDSIAS_SMOKE_LOCK_NAME TILLANDSIAS_DESTRUCTIVE_RESET_OK TILLANDSIAS_VZ_IMAGE_OVERRIDE
-- @env-profile podman
--
-- e2e-preflight.lua — may a local-build e2e smoke, whose first step WIPES this
-- host's Tillandsias runtime, run here? (Port of scripts/e2e-preflight.sh.)
--
-- Usage, as a helper so that stdout is the answer alone:
--   tillandsias-plan script run --helper scripts/lua/e2e-preflight.lua -- eligibility
--       exactly one line, ^(eligible|skip:[a-z0-9-]+)$, exit 0:
--         eligible                     the substrate is usable and nothing live is on it
--         skip:no-podman-binary        Linux: podman is not on PATH
--         skip:no-podman-user-session  no rootless runtime directory
--         skip:smoke-lock-held         another local-build smoke owns this host
--         skip:podman-not-functional   Linux: podman info fails
--         skip:no-macos-hypervisor     Darwin: no Hypervisor.framework support
--         skip:no-wsl                  Windows: no wsl.exe
--         skip:live-runtime-present    a forge or shared stack this run did not start
--   ... -- record
--       writes host, commit, status, version and verdict under
--       target/build-install-smoke-e2e/<run>/, and prints them and that directory
--
-- FAIL SAFE. Only the word `eligible` lets a caller wipe a host. A question that got
-- no answer ends with no verdict, the reason on stderr and exit 1.
--
-- WHAT "LIVE" IS differs by host. Linux and Windows ask podman for the containers; a
-- listing that fails after podman answered counts as PRESENT. Darwin's substrate is
-- the Virtualization.framework guest, so it asks who holds the VM's disk image open,
-- and never podman: there podman is a client of a machine this project does not use,
-- and its answer was the same with and without a live VM (723-fndi). Never match a
-- process name instead: `pgrep -f` found the very shell that ran the check.
--
-- TILLANDSIAS_DESTRUCTIVE_RESET_OK=1 lets an operator overrule live-runtime-present
-- for one invocation. XDG_RUNTIME_DIR, when set, is honoured on every platform.

local fixture = require "common.fixture"
local PATH = env.get("PATH") or "/usr/bin:/bin"

local function set(name) local v = env.get(name); if v and v ~= "" then return v end return nil end
local function run(...) return proc.run({ argv = { ... }, timeout_ms = 60000 }) end
local function succeeds(...) local r = run(...); return r.status == "exited" and r.code == 0 end
local function ask(...)
    local r = run(...)
    if r.status ~= "exited" or r.code ~= 0 then
        error("e2e-preflight: " .. table.concat({ ... }, " ") .. " gave no answer (" .. tostring(r.status) .. " " .. tostring(r.code) .. ")", 0)
    end
    return text.trim(r.stdout or "")
end
local function is_dir(path) return succeeds("test", "-d", path) end

local uname = ask("uname", "-s")
local KIND = uname == "Linux" and "linux" or uname == "Darwin" and "macos" or "windows"

-- The holder is this host's other smoke: a flock where flock exists, a directory where not.
local function smoke_lock_held(runtime)
    local root = set("TILLANDSIAS_SMOKE_LOCK_ROOT") or (runtime .. "/tillandsias-locks")
    local base = root .. "/" .. (set("TILLANDSIAS_SMOKE_LOCK_NAME") or "build-install-smoke-e2e")
    ask("mkdir", "-p", root)
    local r = run("flock", "-n", base .. ".lock", "true")
    if r.status == "spawn_failed" then return is_dir(base .. ".lockdir") end
    if r.status == "exited" and (r.code == 0 or r.code == 1) then return r.code == 1 end
    error("e2e-preflight: cannot tell whether " .. base .. ".lock is held: " .. text.trim(r.stderr or tostring(r.status)), 0)
end

-- tillandsias-dev-* containers are services every consumer re-ensures, so wiping one
-- loses no work (769-g2wr).
local function live_containers()
    local r = run("podman", "ps", "--format", "{{.Names}}")
    if r.status ~= "exited" or r.code ~= 0 then return true end
    for name in (r.stdout or ""):lower():gmatch("[^\r\n]+") do
        if not name:find("^tillandsias%-dev%-") and (name:find("^tillandsias%-") or name:find("git-service", 1, true)) then return true end
    end
    return false
end

local function live_guest()
    local img = set("TILLANDSIAS_VZ_IMAGE_OVERRIDE")
        or ((set("HOME") or "") .. "/Library/Application Support/tillandsias/rootfs.img")
    if not succeeds("test", "-f", img) then return false end
    local r = run("lsof", "--", img)
    if r.status ~= "exited" then
        error("e2e-preflight: " .. img .. " exists and lsof could not say who holds it (" .. tostring(r.status) .. ")", 0)
    end
    return r.code == 0
end

local function eligibility()
    if KIND == "linux" and not fixture.which("podman", PATH) then return "skip:no-podman-binary" end
    local runtime = set("XDG_RUNTIME_DIR")
    if not runtime then
        if KIND == "linux" then runtime = "/run/user/" .. ask("id", "-u")
        elseif KIND == "macos" then runtime = set("TMPDIR") or "/tmp"
        else runtime = set("TEMP") or "/tmp" end
    end
    if (KIND == "linux" or set("XDG_RUNTIME_DIR")) and not is_dir(runtime) then return "skip:no-podman-user-session" end
    if smoke_lock_held(runtime) then return "skip:smoke-lock-held" end

    local live
    if KIND == "macos" then
        local hv = run("sysctl", "-n", "kern.hv_support")
        if hv.code ~= 0 or text.trim(hv.stdout or "") ~= "1" then return "skip:no-macos-hypervisor" end
        live = live_guest
    elseif KIND == "windows" then
        if not fixture.which("wsl.exe", PATH) then return "skip:no-wsl" end
        -- podman lives inside the WSL distro. A host client that is absent or answers
        -- nothing is no runtime (723-fndi), not a refusal (1186-w3ph).
        live = function() return succeeds("podman", "info") and live_containers() end
    else
        -- The one `podman info` of an invocation: on a small host it is half the cost.
        if not succeeds("podman", "info") then return "skip:podman-not-functional" end
        live = live_containers
    end
    if set("TILLANDSIAS_DESTRUCTIVE_RESET_OK") ~= "1" and live() then return "skip:live-runtime-present" end
    return "eligible"
end

local function record()
    if not succeeds("test", "-x", "./build.sh") then error("e2e-preflight: ./build.sh is not an executable file here", 0) end
    local dir = "target/build-install-smoke-e2e/" .. os.date("!%Y%m%dT%H%M%SZ")
    fs.mkdir(dir)
    local function keep(name, body)
        fs.write(dir .. "/" .. name, body == "" and "" or body .. "\n")
        if body ~= "" then out.line(body) end
    end
    local branch = { linux = "linux-next", macos = "osx-next", windows = "windows-next" }
    keep("00-host.txt", "host_kind=" .. KIND .. " host_branch=" .. branch[KIND])
    keep("00-commit.txt", ask("git", "rev-parse", "HEAD"))
    keep("00-status.txt", (run("git", "status", "--short").stdout or ""):gsub("%s+$", ""))
    keep("00-version.txt", fs.exists("VERSION") and text.trim(fs.read("VERSION")) or "")
    keep("00-e2e-eligibility.txt", eligibility())
    out.line(dir)
end

local mode = arg[1]
if mode == "eligibility" then out.line(eligibility())
elseif mode == "record" then record()
else error("usage: e2e-preflight.lua -- eligibility|record", 0) end
