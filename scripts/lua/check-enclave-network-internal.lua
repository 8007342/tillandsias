#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:972-a8vh, order:1118-zvai, order:2622-am64, spec:enclave-network
-- @env PATH TILLANDSIAS_ENCLAVE_NET
--
-- check-enclave-network-internal.lua — is the enclave network actually an enclave?
-- Port of scripts/check-enclave-network-internal.sh (shell-to-lua debt, 2622-am64).
-- The .sh's long rationale lives in its history (git log -- that path); the
-- load-bearing parts are kept below.
--
-- spec:enclave-network: the network MUST be created with
-- `podman network create tillandsias-enclave --internal`. Without --internal
-- podman attaches a gateway and every member gets NAT egress, so the proxy
-- stops being the only way out. Adding the flag reaches no host that already
-- has a network (creation is skipped for an existing one), so this checks both:
--   SOURCE   — every launcher that creates the network passes --internal.
--   DEPLOYED — the network on THIS host, if present, is actually internal.
--
-- Usage: tillandsias-plan script run scripts/lua/check-enclave-network-internal.lua -- [source|check]
--   source — the launchers only: a property of the checkout, safe to gate a build on.
--   check  — (default) also this host's deployed network, which is host state.
-- The repository is the one the CALLER's cwd is in (git rev-parse --show-toplevel),
-- as the .sh's was, so a fixture can point it at a throwaway repo.
--
-- GRAMMAR (exactly one line):
--   ok:enclave-network-internal:<scope>[<n>]  source ok; deployed ok or absent (0)
--   drift:launcher-omits-internal:<csv>       a launcher creates it WITHOUT --internal (1)
--   drift:deployed-network-not-internal:<net> the network on this host has NAT egress (1)
--   unavailable:<reason>                      could not determine (2)
--
-- SOURCE discovery is repo-wide over TRACKED *.sh and *.rs (1118-zvai: a
-- hardcoded list missed two launchers while green). It deliberately:
--   1. does not read documentation (cheatsheets/docs hold EXAMPLES) — the
--      declined scope is printed in the verdict (`declined=docs`);
--   2. matches Rust per FILE, not per invocation (`rust=file-scoped`): the flag
--      is a vector element assembled far from the verb.
-- The shell side IS invocation-scoped: continuations are folded first, comment
-- lines dropped, and the flag must be on the same logical line as the verb.
--
-- HOW FILES ARE READ. The door's fs is confined to the door's own checkout,
-- and the subject repo may be another one, so files are read through git:
-- `git grep -l` narrows to candidates (a .sh never mentioning `network` cannot
-- create one) and only candidates are read, with `cat`. git grep reads the
-- WORKING TREE of tracked files, as the .sh's ls-files + read did.

local MODE = arg[1] or "check"
if MODE ~= "source" and MODE ~= "check" then
    verdict.emit("unavailable:unknown-mode-" .. MODE, 2)
end
local NET = env.get("TILLANDSIAS_ENCLAVE_NET") or "tillandsias-enclave"
if NET == "" then NET = "tillandsias-enclave" end

