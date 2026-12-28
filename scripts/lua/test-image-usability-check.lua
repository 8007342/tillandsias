#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME TILLANDSIAS_PODMAN
-- @trace order:1073-dqtx, order:2412-ewmt, order:2027-e2cf
-- inputs: scripts/lua/verify-image-usable.lua lib/lua/common/ crates/tillandsias-plan/
--
-- test-image-usability-check.lua — an image that EXISTS but whose overlay layer is gone must be
-- REFUSED, and an intact image must still pass. Ported from the .sh of the same name (paid by
-- 2027-e2cf, item of 2412-ewmt); same seven arms.
--
-- BOTH DIRECTIONS, because "refuses a broken image" is trivially satisfied by refusing every
-- image, and that would break every build in the fleet. Arm 1 is the control and it is the
-- load-bearing one.
--
-- THE BROKEN STATE IS CONSTRUCTED: observed once on tlatoanis-macbook-air 2026-09-05, the
-- --no-cache rebuild that cleared it destroyed the evidence. Build an image, then remove the
-- overlay directory its RootFS references.
--
-- HERMETIC BY CONSTRUCTION: the manipulation deletes a directory out of container storage, so it
-- runs against an isolated --root/--runroot in scratch and never touches the host's real store
-- (which holds the toolbox the fleet compiles in). `FROM scratch` plus a COPY needs no registry.
--
-- WHY `podman unshare` FOR THE REMOVAL: rootless overlay content is owned by a subuid, so a plain
-- rm fails with EPERM partway and leaves the layer PARTIALLY present; against that state
-- `image inspect` still returns 0 and only `run` fails, a different and weaker defect. The
-- removal must be complete for arm 3 to mean what it says, so a partial one is a skip.
--
-- Usage: tillandsias-plan script run scripts/lua/test-image-usability-check.lua
-- Verdict: ok:image-usability-check:<n> | violation:... | skip:image-usability-check:<why>

local fixture = require "common.fixture"
local T = fixture.new("image-usability-check")
local PLAN = fixture.plan_binary()
local PODMAN = env.get("TILLANDSIAS_PODMAN")
if not PODMAN or PODMAN == "" then PODMAN = fixture.which("podman") end
if not PODMAN or PODMAN == "" then T:skip("no-podman") end
if PLAN == "" then T:refuse("no-plan-binary") end

local W = T:scratch("store")
local STORE = { "--root", W.abs .. "/root", "--runroot", W.abs .. "/run" }
local function pod(...)
    local argv = { PODMAN }
    for _, a in ipairs(STORE) do argv[#argv + 1] = a end
    for _, a in ipairs({ ... }) do argv[#argv + 1] = a end
    return proc.run{ argv = argv, timeout_ms = 120000 }
end
-- subuid-owned layer content: only podman unshare can remove it, and scratch.rm cannot
local function wipe_store()
    proc.run{ argv = { PODMAN, "unshare", "rm", "-rf", W.abs .. "/root", W.abs .. "/run" }, timeout_ms = 60000 }
end
local function skip(why) wipe_store(); T:skip(why) end

fs.mkdir(W.rel .. "/ctx")
fs.write(W.rel .. "/ctx/f.txt", "hello\n")
fs.write(W.rel .. "/ctx/Containerfile", "FROM scratch\nCOPY f.txt /\n")
local b = pod("build", "-q", "-t", "probe:latest", W.abs .. "/ctx")
-- a host that cannot build into a scratch store cannot run this fixture (1024-c3h3)
if b.code ~= 0 then skip("cannot-build-isolated-store:rc=" .. tostring(b.code)) end

local function verify()
    local r = proc.run{ argv = { PLAN, "script", "run", "scripts/lua/verify-image-usable.lua", "--", "probe:latest" },
        timeout_ms = 120000, env_unset = { "TILLANDSIAS_*", "CARGO_TARGET_DIR" },
        env = { PATH = env.get("PATH"), HOME = env.get("HOME"), TILLANDSIAS_PODMAN = PODMAN,
            TILLANDSIAS_PODMAN_ARGS = table.concat(STORE, " ") } }
    return text.trim(r.stdout or ""), r.code, r.stderr or ""
end

-- 1 INTACT: first, because every later arm is meaningless if a good image is refused
local o1, c1 = verify()
T:arm("1a an intact image passes", o1 == "ok:image-usable:probe:latest", o1)
T:arm("1b an intact image exits 0", c1 == 0, "rc=" .. tostring(c1))

-- 2 PREMISE: the signals that lie still lie
local li = pod("image", "inspect", "probe:latest", "--format", "{{range .RootFS.Layers}}{{println .}}{{end}}")
local layer = ((li.stdout or ""):match("([^\n]+)") or ""):gsub("^sha256:", "")
if layer == "" or not fs.exists(W.rel .. "/root/overlay/" .. layer) then skip("cannot-locate-overlay-dir") end
proc.run{ argv = { PODMAN, "unshare", "rm", "-rf", W.abs .. "/root/overlay/" .. layer }, timeout_ms = 60000 }
-- a partial removal is a DIFFERENT defect and would make arm 3 assert the wrong thing
if fs.exists(W.rel .. "/root/overlay/" .. layer) then skip("partial-layer-removal") end

local ex = pod("image", "exists", "probe:latest")
T:arm("2a PREMISE: 'image exists' still reports 0 over the broken image", ex.code == 0, "rc=" .. tostring(ex.code))
local tr = pod("image", "tree", "probe:latest")
T:arm("2b PREMISE: 'image tree' still reports 0 over the broken image", tr.code == 0, "rc=" .. tostring(tr.code))

-- 3 REFUSED, 4 the refusal names the remedy
local o3, c3, e3 = verify()
T:arm("3a a broken image is refused with a named verdict",
    o3:find("^violation:image%-not%-usable:probe:latest:") ~= nil, o3)
T:arm("3b a broken image exits 1", c3 == 1, "rc=" .. tostring(c3))
T:arm("4 the refusal names the --no-cache remedy", text.contains(e3, "TILLANDSIAS_BUILD_NO_CACHE=1"), e3:sub(1, 200))

wipe_store()
T:finish()
