-- lean-setup.lua — prepare the caches before a Lean program runs in the
-- tillandsias-lean sibling. Run by /usr/local/bin/tillandsias-lean, which then
-- execs the program itself. Exit 0 lets it run; any other code is the answer.
--
-- 1 The program must be one this image serves: lean, lake, elan, lean-lsp-mcp.
--   (Its front doors only: `lake env` runs anything; the container confines.)
--   Except under the SERVICE entry (tillandsias-lean-service, order 3043-bfsk):
--   the host runs it only for a project's committed [[services]] command,
--   which it read from the mirror and validated, so the command is admitted
--   whatever program it names, as an absolute path. The mode is set by that
--   entry alone; tillandsias-lean clears TILLANDSIAS_LEAN_ENTRY, so a one-shot
--   cannot open it, and no one-shot can run the service entry (step 1).
-- 2 ELAN_HOME is PER PROJECT (on the project cache). The image's pinned
--   toolchain is linked in; links whose target is gone (an image bump) are
--   removed, and a default naming a missing toolchain is reset. Toolchains are
--   never shared between projects: one project must not be able to replace
--   the `lean` that checks another's proofs.
-- 3 A Lean project's .lake (~7.7 GB with Mathlib, measured) is a link into
--   the project's durable cache: on the ~/src tmpfs it would fill RAM and be
--   lost with the forge. Made BEFORE `lake new`/`lake init` run, since those
--   fetch Mathlib in the same run.
-- 4 Before a command that unpacks Mathlib into a project that has none yet:
--   the project's own Mathlib download cache (never shared: .ltar files
--   are trusted by name) is trimmed to its cap, oldest first,
--   and the command is refused when the project cache lacks the room, or when
--   .lake is a real directory on the tmpfs.
--
-- Command lines are read the way lake reads them (doris review of #2570): a
-- leading `+<toolchain>`, options before or after the subcommand, `-d/--dir`
-- naming the project, templates `math` and `math-lax` with or without a
-- `.lean`/`.toml` suffix.
--
-- Refusals are one line on stderr, `refused:lean:<reason> remedy=<what to do>`,
-- exit 69 (EX_UNAVAILABLE), the shape of the forge's `flutter` front.
--
-- @trace spec:lean-forge-toolchain, order:2959-c7x8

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
local function mode(p) return lfs.symlinkattributes(p, "mode") end
local function is_dir(p) return lfs.attributes(p, "mode") == "directory" end
local function exists(p) return mode(p) ~= nil end
local function mkdir_p(p)
    local acc = p:sub(1, 1) == "/" and "" or "."
    for part in p:gmatch("[^/]+") do
        acc = acc .. "/" .. part
        if not is_dir(acc) then lfs.mkdir(acc) end
    end
    return is_dir(p)
end
local function read(p)
    local f = io.open(p, "r"); if not f then return nil end
    local s = f:read("a"); f:close(); return s
end

local SEED = env("TILLANDSIAS_LEAN_SEED", "/opt/elan")
local ELAN_HOME = env("ELAN_HOME", SEED)
local SRC = env("TILLANDSIAS_LEAN_SRC_ROOT", "/home/forge/src")
local LAKE_DIR = env("TILLANDSIAS_LEAN_LAKE_DIR", "")
local MATHLIB = env("MATHLIB_CACHE_DIR", "")
local CAP_GB = tonumber(env("TILLANDSIAS_LEAN_CACHE_CAP_GB", "5")) or 5
-- What one Mathlib project unpacks: 7.7 GB measured, rounded up.
local NEED_MIB = tonumber(env("TILLANDSIAS_LEAN_PROJECT_NEED_MIB", "8192")) or 8192

local prog = arg[1]
if env("TILLANDSIAS_LEAN_ENTRY", "") == "service" then
    if prog == nil or prog:sub(1, 1) ~= "/" then
        refuse("service-program:" .. tostring(prog),
            "a [[services]] command starts with an absolute path to the program")
    end
elseif not PROGRAMS[prog or ""] then
    refuse("program:" .. tostring(prog), "this image runs lean, lake, elan or lean-lsp-mcp")
end

-- 2: this project's elan home.
if ELAN_HOME ~= SEED then
    local tcs = ELAN_HOME .. "/toolchains"
    if not mkdir_p(tcs) then
        refuse("elan-home:" .. ELAN_HOME, "the project cache is not writable; run tillandsias-doctor")
    end
    for name in lfs.dir(tcs) do
        local p = tcs .. "/" .. name
        if name ~= "." and name ~= ".." and mode(p) == "link" and lfs.attributes(p) == nil then
            os.remove(p)
            say("removed " .. name .. ": its toolchain left with an older image; a project pinned to it downloads it again")
        end
    end
    for name in lfs.dir(SEED .. "/toolchains") do
        if name ~= "." and name ~= ".." and not exists(tcs .. "/" .. name) then
            lfs.link(SEED .. "/toolchains/" .. name, tcs .. "/" .. name, true)
        end
    end
    local tc = env("TILLANDSIAS_LEAN_DEFAULT_TOOLCHAIN", "")
    local settings = read(ELAN_HOME .. "/settings.toml") or ""
    local default = settings:match('default_toolchain%s*=%s*"([^"]+)"')
    local default_dir = default and default:gsub("/", "--"):gsub(":", "---")
    if tc ~= "" and (default == nil or not is_dir(tcs .. "/" .. default_dir)) then
        os.execute("elan default " .. q(tc) .. " >/dev/null 2>&1")
    end
end

-- Lake's command line: subcommand words, the -d/--dir project, flags dropped.
local VALUE_OPTS = { ["-d"] = "dir", ["--dir"] = "dir", ["-f"] = true, ["--file"] = true,
    ["-K"] = true, ["--packages"] = true, ["--jobs"] = true, ["-j"] = true }
local function lake_line(a)
    local words, dir = {}, nil
    if a[1] ~= "lake" then return words, dir end
    local i = 2
    if a[i] and a[i]:sub(1, 1) == "+" then i = i + 1 end
    while i <= #a do
        local w = a[i]
        local opt, val = w:match("^(%-%-?[%w-]+)=(.*)$")
        if VALUE_OPTS[w] then
            if VALUE_OPTS[w] == "dir" then dir = a[i + 1] end
            i = i + 2
        elseif opt then
            if VALUE_OPTS[opt] == "dir" then dir = val end
            i = i + 1
        elseif w == "--" then
            break
        elseif w:sub(1, 1) == "-" then
            i = i + 1
        else
            words[#words + 1] = w
            i = i + 1
        end
    end
    return words, dir
end

local function is_math_template(t)
    if t == nil then return false end
    local name = t:match("^(.-)%.%a+$") or t
    return name == "math" or name == "math-lax"
end

local function under_src(p) return p == SRC or p:sub(1, #SRC + 1) == SRC .. "/" end

local function project_root(dir)
    local d = dir
    while under_src(d) and d ~= SRC do
        if exists(d .. "/lean-toolchain") or exists(d .. "/lakefile.lean") or exists(d .. "/lakefile.toml") then
            return d
        end
        d = d:match("^(.*)/[^/]+$") or ""
    end
    return nil
end

local function uses_mathlib(root)
    for _, f in ipairs({ "lakefile.toml", "lakefile.lean", "lake-manifest.json" }) do
        local s = read(root .. "/" .. f)
        if s and s:lower():find("mathlib", 1, true) then return true end
    end
    return false
end

local cwd = lfs.currentdir() or ""
local words, dir = {}, nil
if prog == "lake" then words, dir = lake_line(arg) end
local base = cwd
if dir then base = dir:sub(1, 1) == "/" and dir or (cwd .. "/" .. dir) end
local sub = words[1]

-- The project this command acts on, and whether it will be a Mathlib one.
local root, creating_math = nil, false
if sub == "new" and words[2] and words[2]:match("^[%w_%-%.]+$") then
    root = base .. "/" .. words[2]
    creating_math = is_math_template(words[3])
elseif sub == "init" then
    root = base
    creating_math = is_math_template(words[3]) or is_math_template(words[2])
else
    root = project_root(base)
end

-- 3: .lake on the durable cache, made before lake runs.
local function link_lake(proj)
    if LAKE_DIR == "" or not under_src(proj) or proj == SRC then return end
    local l = proj .. "/.lake"
    local key = proj:sub(#SRC + 2):gsub("/", "__")
    local target = LAKE_DIR .. "/" .. key
    local m = mode(l)
    if m == nil then
        if not is_dir(proj) then lfs.mkdir(proj) end
        if not mkdir_p(target) then
            refuse("lake-dir:" .. target, "the project cache is not writable; run tillandsias-doctor")
        end
        lfs.link(target, l, true)
    elseif m == "directory" then
        say(proj .. "/.lake is a directory on the ~/src tmpfs (RAM, lost with the forge); move it with: mv "
            .. l .. " " .. target .. " && ln -s " .. target .. " " .. l)
    end
end

-- Every Lean project under ~/src, not only the one this command names
-- (3056-9scd): the lean-mcp front runs from the checkout root, and a
-- `lake serve` it starts never passes this front, so a project below the
-- root would get a real .lake on the tmpfs (macuahuitl 2026-12-22: fresh
-- clones and no Mathlib build, "Imports are out of date"). Three levels deep;
-- hidden directories and node_modules are skipped.
local function lean_projects(dir, depth, found)
    if depth < 0 then return found end
    if exists(dir .. "/lean-toolchain") or exists(dir .. "/lakefile.lean") or exists(dir .. "/lakefile.toml") then
        found[#found + 1] = dir
        return found
    end
    local ok, iter, state = pcall(lfs.dir, dir)
    if not ok then return found end
    for name in iter, state do
        if name:sub(1, 1) ~= "." and name ~= "node_modules" then
            local p = dir .. "/" .. name
            if mode(p) == "directory" then lean_projects(p, depth - 1, found) end
        end
    end
    return found
end

if root then link_lake(root) end
if LAKE_DIR ~= "" and is_dir(SRC) then
    for _, proj in ipairs(lean_projects(SRC, 3, {})) do
        if proj ~= root then link_lake(proj) end
    end
end
local lake = root and (root .. "/.lake")
local lake_mode = lake and mode(lake)

-- 4: before Mathlib is unpacked into a project that has none.
local function fetch_kind(w)
    if w[1] == "update" or w[1] == "build" or w[1] == "new" or w[1] == "init" then return true end
    return w[1] == "exe" and w[2] == "cache" and (w[3] == "get" or w[3] == "get!")
end

local function free_mib(d)
    local h = io.popen("df -Pk " .. q(d) .. " 2>/dev/null")
    local out = h and h:read("a") or ""
    if h then h:close() end
    local kb = out:match("\n%S+%s+%d+%s+%d+%s+(%d+)")
    return kb and math.floor(tonumber(kb) / 1024) or nil
end

local function trim_cache(d, cap_bytes)
    if not is_dir(d) then return end
    local files, total = {}, 0
    local function walk(p0)
        for name in lfs.dir(p0) do
            if name ~= "." and name ~= ".." then
                local p = p0 .. "/" .. name
                local a = lfs.symlinkattributes(p)
                if a and a.mode == "directory" then walk(p)
                elseif a and a.mode == "file" then
                    files[#files + 1] = { p = p, t = a.modification, s = a.size }
                    total = total + a.size
                end
            end
        end
    end
    walk(d)
    if total <= cap_bytes then return end
    table.sort(files, function(x, y) return x.t < y.t end)
    local freed = 0
    for _, f in ipairs(files) do
        if total - freed <= cap_bytes then break end
        if os.remove(f.p) then freed = freed + f.s end
    end
    say(string.format("trimmed this project's Mathlib download cache by %d MiB to its %d GB cap (oldest files first)",
        freed // (1024 * 1024), CAP_GB))
end

local wants_mathlib = creating_math or (root and uses_mathlib(root))
local unpacked = lake and is_dir(lake .. "/packages/mathlib/.lake/build")
if prog == "lake" and fetch_kind(words) and wants_mathlib and not unpacked then
    if lake_mode == "directory" and under_src(root) then
        refuse("lake-on-tmpfs:" .. lake,
            "Mathlib unpacks ~7.7 GB into .lake, which here is a directory on the ~/src RAM disk; move it as printed above, then retry")
    end
    if MATHLIB ~= "" then
        mkdir_p(MATHLIB)
        trim_cache(MATHLIB, CAP_GB * 1000 * 1000 * 1000)
    end
    local where = LAKE_DIR ~= "" and is_dir(LAKE_DIR) and LAKE_DIR or cwd
    local free = free_mib(where)
    if free and free < NEED_MIB then
        refuse(string.format("disk:%dMiB/%dMiB", free, NEED_MIB),
            "a Mathlib project unpacks ~7.7 GB into the project cache; delete unused project builds under "
            .. (LAKE_DIR ~= "" and LAKE_DIR or "~/.cache/tillandsias-project/lean/lake")
            .. "/ (rm -rf <name>, ~7.7 GB each), or free space on the host disk")
    end
end
os.exit(0)
