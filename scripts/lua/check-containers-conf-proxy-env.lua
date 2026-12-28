#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:923-rmtw, order:801-kqme, order:653-zzkb, order:2591-pjxg, spec:proxy-container
-- @env PATH HOME XDG_CONFIG_HOME TILLANDSIAS_CONTAINERS_CONF TILLANDSIAS_HEADLESS_MAIN TILLANDSIAS_SKIP_SOURCE_CHECK
--
-- check-containers-conf-proxy-env.lua — does this host's containers.conf still
-- carry the orphaned `[engine] env` proxy block? Ported from
-- scripts/check-containers-conf-proxy-env.sh (shell-to-lua debt); verdicts and
-- exit codes are identical. Its fixture moved to
-- scripts/lua/test-containers-conf-proxy-env.lua.
--
-- THE DEFECT (923-rmtw). `[engine] env` in ~/.config/containers/containers.conf
-- is injected by Podman into EVERY container this user launches. The block
-- named http_proxy=http://proxy:3128, and `proxy` resolves only inside the
-- enclave. Init used to write it under a PRESENCE guard, so when the no_proxy
-- list changed (801-kqme) every older host kept the stale list: four days of
-- phantom nix-cache RSTs, and two hosts repaired by hand. An unreachable
-- http_proxy also breaks any container off the enclave (the proxy-exemption
-- class: 116/118/119, 606-9wqd, 653-zzkb). The canonical state is NO BLOCK:
-- containers get proxy env per container from proxy_env_args().
--
-- WHAT THIS COMPARES. DEPLOYED: [engine] env lines naming http(s)_proxy,
-- COMMENTED OR NOT (on yoga a commented block satisfied init's old presence
-- guard while the host had no proxy env at all). COMPILED: read from
-- crates/tillandsias-headless/src/main.rs — the converger REMOVES the block
-- and no writer creates one.
--
-- GRAMMAR (exactly one line):
--   ok:containers-conf-proxy-env-absent          (0)
--   drift:containers-conf-proxy-env-present:<n>  run `tillandsias --init`  (1)
--   drift:compiled-writer-recreates-the-block    the code writes it again  (1)
--   unavailable:<reason>                         could not determine       (2)
-- ADVISORY: a stale conf is a degraded host, not a failed build.
--
-- Seams: TILLANDSIAS_CONTAINERS_CONF, TILLANDSIAS_HEADLESS_MAIN,
-- TILLANDSIAS_SKIP_SOURCE_CHECK (conf-only hosts).
--
-- Usage: tillandsias-plan script run scripts/lua/check-containers-conf-proxy-env.lua

local fixture = require "common.fixture"
local ROOT = fixture.repo_root()
local function nonempty(v) return v ~= nil and v ~= "" end
local CONF = env.get("TILLANDSIAS_CONTAINERS_CONF")
if not nonempty(CONF) then
    local xdg = env.get("XDG_CONFIG_HOME")
    if not nonempty(xdg) then xdg = (env.get("HOME") or "") .. "/.config" end
    CONF = xdg .. "/containers/containers.conf"
end
local MAIN = env.get("TILLANDSIAS_HEADLESS_MAIN")
if not nonempty(MAIN) then MAIN = ROOT .. "/crates/tillandsias-headless/src/main.rs" end

local ENV = { PATH = env.get("PATH") or "/usr/bin:/bin", HOME = env.get("HOME") or "" }
-- fs is repo-confined and the conf lives under $HOME, so files are probed and
-- read with test/cat. -> "absent" | "unreadable" | content
local function probe(path)
    if proc.run({ argv = { "test", "-e", path }, env = ENV, timeout_ms = 10000 }).code ~= 0 then return "absent" end
    local r = proc.run({ argv = { "cat", "--", path }, env = ENV, timeout_ms = 10000 })
    if r.code ~= 0 then return "unreadable" end
    return nil, r.stdout or ""
end

local state, conf = probe(CONF)
if state == "absent" then verdict.emit("ok:containers-conf-proxy-env-absent", 0) end
if state == "unreadable" then verdict.emit("unavailable:containers-conf-unreadable", 2) end

if not nonempty(env.get("TILLANDSIAS_SKIP_SOURCE_CHECK")) then
    local mstate, main = probe(MAIN)
    if mstate then verdict.emit("unavailable:headless-source-unreadable", 2) end
    if main:find("fn ensure_containers_conf_proxy_env", 1, true) then
        verdict.emit("drift:compiled-writer-recreates-the-block", 1)
    end
    if not main:find("fn ensure_containers_conf_no_proxy_env", 1, true) then
        verdict.emit("unavailable:no-converger-in-source", 2)
    end
end

-- Count [engine] env lines naming a proxy variable, commented or not. Section
-- tracking matters: a [containers] env is a different key and not ours.
local hits, in_engine = 0, false
for line in (conf .. "\n"):gmatch("([^\n]*)\n") do
    local sect = line:match("^[ \t]*(%[.*%])[ \t]*$")
    if sect then
        in_engine = (sect == "[engine]")
    elseif in_engine then
        local l = line:gsub("^[ \t]*#?[ \t]*", "")
        local low = l:lower()
        if l:match("^env[ \t]*=") and (low:find("http_proxy", 1, true) or low:find("https_proxy", 1, true)) then
            hits = hits + 1
        end
    end
end
if hits == 0 then verdict.emit("ok:containers-conf-proxy-env-absent", 0) end
verdict.emit("drift:containers-conf-proxy-env-present:" .. hits, 1)
