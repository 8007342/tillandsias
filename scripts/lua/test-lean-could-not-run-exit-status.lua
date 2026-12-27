#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:3084-rmab, spec:local-web-preview
-- @env PATH HOME
--
-- test-lean-could-not-run-exit-status.lua — a Lean call that never ran exits
-- 69 with a refused:lean:<reason> line, on every path, and a proof Lean
-- rejected exits 1 (images/default/cli/lean). Measured on macuahuitl
-- 2026-12-24: a caller reading only the status counted two kernel-checked
-- proofs as rejected when the host answered runtime_busy.
--
-- A stand-in lane client exits with the code a file names, and says what the
-- real one says on that path.
--   1 BUSY       the host refused (runtime_busy; the client exits 69): 69 + refused:lean:
--   2 PREPARING  the image is not ready, try later (the client exits 75): 69 +
--                refused:lean:host-busy (pre-fix: 75 passed through)
--   3 STALE      the lane socket is stale: 69 + refused:lean:lane-stale
--   4 ABSENT     no host lane: 69 + refused:lean:lane-absent
--   5 REJECTED   Lean rejected the proof (exit 1): 1, and no refused: line
--   6 PROVED     Lean accepted (exit 0): 0
--
-- Verdict: ok:lean-could-not-run-exit-status:6 arms | violation:...
--          could-not-run:... where no Lua 5.4 is here and no forge base image

local NAME = "lean-could-not-run-exit-status"
local fixture = require "common.fixture"
local T = fixture.new(NAME)
local SUBJECT = "images/default/cli/lean"
if not fs.exists(SUBJECT) then verdict.emit("violation:" .. NAME .. ":no-subject", 1, SUBJECT .. " does not exist") end

local W = T:scratch("w")
fs.write(W.rel .. "/lean", fs.read(SUBJECT))
fs.write(W.rel .. "/client", [=[
#!/bin/sh
code=$(cat "$W/code")
case "$code" in
    69) echo "lean (tillandsias): runtime_busy: this lean call needs a container of its own" >&2 ;;
    75) echo "Lean is not ready yet; try again in 5 min." >&2 ;;
    1) echo "error: unsolved goals" ;;
esac
exit "$code"
]=])
-- One call per arm: ARM<n>:rc=<status>:refused=<reason or ->.
fs.write(W.rel .. "/drive.sh", [=[
W="$1"; export W; chmod +x "$W/client"
call() { # n lane code
    mkdir -p "$W/$2"; echo "lane_socket_state() { echo $2; }" > "$W/$2/lib-lane.sh"; echo "${3:-0}" > "$W/code"
    err=$(TILLANDSIAS_FLUTTER_LIB_DIR="$W/$2" TILLANDSIAS_FLUTTER_LANE_CLIENT="$W/client" TILLANDSIAS_PROJECT=p \
        lua "$W/lean" Proof.lean 2>&1 >/dev/null); rc=$?
    why=$(printf '%s\n' "$err" | sed -n 's/^refused:lean:\([a-z-]*\) remedy=.*/\1/p' | head -1)
    echo "ARM$1:rc=$rc:refused=${why:--}"
}
call 1 ready 69; call 2 ready 75; call 3 stale; call 4 absent; call 5 ready 1; call 6 ready 0
]=])

local lua_ok = not fixture.is_windows and proc.run{ argv = { "lua", "-e", "assert(_VERSION == 'Lua 5.4')" }, timeout_ms = 10000 }
local r
if lua_ok and lua_ok.code == 0 then
    r = T:run{ fixture.posix_shell(), W.abs .. "/drive.sh", W.abs, timeout_ms = 60000 }
else
    local REPO = "localhost/tillandsias-forge-base"
    local tags = proc.run({ argv = { "podman", "images", "--filter", "reference=" .. REPO, "--format", "{{.Tag}}" }, timeout_ms = 30000 })
    local img
    for _, t in ipairs(text.lines(tags.stdout or "")) do if t:match("^v%d") then img = REPO .. ":" .. t; break end end
    if not img then verdict.could_not_run(NAME, "no Lua 5.4 here and no versioned " .. REPO .. " image") end
    r = T:run{ "podman", "run", "--rm", "--network=none", "--cap-drop=ALL", "--security-opt=label=disable", "--userns=keep-id",
        "-v", W.abs .. ":/w:ro", "--entrypoint", "bash", img, "-c", "cp -r /w /tmp/w && exec bash /tmp/w/drive.sh /tmp/w", timeout_ms = 120000 }
end
local arm = {}
for _, l in ipairs(text.lines(r.stdout or "")) do local n, v = l:match("^ARM(%d+):(.*)$"); if n then arm[tonumber(n)] = v end end
local all = (r.stdout or "") .. (r.stderr or "")
local function is(n, want) return arm[n] == want end
T:arm("1 BUSY a host refusal exits 69 with a refused:lean: line", is(1, "rc=69:refused=host-toolchain-unavailable"), arm[1] or all)
T:arm("2 PREPARING not-ready-try-later exits 69 refused:lean:host-busy, not 75", is(2, "rc=69:refused=host-busy"), arm[2] or all)
T:arm("3 STALE a stale lane exits 69 refused:lean:lane-stale", is(3, "rc=69:refused=lane-stale"), arm[3] or all)
T:arm("4 ABSENT no host lane exits 69 refused:lean:lane-absent", is(4, "rc=69:refused=lane-absent"), arm[4] or all)
T:arm("5 REJECTED a rejected proof exits 1 with no refused: line", is(5, "rc=1:refused=-"), arm[5] or all)
T:arm("6 PROVED an accepted proof exits 0", is(6, "rc=0:refused=-"), arm[6] or all)
T:finish()
