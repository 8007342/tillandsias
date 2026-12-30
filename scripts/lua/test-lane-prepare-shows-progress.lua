#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:3102-blnd, spec:local-web-preview
-- @env PATH HOME
--
-- test-lane-prepare-shows-progress.lua — while the host builds a toolchain image,
-- the lane client (images/default/cli/flutter-lane, which also serves blender-python
-- and lean) prints a status line at least every 30 s of build time to a caller that
-- is not a terminal, which is how an agent runs it.
--
-- memo-windows 2026-12-27: the first Blender build downloaded 427 MB and showed the
-- caller nothing until it ended. The old client printed only when elapsed_s % 30 < 3,
-- and elapsed_s advances by the poll interval plus call latency, so the window can be
-- skipped poll after poll.
--
-- A fake host (socat, one shell per connection) answers toolchain_prepare "preparing"
-- with elapsed_s 4, 14, 25, 35, 46, 56, 67, 77, 88, 98 (a drifting 10 s poll; none of
-- them after the first is within 3 s of a multiple of 30), then "ready", then exit 0.
--   1 FIRST   the first poll prints a line
--   2 STEADY  no two printed lines are more than 30 s of build time apart, and the
--             last one is within 30 s of the end            (pre-fix: one line only)
--   3 READY   the client says Blender is ready and exits 0
--
-- Runs in the forge base image, which carries the client's python3, socat and Lua.
-- Verdict: ok:lane-prepare-shows-progress:3 arms | violation:... | could-not-run:...

local NAME = "lane-prepare-shows-progress"
local fixture = require "common.fixture"
local T = fixture.new(NAME)
local CLI = "images/default/cli/flutter-lane"
if not fs.exists(CLI) then verdict.emit("violation:" .. NAME .. ":no-subject", 1, CLI .. " does not exist") end

local W = T:scratch("w")
fs.write(W.rel .. "/flutter-lane", fs.read(CLI))
fs.write(W.rel .. "/host.sh", [=[
IFS= read -r req
case "$req" in
    *toolchain_prepare*)
        n=$(cat "$W/polls" 2>/dev/null || echo 0); n=$((n + 1)); echo "$n" > "$W/polls"
        e=$(echo "4 14 25 35 46 56 67 77 88 98" | cut -d' ' -f"$n")
        if [ -n "$e" ]; then
            echo '{"jsonrpc":"2.0","id":1,"result":{"structuredContent":{"state":"preparing","toolchain":"blender","elapsed_s":'"$e"',"retry_after_s":1,"step":2,"total":3}}}'
        else
            echo '{"jsonrpc":"2.0","id":1,"result":{"structuredContent":{"state":"ready"}}}'
        fi
        exit 0 ;;
esac
echo '{"jsonrpc":"2.0","id":1,"result":{}}'
echo '{"exit":0}'
sleep 1
]=])
fs.write(W.rel .. "/drive.sh", [=[
W="$1"; export W; mkdir -p "$W/proj"
socat UNIX-LISTEN:"$W/mcp.sock",fork SYSTEM:"sh $W/host.sh" 2>/dev/null &
srv=$!
for _ in $(seq 50); do [ -S "$W/mcp.sock" ] && break; sleep 0.1; done
export TILLANDSIAS_CONTROL_SOCKET="$W/mcp.sock" TILLANDSIAS_PROJECT=p TILLANDSIAS_PROJECT_ROOT="$W/proj"
cd "$W/proj" || exit 3
chmod +x "$W/flutter-lane"  # as the Containerfile installs it
TILLANDSIAS_LANE_TOOLCHAIN=blender "$W/flutter-lane" blender-python --version </dev/null >/dev/null 2>"$W/err"
echo "RC:$?"
sed 's/^/ERR:/' "$W/err"
kill "$srv" 2>/dev/null
]=])

local REPO = "localhost/tillandsias-forge-base"
local tags = proc.run({ argv = { "podman", "images", "--filter", "reference=" .. REPO, "--format", "{{.Tag}}" }, timeout_ms = 30000 })
local img
for _, t in ipairs(text.lines(tags.stdout or "")) do if t:match("^v%d") then img = REPO .. ":" .. t; break end end
if not img then verdict.could_not_run(NAME, "no versioned " .. REPO .. " image (it carries python3, socat and Lua)") end
local r = T:run{ "podman", "run", "--rm", "--network=none", "--cap-drop=ALL", "--security-opt=label=disable", "--userns=keep-id",
    "-v", W.abs .. ":/w:ro", "--entrypoint", "bash", img, "-c", "cp -r /w /tmp/w && exec bash /tmp/w/drive.sh /tmp/w", timeout_ms = 120000 }

local rc, shown, ready = nil, {}, false
for _, l in ipairs(text.lines(r.stdout or "")) do
    local c = l:match("^RC:(%d+)$"); if c then rc = tonumber(c) end
    local e = l:match("^ERR:Preparing Blender.-, (%d+) s")
    if e then shown[#shown + 1] = tonumber(e) end
    if l:match("^ERR:Blender is ready%.") then ready = true end
end
local all = (r.stdout or "") .. (r.stderr or "")
if rc == nil then T:refuse("premise", "the client never ran in the image: " .. all) end
local gap_ok = #shown >= 1
for i = 2, #shown do if shown[i] - shown[i - 1] > 30 then gap_ok = false end end
if #shown >= 1 and 98 - shown[#shown] > 30 then gap_ok = false end
T:arm("1 FIRST the first poll prints a line", shown[1] == 4, all)
T:arm("2 STEADY a line at least every 30 s of build time", gap_ok, "printed at: " .. table.concat(shown, ","))
T:arm("3 READY the client says Blender is ready and exits 0", ready and rc == 0, all)
T:finish()
