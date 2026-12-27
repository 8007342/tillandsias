#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME
-- @trace order:2764-gub9, order:2767-ehtn, order:2768-4gjf, order:880-tdwn
--
-- check-podman-test-stub-hits.lua — the gate's test runs never reach a REAL podman, and the set
-- of tests that reach podman at all can only shrink.
--
-- WHY (2764-gub9). Unseamed, the headless unit suite ran `volume create` / `volume rm` of fixed
-- tillandsias-{audio,imagegen}-* names and `exec tillandsias-router router-reload.sh` against the
-- real podman store on any host with one (recorded 2026-12-10 on tlatoanis-macbook-air: 328
-- calls). The 880-tdwn tripwire existed but the gate never armed it. build.sh now points
-- TILLANDSIAS_PODMAN_BIN at a recording stub for every test pass (and arms the tripwire, so a test
-- that clears the variable panics instead of falling through to PATH); the stub logs
-- `<test name>\t<argv>` for each call and fails it. This decider reads that log.
--
-- A hit is not wrong by itself: 53 tests reach podman today and tolerate its failure. What is
-- wrong is a NEW one, so the list of tests allowed to hit the stub is shrink-only: a hit from a
-- test not on it is red, and a list with a name the base list lacks is red.
--
-- Usage: tillandsias-plan script run scripts/lua/check-podman-test-stub-hits.lua -- <hits.tsv> <list> [<base list>]
-- Verdict: ok:podman-test-stub-hits:<n> hits from <m> listed tests | violation:podman-test-stub-hits:<why>
--        | refused:podman-test-stub-hits:not-armed:<path> | skip:podman-test-stub-hits:no-args

local NAME = "podman-test-stub-hits"
local log, list_path, base_path = arg and arg[1], arg and arg[2], arg and arg[3]
if not log or log == "" or not list_path or list_path == "" then
    verdict.emit("skip:" .. NAME .. ":no-args (build.sh hands it the stub's hit log and the list)", 0)
end

local function lines(path)
    local ok, body = pcall(fs.read, path)
    if not ok or body == nil then return nil end
    local t = {}
    for l in body:gmatch("[^\n]+") do t[#t + 1] = l end
    return t
end
local function name_set(path)
    local ls = lines(path)
    if not ls then return nil end
    local set, n = {}, 0
    for _, l in ipairs(ls) do
        local name = l:match("^%s*([^#%s][^%s]*)")
        if name and not set[name] then set[name] = true; n = n + 1 end
    end
    return set, n
end

local hits = lines(log)
if not hits then
    -- The stub creates the log on its first call; build.sh creates it empty before the run. Absent
    -- means the run was not armed, and an unarmed run proves nothing about real podman.
    verdict.emit("refused:" .. NAME .. ":not-armed:" .. log
        .. " — the test run did not record through the podman stub; build.sh must arm TILLANDSIAS_PODMAN_BIN before the tests run", 1)
end
local allowed, n_allowed = name_set(list_path)
if not allowed then verdict.could_not_run(NAME, "cannot read the list " .. list_path) end

local bad = {}
if base_path and base_path ~= "" then
    local base = name_set(base_path)
    if base then
        local grew = {}
        for name in pairs(allowed) do if not base[name] then grew[#grew + 1] = name end end
        table.sort(grew)
        if #grew > 0 then
            out.line("REFUSED: the list of tests allowed to reach podman grew: " .. table.concat(grew, " "))
            out.line("  why: the list is shrink-only (2764-gub9); a new test that reaches podman must use a fake (TILLANDSIAS_PODMAN_BIN under the seam lock)")
            bad[#bad + 1] = "list-grew:" .. #grew
        end
    end
end

local by_test, unattributed, total = {}, 0, 0
for _, l in ipairs(hits) do
    local name, argv = l:match("^([^\t]*)\t(.*)$")
    if name then
        total = total + 1
        if name == "" or name == "unknown" then
            unattributed = unattributed + 1
        else
            by_test[name] = by_test[name] or {}
            table.insert(by_test[name], argv)
        end
    end
end

local unlisted, seen = {}, {}
for name, argvs in pairs(by_test) do
    seen[name] = true
    if not allowed[name] then unlisted[#unlisted + 1] = name .. " (" .. argvs[1] .. ")" end
end
table.sort(unlisted)
if #unlisted > 0 then
    out.line("REFUSED: " .. #unlisted .. " test(s) not on " .. list_path .. " reached podman:")
    for i, u in ipairs(unlisted) do
        if i > 25 then out.line("  ... and " .. (#unlisted - 25) .. " more"); break end
        out.line("  " .. u)
    end
    out.line("  why: a test that reaches podman unseamed runs the REAL podman outside the gate, against the host's store (2764-gub9)")
    out.line("  remedy: point TILLANDSIAS_PODMAN_BIN at a fake under crate::runtime_assets::podman_seam_lock for that test")
    bad[#bad + 1] = "unlisted:" .. #unlisted
end

local gone = {}
for name in pairs(allowed) do if not seen[name] then gone[#gone + 1] = name end end
table.sort(gone)
if #gone > 0 and unattributed == 0 then
    out.line("note: " .. #gone .. " listed test(s) no longer reach podman; remove them from " .. list_path .. ": " .. table.concat(gone, " "))
end
if unattributed > 0 then
    out.line("note: " .. unattributed .. " hit(s) had no test name (a cargo-test run, not nextest); counted, not judged")
end

if #bad > 0 then verdict.emit("violation:" .. NAME .. ":" .. table.concat(bad, ","), 1) end
local named = 0
for _ in pairs(by_test) do named = named + 1 end
verdict.ok(NAME, total .. " hits from " .. named .. " of " .. n_allowed .. " listed tests" .. (unattributed > 0 and (", " .. unattributed .. " unattributed") or ""))
