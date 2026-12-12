-- @env PATH HOME TILLANDSIAS_PLAN_BIN TILLANDSIAS_SCRIPT_RUNNER_BIN
-- @trace order:2842-hs72
--
-- test-credential-host-push-lane-parity.lua — slice 5 of the check-credential-channel
-- port answers as the .sh does. The reference is the .sh's OWN text, EXTRACTED at test
-- time: _ccc_timeout, _afford, forge_upstream_auth_verdict, _ccc_lane_banner,
-- _ccc_relay_state, _ccc_host_push_lane and _ccc_verdict_with_lane, with
-- credential_channel_verdict (a later slice) stubbed to the world's keyring verdict.
--
-- THE BANNER. No listener tool exists on this host (no nc, socat or busybox; a fixture
-- cargo build skips with no-linker), so most worlds stand a stub in for the banner on
-- BOTH sides: the .sh's _ccc_lane_banner is redefined, and the module's injectable
-- `banner` is given the same answer. That is the seam the .sh made the banner its own
-- function for. proc.tcp_banner's own reads are tested in Rust (2842-mnh8). One world
-- runs the REAL banner on both sides against a closed loopback port: bash /dev/tcp
-- beside proc.tcp_banner.
--
-- Compared: the answer line, the exit code and the stderr bytes.
-- Output: ok:credential-host-push-lane-parity:<n> | violation:...:<n>-failed.

local fixture = require "common.fixture"
local T = fixture.new("credential-host-push-lane-parity")
local ROOT = fixture.repo_root()
local RUNNER = env.get("TILLANDSIAS_SCRIPT_RUNNER_BIN") or env.get("TILLANDSIAS_PLAN_BIN") or ""
if RUNNER == "" then RUNNER = fixture.plan_binary() end
if RUNNER == "" then T:skip("no-plan-binary") end
local BASH = fixture.which("bash")
if not BASH then T:skip("no-bash") end
if not fixture.which("timeout") then T:skip("no-timeout") end
local SH_SRC = "scripts/check-credential-channel.sh"
local DRIVER = ROOT .. "/scripts/lua/check-credential-channel.lua"
local MODULE = "lib/lua/common/credential_host_push_lane.lua"
local W = T:scratch()
local D = W.abs

-- ── (a) the .sh's own text ─────────────────────────────────────────────────
local sh_lines = text.lines(fs.read(SH_SRC))
local function extract(name)
    local out, on = {}, false
    for _, l in ipairs(sh_lines) do
        if not on and l:match("^" .. name:gsub("%-", "%%-") .. "%(%) *{") then
            on = true
            if l:match("}%s*$") then return l .. "\n" end
        end
        if on then
            out[#out + 1] = l
            if l == "}" then break end
        end
    end
    return on and table.concat(out, "\n") .. "\n" or nil
end
local parts = {}
for _, f in ipairs{ "_ccc_timeout", "_afford", "forge_upstream_auth_verdict", "_ccc_lane_banner",
    "_ccc_relay_state", "_ccc_host_push_lane", "_ccc_verdict_with_lane" } do
    local body = extract(f)
    if not body then T:refuse("setup-failed", "could not extract " .. f .. " from " .. SH_SRC) end
    parts[#parts + 1] = body
end
local SC = D .. "/scen"
fs.write(W.rel .. "/harness.sh", "set -uo pipefail\n" .. table.concat(parts, "\n")
    .. 'SC="' .. SC .. '"\n'
    .. 'credential_channel_verdict() { echo "$CCC_V"; return "$CCC_RC"; }\n'
    .. 'if [ "${CCC_REAL_BANNER:-0}" != 1 ]; then\n'
    .. '  _ccc_lane_banner() { [ -f "$SC/banner" ] || return 1; cat "$SC/banner"; }\n'
    .. 'fi\n'
    .. 'case "$1" in\n'
    .. '  lane) out="$(_ccc_host_push_lane)" && rc=0 || rc=$?; printf "%s\\n" "$out"; exit "$rc" ;;\n'
    .. '  with-lane) CCC_V="$2"; CCC_RC="$3"; _ccc_verdict_with_lane; exit $? ;;\n'
    .. 'esac\n')
-- (b) the module with the same stub banner, through its injectable seam
fs.write(W.rel .. "/stub-driver.lua", '-- @env PATH HOME PWD XDG_CONFIG_HOME TILLANDSIAS_CRED_AUTH_MAX_AGE TILLANDSIAS_HOST_KIND TILLANDSIAS_CCC_NO_LANE TILLANDSIAS_HOST_PUSH_HOST TILLANDSIAS_HOST_PUSH_DIR TILLANDSIAS_HOST_PUSH_PORT TILLANDSIAS_HOST_PUSH_PROJECT\n'
    .. 'local L = require("common.credential_host_push_lane")\n'
    .. 'local function stub() local r = proc.run{ argv = { "cat", "' .. SC .. '/banner" } } if r.status == "exited" and r.code == 0 then return r.stdout end return nil end\n'
    .. 'local a = arg or {}\nlocal v, rc\n'
    .. 'if a[1] == "lane" then v, rc = L.lane(stub) else v, rc = L.with_lane(a[2], tonumber(a[3]), stub) end\n'
    .. 'verdict.emit("ok:credential-lane:rc=" .. rc .. ":" .. (v or ""), 0)\n')

-- ── the world ──────────────────────────────────────────────────────────────
fs.mkdir(W.rel .. "/bin"); fs.mkdir(W.rel .. "/scen"); fs.mkdir(W.rel .. "/hp")
fs.write(W.rel .. "/bin/podman", [[#!/bin/sh
S="$(dirname "$0")/../scen"
case "$1" in
  exec) case " $* " in *relay-state*) [ -f "$S/relay" ] && cat "$S/relay" ;; *) [ -f "$S/auth" ] && cat "$S/auth" ;; esac ;;
  *) exit 1 ;;
esac
exit 0
]])
T:must{ "chmod", "+x", D .. "/bin/podman" }
local REPO = D .. "/proj"
T:must{ "git", "init", "-q", REPO }
local HP = D .. "/hp"
local now = os.time()
local function files(kh, key, approle)
    T:must{ "rm", "-rf", HP }; fs.mkdir(W.rel .. "/hp")
    if kh then fs.write(W.rel .. "/hp/known_hosts", kh) end
    if key then fs.write(W.rel .. "/hp/yoga.ed25519", "k\n") end
    if approle then fs.write(W.rel .. "/hp/yoga.approle.json", "{}\n") end
