#!/usr/bin/env -S tillandsias-plan script run
-- @trace spec:local-web-preview, order:1874-pn3s, order:2394-4iwp, order:3117-gpux, spec:gpu-driver-guard
-- @env PATH TILLANDSIAS_PLAN_BIN TILLANDSIAS_SCRIPT_RUNNER_BIN
--
-- test-flutter-shim-fallback.lua — when the host cannot run Flutter, the forge's
-- `flutter` runs a cached SDK from the durable project cache, or refuses with a
-- typed reason and remedy instead of a bare exit 69 (1874-pn3s).
--
-- images/default/cli/flutter runs outside the image through its env seams,
-- with a stub lane client and a stub cached SDK that each print who they are:
--   1 STALE     dead lane, no cache: exit 69 and `refused:flutter:lane-stale
--               remedy=...`, and nothing ran
--   2 UNSET     no lane at all, no cache: `refused:flutter:lane-unset remedy=`
--   3 CACHED    dead lane, an SDK in the project cache: it runs with the
--               caller's args, exit 0, and stderr names the cache path
--   4 NOT-SRC   an "SDK" under the src tmpfs is no cache: refused, not run
--   5 READY     NEGATIVE CONTROL: a live lane runs the lane client, not the
--               cache, and its exit code (3) is the answer
--   6 HOST-DOWN a live lane whose client says 69 (host cannot run it) falls
--               back to the cached SDK
-- Red before 1874-pn3s: the shim was a Python client that exits a bare 69.
--
-- images/default/cli/blender-python has the same shape, and its cached copy
-- has no graphics card, so it runs only for a caller that needs none:
--   7 NO-CARD   dead lane, a cached venv: exit 72, gpu-required, nothing ran
--   8 HOST-DOWN a live lane whose client says 69: the same refusal
--   9 DECLINED  TILLANDSIAS_GPU=0, no lane at all: the venv runs
--  10 NO-VENV   dead lane, no venv: refused:blender-python:lane-stale, 69
--  11 READY     NEGATIVE CONTROL: the lane client's own code is the answer
-- Red before 3117-gpux: 7 and 8 ran the venv and drew for minutes.
--
-- Usage: tillandsias-plan script run scripts/lua/test-flutter-shim-fallback.lua

local SHIM = "images/default/cli/flutter"
local BLENDER = "images/default/cli/blender-python"
local FX = require("common.fixture")
local SH = FX.posix_shell()
-- 3066-38zu: lib-lane.sh judges the lane through the plan binary (2703-fjbp).
-- Name it, or a host without tillandsias-plan on PATH reads every lane as
-- unknown and arms 1, 4, 5 and 6 go red for a reason that is not the shim.
local PLAN = FX.named_plan_binary() or FX.running_plan_binary()
if PLAN == nil then verdict.emit("could-not-run:flutter-shim-fallback:no-plan-binary", 2) end
if not fs.exists(SHIM) then
    verdict.emit("violation:flutter-shim-fallback:no-subject", 1, SHIM .. " does not exist")
end

local top = proc.run({ argv = { "git", "rev-parse", "--show-toplevel" }, timeout_ms = 30000 })
local ROOT = text.trim(top.stdout or "")
if top.status ~= "exited" or top.code ~= 0 or ROOT == "" then
    verdict.could_not_run("flutter-shim-fallback", "git rev-parse --show-toplevel did not answer")
end
local REL = "target/plan-scratch/fs" .. tostring(math.random(1000, 9999))
fs.mkdir(REL)
local DIR = ROOT .. "/" .. REL

