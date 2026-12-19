-- lean-setup.lua — prepare the caches before a Lean program runs in the
-- tillandsias-lean sibling. Run by /usr/local/bin/tillandsias-lean, which then
-- execs the program itself. Exit 0 lets it run; any other code is the answer.
--
-- 1 The program must be one this image serves: lean, lake, elan, lean-lsp-mcp.
-- 2 ELAN_HOME (the shared per-user cache) gets the image's pinned toolchain
--   linked in, so a project on that toolchain downloads nothing and a project
--   on another one installs it there once, for every project.
-- 3 A Lean project's .lake (~7.3 GB with Mathlib, measured) is redirected to
--   the project's durable cache: on the ~/src tmpfs it would fill RAM and be
--   lost with the forge. A symlink, so the forge sees the same files.
-- 4 Before a Mathlib cache fetch (`lake exe cache get`, `lake update`): the
--   shared Mathlib cache is trimmed to its cap (oldest files first), and the
--   fetch is refused when the project cache lacks room to unpack it.
--
-- Refusals are one line on stderr, `refused:lean:<reason> remedy=<what to do>`,
-- exit 69 (EX_UNAVAILABLE), the shape of the forge's `flutter` front.
--
-- @trace spec:formal-model-verification, order:2959-c7x8

local lfs = require "lfs"

local UNAVAILABLE = 69
local PROGRAMS = { lean = true, lake = true, elan = true, ["lean-lsp-mcp"] = true }

