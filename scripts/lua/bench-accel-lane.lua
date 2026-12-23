#!/usr/bin/env -S tillandsias-plan script run
-- @env TILLANDSIAS_BENCH_ENDPOINT TILLANDSIAS_BENCH_CHUNKS TILLANDSIAS_BENCH_LOCUS PATH
-- @trace spec:accel-capability-probe, order:802-2536, order:2918-h7xz
--
-- bench-accel-lane.lua — run the SAME workload on one accelerator lane and print
-- one machine-readable JSON object (order 802-2536). A port of
-- scripts/bench-accel-lane.sh, now a shim that runs this; JSON is parsed in the
-- runner, so jq is no longer needed (914-ahsy, 1375-2x4e). curl stays as the
-- HTTP client and as the timer (%{time_total} measures the request alone).
--
-- The methodology is the windows host's (284513c22) and is unchanged; the .sh
-- history carries each reason:
--   * REAL corpus chunks (spec-index chunks.jsonl), the first N longer than 40
--     characters, in order, so two hosts measure the same text;
--   * a discarded warm-up; every rep reported, a failed request counted, never
--     averaged in;
--   * a distinct prompt per generate rep, or prefill is the prompt cache
--     (measured 12x on tlatoanis-macbook-air 2026-09-03);
--   * decode and prefill from the server's own counters, from one response;
--   * the arm labelled by what /api/ps REPORTED for the GENERATE model, never
--     by intent and never by the embedder (2026-09-03);
--   * --force-lane cpu evicts the model first (keep_alive 0), because a loaded
--     model keeps the placement it was loaded with (793-qc6q).
--
-- Usage:
--   tillandsias-plan script run scripts/lua/bench-accel-lane.lua -- --lane cpu|gpu|npu
--       [--force-lane] [--record] [--endpoint http://127.0.0.1:11434] [--chunks <chunks.jsonl>]
--       [--n 40] [--reps 3] [--embed-model nomic-embed-text] [--gen-model qwen2.5:0.5b]
--       [--model-params-b <F>]
-- Output: the JSON object on stdout, then the runner's verdict line.
-- Verdict: ok:bench-accel-lane:<lane>:<observed> | refused:bench-accel-lane:<reason> (code 2).
-- Never non-zero because a lane was slow.

local cp = require "common.proc"
local NAME = "bench-accel-lane"
local function refuse(reason, detail)
    io.stderr:write("bench-accel-lane: " .. detail .. "\n")
    verdict.emit("refused:" .. NAME .. ":" .. reason, 2)
end
local function getenv(k) local v = env.get(k); if v == "" then return nil end; return v end
local function sh_out(argv, ms)
    local r = cp.run({ argv = argv, timeout_ms = ms or 30000 })
    if r.outcome ~= "ran" then return nil end
    return r.stdout or ""
end
local ROOT = text.trim(sh_out({ "git", "rev-parse", "--show-toplevel" }) or ".")

local o = {
    lane = nil, force = false, record = false, params_b = nil,
    endpoint = getenv("TILLANDSIAS_BENCH_ENDPOINT") or "http://127.0.0.1:11434",
    chunks = getenv("TILLANDSIAS_BENCH_CHUNKS"),
    n = 40, reps = 3, embed_model = "nomic-embed-text", gen_model = "qwen2.5:0.5b",
}
local LOCUS = getenv("TILLANDSIAS_BENCH_LOCUS")
-- One constant feeds stdout and --record, so they cannot drift (808-43mw).
local WORKLOAD_SUITE = "802-2536-v1"
local GEN_PROMPT = "Summarize the purpose of a container enclave in two sentences."
local GEN_TOKENS = 64

local VALUED = { ["--lane"] = "lane", ["--model-params-b"] = "params_b", ["--endpoint"] = "endpoint",
    ["--chunks"] = "chunks", ["--n"] = "n", ["--reps"] = "reps", ["--embed-model"] = "embed_model",
    ["--gen-model"] = "gen_model" }
local i = 1
while i <= #arg do
    local a = arg[i]
    if a == "--force-lane" then o.force = true; i = i + 1
    elseif a == "--record" then o.record = true; i = i + 1
    elseif VALUED[a] then o[VALUED[a]] = arg[i + 1] or ""; i = i + 2
    else refuse("usage", "unknown argument '" .. a .. "'") end
end
o.n, o.reps = tonumber(o.n) or 40, tonumber(o.reps) or 3
if not o.lane or o.lane == "" then refuse("usage", "--lane <cpu|gpu|npu> is required") end

-- The corpus lives OUTSIDE the checkout (the spec-index store, or tmpfs), where
-- fs.* refuses to read, so it is read with cat.
local function read_outside(p) return sh_out({ "cat", p }, 60000) or "" end
-- Ask the producer where it publishes (801-a2by), else the legacy tmpfs path,
-- so a host with a warm legacy index still benchmarks.
if not o.chunks then
    local where = sh_out({ require("common.shell").posix_shell(), ROOT .. "/scripts/spec-index-ensure.sh", "--where" }, 60000) or ""
    local dir = where:match("spec%-index:serving=([^\n]+)")
    if dir and read_outside(dir .. "/chunks.jsonl") ~= "" then
        o.chunks = dir .. "/chunks.jsonl"
    else
        o.chunks = "/dev/shm/tillandsias-experts/spec-index/chunks.jsonl"
    end
end
local corpus = read_outside(o.chunks)
if corpus == "" then refuse("no-corpus", "no chunk corpus at " .. o.chunks .. " (build it with scripts/spec-index-ensure.sh)") end

-- curl, timed by curl. Returns body (or nil) and integer ms (-1 on failure).
local function curl(path, body, max_s, timed)
    local argv = { "curl", "-fsS", "--max-time", tostring(max_s) }
    if timed then for _, x in ipairs({ "-o", "/dev/null", "-w", "%{time_total}" }) do argv[#argv + 1] = x end end
    if body then for _, x in ipairs({ "-H", "Content-Type: application/json", "-d", "@-" }) do argv[#argv + 1] = x end end
    argv[#argv + 1] = o.endpoint .. path
    local r = cp.run({ argv = argv, stdin = body, timeout_ms = (max_s + 10) * 1000 })
    if r.outcome ~= "ran" then return nil, -1 end
    if timed then
        local s = tonumber(text.trim(r.stdout or ""))
        if not s then return nil, -1 end
        return nil, math.floor(s * 1000 + 0.5)
    end
    return r.stdout, 0
end
local function parse(s)
    if not s then return nil end
    local ok, v = pcall(json.parse, s)
    return ok and type(v) == "table" and v or nil
end
if not curl("/api/tags", nil, 10) then refuse("no-endpoint", "endpoint " .. o.endpoint .. " did not answer") end

-- Only cpu is forceable: num_gpu 0 is a real CPU run on the same server. No
-- request-level knob turns an accelerator ON, so gpu/npu send nothing extra and
-- rely on the observation below. This reaches the GENERATE arm only: the embed
-- arm's OpenAI endpoint has no options field.
local lane_opts = {}
if o.force then
    if o.lane == "cpu" then lane_opts = { num_gpu = 0 }
    elseif o.lane ~= "gpu" and o.lane ~= "npu" then refuse("usage", "--force-lane does not know lane '" .. o.lane .. "'") end
end

-- A deterministic sample: the first N chunks longer than 40 characters.
local sample = {}
for line in corpus:gmatch("[^\n]+") do
    if #sample >= o.n then break end
    local row = parse(line)
    local t = row and row.text
    if type(t) == "string" and (utf8.len(t) or #t) > 40 then sample[#sample + 1] = t end
end
if #sample == 0 then refuse("empty-sample", "sample is empty") end
local lens = {}
for _, t in ipairs(sample) do lens[#lens + 1] = utf8.len(t) or #t end
table.sort(lens)
local p50_chars = lens[#lens // 2 + 1]

local function median(xs)
    if #xs == 0 then return -1 end
    table.sort(xs)
    return xs[#xs // 2 + 1]
end

-- Evict the generate model first (--force-lane only): a loaded model keeps the
-- placement it was loaded with, and /api/ps would confirm the stale one.
if o.force then
    curl("/api/generate", json.encode({ model = o.gen_model, keep_alive = 0 }), 30)
    cp.run({ argv = { "sleep", "2" } })
end

local function embed_body(t) return json.encode({ model = o.embed_model, input = t }) end
curl("/v1/embeddings", embed_body(sample[1]), 120, true) -- warm-up, discarded

-- Embed arm: per-chunk wall time; a failed request is -1, excluded from the
-- median and counted beside it.
local embed_medians, embed_failed = {}, {}
for _ = 1, o.reps do
    local times, failed = {}, 0
    for _, t in ipairs(sample) do
        local _, ms = curl("/v1/embeddings", embed_body(t), 120, true)
        if ms < 0 then failed = failed + 1 else times[#times + 1] = ms end
    end
    embed_medians[#embed_medians + 1] = median(times)
    embed_failed[#embed_failed + 1] = failed
end

-- Generate arm: decode and prefill from one response, a distinct prompt per rep
-- (same token length, so reps stay comparable).
local gen_tps, gen_ptps = {}, {}
local function rate(count, dur) count, dur = tonumber(count) or 0, tonumber(dur) or 0; return dur > 0 and count / (dur / 1e9) or 0 end
for rep = 1, o.reps do
    local options = { num_predict = GEN_TOKENS }
    for k, v in pairs(lane_opts) do options[k] = v end
    local r = parse(curl("/api/generate", json.encode({ model = o.gen_model, prompt = "rep " .. rep .. " of " .. o.reps .. ". " .. GEN_PROMPT,
        stream = false, options = options }), 300))
    gen_tps[#gen_tps + 1] = r and rate(r.eval_count, r.eval_duration) or 0
    gen_ptps[#gen_ptps + 1] = r and rate(r.prompt_eval_count, r.prompt_eval_duration) or 0
end

-- What the lane REPORTED for the model the arm measured.
local observed = "unknown"
local ps = parse(curl("/api/ps", nil, 10))
if ps then
    local vram, total = 0, 0
    for _, m in ipairs(ps.models or {}) do
        if m.name == o.gen_model or m.model == o.gen_model then
            vram = math.max(vram, tonumber(m.size_vram) or 0)
            total = math.max(total, tonumber(m.size) or 0)
        end
    end
    local function n(x) return string.format("%d", x) end
    if vram == 0 then
        observed = total == 0 and "unloaded" or ("cpu-resident:0/" .. n(total))
    elseif vram == total then observed = "gpu-resident:" .. n(vram) .. "/" .. n(total)
    else observed = "gpu-partial:" .. n(vram) .. "/" .. n(total) end
end

-- --record (805-wgbb): the half that fits MeasurementRecord, through the
-- checkout's binary first (the installed release may predate the flag).
if o.record then
    local bin = ROOT .. "/target/release/tillandsias"
    if not fs.exists(bin) then bin = ROOT .. "/target/debug/tillandsias" end
    if not fs.exists(bin) then bin = "tillandsias" end
    local function med(xs) local c = {}; for _, x in ipairs(xs) do c[#c + 1] = x end; return #c > 0 and median(c) or 0 end
    local degraded, reason = false, json.null
    if o.lane == "gpu" then
        if observed:match("^cpu%-resident:") or observed == "unloaded" or observed == "unknown" then
            degraded, reason = true, "requested gpu but the runner reported no VRAM-resident model"
        elseif observed:match("^gpu%-partial:") then
            degraded, reason = true, "requested gpu but the model was only partially offloaded"
        end
    elseif o.lane == "cpu" and (observed:match("^gpu%-resident:") or observed:match("^gpu%-partial:")) then
        degraded, reason = true, "requested cpu but the runner offloaded to the GPU"
    end
    -- The size is IN an Ollama tag (<family>:<size>b); absent stays null, never 0.
    local params = tonumber(o.params_b or "") or tonumber(o.gen_model:lower():match(":(%d+%.?%d*)b") or "")
    local payload = json.encode({ device = o.lane, engine = "ollama", prefill_tps = med(gen_ptps), decode_tps = med(gen_tps),
        joules_per_token = json.null, degraded = degraded, degraded_reason = reason, workload_suite = WORKLOAD_SUITE,
        locus = LOCUS or json.null, model = o.gen_model, model_params_b = params or json.null })
    local r = cp.run({ argv = { bin, "--record-measurement", "-" }, stdin = payload, timeout_ms = 60000 })
    io.stderr:write((r.stdout or "") .. (r.stderr or ""))
    if r.outcome ~= "ran" then io.stderr:write("note:bench-accel-lane:record-failed (numbers still on stdout)\n") end
end

out.line(json.encode({
    workload_suite = WORKLOAD_SUITE,
    locus = LOCUS or json.null,
    lane_requested = o.lane,
    lane_observed = observed,
    endpoint = o.endpoint,
    sample = { chunks = #sample, p50_chars = p50_chars, reps = o.reps, source = "spec-index chunks.jsonl" },
    embed = { model = o.embed_model, ms_per_chunk_median_per_rep = json.array(embed_medians), failed_requests_per_rep = json.array(embed_failed) },
    generate = { model = o.gen_model, decode_tps_per_rep = json.array(gen_tps), prefill_tps_per_rep = json.array(gen_ptps) },
}))
verdict.emit("ok:" .. NAME .. ":" .. o.lane .. ":" .. observed, 0)
