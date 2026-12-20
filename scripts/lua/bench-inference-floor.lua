#!/usr/bin/env -S tillandsias-plan script run
-- @env BENCH_ENDPOINT TILLANDSIAS_INFERENCE_ENDPOINT BENCH_ENGINE_LABEL BENCH_NUM_PREDICT TILLANDSIAS_EMBED_MODEL BENCH_EMBED_N BENCH_HOST_NAME BENCH_CORPUS_CHUNKS BENCH_EMBED_CHUNK_CHARS BENCH_PREFILL_REPS BENCH_TOOLCALL_TRIALS BENCH_ENGINE_BINARY BENCH_MODELS TILLANDSIAS_PLAN_BIN TILLANDSIAS_SCRIPT_RUNNER_BIN PATH
-- @trace spec:inference-container, order:2918-h7xz
--
-- bench-inference-floor.lua — measure a host's local-inference floor. A port of
-- scripts/bench-inference-floor.sh (orders 402/410/481/482/552/858-ihcb/861-n7f5/
-- 1835-v7vx); the .sh is now a shim that runs this. JSON is parsed in the runner,
-- so jq is no longer a dependency (914-ahsy, 1375-2x4e). curl stays: it is the
-- HTTP client, and a stub curl on PATH is how the fixture runs it offline.
--
-- The methodology is unchanged, and the reasons live in the .sh history:
--   * the server's own timings (eval_count/eval_duration), warm runs only;
--   * the engine label is read back from /api/ps, never trusted (`claimed=`);
--   * every prompt is unique IN ITS FIRST TOKENS, and the first prefill after a
--     load is discarded (858-ihcb), so prefill is not a prefix-cache hit;
--   * no full-rebuild projection without a measured corpus chunk count;
--   * a build that ignores this host's vector features is published as
--     claimed_engine=refused:<missing>, never as a lane (861-n7f5).
--
-- PINNED GRAMMAR, unchanged from the .sh (one line per model, then embed: and
-- project:, or toolcall: lines with --tool-call), plus the runner's verdict line:
--   host: name=<n> cores=<N> endpoint=<url> claimed_engine=<e> dispatch=<d> num_predict=<N>
--   gen: model=<n> tier=<T> engine=<e> claimed=<e> offload_pct=<N> load_ms=<N> prefill_tok_s=<F>
--        prefill_n=<N> prefill_range=<F>-<F> prefill_prompt_tok=<N> gen_tok_s=<F> prompt_tok=<N>
--        eval_tok=<N> total_ms=<N>
--   embed: model=<n> engine=<e> claimed=<e> n=<N> chars=<N> total_ms=<N> per_chunk_ms=<F> chunks_per_s=<F>
--   project: chunk_chars=<N> (full_rebuild_chunks=<N> full_rebuild_s=<F> |
--        full_rebuild=skipped:no-measured-corpus-chunk-count) delta_10_chunks_s=<F> delta_40_chunks_s=<F>
--   toolcall: model=<n> trial=<N> tool_call_roundtrip=ok|malformed|none final=used|ignored|empty|skipped
--        turn1_ms=<N> turn2_ms=<N> total_ms=<N>
--   toolcall_summary: model=<n> trials=<N> ok=<N> malformed=<N> none=<N> pass_rate=<F>
-- Numbers are formatted by Lua's string.format, which is not locale-dependent
-- here (the 1254-fdsu comma-decimal class cannot occur).
--
-- Usage:
--   tillandsias-plan script run scripts/lua/bench-inference-floor.lua [-- --tool-call]
--   BENCH_ENDPOINT=http://127.0.0.1:11435 BENCH_ENGINE_LABEL=cpu-wsl2 scripts/bench-inference-floor.sh
-- Verdict: ok:bench-inference-floor:<n>-models | refused:bench-inference-floor:<reason> (code 2)

local cp = require "common.proc"
local NAME = "bench-inference-floor"
local function refuse(reason, detail)
    io.stderr:write("bench: ERROR " .. detail .. "\n")
    verdict.emit("refused:" .. NAME .. ":" .. reason, 2)
end

local TOOL_CALL = false
for _, a in ipairs(arg or {}) do
    if a == "--tool-call" then TOOL_CALL = true
    else refuse("usage", "unknown argument: " .. a) end
end

local function getenv(k, d)
    local v = env.get(k)
    if v == nil or v == "" then return d end
    return v
