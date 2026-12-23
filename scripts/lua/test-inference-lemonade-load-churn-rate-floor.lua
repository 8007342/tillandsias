#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME
-- inputs: images/inference/lemonade-lane.sh lib/lua/common/
-- @trace order:2557-9tjn, spec:inference-container
--
-- test-inference-lemonade-load-churn-rate-floor.lua — alternating model loads on memo's
-- Radeon 780M (ROCm and Vulkan builds taking turns, one load every 3-6 s) hard-froze the
-- display on 2026-12-01. The lane must keep ONE llama.cpp GPU runtime per container and
-- send its loads through one serialised gate with a per-device load-rate floor.
--
-- Hermetic: a stub `lemonade` CLI and a stub `curl` on PATH stand in for lemond. No model
-- is loaded and no GPU is touched.
--
--   1 PIN       per profile the lane selects exactly one llamacpp backend (cpu, gpu-vulkan
--               and gpu-rocm -> vulkan, gpu-rocm asked for rocm -> rocm, gpu-cuda -> cuda) and,
--               off gpu-cuda, removes every other GPU build the volume holds
--   2 FLOOR     two back-to-back evicting loads are spaced >= the floor, with the wait note
--   3 SERIAL    two concurrent loads never overlap (flock)
--   4 RESIDENT  a load of an already-resident model is not delayed by a fresh floor
--   5 CONTROL   every other `config set` the lane sends is byte-identical to before
--   6 MUTANT    without the floor's sleep, arm 2's check fails
--
-- Usage: tillandsias-plan script run scripts/lua/test-inference-lemonade-load-churn-rate-floor.lua
-- Verdict: ok:inference-lemonade-load-churn-rate-floor:<n> arms | violation:...

local fixture = require "common.fixture"
local shell = require "common.shell"
local T = fixture.new("inference-lemonade-load-churn-rate-floor")
local ROOT = fixture.repo_root()
local LANE = fs.read("images/inference/lemonade-lane.sh"):gsub("\r", "")

local E = {}
for _, k in ipairs{ "PATH", "HOME" } do E[k] = env.get(k) end
E.TILLANDSIAS_SCRIPT_RUNNER_BIN = ""

-- Shared stubs. $d/state/held/<b> = a backend dir in the volume; $d/calls = CLI log;
-- $d/loads = "start|end <ns> <model>"; $d/state/health.json = what /health answers.
local STUBS = [==[
set -u
d="$1"; lane="$2"
mkdir -p "$d/state" "$d/tools" "$d/root/cache/bin/llamacpp" "$d/gate" "$d/dri"
cat > "$d/tools/lemonade" <<'STUB'
#!/bin/sh
while [ $# -gt 0 ]; do case "$1" in --host | --port) shift 2 ;; *) break ;; esac; done
echo "$*" >> "$FAKE_D/calls"
case "$1 ${2:-}" in
  "status ") exit 0 ;;
  "backends install") mkdir -p "$FAKE_D/root/cache/bin/llamacpp/${3#llamacpp:}"; exit 0 ;;
  "backends uninstall") rm -rf "$FAKE_D/root/cache/bin/llamacpp/${3#llamacpp:}"; exit 0 ;;
  "config set") exit 0 ;;
  "pull "*) exit 0 ;;
esac
exit 0
STUB
cat > "$d/tools/curl" <<'STUB'
#!/bin/sh
out=""; body=""; url=""
while [ $# -gt 0 ]; do case "$1" in
  -o) out="$2"; shift 2 ;; -d) body="$2"; shift 2 ;; -m | -X | -H) shift 2 ;;
  -*) shift ;; *) url="$1"; shift ;;
esac; done
case "$url" in
  *localhost*) ;; *) exit 7 ;;
esac
case "$url" in
  */health) cat "$FAKE_D/state/health.json" > "${out:-/dev/stdout}" ;;
  */load)
    m=$(printf '%s' "$body" | sed -n 's/.*"model_name":"\([^"]*\)".*/\1/p')
    echo "start $(date +%s%N) $m" >> "$FAKE_D/loads"
    sleep "${FAKE_LOAD_S:-0}"
    echo "end $(date +%s%N) $m" >> "$FAKE_D/loads" ;;
