#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME TILLANDSIAS_GUEST_STAGING_SRC
-- @trace spec:ci-release, order:1308-9ej7
--
-- test-guest-staging-refuses-a-wireless-binary.lua — a staged guest binary that
-- CANNOT SERVE THE CONTROL WIRE is refused at staging time, not 524 s into a
-- provision. Lua port of the .sh fixture.
--
-- yolanda 2026-09-20: a guest built without `--features listen-vsock` staged,
-- ran, printed the right version, and never bound the wire. The vsock words
-- link into both builds (the feature gates the LISTENER), so the check asserts
-- the binary's own runtime refusal string is ABSENT, and first proves its
-- reader can see a token known to be present (no strings(1) on Windows).
-- The REAL helpers are cut out of build-guest-binaries.sh and run by a shell:
--   0 DEFINED     the staging script defines guest_binary_serves_wire
--   1 ACCEPT      a binary without the marker passes
--   2 REFUSE      a binary carrying the marker is refused (rc 1)
--   3 REMEDY      the refusal names --features listen-vsock
--   4 BLIND       a binary with no readable control token is UNMEASURED (rc 2)
--   5 FALLBACK    the strings-free `grep -a -o` expression finds tokens
--   6 BRANCH      the reader carries that strings-free branch
--
-- Usage: tillandsias-plan script run scripts/lua/test-guest-staging-refuses-a-wireless-binary.lua
-- Verdict: ok:guest-staging-refuses-a-wireless-binary:all | violation:guest-staging-refuses-a-wireless-binary:<n>-failed

local NAME = "guest-staging-refuses-a-wireless-binary"
local fixture = require("common.fixture")
local top = proc.run({ argv = { "git", "rev-parse", "--show-toplevel" }, timeout_ms = 30000 })
local ROOT = text.trim(top.stdout or "")
if top.code ~= 0 or ROOT == "" then verdict.could_not_run(NAME, "git rev-parse --show-toplevel did not answer") end

local SRC = env.get("TILLANDSIAS_GUEST_STAGING_SRC")
if not SRC or SRC == "" then SRC = "scripts/build-guest-binaries.sh" end
local ok_s, body = pcall(fs.read, SRC)
if not ok_s or not body then verdict.emit("blocked:guest-staging-wire-check:no-script:" .. SRC, 1) end

local passed, failed = 0, {}
local function arm(name, cond, got)
    if cond then passed = passed + 1; out.line("ok:   " .. name)
    else out.line("FAIL: " .. name .. (got and (" — got: " .. tostring(got)) or "")); failed[#failed + 1] = name end
end

-- Cut the helper definitions exactly as the .sh's sed did: each function from
-- its header to the first line starting "}", plus the marker assignment.
local helpers, inside = {}, false
for _, l in ipairs(text.lines(body)) do
    if not inside and (l:match("^_guest_strings%(%)") or l:match("^_guest_reader_works%(%)")
        or l:match("^guest_binary_serves_wire%(%)")) then inside = true end
    if inside then
        helpers[#helpers + 1] = l
        if l:match("^}") then inside = false end
    elseif l:match("^_GUEST_NO_VSOCK_MARKER=") then helpers[#helpers + 1] = l end
end
local H = table.concat(helpers, "\n")
if not H:find("guest_binary_serves_wire", 1, true) then
    out.line("FAIL: 0 the staging script defines no guest_binary_serves_wire")
    verdict.emit("violation:" .. NAME .. ":no-check", 1)
end
arm("0 the staging script defines the wire-capability check", true)

local REL = "target/plan-scratch/guest-wire-" .. tostring(time.now_ms())
local W = ROOT .. "/" .. REL
fs.mkdir(REL)
fs.write(REL .. "/helpers.sh", H .. "\n")
-- Synthetic stand-ins: the check reads STRINGS, so a file carrying the marker
-- is indistinguishable to it from a real feature-less binary.
fs.write(REL .. "/good.bin", "tillandsias headless 56.9.19.2\nsome other text\n")
fs.write(REL .. "/bad.bin", "tillandsias headless 56.9.19.2\nFATAL: built WITHOUT the listen-vsock feature, so no listener can be bound\n")
fs.write(REL .. "/unreadable.bin", "no relevant tokens whatsoever\n")
fs.write(REL .. "/check.sh", '. "$(dirname "$0")/helpers.sh"\nguest_binary_serves_wire "$1"\n')
fs.write(REL .. "/fallback.sh", "LC_ALL=C grep -a -o '[[:print:]]\\{4,\\}' \"$1\" 2>/dev/null\n")

local SH = fixture.posix_shell()
local function run(script, bin)
    local r = proc.run({ argv = { SH, W .. "/" .. script, W .. "/" .. bin }, cwd = ROOT, timeout_ms = 30000,
        env = { PATH = env.get("PATH"), HOME = env.get("HOME") } })
    return r.code, (r.stdout or "") .. (r.stderr or "")
end

local c1, o1 = run("check.sh", "good.bin")
arm("1 a staged binary without the marker is accepted", c1 == 0, "rc=" .. tostring(c1) .. " " .. o1)
local c2, o2 = run("check.sh", "bad.bin")
arm("2 a staged binary built without listen-vsock is REFUSED", c2 == 1, "rc=" .. tostring(c2) .. " " .. o2)
arm("3 the refusal names the remedy", o2:find("--features listen-vsock", 1, true) ~= nil, o2)
local c3, o3 = run("check.sh", "unreadable.bin")
arm("4 a binary the reader cannot read is UNMEASURED, not passed", c3 == 2, "rc=" .. tostring(c3) .. " " .. o3)
local _, fo = run("fallback.sh", "good.bin")
arm("5 the strings-free fallback expression finds tokens (grep -a)", fo:find("tillandsias", 1, true) ~= nil, fo)
arm("6 the reader carries a strings-free branch", H:find("grep -a -o", 1, true) ~= nil)

proc.run({ argv = { "rm", "-rf", W } })
if #failed > 0 then verdict.emit("violation:" .. NAME .. ":" .. #failed .. "-failed", 1) end
verdict.emit("ok:" .. NAME .. ":all", 0)
