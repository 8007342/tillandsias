#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME HOSTNAME
-- @trace order:917-zkge
--
-- probe-nix-capability.lua — fleet nix-capability probe that says HOW it knows.
-- Ported from scripts/probe-nix-capability.sh (deleted with this port); the
-- decision ladder and every verdict word are unchanged.
--
-- WHY THIS EXISTS. 917-zkge recorded five hosts as "no nix at all". On
-- 2026-08-30 that cracked: yoga was nix-capable the whole time. Three probes
-- each answered a confident "no" without having looked — an ensure that never
-- installed, a `podman ps` that never reached a booted machine, a fixture that
-- skipped over a running service. So the contract is REPORT WHAT WAS OBSERVED,
-- and never render an unreachable substrate as an absence: `unknown` is a
-- first-class answer. Substrate state first, inventory second, and every row
-- carries its method.
--
-- EVIDENCE (pirria 2026-08-30): the version evidence is read from STDOUT ONLY
-- and found BY CONTENT, never by line position — a `2>&1 | head -1` capture
-- carried a noisy rc's brew warning as proof that nix answered. The shim branch
-- deliberately keeps stderr: there, the failure message IS the evidence.
--
-- Usage: tillandsias-plan script run scripts/lua/probe-nix-capability.lua -- [host]
--
-- Output: one JSON record line {ts, host, os, verdict, method, detail}, then the
-- verdict line (grammar changed from the .sh's bare JSON object by coordinator
-- ruling 2026-12-07; exit 0 on every answer, as before):
--   ok:probe-nix-capability:capable
--   ok:probe-nix-capability:not-capable
--   ok:probe-nix-capability:one-step-away
--   could-not-run:probe-nix-capability:unknown

local P = "probe-nix-capability"

-- Runs argv; returns nil when it could not be spawned (not on PATH), else the result.
local function run(argv)
    argv.timeout_ms = argv.timeout_ms or 60000
    local ok, r = pcall(proc.run, argv)
    if not ok or r == nil or r.status ~= "exited" or r.code == 127 then return nil end
    return r
end

local function first_line(s)
    return (text.lines(s or "")[1]) or ""
