#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:1148-3439, order:874-w2gc, order:1173-a5ng
-- @env PATH HOME TILLANDSIAS_SALVAGE_ROOT TILLANDSIAS_SALVAGE_TRUNK_REF TILLANDSIAS_TRUNK_BRANCH
--
-- check-salvage-refs-ledger.lua — the local-gate-shaped check for the standing,
-- append-only per-host salvage-refs ledger (plan/salvage-refs.d/, written by
-- scripts/lua/sweep-salvage-refs.lua --apply). Ported from
-- scripts/check-salvage-refs-ledger.sh (shell-to-lua debt); verdicts are
-- byte-identical.
--
-- WHY THIS EXISTS. sweep-salvage-refs.lua files a line the moment a salvage/*
-- ref is first seen; nothing then re-checks that the line still parses or
-- still describes something real. A line with the wrong field count is
-- silently unparseable by every future sweep and by a human skimming the
-- file; a line naming a ref that has since been deleted WITHOUT the trailing
-- ` deleted` marker looks like an outstanding rescue forever.
--
-- GRAMMAR (per non-comment, non-blank line):
--   | <utc-first-seen> | <ref> | <sha> | <ancestry> | <files> |[ deleted]
-- utc-first-seen: ISO-8601 UTC. sha: 40 lowercase hex. ancestry:
-- `on:<branch>[,<branch>...]` or `none`. files: a non-negative integer or `-`.
--
-- CHECKED: every file's grammar; and every non-deleted line, in every file
-- (a salvage ref lives on the shared remote, so any host can tell), must name
-- a ref still on origin. Before refusing, trunk's copy of the file is asked
-- whether it already carries the marker (1173-a5ng: a gate on a tree merged
-- before the marker commit must not refuse a line trunk already marked).
-- THREE STATES there, not two: an unreadable trunk copy is NOT "no marker".
--
-- A missing ledger directory passes vacuously (0 lines).
--
-- Verdict grammar (last stdout line):
--   ok:salvage-refs-ledger:<lines>[:marker-on-trunk:<ref>[,<ref>...]]
--   violation:salvage-refs-ledger:<n>
-- plus `skip:salvage-refs-ledger:origin-unreachable (...)` before it when the
-- remote cannot be asked (grammar half only). Per-violation detail on stderr.
--
-- Seams (fixture use): TILLANDSIAS_SALVAGE_ROOT (repo root, shared with
-- scripts/lua/sweep-salvage-refs.lua), TILLANDSIAS_SALVAGE_TRUNK_REF.
--
-- Usage: tillandsias-plan script run scripts/lua/check-salvage-refs-ledger.lua

local fixture = require "common.fixture"
local ROOT = env.get("TILLANDSIAS_SALVAGE_ROOT")
if ROOT == nil or ROOT == "" then ROOT = fixture.repo_root() end
local LEDGER_DIR = "plan/salvage-refs.d"
local REMOTE = "origin"
local TRUNK_REF = env.get("TILLANDSIAS_SALVAGE_TRUNK_REF")
if TRUNK_REF == nil or TRUNK_REF == "" then
    local tb = env.get("TILLANDSIAS_TRUNK_BRANCH")
    if tb == nil or tb == "" then tb = "linux-next" end
    TRUNK_REF = "origin/" .. tb
end

local ENV = { PATH = env.get("PATH") or "/usr/bin:/bin", HOME = env.get("HOME") or "" }
local function run(argv)
    return proc.run({ argv = argv, cwd = ROOT, env = ENV, timeout_ms = 120000 })
end

-- Read a file under ROOT. fs is repo-confined, so a fixture root outside this
-- checkout is read through cat; either way a failed read is nil, never "".
local function read(rel)
    local ok, s = pcall(fs.read, ROOT .. "/" .. rel)
    if ok and s then return s end
    local r = run({ "cat", "--", rel })
    if r.code == 0 then return r.stdout or "" end
    return nil
end
local function list_md()
    local r = run({ "ls", "-1", "--", LEDGER_DIR })
    if r.code ~= 0 then return nil end
    local names = {}
    for n in (r.stdout or ""):gmatch("[^\n]+") do
        if n:match("%.md$") and n ~= "README.md" then names[#names + 1] = n end
    end
    table.sort(names)
    return names
end
local function lines_of(s)
    local t = {}
    if s == "" then return t end
    for l in (s:sub(-1) == "\n" and s or s .. "\n"):gmatch("([^\n]*)\n") do t[#t + 1] = l end
    return t
end
local function strip(s) return (s:gsub("%s", "")) end
local function ends_with(s, suf) return #s >= #suf and s:sub(-#suf) == suf end
local function has(s, n) return s:find(n, 1, true) ~= nil end

local violations, nlines, marker_on_trunk = 0, 0, {}
local function refuse(file, ...)
    violations = violations + 1
    log.raw("REFUSED: " .. file)
    for _, d in ipairs({ ... }) do log.raw("   " .. d) end
end

-- 0 marked | 1 not | 2 unreadable
local function marker_on_trunk_state(file, ref)
    local r = run({ "git", "show", TRUNK_REF .. ":" .. file })
    if r.code ~= 0 then return 2 end
    for _, l in ipairs(lines_of(r.stdout or "")) do
        if has(l, ref) and ends_with(l, " deleted") then return 0 end
    end
    return 1
end

local names = list_md()
if names == nil then verdict.emit("ok:salvage-refs-ledger:0", 0) end

local remote_heads
local lr = run({ "git", "ls-remote", "--heads", REMOTE, "refs/heads/salvage/*" })
if lr.code == 0 then
    remote_heads = lr.stdout or ""
else
    out.line("skip:salvage-refs-ledger:origin-unreachable (reachability half not checked; grammar half only)")
end

for _, name in ipairs(names) do
    local f = LEDGER_DIR .. "/" .. name
    local content = read(f) or ""
    for ln, raw in ipairs(lines_of(content)) do
        if raw ~= "" and raw:sub(1, 1) ~= "#" then
            nlines = nlines + 1
            local body, deleted = raw, false
            if ends_with(body, " deleted") then deleted = true; body = body:sub(1, -9) end
            if not (body:sub(1, 2) == "| " and ends_with(body, " |") and #body >= 4) then
                refuse(f, "line " .. ln .. " is not shaped like '| a | b | c | d | e |': " .. raw)
                goto continue
            end
            local _, pipes = body:gsub("|", "")
            if pipes ~= 6 then
                refuse(f, "line " .. ln .. " does not have five ' | '-delimited fields (found " .. (pipes - 1) .. " field(s)): " .. raw)
                goto continue
            end
            local fields = {}
            for x in (body .. "|"):gmatch("([^|]*)|") do fields[#fields + 1] = x end
            -- fields: lead, f1..f5, trail (body ends with '|', so trail is "")
            local lead, trail = fields[1], fields[7] or ""
            if lead ~= "" or trail ~= "" then
                refuse(f, "line " .. ln .. " has content outside the leading/trailing pipe: " .. raw)
                goto continue
            end
            local ts, ref, sha, anc, files = strip(fields[2]), strip(fields[3]), strip(fields[4]), strip(fields[5]), strip(fields[6])
            local ok_line = true
            if not ts:match("^%d%d%d%d%-%d%d%-%d%dT%d%d:%d%d:%d%dZ$") then
                refuse(f, "line " .. ln .. " has a malformed first-seen timestamp '" .. ts .. "': " .. raw); ok_line = false
            end
            if ref == "" then refuse(f, "line " .. ln .. " names an empty ref: " .. raw); ok_line = false end
            if not (#sha == 40 and sha:match("^[0-9a-f]+$")) then
                refuse(f, "line " .. ln .. " has a malformed sha '" .. sha .. "': " .. raw); ok_line = false
            end
            if not (anc == "none" or anc:sub(1, 3) == "on:") then
                refuse(f, "line " .. ln .. " has a malformed ancestry verdict '" .. anc .. "' (want 'none' or 'on:<branch>[,<branch>...]'): " .. raw); ok_line = false
            end
            if not (files == "-" or files:match("^[0-9]+$")) then
                refuse(f, "line " .. ln .. " has a malformed files count '" .. files .. "' (want a non-negative integer or '-'): " .. raw); ok_line = false
            end
            if ok_line and not deleted and remote_heads ~= nil and not has(remote_heads, ref) then
                local st = marker_on_trunk_state(f, ref)
                local gone = "line " .. ln .. " names " .. ref .. ", which no longer exists on " .. REMOTE .. " and carries no trailing ' deleted' marker"
                if st == 0 then
                    marker_on_trunk[#marker_on_trunk + 1] = ref
                    log.raw("   line " .. ln .. " names " .. ref .. ", absent from " .. REMOTE .. " and unmarked in this checkout — but " .. TRUNK_REF .. "'s copy of " .. f .. " already carries the marker.")
                    log.raw("   MERGE TRUNK: this tree predates the commit that marked it. Nothing is outstanding.")
                elseif st == 2 then
                    refuse(f, gone, "(and " .. TRUNK_REF .. ":" .. f .. " could not be read, so the behind-tree case could NOT be ruled out — fetch, then re-run)")
                else
                    refuse(f, gone)
                end
            end
        end
        ::continue::
    end
end

if violations > 0 then
    log.raw("  why: " .. violations .. " salvage-ledger line(s) name a ref that is gone from " .. REMOTE .. " and carry no ' deleted' marker (each REFUSED line above names one)")
    log.raw("  remedy: append ' deleted' to each named line, or fetch and re-run where a line says the trunk copy could not be read")
    verdict.emit("violation:salvage-refs-ledger:" .. violations, 1)
end
if #marker_on_trunk > 0 then
    verdict.emit("ok:salvage-refs-ledger:" .. nlines .. ":marker-on-trunk:" .. table.concat(marker_on_trunk, ","), 0)
end
verdict.emit("ok:salvage-refs-ledger:" .. nlines, 0)