local function env(n, d) local v = os.getenv(n); if v == nil or v == "" then return d end return v end
local function q(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end
local function say(msg) io.stderr:write("lean (tillandsias): " .. msg .. "\n"); io.stderr:flush() end
local function refuse(reason, remedy)
    io.stderr:write("refused:lean:" .. reason .. " remedy=" .. remedy .. "\n")
    os.exit(UNAVAILABLE)
end
local function is_dir(p) return lfs.attributes(p, "mode") == "directory" end
local function exists(p) return lfs.symlinkattributes(p, "mode") ~= nil end
local function mkdir_p(p)
    local acc = p:sub(1, 1) == "/" and "" or "."
    for part in p:gmatch("[^/]+") do
        acc = acc .. "/" .. part
        if not is_dir(acc) then lfs.mkdir(acc) end
    end
    return is_dir(p)
end

local SEED = env("TILLANDSIAS_LEAN_SEED", "/opt/elan")
local ELAN_HOME = env("ELAN_HOME", SEED)
local SRC = env("TILLANDSIAS_LEAN_SRC_ROOT", "/home/forge/src")
local LAKE_DIR = env("TILLANDSIAS_LEAN_LAKE_DIR", "")
local MATHLIB = env("MATHLIB_CACHE_DIR", "")
local CAP_GB = tonumber(env("TILLANDSIAS_LEAN_CACHE_CAP_GB", "20")) or 20
-- What one Mathlib project unpacks: 7.3 GB measured, rounded up.
local NEED_MIB = tonumber(env("TILLANDSIAS_LEAN_PROJECT_NEED_MIB", "8192")) or 8192

local prog = arg[1]
if not PROGRAMS[prog or ""] then
    refuse("program:" .. tostring(prog), "this image runs lean, lake, elan or lean-lsp-mcp")
end

-- 2: the shared elan home.
if ELAN_HOME ~= SEED then
    if not mkdir_p(ELAN_HOME .. "/toolchains") then
        refuse("elan-home:" .. ELAN_HOME, "the shared Lean cache is not writable; run tillandsias-doctor")
    end
    for name in lfs.dir(SEED .. "/toolchains") do
        if name ~= "." and name ~= ".." and not exists(ELAN_HOME .. "/toolchains/" .. name) then
            lfs.link(SEED .. "/toolchains/" .. name, ELAN_HOME .. "/toolchains/" .. name, true)
        end
    end
    if not exists(ELAN_HOME .. "/settings.toml") then
        local tc = env("TILLANDSIAS_LEAN_DEFAULT_TOOLCHAIN", "")
        if tc ~= "" then os.execute("elan default " .. q(tc) .. " >/dev/null 2>&1") end
    end
end

-- 3: the project's .lake on the durable cache.
local function project_root(dir)
    local d = dir
    while d:sub(1, #SRC + 1) == SRC .. "/" do
        if exists(d .. "/lean-toolchain") then return d end
        d = d:match("^(.*)/[^/]+$") or ""
    end
    return nil
end

-- The words of a lake command line, flags dropped.
local function lake_words(a)
    local words = {}
    if a[1] ~= "lake" then return words end
    for i = 2, #a do if a[i]:sub(1, 1) ~= "-" then words[#words + 1] = a[i] end end
    return words
end

local cwd = lfs.currentdir() or ""
local root = project_root(cwd)
-- `lake new <name> math` and `lake init` fetch Mathlib in the same run that
-- creates the project (measured: 90 s, 7 GB, all into .lake), so the link
-- must exist BEFORE they run. Lake accepts an existing directory and keeps
-- an existing .lake link (measured 2026-12-19, lake 4.37.1).
local words = lake_words(arg)
local in_src = cwd == SRC or cwd:sub(1, #SRC + 1) == SRC .. "/"
if not root and in_src then
    if words[1] == "new" and words[2] and words[2]:match("^[%w_%-]+$") then
        root = cwd .. "/" .. words[2]
        if not exists(root) then lfs.mkdir(root) end
    elseif words[1] == "init" then
        root = cwd
    end
end
if root and LAKE_DIR ~= "" and root ~= SRC then
    local lake = root .. "/.lake"
    local key = root:sub(#SRC + 2):gsub("/", "__")
    local target = LAKE_DIR .. "/" .. key
    local mode = lfs.symlinkattributes(lake, "mode")
    if mode == nil then
        if not mkdir_p(target) then
            refuse("lake-dir:" .. target, "the project cache is not writable; run tillandsias-doctor")
        end
        lfs.link(target, lake, true)
    elseif mode == "directory" then
        say(root .. "/.lake is a directory on the ~/src tmpfs (RAM, lost with the forge); move it with: mv "
            .. lake .. " " .. target .. " && ln -s " .. target .. " " .. lake)
    end
end

-- 4: before a Mathlib cache fetch.
-- A Mathlib project created by `lake new <name> math` fetches the cache too.
local function fetches_cache(w)
    if w[1] == "update" then return true end
    if w[1] == "new" or w[1] == "init" then return w[3] == "math" or w[2] == "math" end
    return w[1] == "exe" and w[2] == "cache" and w[3] == "get"
end

local function free_mib(dir)
    local h = io.popen("df -Pk " .. q(dir) .. " 2>/dev/null")
    local out = h and h:read("a") or ""
    if h then h:close() end
    local kb = out:match("\n%S+%s+%d+%s+%d+%s+(%d+)")
    return kb and math.floor(tonumber(kb) / 1024) or nil
end

local function trim_cache(dir, cap_bytes)
    if not is_dir(dir) then return end
    local files, total = {}, 0
    local function walk(d)
        for name in lfs.dir(d) do
            if name ~= "." and name ~= ".." then
                local p = d .. "/" .. name
                local a = lfs.symlinkattributes(p)
                if a and a.mode == "directory" then walk(p)
                elseif a and a.mode == "file" then
                    files[#files + 1] = { p = p, t = a.modification, s = a.size }
                    total = total + a.size
                end
            end
        end
    end
    walk(dir)
    if total <= cap_bytes then return end
    table.sort(files, function(x, y) return x.t < y.t end)
    local freed = 0
    for _, f in ipairs(files) do
        if total - freed <= cap_bytes then break end
        if os.remove(f.p) then freed = freed + f.s end
    end
    say(string.format("trimmed the shared Mathlib cache by %d MiB to its %d GB cap (oldest files first)",
        freed // (1024 * 1024), CAP_GB))
end

if fetches_cache(words) then
    if MATHLIB ~= "" then
        mkdir_p(MATHLIB)
        trim_cache(MATHLIB, CAP_GB * 1000 * 1000 * 1000)
    end
    local where = (root and LAKE_DIR ~= "") and LAKE_DIR or cwd
    local free = free_mib(where)
    if free and free < NEED_MIB then
        refuse(string.format("disk:%dMiB/%dMiB", free, NEED_MIB),
            "a Mathlib project unpacks ~7.3 GB into its cache; free space on the host, or remove an old project's cache with tillandsias-cache")
    end
end
os.exit(0)