end
local function last_line(s)
    local l = text.lines(text.trim(s or ""))
    return l[#l] or ""
end

-- STDOUT only; the version line found by content.
local function version_evidence(stdout)
    for _, l in ipairs(text.lines(stdout or "")) do
        if l:lower():find("nix.-%d+%.%d+") then return l end
    end
    return "answered, but printed no recognisable version line"
end

local function hostname()
    local h = arg[1]
    if h and h ~= "" then return h end
    local r = run{ argv = { "hostname", "-s" } }
    h = r and text.trim(r.stdout or "") or ""
    if h == "" then h = env.get("HOSTNAME") or "unknown" end
    return h
end

local HOST = hostname()
local un = run{ argv = { "uname", "-s" } }
local OS = un and text.trim(un.stdout or "") or "unknown"

local KIND = { capable = "ok", ["not-capable"] = "ok", ["one-step-away"] = "ok", unknown = "could-not-run" }

local function emit(v, method, detail)
    if detail == "" then detail = nil end
    print(json.encode({ ts = os.date("!%Y-%m-%dT%H:%M:%SZ"), host = HOST, os = OS,
        verdict = v, method = method, detail = detail or json.null }))
    verdict.emit(KIND[v] .. ":" .. P .. ":" .. v, 0)
end

-- ── 1. HOST NIX, the cheapest true yes ──────────────────────────────────────
local nx = run{ argv = { "nix", "--version" } }
if nx and nx.code == 0 then
    emit("capable", "host nix answered --version", version_evidence(nx.stdout))
end
-- A `nix` on PATH that does not answer is NOT a nix (yoga's shim to an absent
-- host binary). Deliberately stderr HERE: the failure message is the evidence.
if nx then
    emit("unknown", "a 'nix' is on PATH but did not answer --version — it may be a shim to an absent binary; this is NOT evidence of absence",
        first_line((nx.stderr or "") .. (nx.stdout or "")))
end

-- ── 2. SUBSTRATE STATE BEFORE INVENTORY ─────────────────────────────────────
if not run{ argv = { "podman", "--version" } } then
    emit("not-capable", "no host nix, and podman is absent so no container could hold one", "")
end

if OS == "Darwin" then
    -- With the machine never booted, `podman ps -a` errors; ask the machine first.
    local ml = run{ argv = { "podman", "machine", "list", "--format", "{{.Name}} {{.Running}} {{.LastUp}}" } }
    local mlo = ml and ((ml.stdout or "") .. (ml.stderr or "")) or ""
    if not ml or ml.code ~= 0 then
        emit("unknown", "podman machine list failed — the substrate could not be queried, so nothing was observed", text.trim(mlo))
    end
    if text.trim(ml.stdout or "") == "" then
        emit("not-capable", "podman machine list succeeded and reported NO machines — nothing could hold a toolbox", "")
    end
    if not (ml.stdout or ""):lower():find("true", 1, true) then
        emit("unknown", "a podman machine exists but is NOT running, so its container inventory is unreadable — 'no toolbox' here would mean 'could not look'", text.trim(ml.stdout))
    end
else
    local info = run{ argv = { "podman", "info" } }
    if not info or info.code ~= 0 then
        emit("unknown", "podman is present but 'podman info' failed — the container inventory could not be read, which is not the same as it being empty",
            info and last_line((info.stdout or "") .. (info.stderr or "")) or "")
    end
end

-- ── 3. INVENTORY, only now that the substrate answered ──────────────────────
local ps = run{ argv = { "podman", "ps", "-a", "--format", "{{.Names}}" } }
if not ps or ps.code ~= 0 then
    emit("unknown", "podman ps -a failed after info succeeded — inventory unread",
        ps and last_line((ps.stdout or "") .. (ps.stderr or "")) or "")
end
local names = text.lines(ps.stdout or "")
local containers = table.concat(names, " ")
local has_tb = false
for _, n in ipairs(names) do if n == "tillandsias-nix" then has_tb = true end end

if not has_tb then
    -- PIRRIA'S CASE: a live builder toolbox host is one create + dnf install
    -- away, not dead. not-capable is reserved for a host that cannot host the rung.
    if not run{ argv = { "toolbox", "--version" } } then
        emit("not-capable", "podman answered, no tillandsias-nix container, AND no toolbox binary — nothing here can create the rung",
            "containers: " .. containers)
    end
    local im = run{ argv = { "podman", "images", "--format", "{{.Repository}}" } }
    local img
    for _, l in ipairs(text.lines(im and im.stdout or "")) do
        if l:find("fedora-toolbox", 1, true) then img = l; break end
    end
    if img then
        emit("one-step-away", "substrate is present (toolbox binary + live podman + a fedora-toolbox image already cached); only the tillandsias-nix toolbox and its nix are missing",
            "distance: scripts/nix-toolbox.sh ensure, then 'toolbox run -c tillandsias-nix sudo dnf install -y nix'. Image already local (" .. img .. "), so no pull is needed. Containers present: " .. containers)
    end
    emit("one-step-away", "substrate is present (toolbox binary + live podman) but no fedora-toolbox image is cached — the rung is reachable if a pull succeeds, which is NOT established here",
        "distance: a fedora-toolbox pull (unverified from this probe), then scripts/nix-toolbox.sh ensure, then the dnf install. Containers present: " .. containers)
end

-- ── 4. THE TOOLBOX EXISTS — does it hold a nix? ─────────────────────────────
local tn = run{ argv = { "toolbox", "run", "-c", "tillandsias-nix", "nix", "--version" } }
if tn and tn.code == 0 then
    emit("capable", "tillandsias-nix toolbox exists and its nix answered --version", version_evidence(tn.stdout))
end
-- THE yoga CASE: present and running, only the install is missing.
emit("one-step-away",
    "tillandsias-nix toolbox EXISTS but has no working nix — this host is one 'toolbox run -c tillandsias-nix sudo dnf install -y nix' from capable, and must NOT be recorded as no-nix",
    "toolbox present; nix --version inside it did not answer")
