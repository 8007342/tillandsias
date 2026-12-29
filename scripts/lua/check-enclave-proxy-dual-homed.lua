#!/usr/bin/env -S tillandsias-plan script run
-- @trace spec:enclave-network, order:1193-e6kv
-- @env TILLANDSIAS_ENCLAVE_SCRIPT
--
-- check-enclave-proxy-dual-homed.lua — the shell launcher attaches the proxy,
-- and ONLY the proxy, to tillandsias-egress, and never creates that network
-- --internal. Before 1193-e6kv the shell path started the proxy on the internal
-- network alone, so the enclave had no way out.
--
-- A Lua decider rather than an inline litmus command: the shell ratchet refuses
-- a new piped `command:` (1580-8hra).
--
-- Verdicts: ok:enclave-proxy-dual-homed (exit 0), violation:enclave-proxy-dual-
-- homed:<what> (exit 1), could-not-run:enclave-proxy-dual-homed:<why> (exit 3).
local path = env.get("TILLANDSIAS_ENCLAVE_SCRIPT") or "scripts/orchestrate-enclave.sh"
local src = fs.read(path)
if not src then verdict.emit("could-not-run:enclave-proxy-dual-homed:unreadable:" .. path, 3) end

local function bad(what) verdict.emit("violation:enclave-proxy-dual-homed:" .. what, 1) end

if not src:find('EGRESS_NET="tillandsias-egress"', 1, true) then bad("no-egress-net") end

local attach = '--network "$EGRESS_NET"'
local n, i = 0, 1
while true do
    local s, e = src:find(attach, i, true)
    if not s then break end
    n, i = n + 1, e + 1
end
if n ~= 1 then bad("egress-attach-count:" .. n) end

-- The one attach must sit in the podman run that starts PROXY_IMAGE.
local run = src:match('\nif ! podman run(.-)"%$PROXY_IMAGE"')
if not run or not run:find(attach, 1, true) then bad("egress-not-on-proxy") end

for line in src:gmatch("[^\n]+") do
    if line:find("network create", 1, true) and line:find("EGRESS_NET", 1, true) and line:find("--internal", 1, true) then
        bad("egress-internal")
    end
end

verdict.emit("ok:enclave-proxy-dual-homed", 0)
