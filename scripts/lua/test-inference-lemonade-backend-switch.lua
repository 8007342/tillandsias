#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME
-- inputs: images/inference/lemonade-lane.sh lib/lua/common/
-- @trace order:2933-f9n7, order:2557-9tjn, spec:inference-container
--
-- test-inference-lemonade-backend-switch.lua — a model volume first provisioned with one
-- llama.cpp backend must end up serving the one the host asks for now. The lane locks
-- lemond's downloads (no_fetch_executables=true) and lemond saves that in the volume, so a
-- vulkan volume refused cuda on every later start and kept serving vulkan.
--
-- Behavioural: the lane's own provision function runs against a stub `lemonade` CLI that
-- keeps lemond 2026.50.5's measured rules (lenovinha, 2026-12-17):
--   * `backends install X` is refused while no_fetch_executables is true, unless X is held;
--   * `config set llamacpp.backend=X` is refused unless X is held (or auto), locked or not;
--   * a refused `config set` applies NONE of its keys.
--
--   1 SWITCH   a locked vulkan volume asked for cuda ends on cuda, and locked again
--   2 FRESH    an empty volume asked for cuda ends on cuda, and locked
--   3 FAILED   a failed install stays on vulkan, says so, and is locked again
--   4 SETTINGS ctx_size and max_loaded_models are applied in all three
--   5 MUTANT   without the unlock, arm 1's volume stays on vulkan (arm 1 catches it)
--
-- Usage: tillandsias-plan script run scripts/lua/test-inference-lemonade-backend-switch.lua
-- Verdict: ok:inference-lemonade-backend-switch:<n> arms | violation:...

local fixture = require "common.fixture"
local shell = require "common.shell"
local T = fixture.new("inference-lemonade-backend-switch")
local ROOT = fixture.repo_root()
local LANE = fs.read("images/inference/lemonade-lane.sh"):gsub("\r", "")

local E = {}
for _, k in ipairs{ "PATH", "HOME" } do E[k] = env.get(k) end
E.TILLANDSIAS_SCRIPT_RUNNER_BIN = ""

-- $1 scratch dir, $2 lane file, $3 backend held at start ("" = fresh volume), $4 "offline" fails installs
local SCRIPT = [==[
set -u
d="$1"; lane="$2"; held="$3"; net="$4"
mkdir -p "$d/state/held" "$d/tools"
echo auto > "$d/state/llamacpp.backend"; echo false > "$d/state/no_fetch_executables"
if [ -n "$held" ]; then
  : > "$d/state/held/$held"; echo "$held" > "$d/state/llamacpp.backend"; echo true > "$d/state/no_fetch_executables"
fi
cat > "$d/tools/lemonade" <<'STUB'
#!/bin/sh
st="$FAKE_STATE"
while [ $# -gt 0 ]; do case "$1" in --host | --port) shift 2 ;; *) break ;; esac; done
case "$1 ${2:-}" in
  "status ") exit 0 ;;
  "backends install")
    b="${3#llamacpp:}"
    [ -e "$st/held/$b" ] && exit 0
    [ "$(cat "$st/no_fetch_executables")" = true ] && exit 1
    [ "$FAKE_NET" = offline ] && exit 1
    : > "$st/held/$b"; exit 0 ;;
  "config set")
    shift 2
    for kv in "$@"; do case "$kv" in
      llamacpp.backend=auto) ;;
      llamacpp.backend=*) [ -e "$st/held/${kv#*=}" ] || exit 1 ;;
    esac; done
    for kv in "$@"; do printf '%s\n' "${kv#*=}" > "$st/${kv%%=*}"; done
    exit 0 ;;
esac
exit 1
STUB
chmod +x "$d/tools/lemonade"
export FAKE_STATE="$d/state" FAKE_NET="$net"
export TILLANDSIAS_LEMONADE_BACKEND=cuda TILLANDSIAS_LEMONADE_PRELOAD="" TILLANDSIAS_LEMONADE_CUDA_RESIDENT=""
LEMONADE_BIN="$d/tools/lemond"
. "$lane"
tillandsias_lemonade_provision
for k in llamacpp.backend no_fetch_executables ctx_size max_loaded_models; do
  echo "state:$k=$(cat "$d/state/$k" 2>/dev/null)"
done
]==]

local function run(name, held, net, lane_text)
    local s = T:scratch(name)
    local lane = s.rel .. "/lane.sh"
    fs.write(lane, lane_text or LANE)
    -- strict = false: the body sources the lane, which handles each step's rc itself
    local r = shell.run("lemonade-backend-" .. name, SCRIPT, { args = { s.abs, s.abs .. "/lane.sh", held, net }, cwd = ROOT,
        env = E, strict = false, timeout_ms = 60000 })
    return (r.stdout or "") .. (r.stderr or "")
end
local function has(o, ...)
    for _, s in ipairs{ ... } do if not text.contains(o, s) then return false end end
    return true
end
local CUDA, VULKAN, LOCKED = "state:llamacpp.backend=cuda", "state:llamacpp.backend=vulkan", "state:no_fetch_executables=true"

local sw = run("switch", "vulkan", "online")
T:arm("1 SWITCH a locked vulkan volume asked for cuda serves cuda, locked again",
    has(sw, CUDA, LOCKED, "backend llamacpp:cuda ready"), sw:sub(1, 700))
local fr = run("fresh", "", "online")
T:arm("2 FRESH an empty volume asked for cuda serves cuda, locked", has(fr, CUDA, LOCKED, "backend llamacpp:cuda ready"), fr:sub(1, 700))
local of = run("failed", "vulkan", "offline")
T:arm("3 FAILED a failed install keeps vulkan, says so, and is locked again",
    has(of, VULKAN, LOCKED, "llamacpp:cuda install failed") and not text.contains(of, "cuda ready"), of:sub(1, 700))
local set = true
for _, o in ipairs{ sw, fr, of } do set = set and has(o, "state:ctx_size=32768", "state:max_loaded_models=3") end
T:arm("4 SETTINGS ctx_size and max_loaded_models are applied in every case", set, of:sub(1, 700))
local mutant, n = LANE:gsub("no_fetch_executables=false", "broadcast=false")
local mu = run("mutant", "vulkan", "online", mutant)
T:arm("5 MUTANT without the unlock the vulkan volume stays on vulkan", n >= 1 and has(mu, VULKAN, "install failed"), "replaced=" .. n .. " " .. mu:sub(1, 600))
T:finish()
