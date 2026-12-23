#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME
-- inputs: images/inference/lemonade-lane.sh lib/lua/common/
-- @trace order:2874-i4tf, order:2867-9nkg, spec:inference-container
--
-- test-inference-lemonade-web-app-provisioned.lua — lemond serves its browser UI at /
-- only when resources/web-app sits beside the binary at start (upstream web_ui.cpp
-- registers the route behind fs::exists), and the embeddable tarball ships none. The
-- lane fetches the release rpm of the same version, checks its pinned SHA-256 BEFORE
-- unpacking, and places resources/web-app/index.html beside lemond. Behavioural: the
-- lane's own function runs under a POSIX shell with curl and rpm2archive stubbed (no
-- network, no container).
--
--   1 the web-app asset carries a 64-hex pin and names the pinned version
--   2 the lane installs the web app after the engine and before exec lemond
--   3 with the right digest web-app/index.html is present after install
--   4 NEGATIVE CONTROL a wrong digest refuses, names the reason, installs nothing
--   5 an installed web app is not fetched again
--
-- Usage: tillandsias-plan script run scripts/lua/test-inference-lemonade-web-app-provisioned.lua
-- Verdict: ok:inference-lemonade-web-app-provisioned:<n> arms | violation:...

local fixture = require "common.fixture"
local shell = require "common.shell"
local T = fixture.new("inference-lemonade-web-app-provisioned")
local ROOT = fixture.repo_root()
local LANE = fs.read("images/inference/lemonade-lane.sh"):gsub("\r", "")

local pin = LANE:match('LEMONADE_WEBAPP_SHA256="%${LEMONADE_WEBAPP_SHA256:%-([0-9a-f]+)}"')
T:arm("1a the web-app asset carries a 64-hex pin", pin ~= nil and #pin == 64, tostring(pin))
T:arm("1b the web-app asset is the rpm of the pinned version",
    text.contains(LANE, 'lemonade-server-${LEMONADE_VERSION}-fc44.x86_64.rpm'), "asset does not follow LEMONADE_VERSION")
local i = LANE:find("tillandsias_lemonade_install || exit 0", 1, true)
local w = LANE:find("tillandsias_lemonade_webapp_install || true", 1, true)
local x = LANE:find('exec "$LEMONADE_BIN"', 1, true)
T:arm("2 the lane installs the web app after the engine, before lemond starts",
    i ~= nil and w ~= nil and x ~= nil and i < w and w < x, "install=" .. tostring(i) .. " webapp=" .. tostring(w) .. " exec=" .. tostring(x))

local E = {}
for _, k in ipairs{ "PATH", "HOME" } do E[k] = env.get(k) end
-- scrubbed: this fixture runs no plan binary, and must not inherit a caller's runner
E.TILLANDSIAS_SCRIPT_RUNNER_BIN = ""
-- One run: $1 scratch dir, $2 "right"|"wrong" digest. Prints markers the arms read.
local SCRIPT = [==[
set -u
d="$(cd "$1" && pwd)"; mode="$2"
mkdir -p "$d/stub" "$d/src/opt/share/lemonade-server/resources/web-app" "$d/tools"
printf '<html><head></head><body>lemonade</body></html>\n' > "$d/src/opt/share/lemonade-server/resources/web-app/index.html"
(cd "$d/src" && tar -czf "$d/asset.rpm" ./opt) || { echo "fixture:no-tar"; exit 0; }
cat > "$d/stub/curl" <<'STUB'
#!/bin/sh
out=""; while [ $# -gt 0 ]; do [ "$1" = "-o" ] && { out="$2"; shift; }; shift; done
echo x >> "$FAKE_CALLS"
cp "$FAKE_ASSET" "$out"
STUB
printf '#!/bin/sh\nexec cat\n' > "$d/stub/rpm2archive"
chmod +x "$d/stub/curl" "$d/stub/rpm2archive"
right="$(sha256sum "$d/asset.rpm" | cut -d" " -f1)"
if [ "$mode" = right ]; then sha="$right"; else sha="$(printf '%064d' 0)"; fi
export FAKE_ASSET="$d/asset.rpm" FAKE_CALLS="$d/calls"
: > "$FAKE_CALLS"
PATH="$d/stub:$PATH"
LEMONADE_BIN="$d/tools/lemond" LEMONADE_WEBAPP_SHA256="$sha"
. ./images/inference/lemonade-lane.sh
LEMONADE_BIN="$d/tools/lemond" LEMONADE_WEBAPP_SHA256="$sha"
command -v tillandsias_lemonade_webapp_install >/dev/null 2>&1 || { echo "result:no-function"; exit 0; }
tillandsias_lemonade_webapp_install; echo "rc1:$?"
[ -f "$d/tools/resources/web-app/index.html" ] && echo "present:yes" || echo "present:no"
tillandsias_lemonade_webapp_install; echo "rc2:$?"
echo "calls:$(wc -l < "$FAKE_CALLS" | tr -d ' ')"
]==]

local function run(mode)
    local s = T:scratch(mode)
    -- strict = false: the body sources lemonade-lane.sh and reads each step's rc itself
    local r = shell.run("lemonade-webapp-" .. mode, SCRIPT, { args = { s.abs, mode }, cwd = ROOT, env = E,
        strict = false, timeout_ms = 60000 })
    return (r.stdout or "") .. (r.stderr or "")
end

local ok = run("right")
T:arm("3 with the right digest web-app/index.html is present after install",
    text.contains(ok, "rc1:0") and text.contains(ok, "present:yes") and text.contains(ok, "verified (sha256 ok) and installed beside lemond"), ok:sub(1, 600))
T:arm("5 an installed web app is not fetched again", text.contains(ok, "rc2:0") and text.contains(ok, "calls:1"), ok:sub(1, 600))
local bad = run("wrong")
T:arm("4 NEGATIVE CONTROL a wrong digest refuses, names the reason, installs nothing",
    text.contains(bad, "rc1:1") and text.contains(bad, "present:no")
        and text.contains(bad, "webapp-integrity-refused:payload-digest-mismatch"), bad:sub(1, 600))
T:finish()
