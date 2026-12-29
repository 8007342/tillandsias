-- @trace spec:user-runtime-lifecycle, spec:init-incremental-builds, spec:nix-builder, order:776-cm74, order:2924-5j9m
--
-- common/image_sources.lua — the content hash of a container image's sources. It is
-- the image's cache key, its canonical tag and what the freshness check compares.
--
--   local h, why, remedy = require("common.image_sources").hash(name, image_dir, root)
--
-- h is 64 hex digits, or nil with the reason and what clears it. The paths are
-- absolute; image_dir is under root. The forge image also hashes the three trees
-- build-image.sh copies into it.
--
-- TRACKED FILES HASH WHAT GIT STORES, NOT WORKING-TREE BYTES (776-cm74): the mode
-- and blob id from the index. Two clones of one commit then agree whatever
-- core.autocrlf or core.fileMode say. Untracked sources are refused, and so are
-- ignored files in the copied trees: they would enter the image without moving the
-- hash. Only a root outside git hashes the files themselves.
--
-- A git that cannot list the sources is refused: read as an empty list, it hid
-- untracked files and answered "no-sources", which became an image tag (2924-5j9m).

local G = require "common.git"
local M = {}

local COPIED = { forge = { "skills", "cheatsheets", "cheatsheet-sources" } }
local function extend(t, u) for _, v in ipairs(u) do t[#t + 1] = v end; return t end
local function split0(s) local t = {}; for f in s:gmatch("[^%z]+") do t[#t + 1] = f end; return t end

local function tracked(root, rels, copied, manifest)
    local function ls(args, dirs)
        local r = G.run(extend(extend({ "ls-files", "-z" }, args), extend({ "--" }, dirs)), { cwd = root })
        if r.outcome ~= "ran" then return nil, "git ls-files failed: " .. text.trim(r.stderr or "") .. " " .. tostring(r.why), "fix what git reports, then re-run" end
        if r.truncated then return nil, "git ls-files listed more than this runner can read", "remove the generated files from the image sources" end
        return split0(r.stdout)
    end
    for _, c in ipairs{
        { { "--others", "--exclude-standard" }, rels, "untracked image source files" },
        { { "--others", "--ignored", "--exclude-standard" }, copied, "ignored files would be copied into the image without a tracked cache key" },
    } do
        local found, why, remedy = {}, nil, nil
        if #c[2] > 0 then found, why, remedy = ls(c[1], c[2]) end
        if not found then return nil, why, remedy end
        if #found > 0 then return nil, c[3] .. ":\n  " .. table.concat(found, "\n  "), "git add them, or remove them" end
    end
    local entries, why, remedy = ls({ "-s" }, rels)
    if not entries then return nil, why, remedy end
    for _, e in ipairs(entries) do
        local mode, oid, rel = e:match("^(%d+) (%x+) %d\t(.*)$")
        local kind = ({ ["120000"] = "symlink", ["100755"] = "file", ["100644"] = "file" })[mode]
        if not kind then return nil, "unsupported tracked image source: " .. e, "remove the submodule or special entry from the image sources" end
        manifest[#manifest + 1] = table.concat({ hash.sha256(rel), kind, mode, oid }, ":")
    end
    return true
end

local function plain(root, rels, manifest)
    local function read(argv)
        local r = proc.run{ argv = argv, cwd = root, timeout_ms = 60000 }
        if r.status ~= "exited" or r.code ~= 0 or r.truncated then return nil, table.concat(argv, " ") .. " failed or was too large to read: " .. text.trim(r.stderr or ""), "check that the file is readable" end
        return r.stdout
    end
    for _, dir in ipairs(rels) do
        local there = proc.run{ argv = { "test", "-d", dir }, cwd = root }.code == 0
        for _, k in ipairs(there and { { "f", "file", "cat" }, { "l", "symlink", "readlink" } } or {}) do
            local list, why, remedy = read{ "find", dir, "-type", k[1], "-print0" }
            if not list then return nil, why, remedy end
            for _, rel in ipairs(split0(list)) do
                local mode = read{ "stat", "-c", "%a", "./" .. rel } or read{ "stat", "-f", "%Lp", "./" .. rel }
                local body, bwhy, bremedy = read{ k[3], "./" .. rel }
                if not mode or not body then return nil, bwhy or ("stat cannot read " .. rel), bremedy or "check that the file is readable" end
                manifest[#manifest + 1] = table.concat({ hash.sha256(rel), k[2], text.trim(mode), hash.sha256(body) }, ":")
            end
        end
    end
    return true
end

function M.hash(name, image_dir, root)
    root, image_dir = root:gsub("/+$", ""), image_dir:gsub("/+$", "")
    if image_dir:sub(1, #root + 1) ~= root .. "/" then return nil, image_dir .. " is not a directory under " .. root, "pass the image directory of that checkout" end
    local copied = COPIED[name] or {}
    local rels = extend({ image_dir:sub(#root + 2) }, copied)
    -- The layer policy is a build input too: changing it must rebuild every image.
    local manifest = { "layer-policy:squash-new" }
    local gd, why = G.git_dir(root)
    if gd == nil then return nil, why, "fix what git reports, then re-run" end
    local ok, w, remedy
    if gd then ok, w, remedy = tracked(root, rels, copied, manifest) else ok, w, remedy = plain(root, rels, manifest) end
    if not ok then return nil, w, remedy end
    if #manifest == 1 then return nil, "no source files for image " .. name .. " in " .. table.concat(rels, ", "), "check the image name, and that its directory is tracked" end
    table.sort(manifest)
    return hash.sha256(table.concat(manifest, "\n") .. "\n")
end

return M
