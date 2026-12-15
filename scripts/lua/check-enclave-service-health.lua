#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME TILLANDSIAS_ENCLAVE_SERVICE_PREFIX TILLANDSIAS_ENCLAVE_EXPECTED_SERVICES TILLANDSIAS_ENCLAVE_ACT_GRACE_S TILLANDSIAS_ENCLAVE_ACT_CAP TILLANDSIAS_ENCLAVE_ACT_WINDOW_S TILLANDSIAS_CYCLE_STATE_DIR XDG_RUNTIME_DIR CONTAINER_HOST CONTAINERS_CONF
-- @trace spec:runtime-diagnostics, order:798-tk7b, order:975-rsgm, order:1219-dcma, order:2822-9jcv
--
-- check-enclave-service-health.lua — ONE place that reports the health of the
-- whole enclave service set, with each dead service's last exit code, signal,
-- and age. Order 798-tk7b; ported from scripts/check-enclave-service-health.sh
-- (2822-9jcv), which is retired. Its output is byte-for-byte the .sh's.
--
-- THE DEFECT it was written for (macuahuitl 2026-08-17): `tillandsias-nix
-- Exited (143) 2 days ago` and `tillandsias-vault Exited (137) 5 hours ago
-- (healthy)` raised no alarm anywhere a cycle would see. podman prints
-- `(healthy)` because the recorded healthcheck OUTLIVES the container; a dead
-- service advertising healthy is worse than one advertising nothing, so that
-- state is named health=stale-healthy here rather than passing podman's word on.
--
-- A REPORTER, NOT A SUPERVISOR. The in-container supervisors (767-es4w proxy,
-- 767-nkkq forge harness) speak only while their container lives; this is the
-- HOST's view of which containers are dead right now. It starts nothing unless
-- --act is given, and speaks the supervisors' grammar:
--   <class>:<subject>:key=value:...  with service, rc, signal, age, restarts,
--   health, origin (product-<image> from the io.tillandsias.image.name label, or
--   unlabelled), age_s.
--
-- --act (order 975-rsgm): restart a dead service only when part of the stack is
-- up, the stop is older than the grace (TILLANDSIAS_ENCLAVE_ACT_GRACE_S, 1800),
-- no operator hold marker exists ($STATE/service-hold-<name>), and it has been
-- restarted fewer than the cap (TILLANDSIAS_ENCLAVE_ACT_CAP, 3) times in the
-- window (TILLANDSIAS_ENCLAVE_ACT_WINDOW_S, 86400). The state dir is
-- TILLANDSIAS_CYCLE_STATE_DIR or ~/.cache/tillandsias, outside the repo, so it
-- is read and written through cat/tee/test (the runner's fs is repo-confined).
--
-- EXPECTED SET: --expect a,b / TILLANDSIAS_ENCLAVE_EXPECTED_SERVICES; `none`
-- opts out; unset reads images/default/enclave-services.txt, but only on a host
-- that has a <prefix>vault container (a host that never had an enclave is not
-- reported absent).
--
-- STDOUT, exactly one line (stderr carries the per-service lines and the why):
--   ok:enclave-service-health:services=<n>:up=<n>:down=0:dead=0:absent=<n>
--   degraded:enclave-service-health:services=..:up=..:down=..:dead=..:absent=..   (rc 1 with --strict)
--   blocked:enclave-service-health:<no-podman|unreadable>                         (rc 0; rc 2 for a bad argument)

local cp = require "common.proc"

local function env_or(k, d) local v = env.get(k); if v == nil or v == "" then return d end; return v end
local function num(s) return (s and s:match("^%d+$")) and tonumber(s) or nil end

local PREFIX = env_or("TILLANDSIAS_ENCLAVE_SERVICE_PREFIX", "tillandsias-")
local EXPECTED = env.get("TILLANDSIAS_ENCLAVE_EXPECTED_SERVICES") or ""
local STRICT, ACT = false, false
local ACT_GRACE_S = num(env_or("TILLANDSIAS_ENCLAVE_ACT_GRACE_S", "1800")) or 1800
local ACT_CAP = num(env_or("TILLANDSIAS_ENCLAVE_ACT_CAP", "3")) or 3
local ACT_WINDOW_S = num(env_or("TILLANDSIAS_ENCLAVE_ACT_WINDOW_S", "86400")) or 86400
local STATE_DIR = env_or("TILLANDSIAS_CYCLE_STATE_DIR", (env.get("HOME") or "") .. "/.cache/tillandsias")

local a, i = arg or {}, 1
while i <= #a do
    local x = a[i]
    if x == "--strict" then STRICT = true; i = i + 1
    elseif x == "--act" then ACT = true; i = i + 1
    elseif x == "--expect" then EXPECTED = a[i + 1] or ""; i = i + 2
    elseif x:sub(1, 9) == "--expect=" then EXPECTED = x:sub(10); i = i + 1
    elseif x == "--prefix" then PREFIX = a[i + 1] or ""; i = i + 2
    elseif x == "-h" or x == "--help" then
        log.raw("check-enclave-service-health.lua [--strict] [--act] [--expect a,b|none] [--prefix p]")
        verdict.emit("ok:enclave-service-health:help", 0)
    else
        log.raw("  unknown argument: " .. x)
        verdict.emit("blocked:enclave-service-health:unreadable", 2)
    end
end

local function podman(args, timeout_ms)
    local argv = { "podman" }
    for _, x in ipairs(args) do argv[#argv + 1] = x end
    return cp.run{ argv = argv, timeout_ms = timeout_ms or 15000 }
end

local ps = podman{ "ps", "-a", "--format", "{{.Names}}|{{.State}}|{{.ExitCode}}|{{.StartedAt}}|{{.ExitedAt}}|{{.Restarts}}" }
if ps.outcome == "could-not-run" then verdict.emit("blocked:enclave-service-health:no-podman", 0) end
if not ps.ok then
    local rc = ps.code or (ps.status == "timed-out" and 124) or 1
    log.raw("  podman ps -a exited " .. tostring(rc) .. "; no reading was taken. This is NOT a report of a healthy stack.")
    verdict.emit("blocked:enclave-service-health:unreadable", 0)
end

-- the clock is `date -u +%s`, as the .sh read it, so a fixture can pin it
local now = num(text.trim(cp.run{ argv = { "date", "-u", "+%s" }, timeout_ms = 5000 }.stdout or "")) or 0

local function age(s)
    if s < 0 then return "unknown" end
    if s < 60 then return ("%ds"):format(s) end
    if s < 3600 then return ("%dm"):format(s // 60) end
    if s < 86400 then return ("%dh%dm"):format(s // 3600, (s % 3600) // 60) end
    return ("%dd%dh"):format(s // 86400, (s % 86400) // 3600)
end

if EXPECTED == "none" then
    EXPECTED = ""
elseif EXPECTED == "" then
    local declared = fs.read("images/default/enclave-services.txt")
    if declared and podman({ "container", "exists", PREFIX .. "vault" }).ok then
        local keep = {}
        for _, l in ipairs(text.lines(declared)) do
            if not l:find("^%s*#") and not l:find("^%s*$") then keep[#keep + 1] = l end
        end
        EXPECTED = table.concat(keep, ",")
    end
end

local names, details, down_list = {}, {}, {}
local up, down, dead, absent, total = 0, 0, 0, 0, 0
local saw_stale_healthy = false
local SIG = { [9] = "SIGKILL", [15] = "SIGTERM", [11] = "SIGSEGV" }

for _, line in ipairs(text.lines(ps.stdout or "")) do
    -- `IFS='|' read -r` with six names: the sixth takes the rest of the line
    local f, rest = {}, line
    for k = 1, 5 do
        local p = rest:find("|", 1, true)
        if p then f[k] = rest:sub(1, p - 1); rest = rest:sub(p + 1) else f[k] = rest; rest = "" end
    end
    f[6] = rest
    local name, state, exitcode, _, exited, restarts = f[1], f[2], f[3], f[4], f[5], f[6]
    if name ~= "" and name:sub(1, #PREFIX) == PREFIX then
        total = total + 1
        names[#names + 1] = name
        if state == "running" then
            up = up + 1
        else
            down = down + 1
            local sig = "none"
            local ec = num(exitcode)
            if not ec then exitcode = "unknown"
            elseif ec > 128 and ec < 192 then sig = SIG[ec - 128] or ("SIG" .. (ec - 128)) end
            if not num(restarts) then restarts = "0" end
            local age_s = -1
            local ex = num(exited)
            if ex and now > 0 and ex > 0 then age_s = now - ex end
            local insp = podman{ "inspect", name, "--format",
                '{{if .State.Health}}{{.State.Health.Status}}{{end}}|{{if .Config.Labels}}{{index .Config.Labels "io.tillandsias.image.name"}}{{end}}' }
            local raw = (insp.stdout or ""):gsub("\n$", "")
            -- `cut -d'|' -f1` / `-f2`: with no delimiter cut prints the whole line for both
            local h, o = raw, raw
            local p = raw:find("|", 1, true)
            if p then
                h = raw:sub(1, p - 1)
                local q = raw:find("|", p + 1, true)
                o = raw:sub(p + 1, q and q - 1 or nil)
            end
            local health = h:gsub("%s", "")
            local origin = o:gsub("%s", "")
            if health == "" then health = "none" end
            if origin == "" or origin == "<novalue>" then origin = "unlabelled" else origin = "product-" .. origin end
            if health == "healthy" then health = "stale-healthy"; saw_stale_healthy = true end
            local class
            if exitcode == "0" then class = "note:enclave-service-stopped"
            else class = "fail:enclave-service-dead"; dead = dead + 1 end
            details[#details + 1] = ("%s:service=%s:state=%s:rc=%s:signal=%s:age=%s:restarts=%s:health=%s:origin=%s:age_s=%d")
                :format(class, name, state, exitcode, sig, age(age_s), restarts, health, origin, age_s)
            down_list[#down_list + 1] = { name = name, age_s = age_s }
        end
    end
end

-- ── --act (975-rsgm) ─────────────────────────────────────────────────────
local function state_file_exists(p) return cp.run{ argv = { "test", "-f", p }, timeout_ms = 5000 }.ok end
if ACT then
    for _, d in ipairs(down_list) do
        local name, age_s = d.name, d.age_s
        if state_file_exists(STATE_DIR .. "/service-hold-" .. name) then
            details[#details + 1] = "note:enclave-service-held:service=" .. name .. ":action=none:reason=operator-hold-marker"
        elseif up == 0 then
            details[#details + 1] = "note:enclave-service-unattended:service=" .. name .. ":action=none:reason=stack-down"
        elseif age_s < 0 or age_s < ACT_GRACE_S then
            details[#details + 1] = ("note:enclave-service-grace:service=%s:action=none:age_s=%d:grace_s=%d"):format(name, age_s, ACT_GRACE_S)
        else
            local cf = STATE_DIR .. "/service-restarts-" .. name
            local cepoch, ccount = 0, 0
            if state_file_exists(cf) then
                local first = (cp.run{ argv = { "cat", cf }, timeout_ms = 5000 }.stdout or ""):match("^[^\n]*") or ""
                local e, c = first:match("^%s*(%S*)%s*(%S*)")
                cepoch, ccount = num(e) or 0, num(c) or 0
                if cepoch > 0 and now - cepoch > ACT_WINDOW_S then cepoch, ccount = 0, 0 end
            end
            if ccount >= ACT_CAP then
                details[#details + 1] = ("fail:enclave-service-flapping:service=%s:restarts=%d:window_s=%d:action=operator"):format(name, ccount, ACT_WINDOW_S)
            elseif podman({ "start", name }).ok then
                if cepoch == 0 then cepoch = now end
                ccount = ccount + 1
                cp.run{ argv = { "mkdir", "-p", STATE_DIR }, timeout_ms = 5000 }
                cp.run{ argv = { "tee", cf }, stdin = ("%d %d\n"):format(cepoch, ccount), timeout_ms = 5000 }
                details[#details + 1] = ("fix:enclave-service-restarted:service=%s:restarts=%d:action=started"):format(name, ccount)
            else
                details[#details + 1] = "fail:enclave-service-start-failed:service=" .. name .. ":action=operator"
            end
        end
    end
end

if EXPECTED ~= "" then
    local have = {}
    for _, n in ipairs(names) do have[n] = true end
    for want in (EXPECTED .. ","):gmatch("([^,]*),") do
        if want ~= "" and not have[want] then
            absent = absent + 1
            total = total + 1
            details[#details + 1] = "fail:enclave-service-absent:service=" .. want
                .. ":state=absent:rc=none:signal=none:age=unknown:restarts=0:health=none:origin=unknown:age_s=-1"
        end
    end
end

local MSG_STALE = {
    [==[  NOTE: health=stale-healthy means podman still reports the LAST healthcheck result for a container that is no longer running. The service is dead; the word 'healthy' beside it is podman's stale record, not a reading.]==],
}
local MSG_CAUSE = {
    [==[  CAUSE: an enclave service exited and nothing restarted it. rc>128 means it died of signal rc-128 (143=SIGTERM, 137=SIGKILL, 139=SIGSEGV); the in-container supervisors (767-es4w proxy, 767-nkkq forge harness) can only speak while their container lives, so a stopped container is silent by construction.]==],
    [==[  REMEDY: 'podman logs <service>' for the last words, then bring the enclave up through]==],
    [==[  the orchestration: 'tillandsias --ensure-enclave' (idempotent), NOT 'podman start <service>' and NOT '--init', which only builds images (1004-xw3q). VERSION: --ensure-enclave is TRUNK-ONLY as of 2026-09-04 and is absent from the released v0.4.260830.5, where this remedy fails with an unknown flag — update rather than substitute --init. Order 975-rsgm: a bare]==],
    [==[  'podman start' skips the preconditions the launch path establishes — for the]==],
    [==[  proxy that is the CA key secret, and starting without it produces a DIFFERENT]==],
    [==[  failure (squid: X509_check_private_key() failed) whose message names neither]==],
    [==[  the certificate nor the key, sending the reader at the wrong subsystem.]==],
    [==[  If it exits again immediately, that is a crash loop and belongs in a packet,]==],
    [==[  not a restart.]==],
}
local MSG_UNCOVERED_HEAD = {
    [==[  NOT COVERED BY THAT REMEDY (1219-dcma) — 'tillandsias --ensure-enclave' ensures]==],
    [==[  VAULT and PROXY only, plus an exited tillandsias-inference (2656-qc8s). It will exit 0 and print ok:enclave-ensured without touching:]==],
}
local MSG_UNCOVERED_TAIL = {
    [==[  An ABSENT tillandsias-inference is still started only by a FORGE LAUNCH]==],
    [==[  ('tillandsias <project> --opencode' or --codex), which waits for the inference]==],
    [==[  API to answer before proceeding.]==],
    [==[  Read 'podman logs <service>' first: rc=137 is SIGKILL and READS like]==],
    [==[  an OOM, but check 'journalctl -k' for an actual out-of-memory record before]==],
    [==[  believing that — on lenovinha the kernel had none and the kill came from outside.]==],
}

if #details > 0 then
    for _, l in ipairs(details) do log.raw(l) end
    if saw_stale_healthy then for _, l in ipairs(MSG_STALE) do log.raw(l) end end
    for _, l in ipairs(MSG_CAUSE) do log.raw(l) end
    -- 1219-dcma: --ensure-enclave covers vault, proxy and an exited inference only
    local seen, uncovered = {}, {}
    for _, l in ipairs(details) do
        local s = l:match(":service=([^:]*):")
        if s and not seen[s] then
            seen[s] = true
            if not (s == "tillandsias-vault" or s == "tillandsias-proxy" or s == "tillandsias-inference") then
                uncovered[#uncovered + 1] = s
            end
        end
    end
    table.sort(uncovered)
    if #uncovered > 0 then
        for _, l in ipairs(MSG_UNCOVERED_HEAD) do log.raw(l) end
        for _, s in ipairs(uncovered) do log.raw("      " .. s) end
        for _, l in ipairs(MSG_UNCOVERED_TAIL) do log.raw(l) end
    end
end

if down > 0 or absent > 0 then
    verdict.emit(("degraded:enclave-service-health:services=%d:up=%d:down=%d:dead=%d:absent=%d"):format(total, up, down, dead, absent),
        STRICT and 1 or 0)
end
verdict.emit(("ok:enclave-service-health:services=%d:up=%d:down=0:dead=0:absent=%d"):format(total, up, absent), 0)
