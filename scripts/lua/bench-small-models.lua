#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2685-3eji
-- @env BENCH_OUTPUT_CAP BENCH_URL BENCH_MODEL BENCH_HOST BENCH_ENGINE BENCH_RUNS BENCH_SERVER_PID BENCH_PROVENANCE TILLANDSIAS_PLAN_BIN TILLANDSIAS_SCRIPT_RUNNER_BIN
--
-- bench-small-models.lua — the SHARED small-coding task set for local small
-- models (order 2685-3eji, operator direction 2026-12-07). yoga, yolanda and
-- memo run THIS file, unchanged, against an OpenAI-compatible server
-- (llama-server, Lemonade, FLM), so their rows compare.
--
--   BENCH_URL=http://127.0.0.1:8080 BENCH_MODEL=<id> BENCH_HOST=yoga \
--   BENCH_ENGINE="llama.cpp vulkan b1234" [BENCH_SERVER_PID=<pid>] [BENCH_RUNS=3] \
--   tillandsias-plan script run scripts/lua/bench-small-models.lua
--
-- TASKS, each scored mechanically (no judge model):
--   edit      fix a buggy Lua function; PASS = the returned function passes
--             the hidden asserts (run in the sandboxed `tillandsias-plan lua`)
--   test      write asserts for clamp(); PASS = they pass on the correct
--             clamp AND fail on a mutant (a test that cannot fail is not one)
--   diff      explain a diff; PASS = the answer names the changed value and
--             what it governs (keyword-scored: the one task that is not
--             executed, reported as such)
--   toolcall  OpenAI `tools` request with OpenCode's `read` tool; PASS =
--             exactly the call read{filePath="src/config.lua"}, valid JSON
--   grounded  answer from three numbered excerpts; PASS = states the fact
--             from excerpt 2 AND cites [E2] AND cites nothing it did not use
--
-- METRICS per task: pass, prefill ms (prompt processing, the time to first
-- token), decode tokens/s, from the server's own `timings` when it returns
-- them (llama-server does; others print "n/a" rather than an estimate).
-- Per run: n_ctx the server actually loaded (/props), resident memory of
-- BENCH_SERVER_PID (VmRSS; GPU/NPU memory is reported by the caller).
-- Temperature 0, a fixed seed; BENCH_RUNS repeats (default 3) and reports
-- passes/runs, median prefill and decode.
--
-- Output: one `row:` line per task, then the verdict
--   ok:bench-small-models:<model>:<passed>/<scored>[:capped=<n>]   (exit 0; a measurement, not a gate)
-- Each row: result=pass|fail|capped, capped=<runs that hit BENCH_OUTPUT_CAP with
-- no final answer>, max_tokens, thinking=on|off, think_tokens (median). A capped
-- row is left out of <scored>: the cap, not the model, decided it.

local URL = (env.get("BENCH_URL") or "http://127.0.0.1:8080"):gsub("/$", "")
local MODEL = env.get("BENCH_MODEL") or ""
local HOST = env.get("BENCH_HOST") or "?"
local ENGINE = env.get("BENCH_ENGINE") or "?"
local RUNS = tonumber(env.get("BENCH_RUNS") or "") or 3
local PID = env.get("BENCH_SERVER_PID") or ""
if MODEL == "" then verdict.emit("refused:bench-small-models:no-model", 2, "  set BENCH_MODEL to the server's model id") end