local failed, passed = {}, 0
local function arm(name, cond, got)
    got = got and tostring(got):gsub("\n", " | ") or nil
    if cond then
        passed = passed + 1
        out.line("ok:   " .. name .. (got and (" — " .. got) or ""))
    else
        out.line("FAIL: " .. name .. " — got: " .. tostring(got))
        failed[#failed + 1] = name
    end
end
local function has(s, needle) return (s or ""):find(needle, 1, true) ~= nil end

-- A dead lane: bind, hard-link, close (the link outlives its listener).
local ok_b, bound = pcall(fs.listen_unix, REL .. "/b.s")
if not ok_b then
    if tostring(bound):find("unsupported", 1, true) then
        verdict.ok("flutter-shim-fallback", "skip: this runtime cannot create unix sockets")
    end
    verdict.emit("violation:flutter-shim-fallback:no-fixture-socket", 1, tostring(bound))
end
proc.run({ argv = { "ln", DIR .. "/b.s", DIR .. "/d.s" }, timeout_ms = 10000 })
bound:close()
local live = fs.listen_unix(REL .. "/l.s")

fs.mkdir(REL .. "/cache/flutter-sdk/bin")
fs.mkdir(REL .. "/src/cache/flutter-sdk/bin")
fs.mkdir(REL .. "/empty")
fs.mkdir(REL .. "/cache/bpy/venv/bin")
fs.write(REL .. "/cache/bpy/venv/bin/python", "#!/bin/sh\necho \"cached-venv $*\"\n")
fs.write(REL .. "/cache/flutter-sdk/bin/flutter", "#!/bin/sh\necho \"cached-sdk $*\"\n")
fs.write(REL .. "/src/cache/flutter-sdk/bin/flutter", "#!/bin/sh\necho \"src-sdk $*\"\n")
fs.write(REL .. "/client-3", "#!/bin/sh\necho \"lane-client $*\"\nexit 3\n")
fs.write(REL .. "/client-69", "#!/bin/sh\necho 'flutter (tillandsias): the image failed to build' >&2\nexit 69\n")
proc.run({ argv = { "chmod", "+x", DIR .. "/cache/flutter-sdk/bin/flutter", DIR .. "/src/cache/flutter-sdk/bin/flutter",
    DIR .. "/cache/bpy/venv/bin/python", DIR .. "/client-3", DIR .. "/client-69" }, timeout_ms = 10000 })

local function run(sock, cache, client, shim, gpu)
    shim = shim or SHIM
    local envt = {
        PATH = env.get("PATH") or "/usr/bin:/bin",
        TILLANDSIAS_FLUTTER_LIB_DIR = ROOT .. "/images/default",
        TILLANDSIAS_PLAN_BIN = PLAN,
        TILLANDSIAS_FLUTTER_LANE_CLIENT = client or (DIR .. "/client-3"),
        TILLANDSIAS_PROJECT_CACHE = cache,
        TILLANDSIAS_FLUTTER_SRC_DIR = DIR .. "/src",
        TILLANDSIAS_GPU = gpu,
    }
    if sock then envt.TILLANDSIAS_CONTROL_SOCKET = sock end
    -- The shim is stock Lua (2394-4iwp): it is loaded here, with io.popen and
    -- os.execute backed by proc.run of the shell (the runtime refuses `sh -c <string>`).
    local so, se, stop = {}, {}, {}
    local function sink(t) return { write = function(self, ...) for _, v in ipairs({ ... }) do t[#t + 1] = v end return self end,
        flush = function(self) return self end } end
    local function shell(c)
        return proc.run({ argv = { SH, "-s" }, stdin = c .. "\n", env = envt, timeout_ms = 30000 })
    end
    local world = { string = string, table = table, ipairs = ipairs, tostring = tostring, type = type,
        arg = { [0] = shim, "build", "web" },
        io = { stdout = sink(so), stderr = sink(se), popen = function(c)
            local r = shell(c)
            local x = r.stdout or ""
            return { read = function() local y = x; x = ""; return y end, close = function() return r.code == 0 or nil, "exit", r.code end }
        end },
        os = { getenv = function(n) return envt[n] end, exit = function(c) stop.code = c; error(stop) end,
            execute = function(c)
                local r = shell(c)
                so[#so + 1] = r.stdout or ""; se[#se + 1] = r.stderr or ""
                return r.code == 0 or nil, "exit", r.code
            end } }
    local f, why = load((fs.read(shim):gsub("^#![^\n]*", "")), "=flutter", "t", world)
    if not f then return "load", "", tostring(why) end
    local ok, got = pcall(f)
    if not ok and got ~= stop then se[#se + 1] = tostring(got) end
    return stop.code or 0, table.concat(so), table.concat(se)
end

local c, o, e = run(DIR .. "/d.s", DIR .. "/empty")
arm("1 STALE dead lane, no cache: a typed refusal with a remedy, exit 69, nothing ran",
    c == 69 and has(e, "refused:flutter:lane-stale remedy=") and o == "", "rc=" .. tostring(c) .. " " .. e)

c, o, e = run(nil, DIR .. "/empty")
arm("2 UNSET no lane: refused:flutter:lane-unset with a remedy",
    c == 69 and has(e, "refused:flutter:lane-unset remedy="), "rc=" .. tostring(c) .. " " .. e)

c, o, e = run(DIR .. "/d.s", DIR .. "/cache")
arm("3 CACHED dead lane: the cached SDK runs with the caller's args, from the cache path",
    c == 0 and has(o, "cached-sdk build web") and has(e, DIR .. "/cache/flutter-sdk"), "rc=" .. tostring(c) .. " " .. o .. " " .. e)

c, o, e = run(DIR .. "/d.s", DIR .. "/src/cache")
arm("4 NOT-SRC an SDK under the src tmpfs is not used",
    c == 69 and not has(o, "src-sdk") and has(e, "refused:flutter:lane-stale"), "rc=" .. tostring(c) .. " " .. o .. " " .. e)

c, o, e = run(DIR .. "/l.s", DIR .. "/cache")
arm("5 READY a live lane runs the lane client and returns its code, not the cache",
    c == 3 and has(o, "lane-client build web") and not has(o, "cached-sdk"), "rc=" .. tostring(c) .. " " .. o)

c, o, e = run(DIR .. "/l.s", DIR .. "/cache", DIR .. "/client-69")
arm("6 HOST-DOWN a live lane whose host cannot run flutter falls back to the cache",
    c == 0 and has(o, "cached-sdk build web") and has(e, "host-toolchain-unavailable"), "rc=" .. tostring(c) .. " " .. o .. " " .. e)

c, o, e = run(DIR .. "/d.s", DIR .. "/cache", nil, BLENDER)
arm("7 NO-CARD dead lane: a render is refused at once with 72, the cached venv does not run",
    c == 72 and o == "" and has(e, "refused:blender-python:gpu-required") and has(e, "lane-stale") and has(e, "TILLANDSIAS_GPU=0"),
    "rc=" .. tostring(c) .. " " .. o .. " " .. e)

c, o, e = run(DIR .. "/l.s", DIR .. "/cache", DIR .. "/client-69", BLENDER)
arm("8 HOST-DOWN a host that does not run the script gives the same refusal",
    c == 72 and o == "" and has(e, "refused:blender-python:gpu-required"), "rc=" .. tostring(c) .. " " .. o .. " " .. e)

c, o, e = run(nil, DIR .. "/cache", nil, BLENDER, "0")
arm("9 DECLINED without a lane, a script that needs no card runs in the cached venv",
    c == 0 and has(o, "cached-venv build web"), "rc=" .. tostring(c) .. " " .. o .. " " .. e)

c, o, e = run(DIR .. "/d.s", DIR .. "/empty", nil, BLENDER)
arm("10 NO-VENV dead lane, no venv: a typed refusal with a remedy, exit 69",
    c == 69 and o == "" and has(e, "refused:blender-python:lane-stale remedy="), "rc=" .. tostring(c) .. " " .. e)

c, o, e = run(DIR .. "/l.s", DIR .. "/cache", nil, BLENDER)
arm("11 READY a live lane runs the lane client and returns its code",
    c == 3 and has(o, "lane-client blender-python build web"), "rc=" .. tostring(c) .. " " .. o)

live:close()
proc.run({ argv = { "rm", "-rf", DIR }, timeout_ms = 30000 })
if #failed > 0 then
    verdict.emit("violation:flutter-shim-fallback:" .. #failed .. "-failed", 1)
end
verdict.ok("flutter-shim-fallback", passed .. " arms")