end
local function scen(s)
    T:must{ "rm", "-rf", SC }; fs.mkdir(W.rel .. "/scen")
    for k, v in pairs(s) do fs.write(W.rel .. "/scen/" .. k, v) end
end
local KH = "@cert-authority tillandsias-mirror ssh-ed25519 AAAA\n"
local AUTH_OK = "0000 refs/tillandsias/upstream-auth/authorized/" .. (now - 60) .. "\n"
local AUTH_DENIED = "0000 refs/tillandsias/upstream-auth/denied/permission/" .. (now - 60) .. "\n"

local function both(verb, extra, envx, real)
    local e = { PATH = D .. "/bin:/usr/bin:/bin", HOME = env.get("HOME"), PWD = REPO,
        TILLANDSIAS_HOST_PUSH_HOST = "yoga", TILLANDSIAS_HOST_PUSH_DIR = HP, TILLANDSIAS_HOST_PUSH_PORT = "2223" }
    for k, v in pairs(envx or {}) do e[k] = (v ~= false) and v or nil end
    local se = {}; for k, v in pairs(e) do se[k] = v end
    if real then se.CCC_REAL_BANNER = "1" end
    local argv = { BASH, D .. "/harness.sh", verb }
    for _, x in ipairs(extra or {}) do argv[#argv + 1] = x end
    argv.cwd, argv.env, argv.env_unset = REPO, se, { "TILLANDSIAS_*" }
    local s = T:run(argv) -- native-argv: the .sh's own text is the reference
    local largv = { RUNNER, "script", "run", real and DRIVER or (D .. "/stub-driver.lua"), "--", verb }
    for _, x in ipairs(extra or {}) do largv[#largv + 1] = x end
    largv.cwd, largv.env, largv.env_unset = REPO, e, { "TILLANDSIAS_*" }
    return s, T:run(largv)
end
local function same(name, verb, extra, want, wrc, envx, real)
    local s, l = both(verb, extra, envx, real)
    local sv = text.trim(s.stdout or "")
    local lrc, lv = (text.trim(l.stdout or "")):match("^ok:credential%-lane:rc=(%d+):(.*)$")
    local ok = sv == want and s.code == wrc and lv == sv and tonumber(lrc) == s.code and (s.stderr or "") == (l.stderr or "")
    T:arm(name .. " (" .. (sv ~= "" and sv or "<no line>") .. ", rc " .. tostring(s.code) .. ")", ok,
        ("sh=[%s] rc=%s | lua=[%s] rc=%s | raw lua=[%s]\n  sh stderr:  [%s]\n  lua stderr: [%s]"):format(
        sv, tostring(s.code), tostring(lv), tostring(lrc), text.trim(l.stdout or ""), s.stderr or "", l.stderr or ""))
end

-- lane worlds
files(KH, true, true); scen{ banner = "SSH-2.0", auth = AUTH_OK }
same("a wired lane with an authorized upstream", "lane", nil, "ok:host-push-lane:tillandsias-mirror", 0)
same("a forge never has the lane", "lane", nil, "", 1, { TILLANDSIAS_HOST_KIND = "forge" })
same("the no-lane override", "lane", nil, "", 1, { TILLANDSIAS_CCC_NO_LANE = "1" })
files(KH, true, false)
same("no AppRole document", "lane", nil, "", 1)
files(KH, false, true)
same("no host key", "lane", nil, "", 1)
files("ssh-ed25519 AAAA host\n", true, true)
same("known_hosts without @cert-authority", "lane", nil, "", 1)
files(KH, true, true); scen{ auth = AUTH_OK }
same("no banner", "lane", nil, "", 1)
scen{ banner = "HTTP/1.", auth = AUTH_OK }
same("a banner that is not SSH-2.0", "lane", nil, "", 1)
scen{ banner = "SSH-2.0", auth = AUTH_DENIED }
same("wired, but upstream refuses", "lane", nil, "blocked:upstream-push-unauthorized", 2)
scen{ banner = "SSH-2.0", auth = AUTH_OK, relay = "refs/tillandsias/relay-state/broken/credential/1\n" }
same("wired, the mirror broken at the credential layer", "lane", nil, "blocked:mirror-broken:credential", 2)
scen{ banner = "SSH-2.0", auth = AUTH_OK, relay = "refs/tillandsias/relay-state/broken/transport/1\n" }
same("wired, the mirror broken at another layer", "lane", nil, "blocked:mirror-broken:transport", 2)
scen{ banner = "SSH-2.0", auth = AUTH_OK, relay = "refs/tillandsias/relay-state/degraded/transport/1\n" }
same("wired, the mirror only degraded", "lane", nil, "ok:host-push-lane:tillandsias-mirror", 0)
scen{ banner = "SSH-2.0", auth = AUTH_OK }
same("the project name comes from the common git dir", "lane", nil, "ok:host-push-lane:tillandsias-mirror", 0, { TILLANDSIAS_HOST_PUSH_PROJECT = false })

-- with-lane worlds
scen{ banner = "SSH-2.0", auth = AUTH_OK }
same("with-lane: a keyring pass stands", "with-lane", { "ok:git-credential-store", "0" }, "ok:git-credential-store", 0)
same("with-lane: a keyring failure goes through a wired lane", "with-lane", { "missing:no-credential-channel", "1" }, "ok:host-push-lane:tillandsias-mirror", 0)
scen{ banner = "SSH-2.0", auth = AUTH_DENIED }
same("with-lane: a wired lane whose upstream refuses names that refusal", "with-lane", { "missing:no-credential-channel", "1" }, "blocked:upstream-push-unauthorized", 1)
scen{ auth = AUTH_OK }
same("with-lane: no lane leaves the keyring's answer", "with-lane", { "missing:no-credential-channel", "1" }, "missing:no-credential-channel", 1)

-- the REAL banner on both sides, against a closed loopback port
local closed = "1"   -- port 1 (tcpmux) is not served on a fleet host; checked below
local probe = proc.tcp_banner{ host = "127.0.0.1", port = 1, timeout_ms = 1000, max_bytes = 1 }
if probe.status ~= "connect_failed" then
    T:arm("REAL banner premise: 127.0.0.1:1 is closed", false, "something listens on 127.0.0.1:1 here")
else
    scen{ auth = AUTH_OK }
    same("REAL banner on both sides: a closed loopback port is no lane", "lane", nil, "", 1, { TILLANDSIAS_HOST_PUSH_PORT = closed }, true)
end

-- ── teeth: a mutant that ignores a broken relay must redden parity ──
local src = fs.read(MODULE)
local mutated, n = src:gsub('if rstate:sub%(1, 7%) == "broken/" then', 'if false then', 1)
if n ~= 1 then
    T:arm("MUTANT setup: the broken-relay check is present to remove", false, "pattern not found")
else
    fs.write(W.rel .. "/mutant.lua", (fs.read(W.rel .. "/stub-driver.lua"):gsub(
        'local L = require%("common.credential_host_push_lane"%)\n',
        function() return "local L = (function()\n" .. mutated .. "\nend)()\n" end, 1)))
    scen{ banner = "SSH-2.0", auth = AUTH_OK, relay = "refs/tillandsias/relay-state/broken/credential/1\n" }
    local e = { PATH = D .. "/bin:/usr/bin:/bin", HOME = env.get("HOME"), PWD = REPO,
        TILLANDSIAS_HOST_PUSH_HOST = "yoga", TILLANDSIAS_HOST_PUSH_DIR = HP, TILLANDSIAS_HOST_PUSH_PORT = "2223" }
    local m = T:run{ RUNNER, "script", "run", D .. "/mutant.lua", "--", "lane", cwd = REPO, env = e, env_unset = { "TILLANDSIAS_*" } }
    T:arm("MUTANT ignoring a broken relay answers ok where the .sh refuses (parity has teeth)",
        text.contains(m.stdout or "", "ok:credential-lane:rc=0:ok:host-push-lane:"), "mutant said: " .. (m.stdout or "") .. (m.stderr or ""))
end

T:finish({ ok = function(k) return "ok:credential-host-push-lane-parity:" .. k end })
