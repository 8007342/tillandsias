#!/usr/bin/env -S tillandsias-plan script run
-- @trace spec:secret-rotation, spec:proxy-container, order:791-swxt, order:1247-cam7, order:2623-f35p
-- @env PATH HOME TILLANDSIAS_CA_DIR
--
-- clamp-ca-material.lua — re-clamp CA material that a PRE-FIX binary created
-- world-readable (order 791-swxt, residue of 755-qcxh). Port of
-- scripts/clamp-ca-material.sh (shell-to-lua debt, 2623-f35p); its --selftest
-- is now scripts/lua/test-clamp-ca-material.lua.
--
-- WHY A HOST-SIDE SCRIPT AND NOT A CODE FIX: the heal lives in the tray binary,
-- and hosts run a published release that may predate it. A security fix that
-- changes how material is CREATED is only half done; the material already
-- created is the other half, and the binary that created it cannot repair it.
--
-- ORDER MATTERS. The directory is clamped BEFORE the keys: 0700 removes
-- traversal for other uids at once.
--
-- MODES ARE READ THROUGH SYMLINKS (2623-f35p). The keys are now symlinks into
-- $XDG_RUNTIME_DIR/tillandsias/keys. The .sh read the LINK's own mode (always
-- 777) while chmod acted on the TARGET, so on every such host --check was
-- permanently red and --fix reported `clamped:2` on every run while changing
-- nothing (measured on yoga 2026-12-06: targets 0600 under a 0700 dir). The
-- mode read here is the target's (stat -L), the same object chmod changes.
--
-- The .crt files are PUBLIC by design and are deliberately NOT clamped.
--
-- Output (exactly one stdout line; why/remedy on stderr):
--   ok:ca-material:(already-clamped|clamped:<n>|absent)            exit 0
--   violation:ca-material:<n> path(s) not owner-only under <dir>   exit 1  (--check)
--   violation:ca-material:cannot chmod <path>                       exit 1
--
-- Usage: tillandsias-plan script run scripts/lua/clamp-ca-material.lua -- [--check|--fix]

local PRIVATE = { "intermediate.key", "vault.key" }

local function first_line(s) return text.trim(((s or "") .. "\n"):match("^([^\n]*)\n")) end
local function stat_fmt(gnu, bsd, path)
    local r = proc.run{ argv = { "stat", "-L", "-c", gnu, path }, timeout_ms = 10000 }
    if r.code ~= 0 then r = proc.run{ argv = { "stat", "-L", "-f", bsd, path }, timeout_ms = 10000 } end
    if r.code ~= 0 then return nil end
    local v = first_line(r.stdout)
    return v ~= "" and v or nil
end
local function mode_of(p) return stat_fmt("%a", "%Lp", p) end
local function owner_of(p) return stat_fmt("%U", "%Su", p) or "unknown" end
local function exists(p, flag) return proc.run{ argv = { "test", flag, p }, timeout_ms = 10000 }.code == 0 end
local function whoami()
    local r = proc.run{ argv = { "id", "-un" }, timeout_ms = 10000 }
    return r.code == 0 and first_line(r.stdout) or "this uid"
end
local function afford(why, remedy) log.raw("  why: " .. why); log.raw("  remedy: " .. remedy) end

local function cannot_chmod(path, mode)
    afford("chmod " .. mode .. " " .. path .. " failed, and its owner is " .. owner_of(path) .. " while this runs as " .. whoami()
        .. "; only the owner (or root) can change its mode, and until then CA private material stays readable beyond its owner",
        "if a container uid owns it (rootless podman maps them), run podman unshare chmod " .. mode .. " " .. path
        .. "; if another host user owns it, run chmod " .. mode .. " " .. path .. " as that user; then re-run "
        .. "tillandsias-plan script run scripts/lua/clamp-ca-material.lua")
    verdict.emit("violation:ca-material:cannot chmod " .. path, 1)
end

-- 0 changed, 2 already, or cannot_chmod (which exits).
local function clamp(path, want)
    local m = mode_of(path)
    if m == want then return 2 end
    if not m or proc.run{ argv = { "chmod", want, path }, timeout_ms = 10000 }.code ~= 0 then cannot_chmod(path, want) end
    return 0
end

local function ca_dir()
    local d = env.get("TILLANDSIAS_CA_DIR") or ""
    if d ~= "" then return d end
    local manifest = "images/default/ca-path.txt"
    local ok, body = pcall(fs.read, manifest)
    if not ok or not body then verdict.could_not_run("ca-material", "manifest-unreadable:" .. manifest) end
    for _, line in ipairs(text.lines(body)) do
        local t = text.trim(line)
        if t ~= "" and t:sub(1, 1) ~= "#" then
            return (t:gsub("%s", ""):gsub("%${HOME}", function() return env.get("HOME") or "" end)) .. "/ca"
        end
    end
    verdict.could_not_run("ca-material", "manifest-empty:" .. manifest)
end

local MODE = arg[1] or "--fix"
if MODE ~= "--check" and MODE ~= "--fix" and MODE ~= "fix" then
    verdict.emit("refused:ca-material:usage:" .. MODE .. " — [--check|--fix]", 2)
end
local dir = ca_dir()
if not exists(dir, "-d") then verdict.emit("ok:ca-material:absent", 0) end

if MODE == "--check" then
    local offenders = 0
    if mode_of(dir) ~= "700" then offenders = offenders + 1 end
    for _, n in ipairs(PRIVATE) do
        local p = dir .. "/" .. n
        if exists(p, "-f") and mode_of(p) ~= "600" then offenders = offenders + 1 end
    end
    if offenders > 0 then
        afford("the CA directory must be 0700 and its private keys 0600, or another local uid can read a key and mint certificates the enclave trusts (755-qcxh)",
            "run tillandsias-plan script run scripts/lua/clamp-ca-material.lua (without --check) to clamp them, then re-run with --check")
        verdict.emit("violation:ca-material:" .. offenders .. " path(s) not owner-only under " .. dir, 1)
    end
    verdict.emit("ok:ca-material:already-clamped", 0)
end

-- Directory FIRST — see the header.
local changed = 0
if clamp(dir, "700") == 0 then changed = changed + 1 end
for _, n in ipairs(PRIVATE) do
    local p = dir .. "/" .. n
    if exists(p, "-f") and clamp(p, "600") == 0 then changed = changed + 1 end
end
if changed > 0 then verdict.emit("ok:ca-material:clamped:" .. changed, 0) end
verdict.emit("ok:ca-material:already-clamped", 0)
