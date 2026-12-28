#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME
-- @trace order:2027-e2cf
--
-- smoke-lane-capture.lua — record the forge lane's network and agent logs DURING a smoke lane,
-- so the next natural EPROTO (2027-e2cf) is captured instead of re-requested. It costs no
-- agent turns: it only observes the lane the smoke runs anyway.
--
-- WHY. 2027-e2cf is intermittent (yoga: EPROTO in v56.10.31.1, v56.10.31.2, v56.11.7.1,
-- v56.11.29.1; five deliberate repro lanes on 2026-11-30 all answered). A fix needs a criterion
-- that reds on today's code, and only a captured failure can give one. Torn down with the lane,
-- the forge's sockets and opencode's own log are gone by the time anyone looks.
--
-- Runs BESIDE the lane (smoke skill §4, backgrounded like smoke-agent-watch.lua):
--   waits for the forge container (`*-forge`), then every --interval-ms until it is gone:
--     <out>/04c-lane-sockets.txt   `@<utc>` then `ss -tnpi dst <proxy-ip>` inside the forge
--     <out>/04c-opencode-log.txt   the forge's ~/.local/share/opencode/log/*.log, last copy seen
--   then <out>/04c-squid-opencode.txt: the proxy's log lines for opencode hosts since start.
-- Evidence stays on the host (attest-smoke digests it, never commits it).
--
-- Usage: tillandsias-plan script run scripts/lua/smoke-lane-capture.lua -- --out target/smoke-e2e \
--          [--wait-s 900] [--interval-ms 250]
-- Verdict: ok:smoke-lane-capture:samples=<n>:eproto=<yes|no>:squid=<n> | skip:smoke-lane-capture:no-forge
--          | could-not-run:smoke-lane-capture:<why>

local args = arg or {}
local function opt(name, default)
    for i = 1, #args do if args[i] == name then return args[i + 1] end end
    return default
end
local OUT = opt("--out")
local WAIT_S = tonumber(opt("--wait-s", "900"))
local INTERVAL = tonumber(opt("--interval-ms", "250")) / 1000
if not OUT then verdict.emit("could-not-run:smoke-lane-capture:no-out", 3) return end
fs.mkdir(OUT)

local function run(argv, ms)
    local r = proc.run{ argv = argv, timeout_ms = ms or 15000, env_unset = { "TILLANDSIAS_*" } }
    return r.status == "exited" and r.code == 0, r.stdout or "", r
end
local function utc() local _, o = run({ "date", "-u", "+%Y-%m-%dT%H:%M:%S.%NZ" }) return text.trim(o) end
local function nap() run({ "sleep", tostring(INTERVAL) }, 5000) end

local started = utc()
-- The proxy is resolved WHEN THE LANE RUNS, never at start: the smoke's §3b stops every
-- container before §4, so at t=0 there is no proxy and a one-shot inspect always answered
-- no-proxy-ip (found by memo on the v56.11.30.1 smoke). The lane itself restarts it.
local function proxy_ip()
    local ok, o = run({ "podman", "inspect", "tillandsias-proxy", "--format",
        '{{with index .NetworkSettings.Networks "tillandsias-enclave"}}{{.IPAddress}}{{end}}' })
    o = text.trim(o)
    if ok and o ~= "" then return o end
end

local function forge()
    local ok, o = run({ "podman", "ps", "--format", "{{.Names}}" })
    if not ok then return nil end
    for n in o:gmatch("[^\n]+") do if n:match("%-forge$") then return n end end
end

local name
local deadline = WAIT_S / INTERVAL
for _ = 1, deadline do
    name = forge()
    if name then break end
    nap()
end
if not name then verdict.emit("skip:smoke-lane-capture:no-forge", 0) return end

local sockets, samples, oclog, ip = {}, 0, nil, nil
while forge() == name do
    ip = ip or proxy_ip()
    if ip then
        local _, s = run({ "podman", "exec", name, "ss", "-tnpi", "dst", ip })
        sockets[#sockets + 1] = "@" .. utc() .. "\n" .. s
    else
        sockets[#sockets + 1] = "@" .. utc() .. "\nno-proxy-ip-yet"
    end
    samples = samples + 1
    local okl, l = run({ "podman", "exec", name, "find", "/home/forge/.local/share/opencode/log", "-name", "*.log", "-exec", "cat", "{}", "+" })
    if okl and l ~= "" then oclog = l end
    if samples % 20 == 0 then
        fs.write(OUT .. "/04c-lane-sockets.txt", table.concat(sockets, "\n"))
        if oclog then fs.write(OUT .. "/04c-opencode-log.txt", oclog) end
    end
    nap()
end
fs.write(OUT .. "/04c-lane-sockets.txt", table.concat(sockets, "\n"))
if oclog then fs.write(OUT .. "/04c-opencode-log.txt", oclog) end

local _, logs = run({ "podman", "logs", "--since", started, "tillandsias-proxy" }, 30000)
local hits = {}
for line in logs:gmatch("[^\n]+") do if line:find("opencode", 1, true) then hits[#hits + 1] = line end end
fs.write(OUT .. "/04c-squid-opencode.txt", table.concat(hits, "\n") .. "\n")

if not ip then
    -- the lane ran and ended with no proxy ever resolvable: nothing was observed on the wire
    verdict.emit("could-not-run:smoke-lane-capture:no-proxy-ip:samples=" .. samples, 3)
    return
end
local eproto = oclog and text.contains(oclog, "EPROTO") and "yes" or "no"
verdict.ok("smoke-lane-capture", "samples=" .. samples .. ":eproto=" .. eproto .. ":squid=" .. #hits)
