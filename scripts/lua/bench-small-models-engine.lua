#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2686-j5zh
--
-- bench-small-models-engine.lua — measure ONE local GGUF model on ONE llama.cpp engine
-- (cpu or vulkan) inside a throwaway podman container, and print one YAML row.
--
-- Run (the caller holds the host GPU lock for the whole run):
--   flock /tmp/claude-1000/gpu.lock \
--     target/release/tillandsias-plan lua --unsandboxed scripts/lua/bench-small-models-engine.lua \
--       --model ~/.cache/tillandsias/models/bench/Bonsai-8B-Q1_0.gguf --name Bonsai-8B --quant Q1_0 \
--       --engine cpu --image ghcr.io/ggml-org/llama.cpp:full-vulkan --build b1234 \
--       [--mem 24g] [--extra "--n-cpu-moe 99"] [--ctx-ladder 8192,16384,32768,65536] [--skip-bench]
--
-- What it measures:
--   llama-bench pp512 / tg128 (tok/s); llama-server load time (container start to /health 200);
--   TTFT and prefill/decode tok/s on a real prompt (server `timings`); resident RAM (podman
--   stats) and, for vulkan, amdgpu VRAM/GTT deltas from sysfs; the largest ctx on the ladder
--   whose server loads and answers under the memory cap (stops at the first failure); and the
--   pass rate from yoga's SHARED runner (--tasks, default scripts/lua/bench-small-models.lua, order 2685-3eji), run unchanged.
--
-- Safety: one container at a time, named tsbench-<pid>-*, stopped and removed by EXACT name.
-- It never talks to the host's Lemonade or tillandsias containers. Hosts are `localhost`.
-- No credentials are sent anywhere.

local function sh(cmd)
  local p = io.popen(cmd .. " 2>/dev/null")
  local out = p:read("a")
  p:close()
  return (out:gsub("%s+$", ""))
end
local function q(s) return "'" .. tostring(s):gsub("'", "'\\''") .. "'" end
local function now() return tonumber(sh("date +%s.%N")) end
local function log(...) io.stderr:write("[bench] ", table.concat({...}, " "), "\n") end
local function sleep(s) os.execute("sleep " .. s) end

-- args ------------------------------------------------------------------------
local A = {mem = "24g", ctx_ladder = "8192,16384,32768,65536", extra = "", build = "unknown",
           tasks = "scripts/lua/bench-small-models.lua", port = "18093",
           plan = "target/release/tillandsias-plan"}
do
  local i = 1
  while i <= #arg do
    local k = arg[i]:gsub("^%-%-", ""):gsub("%-", "_")
    if k == "skip_bench" or k == "skip_ctx" then A[k] = true; i = i + 1
    else A[k] = arg[i + 1]; i = i + 2 end
  end
end
assert(A.model and A.name and A.engine and A.image, "need --model --name --engine --image")
A.model = A.model:gsub("^~", os.getenv("HOME"))
local dir, file = A.model:match("^(.*)/([^/]+)$")
local gpu = A.engine == "vulkan"
local ngl = gpu and "99" or "0"
local tag = "tsbench-" .. sh("echo $PPID") .. "-" .. A.engine
local base = "podman run --rm --name %s --memory " .. A.mem .. " --memory-swap " .. A.mem ..
  " -v " .. q(dir) .. ":/m:ro,z " ..
  (gpu and "--device /dev/dri --group-add keep-groups --security-opt label=disable " or "")

local function stop(name)
  os.execute("podman stop -t 5 " .. q(name) .. " >/dev/null 2>&1")
  os.execute("podman rm -f " .. q(name) .. " >/dev/null 2>&1")
end

-- amdgpu memory (bytes) --------------------------------------------------------
local drm = sh("for d in /sys/class/drm/card*/device; do [ -r $d/mem_info_gtt_used ] && echo $d && break; done")
local function gpumem()
  if drm == "" then return 0, 0 end
  return tonumber(sh("cat " .. drm .. "/mem_info_vram_used")) or 0,
         tonumber(sh("cat " .. drm .. "/mem_info_gtt_used")) or 0