end
local EP = getenv("BENCH_ENDPOINT", getenv("TILLANDSIAS_INFERENCE_ENDPOINT", "http://127.0.0.1:11434"))
local CLAIMED = getenv("BENCH_ENGINE_LABEL", "unspecified")
local NUM_PREDICT = tonumber(getenv("BENCH_NUM_PREDICT", "200")) or 200
local EMBED_MODEL = getenv("TILLANDSIAS_EMBED_MODEL", "nomic-embed-text")
local EMBED_N = tonumber(getenv("BENCH_EMBED_N", "10")) or 10
local CORPUS_CHUNKS = getenv("BENCH_CORPUS_CHUNKS", "")
local EMBED_CHUNK_CHARS = tonumber(getenv("BENCH_EMBED_CHUNK_CHARS", "250")) or 250
local PREFILL_REPS = tonumber(getenv("BENCH_PREFILL_REPS", "3")) or 3
local TOOLCALL_TRIALS = tonumber(getenv("BENCH_TOOLCALL_TRIALS", "5")) or 5

local function sh_out(argv)
    local r = cp.run({ argv = argv, timeout_ms = 10000 })
    if r.outcome ~= "ran" then return nil end
    return text.trim(r.stdout or "")
end
local HOST_NAME = getenv("BENCH_HOST_NAME", nil) or sh_out({ "hostname" }) or "unknown"

