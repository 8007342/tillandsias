#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME TILLANDSIAS_GATE_SCRATCH_WARN_MB TILLANDSIAS_GATE_SCRATCH_REFUSE TILLANDSIAS_GATE_DEBUG_WARN_MB TILLANDSIAS_PSI_ROOT
-- @trace order:2150-qd38
--
-- gate-tree-hygiene.lua — tree hygiene for the gate (priority:build-speed).
-- Ported from scripts/gate-tree-hygiene.sh (deleted with this port).
--
-- Two questions a slow gate could not answer about itself:
--   1. Was the HOST under pressure? `psi <label>` reports one line of Linux PSI
--      (cpu, memory, io avg10/avg60). The gate logs it at start and end, so a
--      40-minute gate can be told apart from a 40-minute gate on a host that
--      was swapping. Hosts without /proc/pressure answer a named skip.
--   2. Is the CHECKOUT bloated? `scratch` sums untracked-but-not-ignored paths
--      plus the known scratch roots (fixture scratch, agent worktrees), warns
--      above 1 GB, and REFUSES (exit 1) only when the caller opted in with
--      TILLANDSIAS_GATE_SCRATCH_REFUSE=1. A warning never blocks a land on its
--      own. target/debug is a build cache, not scratch: its size is reported
--      with the prune remedy and never counted toward the refusal.
--
-- Never reads file contents (PSI files aside).
--
-- Usage: tillandsias-plan script run scripts/lua/gate-tree-hygiene.lua -- psi <label> | scratch
--
-- Verdict (last line; the grammar changed from the .sh's psi:/ok:/warn:/info:
-- lines by coordinator ruling 2026-12-07, exit codes kept):
--   ok:gate-tree-hygiene:psi:<label> cpu=.. mem=.. mem_full=.. io=.. io_full=..   exit 0
--   skip:gate-tree-hygiene:psi:<label>:unavailable                                 exit 0
--   ok:gate-tree-hygiene:tree-scratch:<mb>MB                                       exit 0
--   degraded:gate-tree-hygiene:tree-scratch:<mb>MB><warn>MB largest: ...           exit 0
--   refused:gate-tree-hygiene:tree-scratch:<mb>MB><warn>MB largest: ...            exit 1
--   refused:gate-tree-hygiene:usage                                                exit 2
--   could-not-run:gate-tree-hygiene:not-a-git-repo                                 exit 3
-- Lines before the verdict are prose: the target/debug size and the remedies.
--
-- Env:
--   TILLANDSIAS_GATE_SCRATCH_WARN_MB    threshold, default 1024
--   TILLANDSIAS_GATE_SCRATCH_REFUSE=1   turn the warning into exit 1
--   TILLANDSIAS_GATE_DEBUG_WARN_MB      target/debug threshold, default 20480
--   TILLANDSIAS_PSI_ROOT                /proc/pressure override (fixtures)

local P = "gate-tree-hygiene"

local function cat(path)
    local r = proc.run{ argv = { "cat", path }, timeout_ms = 10000 }
    if r.status ~= "exited" or r.code ~= 0 then return nil end
    return r.stdout or ""
end