end
local function mib(b) return math.floor(b / 1048576 + 0.5) end

local row = {host = "memo", engine = A.engine, build = A.build, image = A.image,
             model = A.name, quant = A.quant or "?", file = file, date = os.date("!%Y-%m-%d"),
             mem_cap = A.mem, extra_args = A.extra}
log("sha256", file)
row.sha256 = sh("sha256sum " .. q(A.model) .. " | cut -d' ' -f1")

-- llama-bench ------------------------------------------------------------------
if not A.skip_bench then
  local name = tag .. "-bench"
  local cmd = string.format(base, name) .. "--entrypoint /app/llama-bench " .. A.image ..
    " -m /m/" .. q(file) .. " -p 512 -n 128 -r 2 -ngl " .. ngl .. " " .. A.extra .. " -o json"
  log("llama-bench")
  local out = sh(cmd)
  stop(name)
  local path = os.tmpname()
  local f = io.open(path, "w"); f:write(out); f:close()
  row.pp512_tps = tonumber(sh("jq -r '.[]|select(.n_prompt==512)|.avg_ts' " .. path)) or "fail"
  row.tg128_tps = tonumber(sh("jq -r '.[]|select(.n_gen==128)|.avg_ts' " .. path)) or "fail"
  os.remove(path)
end

-- server lifecycle -------------------------------------------------------------
local url = "http://localhost:" .. A.port
local function start_server(ctx)
  local name = tag .. "-srv"
  stop(name)
  local v0, g0 = gpumem()
  local cmd = string.format(base, name):gsub("^podman run %-%-rm", "podman run -d --rm") ..
    "--network host --entrypoint /app/llama-server " .. A.image ..
    " -m /m/" .. q(file) .. " --host localhost --port " .. A.port .. " --jinja -np 1 -c " .. ctx ..
    " -ngl " .. ngl .. " " .. A.extra .. " >/dev/null"
  local t0 = now()
  os.execute(cmd)
  for _ = 1, 600 do
    local code = sh("curl -s -o /dev/null -w '%{http_code}' " .. url .. "/health")
    if code == "200" then
      local v1, g1 = gpumem()
      return name, now() - t0, v1 - v0, g1 - g0
    end
    if sh("podman ps -q --filter name=^" .. name .. "$") == "" then break end
    sleep(1)
  end
  log("server failed at ctx", ctx, sh("podman logs --tail 5 " .. q(name)))
  stop(name)
  return nil
end
local function rss(name)
  return sh("podman stats --no-stream --format '{{.MemUsage}}' " .. q(name) .. " | cut -d/ -f1")
end

local function chat(messages_json, extra_json, max_tokens)
  local body = os.tmpname()
  local f = io.open(body, "w")
  f:write(sh("jq -nc --argjson m " .. q(messages_json) .. " --argjson x " .. q(extra_json or "{}") ..
    " '{messages:$m, temperature:0, max_tokens:" .. (max_tokens or 768) ..
    ", chat_template_kwargs:{enable_thinking:false}} + $x'"))
  f:close()
  local resp = os.tmpname()
  os.execute("curl -s -m 900 -H 'Content-Type: application/json' -d @" .. body .. " " .. url ..
    "/v1/chat/completions > " .. resp)
  os.remove(body)
  return resp
end
local function jqf(path, expr) return sh("jq -r " .. q(expr) .. " " .. path) end
local function content(path)
  local c = jqf(path, ".choices[0].message.content // \"\"")
  return (c:gsub("<think>.-</think>", ""))
end

