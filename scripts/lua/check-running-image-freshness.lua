#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME XDG_RUNTIME_DIR CONTAINER_HOST
-- @trace spec:git-mirror-service, spec:user-runtime-lifecycle, spec:litmus-framework, order:422, order:2669-gp3e
--
-- check-running-image-freshness.lua — detect running containers whose image is
-- OLDER than the image sources in this checkout. PORTED from
-- scripts/check-running-image-freshness.sh (shell-to-lua debt); its history is in
-- `git log -p -- scripts/check-running-image-freshness.sh`.
--
-- WHY (order 422). Three times a fix shipped, its litmus went green, and hours
-- went into the defect it had already fixed, because the RUNNING container still
-- served a pre-fix image (301->302, 369->384, 414->422; the last cost a mirror
-- that lost push an hour into every forge session).
--
-- The build engine tags every image with a content hash of its sources
-- (scripts/hash-image-sources.sh), so "is the running container current?" is
-- "does its image carry the tag equal to the current source hash?": no
-- timestamps, no heuristics.
--
-- THREE STATES, and STALE only on positive evidence (corrected 2026-07-19):
--   current        the canonical localhost/tillandsias-<img>:<hash> tag is on the image
--   STALE          the image carries SOME 64-hex source-hash tag, not the expected one
--   INDETERMINATE  only an io.tillandsias.image.source-digest label (the Rust
--                  image_builder's identity, which shell and Lua cannot recompute),
--                  or no identity at all (tags pruned by a later build). Absence
--                  of evidence is not evidence of drift.
--
-- Usage: tillandsias-plan script run scripts/lua/check-running-image-freshness.lua --
--          [--require-running] [--strict] [--name NAME] [image ...]
--   image              short name (git, vault, ...); default every images/*/ with a Containerfile
--   --require-running  no running container for an image is a failure (e2e lanes)
--   --name NAME        only the container named exactly NAME (a fixture scopes it, 2093-post)
--   --strict           an INDETERMINATE identity fails (exit 3)
--
-- Per container, one line: `ok: <c> runs current ...`, `FAIL: <c> runs a STALE ...`
-- (with running/expected/fix lines), or `indeterminate: <c> ...`. Then:
--   PASS: running image freshness (checked N container(s), I indeterminate, skipped S image(s) with none running)
--   ok:running-image-freshness:checked=N indeterminate=I skipped=S                     exit 0
--   violation:running-image-freshness:drift — ...                                     exit 1
--   refused:running-image-freshness:usage:<what>                                       exit 2
--   violation:running-image-freshness:indeterminate-strict:<n>                         exit 3

local NAME = "running-image-freshness"
local function usage(what)
    log.raw("Usage: check-running-image-freshness.lua [--require-running] [--strict] [--name NAME] [image ...]")
    log.raw("  why: " .. what)
    log.raw("  remedy: name images by their images/<dir> short name and use only the flags above")
    verdict.emit("refused:" .. NAME .. ":usage:" .. what, 2)
end

local require_running, strict, only_name = false, false, ""
local images = {}
local argv = arg or {}
local i = 1
while i <= #argv do
    local a = argv[i]
    if a == "--require-running" then require_running = true
    elseif a == "--strict" then strict = true
    elseif a == "--name" then
        if argv[i + 1] == nil then usage("--name-needs-a-value") end
        only_name = argv[i + 1]; i = i + 1
    elseif a == "-h" or a == "--help" then usage("help")
    elseif a:sub(1, 1) == "-" then usage("unknown-flag:" .. a)
    else images[#images + 1] = a end
    i = i + 1
end

local ROOT = require("common.fixture").repo_root()
local E = { PATH = env.get("PATH"), HOME = env.get("HOME"), XDG_RUNTIME_DIR = env.get("XDG_RUNTIME_DIR"),
    CONTAINER_HOST = env.get("CONTAINER_HOST") }
local function run(a, ms) return proc.run{ argv = a, env = E, timeout_ms = ms or 60000 } end
local function podman(...) return run({ "podman", ... }) end

if run({ "podman", "--version" }).status ~= "exited" then usage("podman-not-found") end
local HASH = ROOT .. "/scripts/hash-image-sources.sh"
if run({ "test", "-x", HASH }).code ~= 0 then usage("missing-hash-image-sources.sh") end

if #images == 0 then
    local names = {}
    -- fs.list answers files only, so the directories come from ls.
    for n in ((run({ "ls", "-1", ROOT .. "/images" }).stdout or "") .. "\n"):gmatch("([^\n]*)\n") do
        if n ~= "" and fs.exists("images/" .. n .. "/Containerfile") then names[#names + 1] = n end
    end
    table.sort(names)
    images = names
end

local function esc(s) return (s:gsub("[%^%$%(%)%%%.%[%]%*%+%-%?]", "%%%0")) end
local function words(s) local t = {}; for w in (s or ""):gmatch("%S+") do t[#t + 1] = w end; return t end
local function hash_tag(tag, image)
    local h = tag:match("tillandsias%-" .. esc(image) .. ":(%x+)$")
    return h ~= nil and #h == 64 and not h:find("[A-F]")
end

local ps = podman("ps", "--format", "{{.Names}}\t{{.Image}}")
local rows = {}
for line in ((ps.stdout or "") .. "\n"):gmatch("([^\n]*)\n") do
    local n, img = line:match("^([^\t]*)\t(.*)$")
    if n then rows[#rows + 1] = { name = n, image = img } end
end

local drifted, checked, skipped, indeterminate = false, 0, 0, 0
for _, image in ipairs(images) do
    if not fs.exists("images/" .. image) then usage("no-such-image-dir:images/" .. image) end
    local h = run({ HASH, image, ROOT .. "/images/" .. image, ROOT })
    local expected = text.trim(h.stdout or "")
    if h.code ~= 0 or expected == "" then usage("cannot-hash-sources:" .. image) end

    -- Every container whose image repository is this image, whatever its tag.
    local repo = "tillandsias-" .. image .. ":"
    local containers = {}
    for _, r in ipairs(rows) do
        local at = r.image:find(repo, 1, true)
        if at and (at == 1 or r.image:sub(at - 1, at - 1) == "/") and (only_name == "" or r.name == only_name) then
            containers[#containers + 1] = r.name
        end
    end

    if #containers == 0 then
        if require_running then
            log.raw("FAIL: no running container for tillandsias-" .. image .. " (--require-running)")
            drifted = true
        else
            skipped = skipped + 1
        end
    end

    for _, c in ipairs(containers) do
        checked = checked + 1
        local id = text.trim(podman("inspect", "-f", "{{.Image}}", c).stdout or "")
        if id == "" then
            log.raw("FAIL: cannot resolve image id for container " .. c)
            drifted = true
        else
            local tags = words(podman("inspect", "-f", "{{range .RepoTags}}{{.}} {{end}}", id).stdout)
            local digest = text.trim(podman("inspect", "-f", '{{index .Labels "io.tillandsias.image.source-digest"}}', id).stdout or "")
            local current, stale_tag, any_tag = false, nil, nil
            for _, t in ipairs(tags) do
                if t == "localhost/tillandsias-" .. image .. ":" .. expected then current = true end
                if not stale_tag and hash_tag(t, image) then stale_tag = t end
                if not any_tag and t:find(repo, 1, true) then any_tag = t end
            end
            if current then
                -- Positive evidence of currency on the exact image this container runs.
                out.line("ok: " .. c .. " runs current tillandsias-" .. image .. " (" .. expected:sub(1, 12) .. ")")
            elseif stale_tag then
                -- Some canonical hash tag, not the expected one: positive evidence of
                -- drift, which takes precedence over an inherited source-digest label.
                log.raw("FAIL: " .. c .. " runs a STALE tillandsias-" .. image .. " image")
                log.raw("      running:  " .. stale_tag)
                log.raw("      expected: localhost/tillandsias-" .. image .. ":" .. expected)
                log.raw("      fix:      ./build-" .. image .. ".sh && relaunch the container")
                drifted = true
            elseif digest ~= "" and digest ~= "<no value>" then
                out.line("indeterminate: " .. c .. " carries a source-digest label (" .. digest:sub(1, 19) .. "…);")
                out.line("               freshness for this image is owned by tillandsias-core::image_builder.")
                indeterminate = indeterminate + 1
            else
                out.line("indeterminate: " .. c .. " carries neither a canonical source-hash tag nor a")
                out.line("               source-digest label (running: " .. (any_tag or ("<untagged> " .. id)) .. ");")
                out.line("               cannot prove current or stale. Rebuild to establish identity.")
                indeterminate = indeterminate + 1
            end
        end
    end
end

if drifted then
    log.raw("  why: a running container's image is older than this checkout's image sources")
    log.raw("  remedy: rebuild the named image (./build-<image>.sh) and relaunch its container")
    verdict.emit("violation:" .. NAME .. ":drift — running image(s) older than the checkout; the fix you are testing may not be deployed", 1)
end
if indeterminate > 0 and strict then
    log.raw("INDETERMINATE (--strict): " .. indeterminate .. " container(s) could not be evaluated")
    log.raw("  why: --strict requires every image to carry its canonical source-hash tag")
    log.raw("  remedy: rebuild the image with scripts/build-image.sh so it carries that tag")
    verdict.emit("violation:" .. NAME .. ":indeterminate-strict:" .. indeterminate, 3)
end
out.line("PASS: running image freshness (checked " .. checked .. " container(s), " .. indeterminate
    .. " indeterminate, skipped " .. skipped .. " image(s) with none running)")
verdict.emit("ok:" .. NAME .. ":checked=" .. checked .. " indeterminate=" .. indeterminate .. " skipped=" .. skipped, 0)