-- One request through curl. Returns the body, or nil on any failure (curl -f).
-- The body goes on stdin (-d @-), so a prompt never lands in argv.
local function req(path, body, max_s)
    local argv = { "curl", "-fsS", "-m", tostring(max_s or 900) }
    if body then
        for _, a in ipairs({ "-H", "Content-Type: application/json", "-d", "@-" }) do argv[#argv + 1] = a end
    end
    argv[#argv + 1] = EP .. path
    local r = cp.run({ argv = argv, stdin = body, timeout_ms = ((max_s or 900) + 10) * 1000 })
    if r.outcome ~= "ran" or (r.stdout or "") == "" then return nil end
    return r.stdout
end
local function parse(s)
    if not s then return nil end
    local ok, v = pcall(json.parse, s)
    if ok and type(v) == "table" then return v end
    return nil
end
local function num(v) return tonumber(v) or 0 end
-- jq's number printing: an integral value prints without a fraction.
local function jqnum(x)
    if x == math.floor(x) and math.abs(x) < 1e15 then return string.format("%d", x) end
    return (string.format("%.15g", x))
end

if not req("/api/version", nil, 5) then refuse("no-endpoint", "no inference endpoint at " .. EP) end

local PROMPT = "You are a build engineer. Explain, in careful detail, why a language model's token generation speed on a small CPU is limited by memory bandwidth rather than by arithmetic throughput, and what that implies for choosing a model size on a machine with a single memory channel."
-- Unique per run, and placed FIRST in every prompt (858-ihcb): a server reuses a
-- matching prefix, so a unique suffix does not defeat the cache.
local RUN_ID = tostring(time.now_ms())
local function unique_prompt(tag) return "Case " .. tag .. "-" .. RUN_ID .. ". " .. PROMPT end

local function generate(model, prompt, n)
    return parse(req("/api/generate", json.encode({ model = model, prompt = prompt, stream = false,
        options = { num_predict = n } })))
end

-- Where the model ACTUALLY resides: engine and offload percent.
local function derive_engine(model)
    local ps = parse(req("/api/ps", nil, 10))
    if not ps then return "unknown", 0 end
    for _, m in ipairs(ps.models or {}) do
        local name = m.name or ""
        if name == model or name:sub(1, #model) == model then
            local size = tonumber(m.size)
            if not size or size ~= math.floor(size) then return "unknown", 0 end
            local vram = tonumber(m.size_vram) or 0
            local pct = size > 0 and math.floor(vram * 100 / size) or 0
            return (pct >= 50 and "accelerated" or "cpu"), pct
        end
    end
    return "unknown", 0
end

-- Isolated prefill: num_predict 1, a unique prompt per repetition, the first
-- post-load repetition discarded. Median, not mean.
local function bench_prefill(model)
    local vals, ptok = {}, 0
    for i = 1, PREFILL_REPS + 1 do
        local r = generate(model, unique_prompt("pf" .. i .. "-" .. model), 1)
        if r and i > 1 and num(r.prompt_eval_duration) > 0 then
            vals[#vals + 1] = num(r.prompt_eval_count) / (num(r.prompt_eval_duration) / 1e9)
            ptok = num(r.prompt_eval_count)
        end
    end
    if #vals == 0 then return nil end
    table.sort(vals)
    local n = #vals
    local med = (n % 2 == 1) and vals[(n + 1) // 2] or (vals[n // 2] + vals[n // 2 + 1]) / 2
    return string.format("%.2f", med), jqnum(ptok), n, string.format("%.2f-%.2f", vals[1], vals[n])
end

local function bench_model(model, tier)
    generate(model, unique_prompt("warm-" .. model), 16) -- warm-up, discarded
    local engine, pct = derive_engine(model)
    local pf, pft, pfn, pfr = bench_prefill(model)
    if not pf then pf, pft, pfn, pfr = "0", "0", 0, "0-0" end
    local r = generate(model, unique_prompt("gen-" .. model), NUM_PREDICT)
    if not r then
        out.line("gen: model=" .. model .. " tier=" .. tier .. " engine=" .. engine .. " claimed=" .. CLAIMED .. " ERROR=no-response")
        return
    end
    local ed = num(r.eval_duration) / 1e9
    local gts = ed > 0 and math.floor(num(r.eval_count) / ed * 100) / 100 or 0
    out.line(string.format(
        "gen: model=%s tier=%s engine=%s claimed=%s offload_pct=%d load_ms=%s prefill_tok_s=%s prefill_n=%d prefill_range=%s prefill_prompt_tok=%s gen_tok_s=%s prompt_tok=%s eval_tok=%s total_ms=%s",
        model, tier, engine, CLAIMED, pct, jqnum(math.floor(num(r.load_duration) / 1e6)), pf, pfn, pfr, pft,
        jqnum(gts), jqnum(num(r.prompt_eval_count)), jqnum(num(r.eval_count)), jqnum(math.floor(num(r.total_duration) / 1e6))))
end

local function bench_embed()
    -- Real prose, not random bytes (random bytes tokenize near worst case).
    local chunk
    if fs.exists("methodology/philosophy.yaml") then
        chunk = fs.read("methodology/philosophy.yaml"):sub(1, EMBED_CHUNK_CHARS)
    else
        chunk = string.rep("the quick brown fox jumps over the lazy dog. ", 45):sub(1, EMBED_CHUNK_CHARS)
    end
    local payload = json.encode({ model = EMBED_MODEL, input = chunk })
    req("/api/embed", payload, 300) -- warm-up, loads the embedding model
    local engine = derive_engine(EMBED_MODEL)
    -- Sequential, one round trip per chunk: the shape a commit-time re-embed uses.
    local t0 = time.now_ms()
    for _ = 1, EMBED_N do req("/api/embed", payload, 300) end
    local total_ms = time.now_ms() - t0
    local per = total_ms / EMBED_N
    local per_s = string.format("%.1f", per)
    per = tonumber(per_s) -- the .sh projected from the printed value; keep that
    local cps = total_ms > 0 and string.format("%.2f", EMBED_N * 1000 / total_ms) or "0"
    out.line(string.format("embed: model=%s engine=%s claimed=%s n=%d chars=%d total_ms=%d per_chunk_ms=%s chunks_per_s=%s",
        EMBED_MODEL, engine, CLAIMED, EMBED_N, EMBED_CHUNK_CHARS, total_ms, per_s, cps))
    local deltas = string.format(" delta_10_chunks_s=%.2f delta_40_chunks_s=%.2f", 10 * per / 1000, 40 * per / 1000)
    local c = tonumber(CORPUS_CHUNKS)
    if c then
        out.line(string.format("project: chunk_chars=%d full_rebuild_chunks=%d full_rebuild_s=%.1f", EMBED_CHUNK_CHARS, c, c * per / 1000) .. deltas)
    else
        out.line(string.format("project: chunk_chars=%d full_rebuild=skipped:no-measured-corpus-chunk-count", EMBED_CHUNK_CHARS) .. deltas)
    end
end

-- Tool-call round trip (1835-v7vx): turn 1 must carry a well-formed call to
-- get_build_number for project tillandsias; turn 2 must USE the trial-unique
-- build number handed back, which cannot be guessed from the prompt.
local TC_TOOLS = { { type = "function", ["function"] = { name = "get_build_number",
    description = "Return the current build number of a named project.",
    parameters = { type = "object", properties = { project = { type = "string", description = "project name" } },
        required = { "project" } } } } }
local TC_USER = "What is the current build number of the project tillandsias? Use the tool."

local function bench_tool_call(model)
    if model == "" or model:find("[^A-Za-z0-9:._/-]") then
        out.line("toolcall: model=" .. model .. " ERROR=model-id-has-characters-this-arm-will-not-embed-in-json")
        return
    end
    local ok, bad, none = 0, 0, 0
    for trial = 1, TOOLCALL_TRIALS do
        local n = 48200 + trial * 7
        local msgs = { { role = "user", content = TC_USER } }
        local function chat()
            return req("/v1/chat/completions", json.encode({ model = model, temperature = 0, max_tokens = 400,
                tools = TC_TOOLS, messages = msgs }))
        end
        local t0 = time.now_ms()
        local r1 = parse(chat())
        local ms1 = time.now_ms() - t0
        local verdict_, final, ms2 = "none", "skipped", 0
        local m1 = r1 and r1.choices and r1.choices[1] and r1.choices[1].message
        local call = m1 and m1.tool_calls and m1.tool_calls[1]
        local fn = call and call["function"]
        local id = call and (call.id or "call_1") or ""
        if fn and fn.name and fn.name ~= "" then
            verdict_ = "malformed"
            local a = type(fn.arguments) == "table" and fn.arguments or parse(fn.arguments) or {}
            local proj = string.lower(tostring(a.project or ""))
            if type(id) ~= "string" or id:find("[^A-Za-z0-9_.-]") then id = "" end
            if fn.name == "get_build_number" and proj == "tillandsias" and id ~= "" then verdict_ = "ok" end
        end
        if verdict_ == "ok" then
            msgs[#msgs + 1] = m1
            msgs[#msgs + 1] = { role = "tool", tool_call_id = id, content = "build " .. n }
            local t1 = time.now_ms()
            local r2 = parse(chat())
            ms2 = time.now_ms() - t1
            local m2 = r2 and r2.choices and r2.choices[1] and r2.choices[1].message
            local c = m2 and type(m2.content) == "string" and m2.content or ""
            if c == "" then final = "empty"
            elseif text.contains(c, tostring(n)) then final = "used"
            else final = "ignored" end
            if final ~= "used" then verdict_ = "malformed" end
        end
        if verdict_ == "ok" then ok = ok + 1 elseif verdict_ == "malformed" then bad = bad + 1 else none = none + 1 end
        out.line(string.format("toolcall: model=%s trial=%d tool_call_roundtrip=%s final=%s turn1_ms=%d turn2_ms=%d total_ms=%d",
            model, trial, verdict_, final, ms1, ms2, ms1 + ms2))
    end
    out.line(string.format("toolcall_summary: model=%s trials=%d ok=%d malformed=%d none=%d pass_rate=%.2f",
        model, TOOLCALL_TRIALS, ok, bad, none, TOOLCALL_TRIALS > 0 and ok / TOOLCALL_TRIALS or 0))
end

-- Engine CPU dispatch gate (861-n7f5), only when an engine binary is named.
local DISPATCH = "unchecked:no-engine-binary"
local engine_bin = getenv("BENCH_ENGINE_BINARY", nil)
if engine_bin then
    local plan = getenv("TILLANDSIAS_PLAN_BIN", nil) or getenv("TILLANDSIAS_SCRIPT_RUNNER_BIN", nil)
    if plan then
        local root = sh_out({ "git", "rev-parse", "--show-toplevel" }) or "."
        local r = cp.run({ argv = { plan, "script", "run", root .. "/scripts/lua/check-engine-cpu-dispatch.lua", "--", engine_bin }, timeout_ms = 60000 })
        -- "failed" is the checker's answer (refused: exits non-zero); only a
        -- checker that could not run has no answer.
        if r.outcome == "could-not-run" then DISPATCH = ""
        else DISPATCH = text.trim((r.stdout or ""):match("^[^\n]*") or "") end
    else
        DISPATCH = "unavailable:no-runnable-plan-binary"
    end
    if DISPATCH == "" then DISPATCH = "unavailable:check-did-not-run" end
    if DISPATCH:sub(1, 8) == "refused:" then
        io.stderr:write("[bench-inference-floor] REFUSING to publish an engine lane label:\n  " .. DISPATCH ..
            "\n  Re-run with a build that dispatches this host's vector features,\n  or read the numbers below as a build comparison, not a lane.\n")
        CLAIMED = DISPATCH
    end
end
local cores = sh_out({ "nproc" }) or "unknown"
out.line(string.format("host: name=%s cores=%s endpoint=%s claimed_engine=%s dispatch=%s num_predict=%d",
    HOST_NAME, cores, EP, CLAIMED, DISPATCH, NUM_PREDICT))

-- Model set: space-separated <model>=<label>; split on the LAST '=' so tags
-- with ':' survive. A missing model reports ERROR=no-response, never aborts.
local count = 0
for spec in getenv("BENCH_MODELS", "qwen2.5:0.5b=T0 tinyllama:1.1b=T1 phi3.5:3.8b=T2"):gmatch("%S+") do
    local model, label = spec:match("^(.*)=([^=]*)$")
    if not model then model, label = spec, "-" end
    if model ~= "" then
        count = count + 1
        if TOOL_CALL then bench_tool_call(model) else bench_model(model, label) end
    end
end
if not TOOL_CALL then bench_embed() end
verdict.emit("ok:" .. NAME .. ":" .. count .. "-models", 0)