local function git(args)
    local a = { "git" }
    for _, x in ipairs(args) do a[#a + 1] = x end
    return proc.run{ argv = a, timeout_ms = 60000 }
end
local function zlist(s)
    local t = {}
    for p in (s or ""):gmatch("[^%z]+") do t[#t + 1] = p end
    return t
end

local top = git{ "rev-parse", "--show-toplevel" }
local ROOT = top.code == 0 and text.trim(top.stdout or "") or ""
if ROOT == "" then
    -- The .sh fell back to a find over its own repo; a door script has no such
    -- "own repo" that differs from the caller's, so a non-repo cwd is a refusal.
    verdict.emit("unavailable:source-discovery-empty-sh-0-rs-0", 2)
end

local scanned_sh, scanned_rs = 0, 0
for _, p in ipairs(zlist(git{ "-C", ROOT, "ls-files", "-z", "--", "*.sh", "*.rs" }.stdout)) do
    if p:sub(-3) == ".sh" then scanned_sh = scanned_sh + 1 else scanned_rs = scanned_rs + 1 end
end
if scanned_sh == 0 or scanned_rs == 0 then
    verdict.emit("unavailable:source-discovery-empty-sh-" .. scanned_sh .. "-rs-" .. scanned_rs, 2)
end

local function grep_l(pattern, glob)
    local set = {}
    local r = git{ "-C", ROOT, "grep", "-l", "-z", "-F", "-e", pattern, "--", glob }
    for _, p in ipairs(zlist(r.stdout)) do set[p] = true end
    return set
end

local offenders = {}

-- Shell: fold continuations (one trailing backslash per pass, as the awk did),
-- drop comment lines, then the same three tests the grep chain applied.
local function sh_offends(body)
    local lines, cur = {}, nil
    for l in (body .. "\n"):gmatch("([^\n]*)\n") do
        if cur then l = cur .. " " .. l; cur = nil end
        if l:sub(-1) == "\\" then cur = l:sub(1, -2) else lines[#lines + 1] = l end
    end
    if cur then lines[#lines + 1] = cur end
    for _, l in ipairs(lines) do
        if not l:match("^%s*#")
            and (l:find("podman[^|;&]*network%s+create") or l:find("PODMAN[^|;&]*network%s+create"))
            and l:lower():find("enclave", 1, true)
            and not l:find("--internal", 1, true) then
            return true
        end
    end
    return false
end

local sh_cands = {}
for p in pairs(grep_l("network", "*.sh")) do sh_cands[#sh_cands + 1] = p end
table.sort(sh_cands)
for _, rel in ipairs(sh_cands) do
    local r = proc.run{ argv = { "cat", ROOT .. "/" .. rel }, timeout_ms = 30000 }
    if r.code == 0 and sh_offends(r.stdout or "") then offenders[#offenders + 1] = rel end
end

-- Rust: the pair of QUOTED argument literals, and no --internal anywhere in the file.
local rs_net, rs_create, rs_internal = grep_l('"network"', "*.rs"), grep_l('"create"', "*.rs"), grep_l("--internal", "*.rs")
local rs_off = {}
for p in pairs(rs_net) do
    if rs_create[p] and not rs_internal[p] then rs_off[#rs_off + 1] = p end
end
table.sort(rs_off)
for _, p in ipairs(rs_off) do offenders[#offenders + 1] = p end

if #offenders > 0 then
    verdict.emit("drift:launcher-omits-internal:" .. table.concat(offenders, ","), 1)
end

local SCOPE = "sh=" .. scanned_sh .. ",rs=" .. scanned_rs .. ",rust=file-scoped,declined=docs"

if MODE == "source" then
    verdict.emit("ok:enclave-network-internal:source[" .. SCOPE .. "]", 0)
end

-- DEPLOYED half: only meaningful where podman is reachable. A forge has no
-- podman, and that is a scope the source half already covered.
local which = proc.run{ argv = { "podman", "--version" }, timeout_ms = 30000 }
if which.code ~= 0 then
    verdict.emit("ok:enclave-network-internal:source-only-no-podman[" .. SCOPE .. "]", 0)
end
if proc.run{ argv = { "podman", "network", "exists", NET }, timeout_ms = 30000 }.code ~= 0 then
    verdict.emit("ok:enclave-network-internal:source-only-network-absent[" .. SCOPE .. "]", 0)
end
local deployed = text.trim(proc.run{ argv = { "podman", "network", "inspect", NET, "--format", "{{.Internal}}" }, timeout_ms = 30000 }.stdout or "")
if deployed == "true" then
    verdict.emit("ok:enclave-network-internal:source+deployed[" .. SCOPE .. "]", 0)
elseif deployed == "false" then
    -- NOT repaired by relaunching: creation is skipped for an existing network.
    verdict.emit("drift:deployed-network-not-internal:" .. NET, 1)
end
verdict.emit("unavailable:network-inspect-returned-" .. (deployed ~= "" and deployed or "empty"), 2)
