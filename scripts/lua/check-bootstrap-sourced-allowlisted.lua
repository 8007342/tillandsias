#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2790-cj6j, order:1443-xkwb
-- @env TILLANDSIAS_BOOTSTRAP_SOURCER TILLANDSIAS_BOOTSTRAP_ALLOWLIST
--
-- check-bootstrap-sourced-allowlisted.lua — every scripts/*.sh that build.sh
-- SOURCES is on scripts/portability/bootstrap-shell-allowlist.txt (triage R13).
--
-- WHY: a sourced file runs inside build.sh's own bash process, so it cannot
-- become Lua while build.sh is bash. The allowlist is what tells the carried
-- obligations (check-carried-obligations.lua) and the decider-retirement counts
-- which shell must stay shell; on 2026-12-10 it omitted the eight files build.sh
-- sources before any binary exists, plus remote-probe-judge.sh, so the carried
-- obligations offered them as ports. This derives the set from build.sh itself,
-- so a new `source` line cannot drift past the list again.
--
-- Both source forms count, anywhere on a line (after ;, &&, |, (, {, $( or then/do/else):
--   . "$SCRIPT_DIR/scripts/x.sh"      source "${DIR}/scripts/x.sh"
--   . scripts/x.sh                    source ./scripts/x.sh
-- A path held in a variable (`. "$_step_file"`) names no file and is not judged.
-- Comment lines are skipped.
--
-- Seams (fixtures): TILLANDSIAS_BOOTSTRAP_SOURCER (default build.sh) and
-- TILLANDSIAS_BOOTSTRAP_ALLOWLIST (default the allowlist), both repo-relative.
--
-- Verdicts: ok:bootstrap-sourced-allowlisted:<n> sourced
--         | violation:bootstrap-sourced-allowlisted:<path>[,<path>...]   (exit 1)
--         | could-not-run:bootstrap-sourced-allowlisted:<why>            (exit 3)

local SOURCER = env.get("TILLANDSIAS_BOOTSTRAP_SOURCER") or "build.sh"
local ALLOW = env.get("TILLANDSIAS_BOOTSTRAP_ALLOWLIST") or "scripts/portability/bootstrap-shell-allowlist.txt"

local src = fs.exists(SOURCER) and fs.read(SOURCER) or nil
if not src then verdict.emit("could-not-run:bootstrap-sourced-allowlisted:cannot read " .. SOURCER, 3) end
local allow_text = fs.exists(ALLOW) and fs.read(ALLOW) or nil
if not allow_text then verdict.emit("could-not-run:bootstrap-sourced-allowlisted:cannot read " .. ALLOW, 3) end

local allowed = {}
for _, l in ipairs(text.lines(allow_text)) do
    local p = l:match("^%s*(%S+)")
    if p and p:sub(1, 1) ~= "#" then allowed[p] = true end
end

-- a source verb at a command boundary: line start, after ; & | ( { or $(, or after then/do/else
local function sourced_paths(line)
    local out = {}
    local padded = " " .. line
    for verb_at in padded:gmatch("()[%.s]") do
        local before = padded:sub(1, verb_at - 1)
        local boundary = before:match("^%s*$") or before:match("[;&|({]%s*$") or before:match("%$%(%s*$")
            or before:match("%f[%w]then%s+$") or before:match("%f[%w]do%s+$") or before:match("%f[%w]else%s+$")
        if boundary then
            local rest = padded:sub(verb_at)
            local arg = rest:match("^%.%s+(%S+)") or rest:match("^source%s+(%S+)")
            if arg then
                arg = arg:gsub("[;&|)]+$", "") -- `. scripts/c.sh;` ends a command, not the path
                arg = arg:gsub('^"', ""):gsub('"$', ""):gsub("^'", ""):gsub("'$", "")
                local rel = arg:match("^%$%{?[%w_]+%}?/(scripts/[%w%._/%-]+%.sh)$")
                    or arg:match("^%./(scripts/[%w%._/%-]+%.sh)$")
                    or arg:match("^(scripts/[%w%._/%-]+%.sh)$")
                if rel then out[#out + 1] = rel end
            end
        end
    end
    return out
end

local seen, list = {}, {}
for _, l in ipairs(text.lines(src)) do
    if not l:match("^%s*#") then
        for _, p in ipairs(sourced_paths(l)) do
            if not seen[p] then seen[p] = true; list[#list + 1] = p end
        end
    end
end
table.sort(list)
if #list == 0 then
    verdict.emit("could-not-run:bootstrap-sourced-allowlisted:" .. SOURCER .. " sources no scripts/*.sh, so nothing was judged", 3)
end

local missing = {}
for _, p in ipairs(list) do if not allowed[p] then missing[#missing + 1] = p end end
if #missing > 0 then
    log.raw("  why: " .. SOURCER .. " sources these into its own bash process, so they cannot be ported to Lua while it is bash,"
        .. " and without an allowlist entry the carried obligations offer them as ports")
    log.raw("  remedy: add each path to " .. ALLOW .. " with a comment saying why it stays shell")
    verdict.emit("violation:bootstrap-sourced-allowlisted:" .. table.concat(missing, ","), 1)
end
verdict.emit("ok:bootstrap-sourced-allowlisted:" .. #list .. " sourced", 0)
