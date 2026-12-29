#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:3085-kg8u, spec:local-web-preview
-- @env PATH HOME
--
-- test-lane-session-dropped-is-could-not-run.lua — a host that closes a lane
-- session before its exit frame makes the lane client exit 69 (could not
-- run), never 1 (images/default/cli/flutter-lane). Found beside 3084-rmab: a
-- dropped session (tray restart, host crash) read exactly like a proof Lean
-- rejected.
--
-- A fake host (socat on a unix socket, one shell script per connection)
-- answers toolchain_prepare "ready", accepts tillandsias/exec, then does what
-- a mode file says.
--   1 DROPPED   it closes before an exit frame: 69 + host_lane=dropped
--               (pre-fix: 1)
--   2 REJECTED  it sends exit 1: 1, no host_lane= line
--   3 PROVED    it sends exit 0: 0
--   4 LEAN      through the lean front, a dropped session exits 69 with a
--               refused:lean: line
--
-- Runs in the forge base image, which carries the client's python3, socat and
-- Lua. Verdict: ok:lane-session-dropped-is-could-not-run:4 arms |
-- violation:... | could-not-run:... where no versioned forge base image exists

local NAME = "lane-session-dropped-is-could-not-run"
local fixture = require "common.fixture"
local T = fixture.new(NAME)
local CLI = "images/default/cli/"
for _, f in ipairs({ "flutter-lane", "lean" }) do
    if not fs.exists(CLI .. f) then verdict.emit("violation:" .. NAME .. ":no-subject", 1, CLI .. f .. " does not exist") end
end

local W = T:scratch("w")
fs.write(W.rel .. "/flutter-lane", fs.read(CLI .. "flutter-lane"))
fs.write(W.rel .. "/lean", fs.read(CLI .. "lean"))
-- One connection: one request line in, the answer out, then the mode's ending.
fs.write(W.rel .. "/host.sh", [=[
IFS= read -r req
case "$req" in
    *toolchain_prepare*) echo '{"jsonrpc":"2.0","id":1,"result":{"structuredContent":{"state":"ready"}}}'; exit 0 ;;
esac
echo '{"jsonrpc":"2.0","id":1,"result":{}}'
case "$(cat "$W/mode")" in
    drop) exit 0 ;;
    exit1) echo '{"out":"ZXJyb3I6IHVuc29sdmVkIGdvYWxzCg==","fd":1}'; echo '{"exit":1}' ;;
    exit0) echo '{"exit":0}' ;;
esac
sleep 1
]=])
-- ARM<n>:rc=<status>:dropped=<0|1>:refused=<reason or ->
fs.write(W.rel .. "/drive.sh", [=[
W="$1"; export W; mkdir -p "$W/proj" "$W/lib"
echo 'lane_socket_state() { echo ready; }' > "$W/lib/lib-lane.sh"
socat UNIX-LISTEN:"$W/mcp.sock",fork SYSTEM:"sh $W/host.sh" 2>/dev/null &
srv=$!
for _ in $(seq 50); do [ -S "$W/mcp.sock" ] && break; sleep 0.1; done
export TILLANDSIAS_CONTROL_SOCKET="$W/mcp.sock" TILLANDSIAS_PROJECT=p TILLANDSIAS_PROJECT_ROOT="$W/proj"
cd "$W/proj" || exit 3
one() { # n mode command...
    n=$1; echo "$2" > "$W/mode"; shift 2
    err=$("$@" 2>&1 </dev/null >/dev/null); rc=$?
    case "$err" in *host_lane=dropped*) d=1 ;; *) d=0 ;; esac
    why=$(printf '%s\n' "$err" | sed -n 's/^refused:lean:\([a-z-]*\) remedy=.*/\1/p' | head -1)
    echo "ARM$n:rc=$rc:dropped=$d:refused=${why:--}"
}
one 1 drop  env TILLANDSIAS_LANE_TOOLCHAIN=lean python3 "$W/flutter-lane" lean Proof.lean
one 2 exit1 env TILLANDSIAS_LANE_TOOLCHAIN=lean python3 "$W/flutter-lane" lean Proof.lean
one 3 exit0 env TILLANDSIAS_LANE_TOOLCHAIN=lean python3 "$W/flutter-lane" lean Proof.lean
printf '#!/bin/sh\nexec python3 %s "$@"\n' "$W/flutter-lane" > "$W/client"; chmod +x "$W/client"
one 4 drop  env TILLANDSIAS_FLUTTER_LIB_DIR="$W/lib" TILLANDSIAS_FLUTTER_LANE_CLIENT="$W/client" lua "$W/lean" Proof.lean
kill "$srv" 2>/dev/null
]=])

local REPO = "localhost/tillandsias-forge-base"
local tags = proc.run({ argv = { "podman", "images", "--filter", "reference=" .. REPO, "--format", "{{.Tag}}" }, timeout_ms = 30000 })
local img
for _, t in ipairs(text.lines(tags.stdout or "")) do if t:match("^v%d") then img = REPO .. ":" .. t; break end end
if not img then verdict.could_not_run(NAME, "no versioned " .. REPO .. " image (it carries python3, socat and Lua)") end
local r = T:run{ "podman", "run", "--rm", "--network=none", "--cap-drop=ALL", "--security-opt=label=disable", "--userns=keep-id",
    "-v", W.abs .. ":/w:ro", "--entrypoint", "bash", img, "-c", "cp -r /w /tmp/w && exec bash /tmp/w/drive.sh /tmp/w", timeout_ms = 120000 }

local arm = {}
for _, l in ipairs(text.lines(r.stdout or "")) do local n, v = l:match("^ARM(%d+):(.*)$"); if n then arm[tonumber(n)] = v end end
local all = (r.stdout or "") .. (r.stderr or "")
local function is(n, want) return arm[n] == want end
T:arm("1 DROPPED a session closed before its exit frame exits 69 host_lane=dropped", is(1, "rc=69:dropped=1:refused=-"), arm[1] or all)
T:arm("2 REJECTED an exit 1 from the host still exits 1", is(2, "rc=1:dropped=0:refused=-"), arm[2] or all)
T:arm("3 PROVED an exit 0 from the host exits 0", is(3, "rc=0:dropped=0:refused=-"), arm[3] or all)
T:arm("4 LEAN through the lean front a dropped session exits 69 with refused:lean:", is(4, "rc=69:dropped=1:refused=host-toolchain-unavailable"), arm[4] or all)
T:finish()