local function psi(label)
    local root = env.get("TILLANDSIAS_PSI_ROOT") or "/proc/pressure"
    if not cat(root .. "/memory") then verdict.emit("skip:" .. P .. ":psi:" .. label .. ":unavailable", 0) end
    local function field(file, kind)
        local body = cat(root .. "/" .. file)
        for _, l in ipairs(text.lines(body or "")) do
            if l:sub(1, #kind + 1) == kind .. " " then
                return (l:match("avg10=([%d.]*)") or "") .. "/" .. (l:match("avg60=([%d.]*)") or "")
            end
        end
        return "-"
    end
    verdict.emit(string.format("ok:%s:psi:%s cpu=%s mem=%s mem_full=%s io=%s io_full=%s", P, label,
        field("cpu", "some"), field("memory", "some"), field("memory", "full"), field("io", "some"), field("io", "full")), 0)
end

local function scratch()
    local top = proc.run{ argv = { "git", "rev-parse", "--show-toplevel" }, timeout_ms = 30000 }
    local root = text.trim(top.stdout or "")
    if top.code ~= 0 or root == "" then verdict.emit("could-not-run:" .. P .. ":not-a-git-repo", 3) end
    local warn_mb = tonumber(env.get("TILLANDSIAS_GATE_SCRATCH_WARN_MB") or "") or 1024
    local dbg_mb = tonumber(env.get("TILLANDSIAS_GATE_DEBUG_WARN_MB") or "") or 20480

    -- --directory collapses an untracked dir to one entry, so du sees a few roots.
    local roots = {}
    local ls = proc.run{ argv = { "git", "ls-files", "--others", "--exclude-standard", "--directory" }, cwd = root, timeout_ms = 60000 }
    for _, p in ipairs(text.lines(ls.stdout or "")) do if p ~= "" then roots[#roots + 1] = p end end
    for _, p in ipairs{ ".tillandsias/fixture-scratch", ".claude/worktrees" } do
        if proc.run{ argv = { "test", "-e", p }, cwd = root }.code == 0 then roots[#roots + 1] = p end
    end

    local kb, sizes = 0, {}
    if #roots > 0 then
        local argv = { "du", "-sk" }
        for _, p in ipairs(roots) do argv[#argv + 1] = p end
        local du = proc.run{ argv = argv, cwd = root, timeout_ms = 120000 }
        for _, l in ipairs(text.lines(du.stdout or "")) do
            local n, p = l:match("^(%d+)%s+(.+)$")
            if n then kb = kb + tonumber(n); sizes[#sizes + 1] = { kb = tonumber(n), path = p } end
        end
    end
    table.sort(sizes, function(a, b) return a.kb > b.kb end)
    local largest = {}
    for i = 1, math.min(3, #sizes) do
        largest[#largest + 1] = string.format("%s(%dMB)", sizes[i].path, sizes[i].kb // 1024)
    end
    local mb = kb // 1024

    -- target/debug first: it is prose, and the verdict must be the last line.
    if proc.run{ argv = { "test", "-d", "target/debug" }, cwd = root }.code == 0 then
        local d = proc.run{ argv = { "du", "-sk", "target/debug" }, cwd = root, timeout_ms = 120000 }
        local dmb = (tonumber((d.stdout or ""):match("^(%d+)")) or 0) // 1024
        if dmb > dbg_mb then
            print(string.format("target-debug: %dMB>%dMB — build cache, not counted as scratch; prune with: cargo clean --profile dev", dmb, dbg_mb))
        else
            print(string.format("target-debug: %dMB", dmb))
        end
    end

    if mb <= warn_mb then verdict.emit(string.format("ok:%s:tree-scratch:%dMB", P, mb), 0) end
    local head = string.format("%s:tree-scratch:%dMB>%dMB largest: %s", P, mb, warn_mb, table.concat(largest, " "))
    print("remedy: inspect with 'git status --short --ignored=no', then delete scratch you own (fixture scratch is safe: rm -rf .tillandsias/fixture-scratch/*)")
    if env.get("TILLANDSIAS_GATE_SCRATCH_REFUSE") == "1" then
        print("  why: TILLANDSIAS_GATE_SCRATCH_REFUSE=1 asked the gate to stop on a checkout carrying this much untracked scratch")
        print("  or unset TILLANDSIAS_GATE_SCRATCH_REFUSE to make this a warning")
        verdict.emit("refused:" .. head, 1)
    end
    verdict.emit("degraded:" .. head, 0)
end

local mode = arg[1]
if mode == "psi" then psi(arg[2] or "now")
elseif mode == "scratch" then scratch()
else verdict.emit("refused:" .. P .. ":usage — usage: gate-tree-hygiene.lua psi <label> | scratch", 2) end
