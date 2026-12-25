#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2679-v7nr
-- @env TILLANDSIAS_PODMAN_BIN
--
-- tillandsias-substrate-reset.lua — the destructive smoke's §2 wipe, scoped to
-- what Tillandsias OWNS in the rootless podman store.
--
-- WHY: §2 ran `podman system reset --force`, which empties the user's whole
-- store. On v56.12.6.1 (linux memo, 2026-12-07) that took the host's cargo
-- toolbox `tillandsias-builder` with it. Operator ruling: the smoke wipes
-- Tillandsias' substrate, not the host's dev environment.
--
-- OWNERSHIP (an object is Tillandsias' when ANY of these holds):
--   containers  name starts `tillandsias-`, or a label key starts `tillandsias.`
--               or `io.tillandsias.`
--   images      a name `localhost/tillandsias-*`, or such a label
--   volumes     name starts `tillandsias-`, or such a label (anonymous volumes
--               go with their container: `rm -f -v`)
--   networks    name starts `tillandsias-`
--   secrets     name starts `tillandsias-`
-- NEVER, overriding all of the above: a container labelled
-- `com.github.containers.toolbox` (toolbox names it, e.g. tillandsias-builder,
-- and the prefix alone would claim it), nor an image such a container runs.
--
-- Usage:
--   tillandsias-plan script run scripts/lua/tillandsias-substrate-reset.lua -- --dry-run
--   tillandsias-plan script run scripts/lua/tillandsias-substrate-reset.lua -- --apply
--   tillandsias-plan script run scripts/lua/tillandsias-substrate-reset.lua -- --verify
-- --dry-run prints `would-remove <kind> <name>` and `keep <kind> <name> <why>`
-- lines and touches nothing. --apply removes. --verify refuses (exit 1) while any
-- owned object remains, which is §2's post-check in place of "the store is empty".
--
-- Verdicts:
--   ok:substrate-reset:dry-run:planned=<n>:kept-toolbox=<k>      exit 0
--   ok:substrate-reset:applied:removed=<n>:kept-toolbox=<k>      exit 0
--   ok:substrate-reset:verify:clean:kept-toolbox=<k>             exit 0
--   violation:substrate-reset:verify:remaining=<n>               exit 1
--   refused:substrate-reset:apply:failed=<n>                     exit 1
--   could-not-run:substrate-reset:<why>                          exit 3

local NAME = "substrate-reset"
local PODMAN = env.get("TILLANDSIAS_PODMAN_BIN") or ""
if PODMAN == "" then PODMAN = "podman" end
local TOOLBOX = "com.github.containers.toolbox"

local mode = arg and arg[1] or ""
if mode ~= "--dry-run" and mode ~= "--apply" and mode ~= "--verify" then
    verdict.emit("could-not-run:" .. NAME .. ":usage:--dry-run|--apply|--verify", 3)
end

local function podman(args)
    local argv = { PODMAN }
    for _, a in ipairs(args) do argv[#argv + 1] = a end
    return proc.run({ argv = argv, timeout_ms = 300000 })
end

local function list(args)
    local r = podman(args)
    if r.code ~= 0 then
        verdict.emit("could-not-run:" .. NAME .. ":podman-" .. args[1] .. "-failed", 3, r.stderr)
    end
    local out = r.stdout or ""
    if out:match("^%s*$") or out:match("^%s*null%s*$") then return {} end
    local ok, v = pcall(json.parse, out)
    if not ok or type(v) ~= "table" then
        verdict.emit("could-not-run:" .. NAME .. ":podman-" .. args[1] .. "-unparsable", 3)
    end
    return v
end

local function starts(s, p) return type(s) == "string" and s:sub(1, #p) == p end
local function owned_labels(labels)
    if type(labels) ~= "table" then return false end
    for k, _ in pairs(labels) do
        if starts(k, "tillandsias.") or starts(k, "io.tillandsias.") then return true end
    end
    return false
end
local function first_name(c)
    if type(c.Names) == "table" then return c.Names[1] or c.Id end
    return c.Names or c.Name or c.Id
end

local plan, keeps = {}, {}
local function want(kind, id, name) plan[#plan + 1] = { kind = kind, id = id, name = name } end

-- containers
local kept_images = {}
for _, c in ipairs(list({ "ps", "-a", "--format", "json" })) do
    local name = first_name(c) or "?"
    local labels = c.Labels
    if type(labels) == "table" and labels[TOOLBOX] ~= nil then
        keeps[#keeps + 1] = "keep container " .. name .. " toolbox-label"
        if c.ImageID then kept_images[c.ImageID] = true end
    elseif starts(name, "tillandsias-") or owned_labels(labels) then
        want("container", c.Id or name, name)
    end
end

-- images
for _, im in ipairs(list({ "images", "--format", "json" })) do
    local names = type(im.Names) == "table" and im.Names or {}
    local mine = owned_labels(im.Labels)
    for _, n in ipairs(names) do if starts(n, "localhost/tillandsias-") then mine = true end end
    local id = im.Id or im.ID or "?"
    local label = names[1] or id
    if mine and kept_images[id] then
        keeps[#keeps + 1] = "keep image " .. label .. " used-by-toolbox"
    elseif mine then
        want("image", id, label)
    end
end

-- volumes, networks, secrets
for _, v in ipairs(list({ "volume", "ls", "--format", "json" })) do
    if starts(v.Name, "tillandsias-") or owned_labels(v.Labels) then want("volume", v.Name, v.Name) end
end
for _, n in ipairs(list({ "network", "ls", "--format", "json" })) do
    local nm = n.Name or n.name
    if starts(nm, "tillandsias-") then want("network", nm, nm) end
end
for _, s in ipairs(list({ "secret", "ls", "--format", "json" })) do
    local nm = s.Name or (type(s.Spec) == "table" and s.Spec.Name) or nil
    if starts(nm, "tillandsias-") then want("secret", nm, nm) end
end

for _, k in ipairs(keeps) do print(k) end

if mode == "--dry-run" then
    for _, p in ipairs(plan) do print("would-remove " .. p.kind .. " " .. p.name) end
    verdict.emit(string.format("ok:%s:dry-run:planned=%d:kept-toolbox=%d", NAME, #plan, #keeps), 0)
end

if mode == "--verify" then
    for _, p in ipairs(plan) do print("remaining " .. p.kind .. " " .. p.name) end
    if #plan > 0 then
        verdict.emit(string.format("violation:%s:verify:remaining=%d", NAME, #plan), 1)
    end
    verdict.emit(string.format("ok:%s:verify:clean:kept-toolbox=%d", NAME, #keeps), 0)
end

-- --apply: containers first (they hold images, volumes and networks), then the rest.
local RM = {
    container = { "rm", "-f", "-v" },
    image = { "rmi", "-f" },
    volume = { "volume", "rm", "-f" },
    network = { "network", "rm", "-f" },
    secret = { "secret", "rm" },
}
local failed, removed = 0, 0
for _, kind in ipairs({ "container", "image", "volume", "network", "secret" }) do
    for _, p in ipairs(plan) do
        if p.kind == kind then
            local args = {}
            for _, a in ipairs(RM[kind]) do args[#args + 1] = a end
            args[#args + 1] = p.id
            local r = podman(args)
            -- an image or anonymous volume already taken by its container is not a failure
            if r.code == 0 or (r.stderr or ""):match("no such") or (r.stderr or ""):match("not known") then
                removed = removed + 1
                print("removed " .. kind .. " " .. p.name)
            else
                failed = failed + 1
                print("failed " .. kind .. " " .. p.name .. ": " .. (r.stderr or ""):gsub("%s+$", ""))
            end
        end
    end
end
if failed > 0 then
    verdict.emit(string.format("refused:%s:apply:failed=%d", NAME, failed), 1)
end
verdict.emit(string.format("ok:%s:applied:removed=%d:kept-toolbox=%d", NAME, removed, #keeps), 0)
