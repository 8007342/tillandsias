#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:1506-32k5, openspec/changes/fleet-messaging-poc/design.md (Decision 4)
-- @env PATH HOME CARGO_TARGET_DIR TILLANDSIAS_MSG_SERVE_BIN
--
-- test-fleet-msg-identity.lua — one X25519 key per host, its public half in a
-- peer directory, and Noise XX pinned to that directory. Drives the REAL
-- `tillandsias --msg-serve` over loopback with temp key files (the
-- explicit-root seam; no Vault is touched), peers, HOME and store.
--
--   1 handshake  two hosts in the directory complete it and swap proto 1.0
--   2 unknown    a key that is absent, or filed with a noise_fp that does not
--                hash it, is refused with envelope_bytes_read=0
--   3 proto      a hello claiming 2.0 is refused on both ends, by name
--   4 mint       a second --mint changes nothing; --rotate rewrites the key and
--                keeps a field it does not know
--   5 policy     no shipped Vault policy but tray.hcl reaches
--                secret/data/fleet/msg/; git-mirror keeps exactly its grants
-- Controls, where the property is removed and the arm's predicate must fail:
--   NEG-LATE     TILLANDSIAS_MSG_LOOKUP_AFTER_READ=1 moves the lookup after the
--                first read. Compiled only under debug_assertions, so a RELEASE
--                binary fails this by design.
--   NEG-POLICY   a forge.hcl granting secret/data/fleet/* must be named
--
-- PRE-FIX: `--mint` is not a --msg-serve verb, so the mint fails.
-- Verdict: ok:fleet-msg-identity:5/5+2-controls | fail:fleet-msg-identity:...
-- Usage: tillandsias-plan script run scripts/lua/test-fleet-msg-identity.lua

local fixture = require "common.fixture"
local NAME = "fleet-msg-identity"
local T = fixture.new(NAME)
local ROOT = fixture.repo_root()
local function has(s, needle) return (s or ""):find(needle, 1, true) ~= nil end

local BIN = env.get("TILLANDSIAS_MSG_SERVE_BIN") or ""
if BIN == "" then
    if not fixture.which("cargo") then T:skip("no-cargo") end
    log.raw("[" .. NAME .. "] building tillandsias...")
    local b = T:run{ "cargo", "build", "-p", "tillandsias-headless", "--bin", "tillandsias", cwd = ROOT, timeout_ms = 840000 }
    if b.code ~= 0 then T:refuse("build", (b.stderr or ""):sub(-2000)) end
    local target = env.get("CARGO_TARGET_DIR") or ""
    BIN = (target ~= "" and target or ROOT .. "/target") .. "/debug/tillandsias"
end

local top = T:scratch()
for _, d in ipairs({ "home", "store", "keys", "peers", "elsewhere", "pol" }) do fs.mkdir(top.rel .. "/" .. d) end
local PEERS, ELSEWHERE = "peers", "elsewhere" -- gamma mints in elsewhere: a key nobody trusts

-- The real binary as one host. Every seam needs the explicit TILLANDSIAS_MSG_ROOT.
local function spec(host, peers, extra, args)
    local e = { HOME = top.abs .. "/home", XDG_STATE_HOME = top.abs .. "/home/state",
        TILLANDSIAS_MSG_ROOT = top.abs .. "/store", TILLANDSIAS_MSG_HOST = host,
        TILLANDSIAS_MSG_KEY_FILE = top.abs .. "/keys/" .. host .. ".json",
        TILLANDSIAS_MSG_ACCEPT_TIMEOUT_MS = "15000" }
    for k, v in pairs(extra or {}) do e[k] = v end
    local argv = { BIN, "--msg-serve", "--peers", top.abs .. "/" .. peers }
    for _, a in ipairs(args) do argv[#argv + 1] = a end
    return { argv = argv, env = e, env_unset = { "TILLANDSIAS_*" }, timeout_ms = 60000 }
end
local function as(host, peers, extra, ...) return proc.run(spec(host, peers, extra, { ... })) end
local function peer_file(dir, host) return top.rel .. "/" .. dir .. "/" .. host .. ".yaml" end
local function fp_of(dir, host) return (fs.read(peer_file(dir, host)) or ""):match("noise_fp: *(%S+)") or "" end

-- One --accept-once and one --dial-once over 127.0.0.1.
local function session(acceptor, dialer, opt)
    opt = opt or {}
    local addr
    local p = proc.spawn(spec(acceptor, PEERS, opt.acc, { "--accept-once", "127.0.0.1:0" }))
    p:on_line("stdout", function(l) addr = addr or l:match("^listening:(%S+)") end)
    for _ = 1, 150 do
        if addr then break end
        if proc.select({ p, timeout_ms = 100 }) then break end -- delivers p's lines; proc.run does not
    end
    local dial = { code = 99, stdout = "(acceptor never listened)" }
    if addr then dial = as(dialer, PEERS, opt.dial, "--dial-once", addr) else p:kill() end
    local acc = p:wait()
    return { acc = acc.stdout or "", acc_err = acc.stderr or "", acc_rc = acc.code,
        dial = dial.stdout or "", dial_rc = dial.code,
        all = string.format("acc rc=%s [%s] [%s] dial rc=%s [%s]", tostring(acc.code), tostring(acc.stdout),
            tostring(acc.stderr), tostring(dial.code), tostring(dial.stdout)) }
end

local ma = as("alpha", PEERS, nil, "--mint")
local mb = as("beta", PEERS, nil, "--mint")
local mg = as("gamma", ELSEWHERE, nil, "--mint")
local minted = (ma.stdout or "") .. (ma.stderr or "")
if ma.code ~= 0 or mb.code ~= 0 or mg.code ~= 0 or not has(minted, "ok:msg:minted:alpha:")
    or not has(minted, "store:file:") then
    T:arm("mint", false, "alpha rc=" .. tostring(ma.code) .. " [" .. minted .. "] beta rc=" .. tostring(mb.code)
        .. " gamma rc=" .. tostring(mg.code))
    T:finish({ fail = function() return "fail:" .. NAME .. ":0/5+0-controls" end })
end
local FA, FB, FG = fp_of(PEERS, "alpha"), fp_of(PEERS, "beta"), fp_of(ELSEWHERE, "gamma")

local s = session("beta", "alpha")
T:arm("1 handshake: Noise XX pinned to the directory completes and both ends read proto 1.0",
    s.acc_rc == 0 and s.dial_rc == 0 and has(s.acc, "ok:msg:accept:peer=alpha:fp=" .. FA .. ":proto=1.0")
        and has(s.dial, "ok:msg:dial:peer=beta:fp=" .. FB .. ":proto=1.0"), s.all)

local function refused(r) return r.acc_rc == 1 and has(r.acc, "refused:msg:unknown-peer:" .. FG) end
local function unknown_zero(r) return refused(r) and has(r.acc, "envelope_bytes_read=0") end
local absent = session("beta", "gamma")
local record = fs.read(peer_file(ELSEWHERE, "gamma"))
local other = (FG:sub(1, 1) == "0" and "1" or "0") .. FG:sub(2)
fs.write(peer_file(PEERS, "gamma"), (record:gsub("noise_fp: *%S+", "noise_fp: " .. other)))
local tampered = session("beta", "gamma")
T:arm("2 unknown: an absent key, and one filed with a wrong noise_fp, are refused with no envelope byte read",
    unknown_zero(absent) and unknown_zero(tampered)
        and has(tampered.acc_err, "refused:msg:peer-record:gamma:fp-mismatch"),
    "absent: " .. absent.all .. " tampered: " .. tampered.all)

local late = session("beta", "gamma", { acc = { TILLANDSIAS_MSG_LOOKUP_AFTER_READ = "1" } })
T:arm("NEG-LATE: with the lookup after the first read, gamma is refused but bytes were read",
    refused(late) and has(late.acc, "envelope_bytes_read=") and not unknown_zero(late),
    late.all .. " (a release binary ignores the seam: drive the debug build)")
T:must{ "rm", "-f", top.abs .. "/" .. PEERS .. "/gamma.yaml" }

s = session("beta", "alpha", { dial = { TILLANDSIAS_MSG_PROTO = "2.0" } })
T:arm("3 proto: a hello claiming 2.0 is refused by name on both ends",
    s.acc_rc == 1 and s.dial_rc == 1 and has(s.acc, "refused:msg:proto-major:2")
        and has(s.dial, "refused:msg:peer-said:refused:msg:proto-major:2"), s.all)

local mine = peer_file(PEERS, "alpha")
fs.write(mine, fs.read(mine) .. "announce_pub: ed25519-from-1548-cii8\n")
local before = fs.read(mine)
local again = as("alpha", PEERS, nil, "--mint")
local unchanged = fs.read(mine) == before
local rot = as("alpha", PEERS, nil, "--mint", "--rotate")
local FA2 = fp_of(PEERS, "alpha")
T:arm("4 mint: a second --mint changes nothing; --rotate rewrites the key and keeps announce_pub",
    again.code == 0 and has(again.stdout, "skip:msg:key-exists:alpha:" .. FA) and unchanged and rot.code == 0
        and FA2 ~= "" and FA2 ~= FA and has(rot.stdout, "ok:msg:rotated:alpha:" .. FA .. "->" .. FA2)
        and has("\n" .. fs.read(mine), "\nannounce_pub: ed25519-from-1548-cii8\n"),
    "second [" .. tostring(again.stdout) .. "] unchanged=" .. tostring(unchanged) .. " rotate [" .. tostring(rot.stdout) .. "]")

-- Does a Vault path pattern (a trailing * is a prefix, + is one segment) match?
local function grants(pat, path)
    local glob = pat:sub(-1) == "*"
    if glob then pat = pat:sub(1, -2) end
    local re = pat:gsub("[%-%.%%%[%]%^%$%(%)%?%*]", "%%%0"):gsub("%+", "[^/]+")
    return path:match("^" .. re .. (glob and "" or "$")) ~= nil
end
local PROBES = { "secret/data/fleet/msg/static", "secret/data/fleet/msg/x", "secret/metadata/fleet/msg/static" }
-- policies: { [file name] = text }. One line per violation; empty is clean.
local function audit(policies)
    local bad, tray_reads, mirror = {}, false, {}
    for name, body in pairs(policies) do
        for pat, stanza in body:gsub("#[^\n]*", ""):gmatch('path%s+"([^"]*)"%s*(%b{})') do
            local caps = (stanza:match("capabilities%s*=%s*%[(.-)%]") or ""):gsub('[%s"]', "")
            if name == "git-mirror.hcl" then mirror[#mirror + 1] = pat .. ":" .. caps end
            for _, probe in ipairs(PROBES) do
                if grants(pat, probe) and name == "tray.hcl" then
                    tray_reads = tray_reads or (probe == PROBES[1] and has("," .. caps .. ",", ",read,"))
                elseif grants(pat, probe) and caps ~= "deny" then
                    bad[#bad + 1] = name .. " grants [" .. caps .. "] on " .. probe .. ' via "' .. pat .. '"'
                end
            end
        end
    end
    if not tray_reads then bad[#bad + 1] = "tray.hcl cannot read " .. PROBES[1] end
    table.sort(mirror)
    if table.concat(mirror, ";") ~= "secret/data/github/token:read;secret/metadata/github/token:read" then
        bad[#bad + 1] = "git-mirror.hcl grants changed: " .. table.concat(mirror, ";")
    end
    return bad
end
local policies, count = {}, 0
for _, f in ipairs(text.lines(T:must{ "git", "ls-files", "--", "images/vault/policies/*.hcl", cwd = ROOT }.stdout)) do
    if f ~= "" then policies[f:match("[^/]+$")] = fs.read(f); count = count + 1 end
end
local premise = grants("secret/*", PROBES[1]) and grants("secret/+/fleet/msg/*", PROBES[3])
    and grants("secret/data/fleet*", PROBES[1]) and not grants("secret/data/github/token", PROBES[1])
    and not grants("secret/data/fleet", PROBES[1])
local bad = audit(policies)
T:arm("5 policy: of " .. count .. " shipped policies only tray.hcl reaches secret/data/fleet/msg/; git-mirror unchanged",
    premise and count >= 12 and #bad == 0, "premise=" .. tostring(premise) .. " [" .. table.concat(bad, "; ") .. "]")

policies["forge.hcl"] = policies["forge.hcl"] .. '\npath "secret/data/fleet/*" {\n  capabilities = ["read"]\n}\n'
local named = table.concat(audit(policies), "; ")
T:arm("NEG-POLICY: a forge.hcl granting secret/data/fleet/* is named",
    has(named, "forge.hcl grants [read] on " .. PROBES[1]), named)

T:finish({ ok = function() return "ok:" .. NAME .. ":5/5+2-controls" end,
    fail = function(n) return "fail:" .. NAME .. ":" .. n .. "-failed" end })
