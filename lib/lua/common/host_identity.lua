-- @trace order:851-gpb5, order:1257-jxu9, order:2895-csx4
--
-- host_identity.lua — ONE deterministic, unique, meaningful host slug. Ported
-- from scripts/derive-host-identity.sh. Command line: scripts/lua/derive-host-identity.lua.
--
-- GRAMMAR:  <osgroup>-<cpu>-<accel>-<hostname>
--   e.g.    silverblue-ryzen7-amd+nvidia-thinkpad
--           linux-xeon-nvidia-macuahuitl
--           macos-m5-apple-airbook
--
-- UNIQUENESS is the hostname's alone (operator, 2026-08-22); the rest is
-- descriptive, so a roster is readable. The slug is the default work seed and
-- names the tracked per-host accuracy file: changing what a host derives
-- renames that host.
--
-- DEGRADES, NEVER GUESSES. A component that cannot be established is `unknown`:
-- a wrong tier silently mis-routes work.
--
-- TILLANDSIAS_HOST_KIND and TILLANDSIAS_ACCEL_DEV_ROOT are read when the calling
-- script declares them in its @env, and count as unset when it does not.

local M = {}

local function declared_env(k)
    local ok, v = pcall(env.get, k)
    return ok and v or ""
end
local function run(...)
    local r = proc.run{ argv = { ... }, timeout_ms = 60000 }
    return r.stdout or "", r.status == "exited" and r.code == 0
end
local function first_line(s) return s:match("^[^\n]*") or "" end
local function has(s, sub) return s:find(sub, 1, true) ~= nil end
local function kernel() return first_line((run("uname", "-s"))) end

function M.os_group()
    local k = kernel()
    if k == "Darwin" then return "macos" end
    if k:find("^MINGW") or k:find("^MSYS") or k:find("^CYGWIN") then return "windows" end
    if k ~= "Linux" then return "unknown" end
    -- A forge container is its own group: it is ephemeral and must never be
    -- confused with the durable host it runs on.
    if declared_env("TILLANDSIAS_HOST_KIND") == "forge" then return "forge" end
    -- Immutable Linux. The markers disagree in the wild, so any one is enough.
    if select(2, run("test", "-f", "/run/ostree-booted")) then return "silverblue" end
    if proc.run{ argv = { "rpm-ostree", "--version" }, timeout_ms = 60000 }.status ~= "spawn_failed" then return "silverblue" end
    local variant = ("\n" .. (run("cat", "/etc/os-release"))):match("\nVARIANT_ID=([^\n]*)") or ""
    for _, v in ipairs{ "silverblue", "kinoite", "sericea", "onyx" } do
        if variant:sub(1, #v) == v then return "silverblue" end
    end
    return "linux"
end

-- Ordered: the first match wins. Each entry's words must appear in order.
local CPUS = {
    { "threadripper", "Threadripper" },
    { "ryzen9", "Ryzen 9" }, { "ryzen7", "Ryzen 7" }, { "ryzen5", "Ryzen 5" }, { "ryzen3", "Ryzen 3" },
    { "xeon", "Xeon" },
    { "i9", "Core", "i9" }, { "i7", "Core", "i7" }, { "i5", "Core", "i5" }, { "i3", "Core", "i3" },
    { "core-ultra", "Core", "Ultra" },
    { "lowpower", "Celeron" }, { "lowpower", "Pentium" }, { "lowpower", "N100" }, { "lowpower", "N95" },
}
function M.cpu_of(model)
    if has(model, "Apple M") then return "m" .. (model:match(".*Apple M(%d*)") or "") end
    for _, c in ipairs(CPUS) do
        local at = 1
        for i = 2, #c do
            local _, e = model:find(c[i], at, true)
            at = e and e + 1
            if not at then break end
        end
        if at then return c[1] end
    end
    return "unknown"
end
function M.cpu()
    -- ASK uname; do not infer the OS from /proc/cpuinfo existing (2026-08-23:
    -- that order made the Darwin branch unreachable on Linux under a stub).
    if kernel() == "Darwin" then return M.cpu_of(first_line((run("sysctl", "-n", "machdep.cpu.brand_string")))) end
    return M.cpu_of(("\n" .. (run("cat", "/proc/cpuinfo"))):match("\nmodel name%s*: ([^\n]*)") or "")
end

-- A SET, sorted, so the token does not depend on probe order. Vendor level: it
-- names what the host HAS, not whether it is usable (that is 808-7yrd's matrix).
function M.accel()
    local set = {}
    if select(2, run("nvidia-smi", "-L")) then set.nvidia = true end
    -- PARSE THE CLASS FIELD, never match the whole lspci line:
    --   "VGA compatible controller"   contains  ati   (comp-ATI-ble) -> false AMD
    --   "Non-VGA unclassified device" contains  vga                  -> false GPU
    for _, l in ipairs(text.lines((run("lspci", "-mm")))) do
        local class, vendor = l:match('^[^"]*"([^"]*)"[^"]*"([^"]*)"')
        if class == "VGA compatible controller" or class == "3D controller" or class == "Display controller" then
            vendor = vendor:lower()
            if has(vendor, "nvidia") then set.nvidia = true end
            if has(vendor, "advanced micro devices") or has(vendor, "amd") or has(vendor, "ati technologies") then set.amd = true end
            if has(vendor, "intel") then set.intel = true end
        end
    end
    -- NPU: /dev/accel/accelN is vendor-neutral (AMD XDNA and Intel AI Boost), so
    -- this says an NPU is present, not whose. The root is overridable for the
    -- fixture only: a device path cannot be shadowed through PATH.
    local root = declared_env("TILLANDSIAS_ACCEL_DEV_ROOT")
    if root == "" then root = "/dev/accel" end
    for _, n in ipairs(text.lines((run("ls", "-1", root)))) do
        if n:find("^accel") then set.npu = true end
    end
    if kernel() == "Darwin" then set.apple = true end
    local names = {}
    for n in pairs(set) do names[#names + 1] = n end
    if #names == 0 then return "none" end
    table.sort(names)
    return table.concat(names, "+")
end

-- Short form only: a FQDN embeds a network location, and a host that moves desks
-- must not become a different worker. Then a slug: lower case, every run of
-- anything else one `-`, trimmed.
function M.hostname()
    local h = text.trim((run("hostname", "-s")))
    if h == "" then h = first_line((run("uname", "-n"))):match("^[^.]*") end
    if h == "" then h = first_line((run("cat", "/etc/hostname"))):match("^[^.]*") end
    if h == "" then return "unknown" end
    return (h:lower():gsub("[^a-z0-9]+", "-"):gsub("^%-+", ""):gsub("%-+$", ""))
end

function M.slug()
    return table.concat({ M.os_group(), M.cpu(), M.accel(), M.hostname() }, "-")
end

return M
