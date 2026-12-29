#!/usr/bin/env -S tillandsias-plan script run
-- @trace spec:inference-container, order:392, order:2681-apqb, order:2656-qc8s
-- @env PATH TILLANDSIAS_NPU_SYSFS_ROOT
--
-- inference-tier-probe.lua — PORTED from inference-tier-probe.sh (2681-apqb):
-- classify this host's inference hardware tier, and (hybrid lane Y3) name its
-- NPU and whether an engine that can drive it is installed.
--
--   tillandsias-plan script run scripts/lua/inference-tier-probe.lua
--
-- Emits EXACTLY ONE line and exits 0:
--   ^tier:(gpu-cuda|gpu-rocm|metal|cpu) npu=(none|xdna|intel-npu):(engine-ready|engine-absent)$
-- The class token stays FIRST and unchanged (order 392): a reader that takes
-- the text before the first space still reads the old grammar. The tier class
-- is unchanged from the .sh: the installed `tillandsias --inference-tier` wins
-- when it answers in the grammar (the launch-authoritative detection), else
-- Darwin is metal, nvidia-smi must LIST a GPU, rocminfo must report a gfx
-- agent, and anything else is cpu. A tool merely existing is never enough.
--
-- NPU vendor: the kernel driver bound to each /sys/class/accel/accel* device —
-- amdxdna is xdna (AMD Ryzen AI), intel_vpu is intel-npu (Intel Core Ultra).
-- Any other or no accel device is none. Darwin is none (the Neural Engine is
-- not an accel device and no engine here targets it).
-- NPU engine: an executable on PATH that serves that NPU — FastFlowLM (`flm`)
-- for xdna, OpenVINO Model Server (`ovms`) for intel-npu (Lemonade has no Intel
-- NPU recipe; 2656-qc8s). The driver being loaded is not an engine: yoga has
-- amdxdna bound and nothing that runs a model on it.
--
-- TILLANDSIAS_NPU_SYSFS_ROOT (default /sys) lets a fixture present another
-- host's sysfs; nothing else reads it.

local function run(argv)
    local p = proc.run{ argv = argv, timeout_ms = 20000 }
    return p.ok and p.code == 0, p.stdout or ""
end

local function on_path(name)
    for d in (env.get("PATH") or ""):gmatch("[^:]+") do
        if run({ "test", "-x", d .. "/" .. name }) then return true end
    end
    return false
end

-- ── tier class (the .sh, unchanged) ─────────────────────────────────────────
local function tier_class()
    local ok, out = run({ "tillandsias", "--inference-tier" })
    local t = ok and text.trim(out) or ""
    for _, c in ipairs({ "gpu-cuda", "gpu-rocm", "metal", "cpu" }) do
        if t == "tier:" .. c then return c end
    end
    local _, os_name = run({ "uname", "-s" })
    if text.trim(os_name) == "Darwin" then return "metal" end
    local nv_ok, nv = run({ "nvidia-smi", "-L" })
    if nv_ok and text.trim(nv) ~= "" then return "gpu-cuda" end
    local ro_ok, ro = run({ "rocminfo" })
    if ro_ok and ro:find("gfx", 1, true) then return "gpu-rocm" end
    return "cpu"
end

-- ── NPU vendor and engine ───────────────────────────────────────────────────
local DRIVER_VENDOR = { amdxdna = "xdna", intel_vpu = "intel-npu" }
local VENDOR_ENGINE = { xdna = "flm", ["intel-npu"] = "ovms" }

local function npu_vendor(class)
    if class == "metal" then return "none" end
    local root = env.get("TILLANDSIAS_NPU_SYSFS_ROOT") or ""
    if root == "" then root = "/sys" end
    local ok, names = run({ "ls", root .. "/class/accel" })
    if not ok then return "none" end
    for _, n in ipairs(text.lines(names)) do
        if n:match("^accel%d+$") then
            local lok, link = run({ "readlink", root .. "/class/accel/" .. n .. "/device/driver" })
            local drv = lok and text.trim(link):match("([^/]+)$") or nil
            if drv and DRIVER_VENDOR[drv] then return DRIVER_VENDOR[drv] end
        end
    end
    return "none"
end

local class = tier_class()
local vendor = npu_vendor(class)
local engine = (VENDOR_ENGINE[vendor] and on_path(VENDOR_ENGINE[vendor])) and "engine-ready" or "engine-absent"
verdict.emit("tier:" .. class .. " npu=" .. vendor .. ":" .. engine, 0)
