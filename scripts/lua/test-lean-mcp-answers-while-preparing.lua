#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2998-pend, spec:lean-forge-toolchain
-- @env PATH HOME XDG_RUNTIME_DIR
--
-- test-lean-mcp-answers-while-preparing.lua — `lean-mcp` in a Lean project whose
-- image is not built yet (images/default/cli/lean, lean-mcp-front.lua). The
-- harness gives a server about 30 s; the first build takes minutes.
--
-- A stand-in lane client prints the real one's progress line until a gate file
-- appears, then speaks MCP. It logs every line it is sent.
--   1 INIT      initialize is answered in under 2 s while preparing, with the
--               request's own id and protocol version
--   2 TOOLS     tools/list lists the pinned server's tools while preparing, and
--               none of the four remote ones
--   3 CALL      a call while preparing gets the progress line, not an error, and
--               the request's id even when an argument is also named "id"
--   4 HANDOVER  after the gate opens, the next call in the same session is the
--               real server's answer
--   13 INSTRUCTIONS initialize names no turned-off remote search tool (3073-mlsr:
--               the pinned server's text advertised four), and names mathlib_search
--   5 ORDER     the real server saw initialize, initialized, then the call, and
--               the harness saw one answer to initialize
--   6 FAILED    a client that gives up (69): the call is an error with its reason
--   7 RETRY     and the next call starts it again and is answered for real
--   8 BUSY      a client that exits 75 (try later) is not an error
--   9 DIES      a server that ends mid-session ends lean-mcp too
--  10 LEAVES    a harness that leaves while preparing leaves no client behind
--  11 PIN       the snapshot is of the version images/lean installs
--  12 CONTROL   without the snapshot it starts the client the plain way, and
--               initialize gets no answer while preparing (the defect)
--
-- Runs with this host's Lua 5.4 on Linux, else in the forge base image.
--
-- Verdict: ok:lean-mcp-answers-while-preparing:<n> arms | violation:...
--          could-not-run:... where neither is available

local NAME = "lean-mcp-answers-while-preparing"
local fixture = require "common.fixture"
local T = fixture.new(NAME)
local CLI = "images/default/cli/"
for _, f in ipairs({ "lean", "lean-mcp-front.lua", "lean-mcp-snapshot.jsonl" }) do
    if not fs.exists(CLI .. f) then verdict.emit("violation:" .. NAME .. ":no-subject", 1, CLI .. f .. " does not exist") end
end

local W = T:scratch("w")
fs.mkdir(W.rel .. "/lib"); fs.mkdir(W.rel .. "/plain"); fs.mkdir(W.rel .. "/src")
fs.write(W.rel .. "/src/lean-toolchain", "leanprover/lean4:v4.37.1\n")
for _, d in ipairs({ "/lib", "/plain" }) do
    fs.write(W.rel .. d .. "/lib-lane.sh", "lane_socket_state() { echo ready; }\n")
    fs.write(W.rel .. d .. "/lean-mcp-front.lua", fs.read(CLI .. "lean-mcp-front.lua"))
end
fs.write(W.rel .. "/lib/lean-mcp-snapshot.jsonl", fs.read(CLI .. "lean-mcp-snapshot.jsonl"))
fs.write(W.rel .. "/lean-mcp", fs.read(CLI .. "lean"))
fs.write(W.rel .. "/client", [=[
#!/usr/bin/env lua
local S = os.getenv("S")
local function has(n) local f = io.open(S .. "/" .. n); if f then f:close() end return f ~= nil end
local function log(s) local f = io.open(S .. "/log", "a"); f:write(s, "\n"); f:close() end
local pid = io.open("/proc/self/stat"):read("a"):match("^%d+")
local f = io.open(S .. "/client.pid", "w"); f:write(pid); f:close()
log("start")
if has("give-up") then io.stderr:write("lean (tillandsias): the image failed to build\n"); os.exit(69) end
if has("try-later") then io.stderr:write("Lean is not ready yet; try again in 5 min.\n"); os.exit(75) end
io.stderr:write("Preparing Lean (one time, a few minutes): step 3/9, 12 s\n"); io.stderr:flush()
while not has("gate") do os.execute("sleep 0.1") end
for line in io.stdin:lines() do
    log(line)
    if line:find('"die"', 1, true) then os.exit(1) end
    local id = line:match('"id":("tillandsias[^"]*")') or line:match('"id":(%d+)}$')
    if id then io.stdout:write('{"jsonrpc":"2.0","id":' .. id .. ',"result":{"real":true}}\n'); io.stdout:flush() end
end
]=])

-- Each session is a fifo the script writes to, so requests can wait for events.
fs.write(W.rel .. "/drive.sh", [=[
cd "$1" || exit 1
chmod +x client lean-mcp
B="$PWD"
export TILLANDSIAS_PROJECT=demo TILLANDSIAS_PROJECT_ROOT="$B/src" TILLANDSIAS_FLUTTER_LANE_CLIENT="$B/client" TILLANDSIAS_LEAN_MCP_CALL_WAIT_S=2
INIT='{"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"t","version":"0"}},"jsonrpc":"2.0","id":7}'
call() { printf '{"method":"tools/call","params":{"name":"lean_goal","arguments":{"id":99,"x":"%s"}},"jsonrpc":"2.0","id":%s}\n' "$2" "$1"; }
now() { date +%s%N; }
open() { # <name> <libdir>
    export S="$B/s-$1"; mkdir -p "$S"; mkfifo "$S/in"; shift_lib="$2"; [ -z "$3" ] || : > "$S/$3"
    TILLANDSIAS_FLUTTER_LIB_DIR="$B/$2" ./lean-mcp < "$S/in" > "$S/out" 2> "$S/err" &
    FRONT=$!; exec 8> "$S/in"
}
answer() { # <id> <tenths>: wait for that answer
    n=0; while ! grep -q "\"id\":$1," "$S/out" && [ "$n" -lt "$2" ]; do sleep 0.1; n=$((n+1)); done
    grep "\"id\":$1," "$S/out" | head -1 | cut -c1-400
}
gone() { n=0; while kill -0 "$1" 2>/dev/null && [ "$n" -lt 50 ]; do sleep 0.1; n=$((n+1)); done; kill -0 "$1" 2>/dev/null && echo no || echo yes; }

open main lib
t=$(now); echo "$INIT" >&8; answer 7 100 >/dev/null; t=$(( ($(now) - t) / 1000000 ))
echo "ARM1:ms=$t:proto=$(grep "\"id\":7," "$S/out" | grep -c '"protocolVersion":"2024-11-05"')"
i=$(grep '"id":7,' "$S/out" | head -1)
echo "ARM13:dead=$(echo "$i" | grep -oE 'lean_(leansearch|loogle|leanfinder|hammer_premise)' | wc -l | tr -d ' '):search=$(echo "$i" | grep -c 'mathlib_search'):local=$(echo "$i" | grep -c 'lean_local_search')"
echo '{"method":"notifications/initialized","jsonrpc":"2.0"}' >&8
echo '{"method":"tools/list","jsonrpc":"2.0","id":8}' >&8; answer 8 30 >/dev/null
l=$(grep '"id":8,' "$S/out")
echo "ARM2:goal=$(echo "$l" | grep -c '"name":"lean_goal"'):remote=$(echo "$l" | grep -cE '"name":"lean_(leansearch|loogle|leanfinder|hammer_premise)"')"
call 9 a >&8; echo "ARM3:$(answer 9 60)"
: > "$S/gate"; call 10 b >&8; echo "ARM4:$(answer 10 60)"
echo "ARM5:log=$(sed -E 's/.*"method":"([^"]*)".*/\1/' "$S/log" | tr '\n' ' '):inits=$(grep -c '"id":7,' "$S/out"):own=$(grep -c 'tillandsias-lean-init' "$S/out")"
exec 8>&-; gone "$FRONT" >/dev/null

open fail lib give-up
echo "$INIT" >&8; answer 7 30 >/dev/null; n=0; sleep 0.5; call 9 a >&8; echo "ARM6:$(answer 9 60)"
rm -f "$S/give-up"; : > "$S/gate"; call 10 b >&8; echo "ARM7:$(answer 10 60)"
exec 8>&-; gone "$FRONT" >/dev/null

open busy lib try-later
echo "$INIT" >&8; answer 7 30 >/dev/null; sleep 0.5; call 9 a >&8; echo "ARM8:$(answer 9 60)"
exec 8>&-; gone "$FRONT" >/dev/null

open die lib gate
echo "$INIT" >&8; answer 7 30 >/dev/null; call 9 a >&8; r=$(answer 9 60 | grep -c '"real":true'); call 10 die >&8
echo "ARM9:real=$r:gone=$(gone "$FRONT")"; exec 8>&-

open leave lib
echo "$INIT" >&8; answer 7 30 >/dev/null; n=0; while [ ! -s "$S/client.pid" ] && [ $n -lt 30 ]; do sleep 0.1; n=$((n+1)); done
c=$(cat "$S/client.pid"); kill -0 "$c" 2>/dev/null && was=yes || was=no; exec 8>&-
echo "ARM10:was=$was:front=$(gone "$FRONT"):client=$(gone "$c")"

open plain plain
echo "$INIT" >&8; echo "ARM12:answered=$(answer 7 30 | grep -c id):started=$(grep -c start "$S/log")"
: > "$S/gate"; exec 8>&-; gone "$FRONT" >/dev/null
echo DONE
]=])

local lua_ok = not fixture.is_windows and proc.run{ argv = { "lua", "-e", "assert(_VERSION == 'Lua 5.4'); assert(io.open('/proc/self/stat'))" }, timeout_ms = 10000 }
local r
if lua_ok and lua_ok.code == 0 then
    r = T:run{ fixture.posix_shell(), W.abs .. "/drive.sh", W.abs, timeout_ms = 120000 }
else
    local REPO = "localhost/tillandsias-forge-base"
    local tags = proc.run({ argv = { "podman", "images", "--filter", "reference=" .. REPO, "--format", "{{.Tag}}" }, timeout_ms = 30000 })
    local img
    for _, t in ipairs(text.lines(tags.stdout or "")) do if t:match("^v%d") then img = REPO .. ":" .. t; break end end
    if not img then verdict.could_not_run(NAME, "no Lua 5.4 with /proc here and no versioned " .. REPO .. " image") end
    r = T:run{ "podman", "run", "--rm", "--network=none", "--cap-drop=ALL", "--security-opt=label=disable", "--userns=keep-id",
        "-v", W.abs .. ":/w:ro", "--entrypoint", "bash", img, "-c", "cp -r /w /tmp/w && exec bash /tmp/w/drive.sh /tmp/w", timeout_ms = 180000 }
end

local arm = {}
for _, l in ipairs(text.lines(r.stdout or "")) do local n, v = l:match("^ARM(%d+):(.*)$"); if n then arm[tonumber(n)] = v end end
local all = (r.stdout or "") .. (r.stderr or "")
local function has(n, s) return (arm[n] or ""):find(s, 1, true) ~= nil end
local ms = tonumber((arm[1] or ""):match("^ms=(%d+)"))
T:arm("1 INIT initialize is answered in under 2 s while preparing", ms ~= nil and ms < 2000 and has(1, "proto=1"), arm[1] or all)
T:arm("2 TOOLS the pinned server's tools are listed, the remote ones are not", has(2, "goal=1:remote=0"), arm[2])
T:arm("3 CALL a call while preparing gets the progress line under its own id",
    has(3, "step 3/9") and has(3, '"isError":false') and has(3, '"id":9,'), arm[3])
T:arm("4 HANDOVER the next call in the same session is the real server's", has(4, '"real":true'), arm[4])
T:arm("5 ORDER the real server is initialised once, and the harness sees one answer",
    has(5, "log=start initialize notifications/initialized tools/call :inits=1:own=0"), arm[5])
T:arm("6 FAILED a client that gave up is an error with its reason", has(6, "the image failed to build") and has(6, '"isError":true'), arm[6])
T:arm("7 RETRY the next call starts it again", has(7, '"real":true'), arm[7])
T:arm("8 BUSY try-later is not an error", has(8, "try again in 5 min") and has(8, '"isError":false'), arm[8])
T:arm("9 DIES a server that ends mid-session ends lean-mcp", has(9, "real=1:gone=yes"), arm[9])
T:arm("10 LEAVES no client is left when the harness leaves", has(10, "was=yes:front=yes:client=yes"), arm[10])
local pin = (fs.read("images/lean/lean-lsp-mcp.requirements.txt") or ""):match("\nlean%-lsp%-mcp==([%w.]+)")
T:arm("11 PIN the snapshot is of the pinned version",
    pin ~= nil and fs.read(CLI .. "lean-mcp-snapshot.jsonl"):find('"serverInfo":{"name":"Lean LSP","version":"' .. pin .. '"}', 1, true) ~= nil, tostring(pin))
T:arm("12 CONTROL without the snapshot initialize waits for the image", has(12, "answered=0:started=1"), arm[12])
-- 3073-mlsr: the instructions name no tool tools/list lacks, and say where search is.
T:arm("13 INSTRUCTIONS name none of the turned-off search tools and point at mathlib_search",
    has(13, "dead=0:search=1:local=1"), arm[13])
T:finish{}
