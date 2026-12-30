#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2918-exrb
-- @env PLACE_URL PLACE_RUNS PLACE_GPU_BACKEND PLACE_NPU_MODEL PLACE_OUT
--
-- measure-small-model-placement.lua — p50/p90 latency per device for the small resident
-- models (the 4B classifier and the 0.6B embedder), plus agreement with the CPU.
-- Design: plan/issues/small-model-placement-design-2026-12-17.md.
--
--   PLACE_URL=http://localhost:13305/api/v1  (a host Lemonade; default shown)
--   PLACE_RUNS=20                            (repeats of the 4 prompts; default 20)
--   PLACE_GPU_BACKEND=vulkan                 (Lemonade llamacpp_backend for the GPU rows)
--   PLACE_NPU_MODEL=Qwen3-4B-Instruct-2507-NPU   ("" skips the NPU row)
--   PLACE_OUT=plan/evidence/<dir>/placement.json (optional; must be inside the repo)
--   tillandsias-plan script run scripts/lua/measure-small-model-placement.lua
--
-- The prompts and agreement rules are experts_probe's (PROMPT_SET_ID experts-probe-v1):
--   * chat: the 16-token completion at temperature 0 must equal the CPU's exactly;
--   * embeddings: cosine >= 0.99 against the CPU's vector.
-- Latency is curl's own time_total per request, so process start-up is not counted.
-- Every config is loaded ALONE: the script unloads everything first. Do not run it
-- while another workload uses the server.
--
-- Output: one `row:` line per config, then
--   ok:measure-small-model-placement:<rows>   (a measurement, not a gate; exit 0)

local URL = (env.get("PLACE_URL") or "http://localhost:13305/api/v1"):gsub("/$", "")
local RUNS = tonumber(env.get("PLACE_RUNS") or "20") or 20
local GPU = env.get("PLACE_GPU_BACKEND") or "vulkan"
local NPU = env.get("PLACE_NPU_MODEL")
if NPU == nil then NPU = "Qwen3-4B-Instruct-2507-NPU" end
local OUT = env.get("PLACE_OUT")

local PROMPTS = {
    "Name the capital of France in one word.",
    "Count from one to five, separated by commas.",
    "fn add(a: i32, b: i32) -> i32 { a + b }",
    "A device is trusted only after its output agrees with the CPU.",
}
local COSINE_MIN = 0.99
local SEP = "\n@@time_total="