local function curl(path, body)
    local argv = { "curl", "-sS", "--max-time", "600", URL .. path }
    if body then
        for _, a in ipairs({ "-H", "Content-Type: application/json", "-d", "@-" }) do argv[#argv + 1] = a end
    end
    local p = proc.run{ argv = argv, stdin = body, timeout_ms = 610000 }
    if not p.ok or p.code ~= 0 then return nil, "curl rc=" .. tostring(p.code) end
    local ok, v = pcall(json.parse, p.stdout or "")
    if not ok then return nil, "non-JSON reply" end
    return v
end

-- (Named BENCH_OUTPUT_CAP, not BENCH_MAX_TOKENS: the door refuses any env name
-- shaped like a credential, and *TOKENS* is, 2029-39bt §4.6.)
-- BENCH_OUTPUT_CAP (coordinator 2026-12-07): default 768, the cap every row
-- before it ran at; recorded on each row. A thinking model's reasoning is
-- measured, and a run that hit the cap with no final answer is CAPPED, never
-- a fail: it says nothing about whether the model could answer.
local MAXTOK = tonumber(env.get("BENCH_OUTPUT_CAP") or "") or 768

local function count_tokens(s)
    if s == "" then return 0 end
    local k = curl("/tokenize", json.encode({ content = s }))
    return k and type(k.tokens) == "table" and #k.tokens or nil
end

local function chat(messages, extra)
    local req = { model = MODEL, messages = messages, temperature = 0, seed = 42, max_tokens = MAXTOK, stream = false }
    for k, v in pairs(extra or {}) do req[k] = v end
    local r, e = curl("/v1/chat/completions", json.encode(req))
    if not r then return nil, e end
    if r.error then return nil, "server error: " .. tostring(r.error.message or r.error) end
    local c = ((r.choices or {})[1]) or {}
    local m = c.message or {}
    local t = r.timings or {}
    local content = m.content or ""
    -- Reasoning arrives either split out (reasoning_content) or inline as a
    -- <think> block; an unclosed <think> is reasoning the cap cut off.
    local thought = type(m.reasoning_content) == "string" and m.reasoning_content or ""
    local inline = content:match("^%s*<think>(.-)</think>") or content:match("^%s*<think>(.*)$")
    if inline then
        thought = thought .. inline
        content = content:gsub("^%s*<think>.-</think>%s*", ""):gsub("^%s*<think>.*$", "")
    end
    local answered = content:match("%S") ~= nil or (type(m.tool_calls) == "table" and #m.tool_calls > 0)
    return { content = content, tool_calls = m.tool_calls, prefill_ms = t.prompt_ms, decode_tps = t.predicted_per_second,
        thinking = thought:match("%S") ~= nil, -- nil (row: n/a) when the server cannot tokenize, e.g. Lemonade has no
        -- /tokenize; `x and count(x) or 0` would record a failed count as 0.
        think_tokens = (function() if not thought:match("%S") then return 0 end return count_tokens(thought) end)(),
        capped = c.finish_reason == "length" and not answered }
end

local function code_block(s)
    return s:match("```lua%s*\n(.-)```") or s:match("```%w*%s*\n(.-)```") or s
end

-- Runs Lua source in the SANDBOXED `tillandsias-plan lua` (no io/os.execute):
-- model output is untrusted code. true when it ran without error.
local SCRATCH = "target/bench-small-models"
fs.mkdir("target")
fs.mkdir(SCRATCH)
local PLAN = require("common.fixture").named_plan_binary() or require("common.fixture").plan_binary()
if PLAN == "" then verdict.emit("could-not-run:bench-small-models:no-plan-binary", 3) end
local function runs_clean(src)
    local f = SCRATCH .. "/candidate.lua"
    fs.write(f, src)
    local p = proc.run{ argv = { PLAN, "lua", f }, timeout_ms = 20000 }
    return p.ok and p.code == 0
end

-- ── the five tasks ──────────────────────────────────────────────────────────
local SYS = "You are a precise coding assistant. Answer with only what is asked."

local TASKS = {}

TASKS[#TASKS + 1] = { name = "edit", run = function()
    local r, e = chat({ { role = "system", content = SYS }, { role = "user", content =
        "This Lua function is wrong for tables of even length:\n\n```lua\nfunction median(t)\n  table.sort(t)\n  return t[math.ceil(#t / 2)]\nend\n```\n\n"
        .. "Return only the corrected function, still named median, in one ```lua block." } })
    if not r then return false, e end
    local src = code_block(r.content) .. "\nassert(median({3, 1, 2}) == 2)\nassert(median({4, 1, 3, 2}) == 2.5)\nassert(median({7}) == 7)\nassert(median({1, 2}) == 1.5)\n"
    return runs_clean(src), r
end }

TASKS[#TASKS + 1] = { name = "test", run = function()
    local r, e = chat({ { role = "system", content = SYS }, { role = "user", content =
        "Write Lua assert() statements that test this function. Cover a value below lo, inside the range, and above hi. "
        .. "Do not redefine clamp. Return only the asserts in one ```lua block.\n\n```lua\nfunction clamp(x, lo, hi)\n  if x < lo then return lo end\n  if x > hi then return hi end\n  return x\nend\n```" } })
    if not r then return false, e end
    local asserts = code_block(r.content)
    local good = "function clamp(x, lo, hi) if x < lo then return lo end if x > hi then return hi end return x end\n"
    local mutant = "function clamp(x, lo, hi) if x < lo then return lo end return x end\n"
    return runs_clean(good .. asserts) and not runs_clean(mutant .. asserts), r
end }

TASKS[#TASKS + 1] = { name = "diff", run = function()
    local r, e = chat({ { role = "system", content = SYS }, { role = "user", content =
        "Explain in two sentences what this diff changes and its effect:\n\n```diff\n-local PROBE_TIMEOUT_S = 30\n+local PROBE_TIMEOUT_S = 300\n"
        .. " local function probe(url)\n   return http.get(url, { timeout = PROBE_TIMEOUT_S })\n end\n```" } })
    if not r then return false, e end
    local a = r.content:lower()
    return a:find("300", 1, true) ~= nil and a:find("timeout", 1, true) ~= nil and (a:find("30 ", 1, true) or a:find("30s", 1, true) or a:find("from 30", 1, true)) ~= nil, r
end, keyword = true }

TASKS[#TASKS + 1] = { name = "toolcall", run = function()
    local tools = { { type = "function", ["function"] = { name = "read", description = "Read a file from the project.",
        parameters = { type = "object", properties = { filePath = { type = "string", description = "Path of the file to read" } }, required = { "filePath" } } } } }
    local r, e = chat({ { role = "system", content = SYS }, { role = "user", content = "Open src/config.lua so we can look at it." } }, { tools = tools })
    if not r then return false, e end
    local tc = r.tool_calls
    if type(tc) ~= "table" or #tc ~= 1 then return false, r end
    local f = tc[1]["function"] or {}
    local ok, args = pcall(json.parse, f.arguments or "")
    return ok and f.name == "read" and type(args) == "table" and args.filePath == "src/config.lua", r
end }

TASKS[#TASKS + 1] = { name = "grounded", run = function()
    local r, e = chat({ { role = "system", content = SYS .. " Use only the excerpts. Cite each excerpt you use as [E1], [E2] or [E3]." },
        { role = "user", content = "[E1] The forge mounts the project read-write at /home/forge/src.\n"
            .. "[E2] expert-serve listens on 127.0.0.1 port 11436 and speaks the OpenAI chat API.\n"
            .. "[E3] The proxy caches package downloads for 24 hours.\n\nQuestion: which port does expert-serve listen on?" } })
    if not r then return false, e end
    local a = r.content
    return a:find("11436", 1, true) ~= nil and a:find("[E2]", 1, true) ~= nil
        and not a:find("[E1]", 1, true) and not a:find("[E3]", 1, true), r
end }

-- ── run ─────────────────────────────────────────────────────────────────────
local props = curl("/props")
local n_ctx = props and ((props.default_generation_settings or {}).n_ctx or props.n_ctx) or "n/a"
local rss = "n/a"
if PID ~= "" then
    local p = proc.run{ argv = { "cat", "/proc/" .. PID .. "/status" }, timeout_ms = 5000 }
    local kb = (p.stdout or ""):match("VmRSS:%s*(%d+)")
    if kb then rss = string.format("%dMiB", math.floor(tonumber(kb) / 1024)) end
end

local function median(t)
    if #t == 0 then return nil end
    table.sort(t)
    if #t % 2 == 1 then return t[(#t + 1) / 2] end
    return (t[#t / 2] + t[#t / 2 + 1]) / 2
end
local function fmt(v, f) return v and string.format(f, v) or "n/a" end

local passed, scored, capped_rows = 0, 0, 0
for _, task in ipairs(TASKS) do
    local wins, fails, capped, pre, dec, think, thinking, why = 0, 0, 0, {}, {}, {}, false, ""
    for _ = 1, RUNS do
        local ok, r = task.run()
        if type(r) == "table" then
            if r.prefill_ms then pre[#pre + 1] = r.prefill_ms end
            if r.decode_tps then dec[#dec + 1] = r.decode_tps end
            if r.thinking then thinking = true end
            if r.think_tokens then think[#think + 1] = r.think_tokens end
        elseif type(r) == "string" then why = r end
        if ok then wins = wins + 1
        elseif type(r) == "table" and r.capped then capped = capped + 1
        else fails = fails + 1 end
    end
    -- pass and fail each need a majority of ALL runs; a capped run is neither,
    -- so a row the cap decided reads capped, never fail.
    local result = (wins * 2 > RUNS) and "pass" or ((fails * 2 > RUNS) and "fail" or "capped")
    if result == "capped" then capped_rows = capped_rows + 1 else scored = scored + 1 end
    if result == "pass" then passed = passed + 1 end
    out.line(string.format("row: host=%s engine=%s model=%s task=%s result=%s pass=%d/%d capped=%d max_tokens=%d thinking=%s think_tokens=%s%s prefill_ms=%s decode_tps=%s n_ctx=%s rss=%s%s",
        HOST, ENGINE, MODEL, task.name, result, wins, RUNS, capped, MAXTOK, thinking and "on" or "off",
        fmt(median(think), "%.0f"), task.keyword and " scoring=keyword" or "",
        fmt(median(pre), "%.0f"), fmt(median(dec), "%.1f"), tostring(n_ctx), rss, why ~= "" and (" error=" .. why) or ""))
end
verdict.emit("ok:bench-small-models:" .. MODEL .. ":" .. passed .. "/" .. scored .. (capped_rows > 0 and (":capped=" .. capped_rows) or ""), 0)
