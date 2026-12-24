#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME
-- inputs: images/inference/lemonade-lane.sh lib/lua/common/
-- @trace order:2936-rsgq, order:543, spec:inference-container
--
-- test-inference-lemonade-flm-pinned.lua — the inference container's Lemonade gets
-- its flm:npu backend (FastFlowLM) only from a pinned fetch, only when an NPU node
-- was passed in, and never runs an unverified archive. Behavioural: the lane's own
-- function runs under a POSIX shell with curl stubbed (no network, no container) and
-- a scratch accel dir standing in for /dev/accel.
--
--   1 the pin is 64 hex and the URL follows FLM_VERSION
--   2 the lane installs FastFlowLM before lemond starts, and checks the digest before unpacking
--   3 with an NPU node and the right digest, flm/npu holds the archive and version.txt
--   4 NEGATIVE CONTROL a wrong digest refuses, names the reason, installs nothing
--   5 a second start does not fetch again
--   6 with no usable NPU node nothing is fetched and nothing installed
--
-- Usage: tillandsias-plan script run scripts/lua/test-inference-lemonade-flm-pinned.lua
-- Verdict: ok:inference-lemonade-flm-pinned:<n> arms | violation:...

local fixture = require "common.fixture"
local shell = require "common.shell"
local T = fixture.new("inference-lemonade-flm-pinned")
local ROOT = fixture.repo_root()
local LANE = fs.read("images/inference/lemonade-lane.sh"):gsub("\r", "")

local pin = LANE:match('FLM_SHA256="%${FLM_SHA256:%-([0-9a-f]+)}"')
T:arm("1a the FastFlowLM archive carries a 64-hex pin", pin ~= nil and #pin == 64, tostring(pin))
T:arm("1b the URL follows FLM_VERSION", text.contains(LANE, "/releases/download/v${FLM_VERSION}/fastflowlm_${FLM_VERSION}_linux.tar.gz"), "URL does not follow FLM_VERSION")
local f = LANE:find("tillandsias_lemonade_flm_install || true", 1, true)
local x = LANE:find('exec "$LEMONADE_BIN"', 1, true)
T:arm("2a the lane installs FastFlowLM before lemond starts", f ~= nil and x ~= nil and f < x, "install=" .. tostring(f) .. " exec=" .. tostring(x))
local body = LANE:match("tillandsias_lemonade_flm_install%(%) {(.-)\n}") or ""
local v, u = body:find('"$FLM_SHA256" ]', 1, true), body:find("tar -xzf", 1, true)
T:arm("2b the digest is checked before the archive is unpacked", v ~= nil and u ~= nil and v < u, "verify=" .. tostring(v) .. " unpack=" .. tostring(u))

local E = {}
for _, k in ipairs{ "PATH", "HOME" } do E[k] = env.get(k) end
-- scrubbed: this fixture runs no plan binary, and must not inherit a caller's runner
E.TILLANDSIAS_SCRIPT_RUNNER_BIN = ""
-- One run: $1 scratch dir, $2 "right"|"wrong" digest, $3 "npu"|"none".
local SCRIPT = [==[
set -u
d="$(cd "$1" && pwd)"; mode="$2"; npu="$3"
mkdir -p "$d/stub" "$d/src/lib" "$d/root" "$d/accel"
printf '#!/bin/sh\necho flm\n' > "$d/src/flm"; chmod +x "$d/src/flm"; printf 'x' > "$d/src/lib/libxrt_core.so.2"
(cd "$d/src" && tar -czf "$d/asset.tgz" flm lib) || { echo "fixture:no-tar"; exit 0; }
[ "$npu" = npu ] && { : > "$d/accel/accel0"; chmod 666 "$d/accel/accel0"; }
cat > "$d/stub/curl" <<'STUB'
#!/bin/sh
out=""; while [ $# -gt 0 ]; do [ "$1" = "-o" ] && { out="$2"; shift; }; shift; done
echo x >> "$FAKE_CALLS"
cp "$FAKE_ASSET" "$out"
STUB
chmod +x "$d/stub/curl"
right="$(sha256sum "$d/asset.tgz" | cut -d" " -f1)"
if [ "$mode" = right ]; then sha="$right"; else sha="$(printf '%064d' 0)"; fi
export FAKE_ASSET="$d/asset.tgz" FAKE_CALLS="$d/calls"
: > "$FAKE_CALLS"
PATH="$d/stub:$PATH"
. ./images/inference/lemonade-lane.sh
LEMONADE_ROOT="$d/root" FLM_SHA256="$sha" FLM_ACCEL_DIR="$d/accel"
command -v tillandsias_lemonade_flm_install >/dev/null 2>&1 || { echo "result:no-function"; exit 0; }
tillandsias_lemonade_flm_install; echo "rc1:$?"
n="$d/root/cache/bin/flm/npu"
[ -x "$n/flm" ] && [ -f "$n/lib/libxrt_core.so.2" ] && echo "present:yes" || echo "present:no"
echo "version:$(cat "$n/version.txt" 2>/dev/null)"
[ -e "$n.partial" ] && echo "partial:left" || echo "partial:none"
tillandsias_lemonade_flm_install; echo "rc2:$?"
echo "calls:$(wc -l < "$FAKE_CALLS" | tr -d ' ')"
]==]

local function run(mode, npu)
    local s = T:scratch(mode .. "-" .. npu)
    -- strict = false: the body sources lemonade-lane.sh and reads each step's rc itself
    local r = shell.run("lemonade-flm-" .. mode .. "-" .. npu, SCRIPT, { args = { s.abs, mode, npu }, cwd = ROOT, env = E,
        strict = false, timeout_ms = 60000 })
    return (r.stdout or "") .. (r.stderr or "")
end

local ok = run("right", "npu")
T:arm("3 with an NPU node and the right digest, flm/npu holds the archive and version.txt",
    text.contains(ok, "rc1:0") and text.contains(ok, "present:yes") and text.contains(ok, "version:v1.0.14")
        and text.contains(ok, "partial:none") and text.contains(ok, "verified (sha256 ok)"), ok:sub(1, 600))
T:arm("5 a second start does not fetch again", text.contains(ok, "rc2:0") and text.contains(ok, "calls:1"), ok:sub(1, 600))
local bad = run("wrong", "npu")
T:arm("4 NEGATIVE CONTROL a wrong digest refuses, names the reason, installs nothing",
    text.contains(bad, "rc1:1") and text.contains(bad, "present:no") and text.contains(bad, "version:\n")
        and text.contains(bad, "partial:none") and text.contains(bad, "engine-integrity-refused:payload-digest-mismatch"), bad:sub(1, 600))
local none = run("right", "none")
T:arm("6 with no usable NPU node nothing is fetched and nothing installed",
    text.contains(none, "rc1:0") and text.contains(none, "present:no") and text.contains(none, "calls:0"), none:sub(1, 600))
T:finish()