-- tasks: yoga's SHARED runner (order 2685-3eji), run UNCHANGED against this server.
local function run_shared(name)
  local pid = sh("podman inspect --format '{{.State.Pid}}' " .. q(name))
  local env = "BENCH_URL=" .. url .. " BENCH_MODEL=" .. q(A.name) .. " BENCH_HOST=memo BENCH_ENGINE=" ..
    q(A.engine .. " " .. A.build) .. " BENCH_SERVER_PID=" .. pid
  local out = sh(env .. " " .. A.plan .. " script run " .. q(A.tasks) .. " 2>&1")
  io.stderr:write(out, "\n")
  local rows = {}
  for l in out:gmatch("[^\n]+") do
    if l:match("^row:") then rows[#rows + 1] = {id = l, pass = true, note = ""} end
  end
  return out:match("ok:bench%-small%-models:[^\n]*") or "fail", rows
end

-- main server run at 8k: load, TTFT, real prompt, tasks --------------------------
local name, load_s, dv, dg = start_server(8192)
if not name then
  row.status = "server-failed"
else
  row.load_s = string.format("%.1f", load_s)
  -- real prompt: a ~600-token code-review request, 256 tokens out.
  local src = sh("sed -n '1,60p' scripts/lua/bench-small-models-engine.lua")
  local msgs = sh("jq -nc --arg u " .. q("Review this Lua for bugs and list three concrete issues:\n\n" .. src) ..
    " '[{role:\"user\",content:$u}]'")
  local resp = chat(msgs, nil, 256)
  row.real_prompt_tokens = tonumber(jqf(resp, ".timings.prompt_n")) or "fail"
  row.ttft_ms = tonumber(jqf(resp, ".timings.prompt_ms|floor")) or "fail"
  row.prefill_tps = tonumber(jqf(resp, ".timings.prompt_per_second*10|floor/10")) or "fail"
  row.decode_tps = tonumber(jqf(resp, ".timings.predicted_per_second*10|floor/10")) or "fail"
  os.remove(resp)
  row.rss = rss(name)
  if gpu then row.vram_mib, row.gtt_mib = mib(dv), mib(dg) end
  local verdict, results = run_shared(name)
  row.tasks_passed = verdict
  row.task_results = results
  stop(name)
  -- ctx ladder: a rung fits when the server loads under the cap and answers a short prompt.
  if not A.skip_ctx then
    row.max_ctx = 0
    for ctx in A.ctx_ladder:gmatch("%d+") do
      local nm = start_server(ctx)
      local fits = false
      if nm then
        local r = chat('[{"role":"user","content":"Say OK."}]', nil, 8)
        fits = jqf(r, ".choices[0].message.content // \"\"") ~= "" or
               jqf(r, ".choices[0].finish_reason // \"\"") ~= ""
        os.remove(r)
        if fits then row["rss_at_ctx_" .. ctx] = rss(nm) end
        stop(nm)
      end
      log("ctx", ctx, fits and "fits" or "FAILS")
      if not fits then break end
      row.max_ctx = tonumber(ctx)
    end
  end
end

-- emit one YAML row ------------------------------------------------------------
local order = {"host", "engine", "build", "image", "model", "quant", "file", "sha256", "date", "mem_cap",
  "extra_args", "status", "load_s", "ttft_ms", "real_prompt_tokens", "prefill_tps", "decode_tps",
  "pp512_tps", "tg128_tps", "rss", "vram_mib", "gtt_mib", "max_ctx", "tasks_passed"}
local function y(v)
  if type(v) == "string" then return '"' .. v:gsub('\\', '\\\\'):gsub('"', '\\"'):gsub("\n", " ") .. '"' end
  return tostring(v)
end
print("  - host: " .. y(row.host))
for _, k in ipairs(order) do
  if k ~= "host" and row[k] ~= nil then print("    " .. k .. ": " .. y(row[k])) end
end
for k, v in pairs(row) do
  if k:match("^rss_at_ctx_") then print("    " .. k .. ": " .. y(v)) end
end
if row.task_results then
  print("    shared_task_rows:")
  for _, r in ipairs(row.task_results) do
    print("      - " .. y(r.id))
  end
end