esac
exit 0
STUB
chmod +x "$d/tools/lemonade" "$d/tools/curl"
# Hermetic (2557-9tjn eviction on macuahuitl: its /dev/nvidia0 made the cpu profile pick
# cuda). Every lane input is forced; nothing is inherited from the host: no TILLANDSIAS_*
# or LEMONADE_* variable, no host tool ahead of the stubs, no real GPU device node.
for v in $(env | sed -n 's/^\(TILLANDSIAS_[A-Za-z0-9_]*\)=.*/\1/p; s/^\(LEMONADE_[A-Za-z0-9_]*\)=.*/\1/p'); do unset "$v"; done
printf '#!/bin/sh\necho "GPU 0: stub"\n' > "$d/tools/nvidia-smi"; chmod +x "$d/tools/nvidia-smi"
case "${FAKE_DRI:-empty}" in full) : > "$d/dri/card0" ;; esac
export FAKE_D="$d" PATH="$d/tools:/usr/bin:/bin" LEMONADE_ROOT="$d/root" LEMONADE_PORT=13305 LEMONADE_HOST=localhost
export TILLANDSIAS_LANE_LOAD_STATE="$d/gate" TILLANDSIAS_LANE_DRI_GLOB="$d/dri/renderD*"
export TILLANDSIAS_LANE_NVIDIA_DEV="$d/no-nvidia0"
LEMONADE_BIN="$d/tools/lemond"
. "$lane"
]==]

local function run(name, body, args, lane_text)
    local s = T:scratch(name)
    fs.write(s.rel .. "/lane.sh", lane_text or LANE)
    local r = shell.run("lemonade-floor-" .. name, STUBS .. body,
        { args = { s.abs, s.abs .. "/lane.sh", table.unpack(args or {}) }, cwd = ROOT,
          env = E, strict = false, timeout_ms = 60000 })
    return (r.stdout or "") .. (r.stderr or "")
end

-- ---- 1 PIN ----------------------------------------------------------------
-- $3 tier, $4 TILLANDSIAS_LEMONADE_BACKEND ("" = auto), $5 "node" = a usable render node
local PIN = [==[
tier="$3"; want="$4"; node="$5"
[ "$node" = node ] && : > "$d/dri/renderD128"
for b in vulkan rocm-stable cuda cpu; do mkdir -p "$d/root/cache/bin/llamacpp/$b"; done
export TILLANDSIAS_INFERENCE_TIER="$tier" TILLANDSIAS_LEMONADE_PRELOAD="" TILLANDSIAS_LEMONADE_CUDA_RESIDENT=""
[ -n "$want" ] && export TILLANDSIAS_LEMONADE_BACKEND="$want"
tillandsias_lemonade_reapply_watch() { :; }
tillandsias_lemonade_provision
echo "selects=$(grep -c 'config set llamacpp.backend=' "$d/calls")"
grep 'config set llamacpp.backend=' "$d/calls" | sed 's/^/select:/'
echo "held=$(ls "$d/root/cache/bin/llamacpp" | tr '\n' ' ')"
]==]
local PROFILES = {
    { "cpu", "cpu", "", "", "cpu", "held=cpu " },
    { "gpu-vulkan", "gpu-vulkan", "", "node", "vulkan", "held=cpu vulkan " },
    { "gpu-rocm", "gpu-rocm", "", "node", "vulkan", "held=cpu vulkan " },
    { "gpu-rocm-asked-rocm", "gpu-rocm", "rocm", "node", "rocm", "held=cpu rocm rocm-stable " },
    { "gpu-cuda", "gpu-cuda", "", "", "cuda", nil },
}
local pin_ok, pin_out = true, ""
for _, p in ipairs(PROFILES) do
    local o = run("pin-" .. p[1], PIN, { p[2], p[3], p[4] })
    local ok = text.contains(o, "selects=1") and text.contains(o, "select:config set llamacpp.backend=" .. p[5] .. "\n")
        and (p[6] == nil or text.contains(o, p[6]))
    if not ok then pin_ok = false; pin_out = pin_out .. "[" .. p[1] .. "] " .. o:sub(1, 400) .. " " end
end
T:arm("1 PIN each profile selects exactly one llamacpp backend and keeps one GPU build", pin_ok, pin_out)

