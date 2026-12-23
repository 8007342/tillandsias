#!/usr/bin/env -S tillandsias-plan script run
-- @env BENCH_DIR BENCH_URL BENCH_MODEL BENCH_LABEL BENCH_SUFFIX BENCH_BODY TILLANDSIAS_PLAN_BIN
--
-- bench-experts-answers.lua — does a SMALL model answer project questions
-- correctly, and how fast, with the Local Experts' context and without it?
--
--   BENCH_DIR   a folder with questions.tsv: <id> TAB <question> TAB <expected>
--               (alternatives split by |, matched case-insensitively as plain
--               text; DECLINE = the repo has no answer, so the model must decline)
--   BENCH_URL   an OpenAI-compatible base, ending in /v1
--   BENCH_MODEL, BENCH_LABEL   model id and the row's name
--   BENCH_SUFFIX  text added to the question (e.g. /no_think)
--   BENCH_BODY    JSON object merged into the request (e.g. {"think":false})
--
-- `-- contexts` writes contexts.json ONCE: the excerpts `experts-retrieve`
-- returns for each question. Every model then reads the same bytes.
-- Output: one JSON line per answer in <label>.jsonl, and one row: line.

local D = env.get("BENCH_DIR")
if not D then verdict.refuse("bench-experts-answers", "BENCH_DIR names no folder") end
local Q = {}
for _, l in ipairs(text.lines(fs.read(D .. "/questions.tsv"))) do
    local id, q, want = l:match("^([^\t]+)\t([^\t]+)\t(.+)$")
    if id then Q[#Q + 1] = { id = id, q = q, want = want } end
end

if arg[1] == "contexts" then
    local all, hits, answerable = {}, 0, 0
    for _, x in ipairs(Q) do
        local r = proc.run{ argv = { arg[-1], "experts-retrieve", "--max-results", "4", x.q }, timeout_ms = 120000 }
        local ok, v = pcall(json.parse, r.stdout or "")
        local parts = {}
        for _, e in ipairs(ok and v.results or {}) do parts[#parts + 1] = "[" .. e.path .. ":" .. e.line_start .. "]\n" .. (e.excerpt or "") end
        local c = table.concat(parts, "\n\n")
        local hit = false
        if x.want ~= "DECLINE" then
            answerable = answerable + 1
            for w in x.want:gmatch("[^|]+") do if c:lower():find(w:lower(), 1, true) then hit = true end end
            if hit then hits = hits + 1 end
        end
        all[x.id] = { context = c, hit = hit, confidence = ok and v.confidence or "error" }
        out.line(x.id .. " hit=" .. tostring(hit) .. " chars=" .. #c .. " confidence=" .. tostring(all[x.id].confidence))
    end
    fs.write(D .. "/contexts.json", json.encode(all) .. "\n")
    verdict.ok("bench-experts-answers", "contexts:" .. hits .. "-of-" .. answerable)
end

local CTX = json.parse(fs.read(D .. "/contexts.json"))
local URL, MODEL, LABEL = env.get("BENCH_URL"), env.get("BENCH_MODEL"), env.get("BENCH_LABEL")
local SUFFIX = env.get("BENCH_SUFFIX") or ""
local EXTRA = json.parse(env.get("BENCH_BODY") or "{}")
local SYS = {
    experts = "Answer the question using ONLY the CONTEXT. Reply with one short sentence that contains the exact name, path, flag or value from the context. If the context does not contain the answer, reply exactly: NOT IN CONTEXT",
    alone = "Answer the question about the Tillandsias project in one short sentence that contains the exact name, path, flag or value. If you do not know, reply exactly: I DO NOT KNOW",
}
local function ask(mode, x)
    local user = mode == "experts" and ("CONTEXT:\n" .. CTX[x.id].context .. "\n\nQUESTION: " .. x.q) or x.q
    local body = { model = MODEL, messages = { { role = "system", content = SYS[mode] }, { role = "user", content = user .. SUFFIX } },
        max_tokens = 160, temperature = 0, stream = false }
    for k, v in pairs(EXTRA) do body[k] = v end
    local r = proc.run{ argv = { "curl", "-sS", "--max-time", "300", "-X", "POST", URL .. "/chat/completions", "-H", "content-type: application/json",
        "-d", "@-", "-w", "\n@@%{time_total}" }, stdin = json.encode(body), timeout_ms = 320000 }
    local raw, secs = (r.stdout or ""):match("^(.*)\n@@([%d.]+)%s*$")
    local ok, v = pcall(json.parse, raw or "")
    local msg = ok and v.choices and v.choices[1] and v.choices[1].message
    if not msg then return nil, (raw or r.stderr or ""):sub(1, 200) end
    local a = (msg.content or ""):gsub("<think>.-</think>", "")
    a = text.trim(a)
    local u, t = v.usage or {}, v.timings or {}
    return { answer = a, secs = tonumber(secs), ptok = u.prompt_tokens, ctok = u.completion_tokens,
        ttft = u.prefill_duration_ttft or (t.prompt_ms and t.prompt_ms / 1000), tps = u.decoding_speed_tps or t.predicted_per_second }
end
local function declined(a)
    a = a:lower()
    for _, p in ipairs({ "not in context", "do not know", "don't know", "does not contain", "not mentioned", "does not mention", "not specified", "does not specify", "not provided" }) do
        if a:find(p, 1, true) then return true end
    end
    return false
end
local function p(xs, q)
    if #xs == 0 then return -1 end
    table.sort(xs)
    return xs[math.max(1, math.ceil(#xs * q))]
end
local log = {}
ask("experts", Q[1]) -- warm-up, not counted: it loads the model
for _, mode in ipairs({ "experts", "alone" }) do
    local right, dec, n, nu, secs, ttft, tps, errs, wrong = 0, 0, 0, 0, {}, {}, {}, 0, {}
    for _, x in ipairs(Q) do
        local r, e = ask(mode, x)
        if not r then errs = errs + 1; log[#log + 1] = json.encode({ id = x.id, mode = mode, error = e })
        else
            local good = false
            if x.want == "DECLINE" then nu = nu + 1; good = declined(r.answer); if good then dec = dec + 1 end
            else
                n = n + 1
                for w in x.want:gmatch("[^|]+") do if r.answer:lower():find(w:lower(), 1, true) then good = true end end
                if good then right = right + 1 end
            end
            if not good then wrong[#wrong + 1] = x.id end
            secs[#secs + 1] = r.secs; if r.ttft then ttft[#ttft + 1] = r.ttft end; if r.tps then tps[#tps + 1] = r.tps end
            r.id, r.mode, r.good = x.id, mode, good
            log[#log + 1] = json.encode(r)
        end
    end
    out.line(("row: %s mode=%s right=%d/%d declined=%d/%d errors=%d ttft_p50=%.2f ttft_p90=%.2f turn_p50=%.2f turn_p90=%.2f tps_p50=%.1f wrong=%s"):format(
        LABEL, mode, right, n, dec, nu, errs, p(ttft, .5), p(ttft, .9), p(secs, .5), p(secs, .9), p(tps, .5), table.concat(wrong, ",")))
end
fs.write(D .. "/" .. LABEL .. ".jsonl", table.concat(log, "\n") .. "\n")
local failed = 0
for _, l in ipairs(log) do if json.parse(l).error then failed = failed + 1 end end
if failed > 0 then verdict.refuse("bench-experts-answers", LABEL .. ":" .. failed .. "-requests-failed") end
verdict.ok("bench-experts-answers", LABEL)
