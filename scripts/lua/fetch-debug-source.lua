#!/usr/bin/env -S tillandsias-plan script run
-- @trace spec:knowledge-source-of-truth
--
-- fetch-debug-source.lua — PORTED from fetch-debug-source.sh: fetch an external
-- dependency's source on demand into the gitignored vendor/debug/<name>/.
-- Manifest-driven: scripts/debug-sources.toml names each source's repo and
-- default_tag. With no argument it LISTS the sources and fetches nothing
-- (a clean clone downloads nothing automatically).
--
--   (no args)        the source list and usage                     ok:debug-source:listed
--   <name> [tag]     shallow clone of <tag> into vendor/debug/<name> ok:debug-source:<name>@<tag>
--   errors           refused:debug-source:<why> (exit 1)
--
-- Usage: tillandsias-plan script run scripts/lua/fetch-debug-source.lua [-- <name> [tag]]

local top = proc.run{ argv = { "git", "rev-parse", "--show-toplevel" }, timeout_ms = 30000 }
local ROOT = text.trim(top.stdout or "")
if not top.ok or ROOT == "" then ROOT = "." end
local MANIFEST = ROOT .. "/scripts/debug-sources.toml"
local VENDOR_DIR = ROOT .. "/vendor/debug"
local USAGE = "tillandsias-plan script run scripts/lua/fetch-debug-source.lua --"

local src = fs.read(MANIFEST)
if not src then verdict.emit("refused:debug-source:manifest-not-found:" .. MANIFEST, 1) end

-- [section] headers and `key = "value"` fields, in manifest order.
local order, sections, cur = {}, {}, nil
for _, line in ipairs(text.lines(src)) do
    local name = line:match("^%[([%w_%-]+)%]$")
    if name then
        cur = name; order[#order + 1] = name; sections[name] = sections[name] or {}
    elseif cur then
        local k, v = line:match('^([%w_]+)%s*=%s*"(.+)"$')
        if k then sections[cur][k] = v end
    end
end

local name, tag = arg and arg[1] or "", arg and arg[2] or ""
if name == "" then
    print("Available debug sources (from " .. MANIFEST .. "):")
    print("")
    for _, n in ipairs(order) do
        local dt = sections[n].default_tag
        if dt then print(string.format("  %-20s (default: %s)", n, dt)) end
    end
    print("")
    print("Usage: " .. USAGE .. " <name> [tag]")
    print("Example: " .. USAGE .. " crun 1.19")
    verdict.emit("ok:debug-source:listed", 0)
end

local s = sections[name]
if not s or not s.repo then verdict.emit("refused:debug-source:unknown-source:" .. name, 1) end
if tag == "" then tag = s.default_tag or "" end
if tag == "" then verdict.emit("refused:debug-source:no-default-tag:" .. name, 1) end

local DEST = VENDOR_DIR .. "/" .. name
if fs.exists(DEST) then
    print("Removing existing checkout: " .. DEST)
    local rm = proc.run{ argv = { "rm", "-rf", DEST }, timeout_ms = 120000 }
    if not rm.ok then verdict.emit("refused:debug-source:could-not-remove:" .. DEST, 1) end
end
fs.mkdir(VENDOR_DIR)

print("Cloning " .. s.repo .. " @ " .. tag .. " into " .. DEST)
local c = proc.run{ argv = { "git", "clone", "--depth", "1", "--branch", tag, s.repo, DEST }, timeout_ms = 1800000 }
local e = text.trim((c.stdout or "") .. (c.stderr or ""))
if e ~= "" then log.raw(e) end
if not c.ok then verdict.emit("refused:debug-source:clone-failed:" .. name .. "@" .. tag, 1) end
print("Done. Source available at " .. DEST)
verdict.emit("ok:debug-source:" .. name .. "@" .. tag, 0)