-- POST; returns (decoded body or nil, seconds, raw).
local function post(path, body, max_time)
    local r = proc.run{ argv = { "curl", "-sS", "--max-time", tostring(max_time or 900), "-X", "POST", URL .. path,
        "-H", "content-type: application/json", "-d", json.encode(body), "-w", SEP .. "%{time_total}" },
        timeout_ms = ((max_time or 900) + 30) * 1000 }
    local s = r.stdout or ""
    local i = s:find(SEP, 1, true)
    local text, secs = s, nil
    if i then text = s:sub(1, i - 1); secs = tonumber(s:sub(i + #SEP)) end
    local ok, v = pcall(json.parse, text)
    return ok and v or nil, secs, text .. (r.stderr or "")
end

local function load(model, backend)
    post("/unload", {}, 120)
    local body = { model_name = model }
    if backend then body.llamacpp_backend = backend end
    local _, secs, raw = post("/load", body, 900)
    return secs, raw
end

local function pct(xs, p)
    local s = {}
    for i, x in ipairs(xs) do s[i] = x end
    table.sort(s)
    if #s == 0 then return nil end
    local k = (#s - 1) * p
    local f, c = math.floor(k), math.ceil(k)
    if f == c then return s[f + 1] end
    return s[f + 1] + (s[c + 1] - s[f + 1]) * (k - f)
end

local function cos(a, b)
    if #a ~= #b or #a == 0 then return -1 end
    local d, na, nb = 0, 0, 0
    for i = 1, #a do d = d + a[i] * b[i]; na = na + a[i] * a[i]; nb = nb + b[i] * b[i] end
    if na == 0 or nb == 0 then return -1 end
    return d / (math.sqrt(na) * math.sqrt(nb))
end

local rows = {}
local function emit(row)
    local parts = {}
    for _, k in ipairs({ "class", "model", "device", "backend", "load_s", "p50_s", "p90_s", "n", "agrees_with_cpu", "min_cosine_vs_cpu", "error" }) do
        if row[k] ~= nil then parts[#parts + 1] = k .. "=" .. tostring(row[k]) end
    end
    out.line("row: " .. table.concat(parts, " "))
    rows[#rows + 1] = row
end

local function r3(x) return x and math.floor(x * 10000 + 0.5) / 10000 or nil end

-- Classifier rows.
local chat = {
    { model = "Qwen3-4B-Instruct-2507-GGUF", backend = "cpu", device = "cpu" },
    { model = "Qwen3-4B-Instruct-2507-GGUF", backend = GPU, device = "gpu" },
}
if NPU ~= "" then chat[#chat + 1] = { model = NPU, device = "npu" } end
local ref
for _, c in ipairs(chat) do
    local row = { class = "classifier", model = c.model, device = c.device, backend = c.backend or "native" }
    local ls, raw = load(c.model, c.backend)
    row.load_s = r3(ls)
    local lat, outs, err = {}, {}, nil
    for _ = 1, RUNS do
        local o = {}
        for _, p in ipairs(PROMPTS) do
            local v, secs, rraw = post("/chat/completions", { model = c.model, messages = { { role = "user", content = p } },
                max_tokens = 16, temperature = 0, stream = false })
            local msg = v and v.choices and v.choices[1] and v.choices[1].message
            if not msg or not secs then err = (rraw or raw or ""):sub(1, 200); break end
            lat[#lat + 1] = secs
            o[#o + 1] = msg.content or ""
        end
        if err then break end
        outs[#outs + 1] = table.concat(o, "\0")
    end
    if err then
        row.error = err:gsub("%s+", " ")
    else
        row.p50_s, row.p90_s, row.n = r3(pct(lat, 0.5)), r3(pct(lat, 0.9)), #lat
        if c.device == "cpu" then ref = outs[1] end
        local agree = ref ~= nil
        for _, o in ipairs(outs) do if o ~= ref then agree = false end end
        row.agrees_with_cpu = agree
    end
    emit(row)
end

-- Embedder rows.
local emb = {
    { model = "Qwen3-Embedding-0.6B-GGUF", backend = "cpu", device = "cpu" },
    { model = "Qwen3-Embedding-0.6B-GGUF", backend = GPU, device = "gpu" },
}
local eref
for _, c in ipairs(emb) do
    local row = { class = "embedder", model = c.model, device = c.device, backend = c.backend }
    local ls, raw = load(c.model, c.backend)
    row.load_s = r3(ls)
    local lat, minc, err = {}, nil, nil
    for _ = 1, RUNS do
        local vecs = {}
        for _, p in ipairs(PROMPTS) do
            local v, secs, rraw = post("/embeddings", { model = c.model, input = p })
            local e = v and v.data and v.data[1] and v.data[1].embedding
            if not e or not secs then err = (rraw or raw or ""):sub(1, 200); break end
            lat[#lat + 1] = secs
            vecs[#vecs + 1] = e
        end
        if err then break end
        if c.device == "cpu" and not eref then eref = vecs end
        if eref then
            for i, e in ipairs(vecs) do
                local x = cos(e, eref[i])
                if not minc or x < minc then minc = x end
            end
        end
    end
    if err then
        row.error = err:gsub("%s+", " ")
    else
        row.p50_s, row.p90_s, row.n = r3(pct(lat, 0.5)), r3(pct(lat, 0.9)), #lat
        row.min_cosine_vs_cpu = minc and math.floor(minc * 1e6 + 0.5) / 1e6 or nil
        row.agrees_with_cpu = minc ~= nil and minc >= COSINE_MIN
    end
    emit(row)
end
post("/unload", {}, 120)

if OUT and OUT ~= "" then
    fs.write(OUT, json.encode({ prompt_set = "experts-probe-v1", runs = RUNS, url = URL, rows = rows }) .. "\n")
end
verdict.ok("measure-small-model-placement", tostring(#rows))
