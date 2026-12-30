#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2681-apqb, order:392, spec:inference-container
-- @env PATH
--
-- test-npu-vendor-tier-line.lua — hybrid lane Y3, NPU half. The tier line
-- (scripts/lua/inference-tier-probe.lua) keeps its tier:<class> token first and
-- names the NPU: npu=<none|xdna|intel-npu>:<engine-ready|engine-absent>.
--
-- Each arm runs the real probe through the plan binary with a presented sysfs
-- (TILLANDSIAS_NPU_SYSFS_ROOT) and a PATH whose GPU tools and installed tray
-- are failing stubs, so the class is cpu everywhere and only the NPU varies:
--
--   1 grammar: one line, ^tier:<class> npu=<vendor>:<engine>$, exit 0
--   2 the class token is the old grammar: tier:cpu with GPU tools stubbed (392)
--   3 an Intel-shaped sysfs (accel0 bound to intel_vpu): npu=intel-npu:engine-absent
--   4 and with an `ovms` on PATH: npu=intel-npu:engine-ready
--   5 an AMD-shaped sysfs (amdxdna) with an `flm` on PATH: npu=xdna:engine-ready
--   6 an accel device bound to an unknown driver: npu=none:engine-absent
--   7 no accel class at all: npu=none:engine-absent
--   8 LIVE: on a host whose own sysfs binds amdxdna (yoga), the real line says
--     npu=xdna (skipped by name on any other host)
--
-- Verdict: ok:npu-vendor-tier-line:<n> arms | violation:...:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("npu-vendor-tier-line")
local ROOT, PLAN = fixture.repo_root(), fixture.plan_binary()
if PLAN == "" then T:refuse("no-plan-binary", "cargo build --release -p tillandsias-plan") end
local PROBE = "scripts/lua/inference-tier-probe.lua"

local W = T:scratch("w")
local A = W.abs
local function stub(dir, name, body)
    fs.mkdir(W.rel .. "/" .. dir)
    fs.write(W.rel .. "/" .. dir .. "/" .. name, "#!/bin/sh\n" .. body .. "\n")
    T:run{ "chmod", "+x", A .. "/" .. dir .. "/" .. name }
end
for _, t in ipairs({ "nvidia-smi", "rocminfo", "tillandsias" }) do stub("gpu", t, "exit 1") end
stub("ovms", "ovms", "exit 0")
stub("flm", "flm", "exit 0")

-- A sysfs tree with one accel device bound to `driver` (nil: no accel class).
local function sysfs(tag, driver)
    local r = W.rel .. "/sys-" .. tag
    fs.mkdir(r)
    if driver then
        for _, d in ipairs({ "/class", "/class/accel", "/class/accel/accel0", "/class/accel/accel0/device",
            "/bus", "/bus/pci", "/bus/pci/drivers", "/bus/pci/drivers/" .. driver }) do fs.mkdir(r .. d) end
        T:run{ "ln", "-s", "../../../../bus/pci/drivers/" .. driver, A .. "/sys-" .. tag .. "/class/accel/accel0/device/driver" }
    end
    return A .. "/sys-" .. tag
end

local BASE_PATH = env.get("PATH") or "/usr/bin:/bin"
local function probe(sys, extra_path)
    local path = A .. "/gpu:" .. (extra_path and (A .. "/" .. extra_path .. ":") or "") .. BASE_PATH
    local p = proc.run{ argv = { PLAN, "script", "run", PROBE }, cwd = ROOT,
        env = { TILLANDSIAS_NPU_SYSFS_ROOT = sys, PATH = path }, timeout_ms = 60000 }
    return p.code, text.trim(p.stdout or "")
end

local DARWIN = text.trim(proc.run{ argv = { "uname", "-s" }, timeout_ms = 5000 }.stdout or "") == "Darwin"
local intel = sysfs("intel", "intel_vpu")
local code, line = probe(intel)
local lines = text.lines(line)
T:arm("1 grammar: one line in the grammar, exit 0",
    code == 0 and #lines == 1 and line:match("^tier:[%w-]+ npu=[%w-]+:engine%-[%a]+$") ~= nil, tostring(code) .. " " .. line)
T:arm("2 the class token is the old grammar: tier:cpu with GPU tools stubbed (tier:metal on darwin)",
    line:match(DARWIN and "^tier:metal " or "^tier:cpu ") ~= nil, line)
if DARWIN then
    -- No accel class on macOS, and the probe reports none for metal by design.
    out.line("skip: 3-7 NPU vendor arms: darwin has no /sys/class/accel")
    T:arm("2b darwin: npu=none:engine-absent", line:find("npu=none:engine-absent", 1, true) ~= nil, line)
    T:finish{}
end
if not fixture.makes_links() then
    out.line("skip: 3-7 NPU vendor arms: sysfs names its driver by a link, and this host makes none (Windows)")
    T:finish{}
end
T:arm("3 Intel-shaped sysfs: npu=intel-npu:engine-absent", line:find("npu=intel-npu:engine-absent", 1, true) ~= nil, line)
_, line = probe(intel, "ovms")
T:arm("4 and with ovms on PATH: npu=intel-npu:engine-ready", line:find("npu=intel-npu:engine-ready", 1, true) ~= nil, line)
_, line = probe(sysfs("xdna", "amdxdna"), "flm")
T:arm("5 AMD-shaped sysfs with flm on PATH: npu=xdna:engine-ready", line:find("npu=xdna:engine-ready", 1, true) ~= nil, line)
_, line = probe(sysfs("other", "some_gpu_driver"))
T:arm("6 an accel device on an unknown driver: npu=none:engine-absent", line:find("npu=none:engine-absent", 1, true) ~= nil, line)
_, line = probe(sysfs("empty", nil))
T:arm("7 no accel class: npu=none:engine-absent", line:find("npu=none:engine-absent", 1, true) ~= nil, line)

-- 8 LIVE, judged by this host's own sysfs.
local rl = proc.run{ argv = { "readlink", "/sys/class/accel/accel0/device/driver" }, timeout_ms = 5000 }
if rl.ok and text.trim(rl.stdout or ""):match("/amdxdna$") then
    local p = proc.run{ argv = { PLAN, "script", "run", PROBE }, cwd = ROOT, timeout_ms = 60000 }
    local l = text.trim(p.stdout or "")
    T:arm("8 LIVE: this host binds amdxdna and the real tier line says npu=xdna", l:find(" npu=xdna:", 1, true) ~= nil, l)
else
    out.line("skip: 8 LIVE: this host has no amdxdna-bound accel0")
end
T:finish{}
