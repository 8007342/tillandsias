#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME
-- inputs: images/inference/lemonade-lane.sh lib/lua/common/
-- @trace order:2954-yszu, spec:inference-container
--
-- test-inference-lemonade-auto-evict-off.lua — lemond's auto_evict, when active, polls
-- nvidia-smi every 2 s plus a 5 s tick and evicts at auto_evict_threshold_pct (0.9): a
-- second eviction policy racing the lane's load gate. 2026.48.3 ships it false; 2026.50.5
-- is unverified. Operator-approved 2026-12-19: the lane turns it off explicitly.
--
-- Hermetic: a stub `lemonade` CLI on PATH stands in for lemond. No GPU is touched.
--
--   1 EVERY        every profile sends `config set auto_evict=false` exactly once
--   2 UNSUPPORTED  a lemond that refuses the key as unknown logs note:lane:auto-evict-unsupported
--                  and the lane carries on (the default model pull still happens)
--   3 SET-E        under set -e, a failed set logs note:lane:auto-evict-set-failed and the
--                  lane is not killed
--   4 CONTROL      every other `config set` the lane sends is byte-identical to before
--   5 MUTANT       without the call, arm 1 fails
--
-- Usage: tillandsias-plan script run scripts/lua/test-inference-lemonade-auto-evict-off.lua
-- Verdict: ok:inference-lemonade-auto-evict-off:<n> arms | violation:...

local fixture = require "common.fixture"
local shell = require "common.shell"
local T = fixture.new("inference-lemonade-auto-evict-off")
local ROOT = fixture.repo_root()
local LANE = fs.read("images/inference/lemonade-lane.sh"):gsub("\r", "")

local E = {}
for _, k in ipairs{ "PATH", "HOME" } do E[k] = env.get(k) end
E.TILLANDSIAS_SCRIPT_RUNNER_BIN = ""

-- $3 = stub mode for `config set auto_evict=...`: ok | unknown | fail
local STUBS = [==[
set -u
d="$1"; lane="$2"; mode="${3:-ok}"
mkdir -p "$d/state" "$d/tools" "$d/root/cache/bin/llamacpp" "$d/gate" "$d/dri"
cat > "$d/tools/lemonade" <<'STUB'
#!/bin/sh
while [ $# -gt 0 ]; do case "$1" in --host | --port) shift 2 ;; *) break ;; esac; done
echo "$*" >> "$FAKE_D/calls"
case "$1 ${2:-} ${3:-}" in
  "config set auto_evict="*)
    case "$FAKE_MODE" in
      unknown) echo "Error: unknown config key: auto_evict"; exit 1 ;;
      fail) echo "Error: connection reset"; exit 1 ;;
    esac; exit 0 ;;
  "backends install "*) mkdir -p "$FAKE_D/root/cache/bin/llamacpp/${3#llamacpp:}"; exit 0 ;;
  "backends uninstall "*) rm -rf "$FAKE_D/root/cache/bin/llamacpp/${3#llamacpp:}"; exit 0 ;;
esac
exit 0
STUB
chmod +x "$d/tools/lemonade"
for v in $(env | sed -n 's/^\(TILLANDSIAS_[A-Za-z0-9_]*\)=.*/\1/p; s/^\(LEMONADE_[A-Za-z0-9_]*\)=.*/\1/p'); do unset "$v"; done
printf '#!/bin/sh\necho "GPU 0: stub"\n' > "$d/tools/nvidia-smi"; chmod +x "$d/tools/nvidia-smi"
export FAKE_D="$d" FAKE_MODE="$mode" PATH="$d/tools:/usr/bin:/bin" LEMONADE_ROOT="$d/root" LEMONADE_PORT=13305 LEMONADE_HOST=localhost
export TILLANDSIAS_LANE_LOAD_STATE="$d/gate" TILLANDSIAS_LANE_DRI_GLOB="$d/dri/renderD*"
export TILLANDSIAS_LANE_NVIDIA_DEV="$d/no-nvidia0"
LEMONADE_BIN="$d/tools/lemond"
. "$lane"
tillandsias_lemonade_reapply_watch() { :; }
]==]

local function run(name, body, args, lane_text)
    local s = T:scratch(name)
    fs.write(s.rel .. "/lane.sh", lane_text or LANE)
    local r = shell.run("lemonade-auto-evict-" .. name, STUBS .. body,
        { args = { s.abs, s.abs .. "/lane.sh", table.unpack(args or {}) }, cwd = ROOT,
          env = E, strict = false, timeout_ms = 60000 })
    return (r.stdout or "") .. (r.stderr or "")
