#!/usr/bin/env -S tillandsias-plan script run
-- @trace spec:tray-app, order:386, order:2613-6hia
-- @env PATH
--
-- container-teardown-straggler-probe.lua — verify stack/terminal teardown
-- leaves no straggling host processes behind (order 386, generalizes 385).
-- Port of scripts/container-teardown-straggler-probe.sh (shell-to-lua debt).
--
-- The operator's invariant: "tearing down containers leaves no straggling host
-- processes." Order 385 fixed the spawn-time zombie class (unreaped
-- terminal-launcher Child handles). This probe is the falsifiable regression
-- guard: after a full stack teardown it asserts ZERO tray-parented Z-state
-- processes AND zero orphaned host-side terminal launchers, and exits 1 if any
-- straggler is found.
--
-- Usage:
--   tillandsias-plan script run scripts/lua/container-teardown-straggler-probe.lua -- [--tray-pid PID]
--
-- With no --tray-pid the tray is the first process (in /proc's lexical order,
-- as the .sh's glob walked it) whose argv contains `tillandsias` then `--tray`.
-- With no tray it still reports orphaned terminal launchers (parent PID 1 or a
-- parent that no longer exists).
--
-- SOURCES. The .sh read /proc/<pid>/{status,stat,cmdline} and readlink'd exe
-- once per process — several forks per pid. Here: ONE `ps` (pid, ppid, state
-- and argv, the same kernel fields) and ONE `find -printf %l` for every exe
-- link. An exe this user cannot read prints nothing and counts as `unknown`,
-- exactly as the .sh's failed readlink did.
--
-- OUTPUT (the .sh summary line, then a verdict line; callers read the exit code):
--   teardown-straggler: clean (zombies=0 orphans=0[ tray=PID])
--   ok:teardown-straggler:clean:zombies=0:orphans=0[:tray=PID]                exit 0
--   teardown-straggler: STRAGGLERS FOUND (zombies=N orphans=M[ tray=PID])
--   violation:teardown-straggler:zombies=N:orphans=M[:tray=PID]              exit 1

local TERMINALS = { ptyxis = true, ["gnome-terminal"] = true, kgx = true, konsole = true, xterm = true }

local tray = nil
local i = 1
while arg[i] do
    if arg[i] == "--tray-pid" then tray = arg[i + 1] or ""; i = i + 2 else i = i + 1 end
end
if tray == "" then tray = nil end

-- pid -> { ppid, state, args }
local procs, order = {}, {}
local ps = proc.run{ argv = { "ps", "-eo", "pid=,ppid=,stat=,args=", "--no-headers" }, timeout_ms = 30000 }
if ps.code ~= 0 then
    verdict.could_not_run("teardown-straggler", "ps -eo failed (rc=" .. tostring(ps.code) .. "): the process table was not read")
end
for line in (ps.stdout or ""):gmatch("[^\n]+") do
    local pid, ppid, st, args = line:match("^%s*(%d+)%s+(%d+)%s+(%S+)%s?(.*)$")
    if pid then
        procs[pid] = { ppid = ppid, state = st:sub(1, 1), args = args or "" }
        order[#order + 1] = pid
    end
end

-- pid -> exe basename ("unknown" when the link is unreadable)
local exe = {}
local f = proc.run{ argv = { "find", "/proc", "-mindepth", "2", "-maxdepth", "2", "-name", "exe", "-printf", "%h %l\n" }, timeout_ms = 30000 }
for line in (f.stdout or ""):gmatch("[^\n]+") do
    local pid, target = line:match("^/proc/(%d+) (.*)$")
    if pid and target ~= "" then exe[pid] = target:match("([^/]+)$") end
end

if not tray then
    table.sort(order)  -- lexical, as /proc/[0-9]* expands
    for _, pid in ipairs(order) do
        local a = procs[pid].args
        local t = a:find("tillandsias", 1, true)
        if t and a:find("--tray", t, true) then tray = pid; break end
    end
end

local zombies, orphans = 0, 0
if tray and procs[tray] then
    for _, p in pairs(procs) do
        if p.ppid == tray and p.state == "Z" then zombies = zombies + 1 end
    end
end
for pid, p in pairs(procs) do
    if TERMINALS[exe[pid] or "unknown"] and (p.ppid == "1" or not procs[p.ppid]) then orphans = orphans + 1 end
end

-- The .sh's summary line is kept verbatim (the smoke logs and findings quote
-- it); the door then needs a verdict line. Callers read only the exit code.
local counts = "zombies=" .. zombies .. " orphans=" .. orphans .. (tray and (" tray=" .. tray) or "")
if zombies == 0 and orphans == 0 then
    out.line("teardown-straggler: clean (" .. counts .. ")")
    verdict.emit("ok:teardown-straggler:clean:" .. counts:gsub(" ", ":"), 0)
end
out.line("teardown-straggler: STRAGGLERS FOUND (" .. counts .. ")")
verdict.emit("violation:teardown-straggler:" .. counts:gsub(" ", ":"), 1)