-- ---- 2/4 FLOOR and RESIDENT -------------------------------------------------
-- health: three models loaded (slots full at max 3). $3 floor, then the loads to make.
local HEALTH = [==[
echo '{"status":"ok","all_models_loaded":[{"model_name":"A","ctx_size":8192,"status":"ready"},{"model_name":"B","ctx_size":8192,"status":"ready"},{"model_name":"C","ctx_size":8192,"status":"ready"}]}' > "$d/state/health.json"
export TILLANDSIAS_LANE_LOAD_FLOOR_S="$3"
command -v tillandsias_lemonade_gated_load >/dev/null 2>&1 || { echo "no-gate"; exit 0; }
]==]
local function gap_s(o)  -- seconds from the first load's end to the second load's start
    local e1 = o:match("end (%d+) ")
    local starts = {}
    for t in o:gmatch("start (%d+) ") do starts[#starts + 1] = t end
    if not e1 or #starts < 2 then return nil end
    return (tonumber(starts[2]) - tonumber(e1)) / 1e9
end
local FLOOR = HEALTH .. [==[
tillandsias_lemonade_gated_load X '{"model_name":"X"}' 30
tillandsias_lemonade_gated_load Y '{"model_name":"Y"}' 30
cat "$d/loads"
]==]
local fl = run("floor", FLOOR, { "3" })
local g = gap_s(fl)
T:arm("2 FLOOR two back-to-back evicting loads are spaced >= the floor (3 s), with the wait note",
    g ~= nil and g >= 2.9 and text.contains(fl, "note:lane:load-floor-wait:Y:"), "gap=" .. tostring(g) .. " " .. fl:sub(1, 600))

-- ---- 3 SERIAL ----------------------------------------------------------------
local SERIAL = HEALTH .. [==[
export FAKE_LOAD_S=1
tillandsias_lemonade_gated_load B '{"model_name":"B"}' 30 &
tillandsias_lemonade_gated_load C '{"model_name":"C"}' 30 &
wait
cat "$d/loads"
]==]
local se = run("serial", SERIAL, { "0" })
local ev = {}
for kind, t in se:gmatch("(%a+) (%d+) ") do ev[#ev + 1] = kind end
local seq = table.concat(ev, ",")
T:arm("3 SERIAL two concurrent loads never overlap (start,end,start,end)", seq == "start,end,start,end", seq .. " " .. se:sub(1, 400))

local RESIDENT = HEALTH .. [==[
date +%s > "$d/gate/last-evicting.gpu0"
t0=$(date +%s)
tillandsias_lemonade_gated_load B '{"model_name":"B"}' 30
echo "took=$(( $(date +%s) - t0 ))"
cat "$d/loads"
]==]
local re = run("resident", RESIDENT, { "30" })
local took = tonumber(re:match("took=(%d+)") or "99")
T:arm("4 RESIDENT a load of an already-resident model is not delayed by a fresh 30 s floor",
    took <= 2 and text.contains(re, "start ") and not text.contains(re, "load-floor-wait"), re:sub(1, 600))

-- ---- 5 CONTROL ---------------------------------------------------------------
-- Every config set except the backend select, as the lane sent them before 2557-9tjn's gate.
local CONTROL = [==[
export TILLANDSIAS_INFERENCE_TIER=gpu-vulkan TILLANDSIAS_LEMONADE_PRELOAD="" TILLANDSIAS_LEMONADE_CUDA_RESIDENT=""
: > "$d/dri/renderD128"
tillandsias_lemonade_provision
grep '^config set' "$d/calls" | grep -v 'llamacpp.backend='
]==]
local EXPECT = "config set llamacpp.args=-b 2048 -ub 2048 broadcast=false auto_check_model_updates=false max_loaded_models=3 ctx_size=32768\n"
    .. "config set no_fetch_executables=false\n"
    .. "config set no_fetch_executables=true\n"
local co = run("control", CONTROL, {})
T:arm("5 CONTROL every other config set is byte-identical", text.contains(co, EXPECT), co:sub(1, 600))

-- ---- 6 MUTANT ----------------------------------------------------------------
local mutant, n = LANE:gsub('sleep "%$_tlg_wait"', ": no-floor")
local mu = run("mutant", FLOOR, { "3" }, mutant)
local mg = gap_s(mu)
T:arm("6 MUTANT without the floor's sleep the loads are not spaced (arm 2 catches it)",
    n == 1 and mg ~= nil and mg < 2.9, "replaced=" .. n .. " gap=" .. tostring(mg))
T:finish()