end

-- ---- 1 EVERY -----------------------------------------------------------------
-- $4 tier, $5 TILLANDSIAS_LEMONADE_BACKEND, $6 "node" = a usable render node
local EVERY = [==[
tier="$4"; want="${5:-}"; node="${6:-}"
[ "$node" = node ] && : > "$d/dri/renderD128"
export TILLANDSIAS_INFERENCE_TIER="$tier" TILLANDSIAS_LEMONADE_PRELOAD="" TILLANDSIAS_LEMONADE_CUDA_RESIDENT=""
[ -n "$want" ] && export TILLANDSIAS_LEMONADE_BACKEND="$want"
tillandsias_lemonade_provision
echo "evict_sets=$(grep -cx 'config set auto_evict=false' "$d/calls")"
]==]
local PROFILES = {
    { "cpu", "cpu", "", "" },
    { "gpu-vulkan", "gpu-vulkan", "", "node" },
    { "gpu-rocm", "gpu-rocm", "", "node" },
    { "gpu-rocm-asked-rocm", "gpu-rocm", "rocm", "node" },
    { "gpu-cuda", "gpu-cuda", "", "" },
}
local function every(lane_text)
    local ok, out = true, ""
    for _, p in ipairs(PROFILES) do
        local o = run("every-" .. p[1] .. (lane_text and "-mutant" or ""), EVERY, { "ok", p[2], p[3], p[4] }, lane_text)
        if not text.contains(o, "evict_sets=1\n") then ok = false; out = out .. "[" .. p[1] .. "] " .. o:sub(1, 300) .. " " end
    end
    return ok, out
end
local ev_ok, ev_out = every()
T:arm("1 EVERY each profile sends config set auto_evict=false exactly once", ev_ok, ev_out)

-- ---- 2 UNSUPPORTED -------------------------------------------------------------
local CARRY_ON = [==[
export TILLANDSIAS_INFERENCE_TIER=cpu TILLANDSIAS_LEMONADE_PRELOAD="M1" TILLANDSIAS_LEMONADE_CUDA_RESIDENT=""
tillandsias_lemonade_provision
echo "rc=$? pulls=$(grep -c '^pull M1' "$d/calls")"
]==]
local un = run("unsupported", CARRY_ON, { "unknown" })
T:arm("2 UNSUPPORTED an unknown-key refusal logs note:lane:auto-evict-unsupported and the lane continues",
    text.contains(un, "note:lane:auto-evict-unsupported") and not text.contains(un, "auto-evict-set-failed")
        and text.contains(un, "rc=0 pulls=1"), un:sub(1, 600))

-- ---- 3 SET-E -------------------------------------------------------------------
local SETE = "set -e\n" .. CARRY_ON .. 'echo "survived"\n'
local se = run("set-e", SETE, { "fail" })
T:arm("3 SET-E a failed set under set -e logs note:lane:auto-evict-set-failed and does not kill the lane",
    text.contains(se, "note:lane:auto-evict-set-failed") and text.contains(se, "pulls=1") and text.contains(se, "survived"),
    se:sub(1, 600))

-- ---- 4 CONTROL -----------------------------------------------------------------
local CONTROL = [==[
export TILLANDSIAS_INFERENCE_TIER=gpu-vulkan TILLANDSIAS_LEMONADE_PRELOAD="" TILLANDSIAS_LEMONADE_CUDA_RESIDENT=""
: > "$d/dri/renderD128"
tillandsias_lemonade_provision
grep '^config set' "$d/calls" | grep -v 'auto_evict='
]==]
local EXPECT = "config set llamacpp.args=-b 2048 -ub 2048 broadcast=false auto_check_model_updates=false max_loaded_models=3 ctx_size=32768\n"
    .. "config set no_fetch_executables=false\n"
    .. "config set llamacpp.backend=vulkan\n"
    .. "config set no_fetch_executables=true\n"
local co = run("control", CONTROL, { "ok" })
T:arm("4 CONTROL every other config set is byte-identical", text.contains(co, EXPECT), co:sub(1, 600))

-- ---- 5 MUTANT ------------------------------------------------------------------
local mutant, n = LANE:gsub('\n    tillandsias_lemonade_auto_evict_off "%$_tlp_cli"\n', "\n")
local mu_ok = every(mutant)
T:arm("5 MUTANT without the call arm 1 fails", n == 1 and not mu_ok, "replaced=" .. n)
T:finish()
