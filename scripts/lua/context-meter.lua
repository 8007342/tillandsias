#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2685-8mn5
-- @env METER_URL METER_INPUT METER_BUDGET METER_CALIBRATION_OUT METER_MODEL_ID METER_VALIDATE
--
-- context-meter.lua — B0 of the context-metered router lane (order 2685-8mn5).
-- Measures what a forwarded chat body COSTS in tokens, and how wrong the
-- router's estimate is.
--
-- The router (images/default/opencode-router.mjs:388) sizes a turn as
--   chars = JSON.stringify(messages).length + JSON.stringify(tools ?? []).length
-- and fits a model by ceil(chars / 3) + 2048. This meter computes the SAME
-- chars (UTF-16 code units, as JS counts them, not bytes), the same estimate,
-- and, when a llama-server is given, the EXACT prompt tokens: the model's own
-- chat template applied to messages+tools (/apply-template), then its own
-- tokenizer (/tokenize). The template is what makes tool schemas cost what
-- they cost; counting the raw JSON would miss it.
--
--   METER_INPUT=<body.json | dir of *.json> [METER_URL=http://127.0.0.1:8080]
--   [METER_BUDGET=<tokens>] tillandsias-plan script run scripts/lua/context-meter.lua
--
-- An input file is either a raw /v1/chat/completions body ({messages, tools})
-- or a router dump ({chars, schema_chars, model, body}, the
-- OPENCODE_ROUTER_METER_DUMP format agreed with B-W1); a dump's own chars is
-- checked against the recount, so a drift between router and meter is loud.
--
-- Output, one line per body:
--   meter: <name> chars=<n> schema_chars=<n> est=<n> tokens=<n|n/a>
--          schema_tokens=<n|n/a> err=<pct|n/a> over=<0|1|n/a>
-- then  calibration: model=<id> bodies=<n> chars_per_token=<r> (min..max)
-- and the verdict:
--   ok:context-meter:<n>:<source>        source = tokenize:<model> | est-chars/3
--   partial:context-meter:<n>:est-only   no METER_URL: estimates, nothing measured
--   refused:context-meter:<why>          bad input; the remedy follows
--
-- Without METER_URL the meter still runs (est only) and says so in the
-- verdict: an estimate is never reported as a measurement.

local URL = (env.get("METER_URL") or ""):gsub("/$", "")
local INPUT = env.get("METER_INPUT") or ""
local BUDGET = tonumber(env.get("METER_BUDGET") or "")

if INPUT == "" then
    verdict.emit("refused:context-meter:no-input", 2,
        "  remedy: set METER_INPUT to a chat body .json or a directory of them")
end

-- JS String.length: UTF-16 code units. Every UTF-8 sequence is one unit except
-- a 4-byte sequence (an astral char), which is two. Continuation bytes add none.
local function js_len(s)
    local _, cont = s:gsub("[\128-\191]", "")
    local _, astral = s:gsub("[\240-\247]", "")
    return #s - cont + astral
end

local function curl(path, body)
    local p = proc.run{ argv = { "curl", "-sS", "--max-time", "120", "-H",
        "Content-Type: application/json", "-d", "@-", URL .. path },
        stdin = body, timeout_ms = 125000 }
    if not p.ok or p.code ~= 0 then return nil, "curl rc=" .. tostring(p.code) end
    local ok, v = pcall(json.parse, p.stdout or "")
    if not ok or type(v) ~= "table" then return nil, "non-JSON reply from " .. path end
    return v
end

local MODEL = nil
if URL ~= "" then
    local p = proc.run{ argv = { "curl", "-sS", "--max-time", "10", URL .. "/props" }, timeout_ms = 15000 }
    local ok, props = pcall(json.parse, (p.ok and p.stdout) or "")
    if not ok or type(props) ~= "table" then
        verdict.emit("refused:context-meter:no-server", 2,
            "  why: " .. URL .. "/props did not answer JSON; exact counts need a llama-server\n"
            .. "  remedy: start llama-server with --jinja, or unset METER_URL for estimates only")
    end
    MODEL = tostring(props.model_alias or props.model_path or "unknown"):gsub("^.*[/\\]", "")
end

-- Exact prompt tokens for {messages, tools} under the loaded model's template.
local function exact_tokens(messages, tools)
    local req = { messages = messages }
    if tools and #tools > 0 then req.tools = tools end
    local t, e = curl("/apply-template", json.encode(req))
    if not t then return nil, e end
    if type(t.prompt) ~= "string" then return nil, "apply-template gave no prompt" end
    local k, e2 = curl("/tokenize", json.encode({ content = t.prompt, add_special = true }))
    if not k then return nil, e2 end
    if type(k.tokens) ~= "table" then return nil, "tokenize gave no tokens" end
    return #k.tokens
end

local files = {}
local listed, names = pcall(fs.list, INPUT)  -- fs.list RAISES on a plain file
if not listed then names = nil end
if names and #names > 0 then
    for _, n in ipairs(names) do
        if n:match("%.json$") then files[#files + 1] = { INPUT:gsub("/$", "") .. "/" .. n, n } end
    end
else
    files[1] = { INPUT, (INPUT:gsub("^.*[/\\]", "")) }
end
if #files == 0 then
    verdict.emit("refused:context-meter:no-bodies", 2, "  why: " .. INPUT .. " holds no .json body")
end

local measured, ratios, failures, prose, bodies = 0, {}, 0, {}, {}
for _, f in ipairs(files) do
    local path, name = f[1], f[2]
    local raw = fs.read(path)
    local ok, doc = pcall(json.parse, raw or "")
    if not ok or type(doc) ~= "table" then
        verdict.emit("refused:context-meter:not-json:" .. name, 2, "  why: " .. path .. " is not a JSON object")
    end
    local body = type(doc.body) == "table" and doc.body or doc
    if type(body.messages) ~= "table" then
        verdict.emit("refused:context-meter:no-messages:" .. name, 2,
            "  why: neither the file nor its .body carries a messages array")
    end
    local tools = type(body.tools) == "table" and body.tools or {}
    local schema_chars = js_len(json.encode(tools))
    -- An empty Lua table encodes as {} or []; JSON.stringify(tools ?? []) is "[]".
    if #tools == 0 then schema_chars = 2 end
    local chars = js_len(json.encode(body.messages)) + schema_chars
    if doc.body and tonumber(doc.chars) and tonumber(doc.chars) ~= chars then
        log.raw(string.format("drift: %s router chars=%d meter chars=%d\n", name, tonumber(doc.chars), chars))
    end
    local est = math.ceil(chars / 3)
    local tok, stok, err, over = "n/a", "n/a", "n/a", "n/a"
    if MODEL then
        local n, e = exact_tokens(body.messages, tools)
        if not n then
            failures = failures + 1
            log.raw("meter: " .. name .. " could-not-measure: " .. e .. "\n")
        else
            measured = measured + 1
            tok = n
            -- Schema cost: the same messages with and without tools.
            if #tools > 0 then
                local bare = exact_tokens(body.messages, {})
                if bare then stok = n - bare end
            else
                stok = 0
            end
            err = string.format("%+.1f%%", (est - n) * 100 / n)
            ratios[#ratios + 1] = chars / n
            -- the prose rate: the body with its schema taken out on both sides
            local st = tonumber(stok) or 0
            if n - st > 0 then prose[#prose + 1] = (chars - schema_chars) / (n - st) end
            bodies[#bodies + 1] = { name = name, chars = chars, schema_chars = schema_chars, ntools = #tools, tokens = n }
            if BUDGET then over = (n > BUDGET) and 1 or 0 end
        end
    elseif BUDGET then
        over = (est > BUDGET) and 1 or 0
    end
    print(string.format("meter: %s chars=%d schema_chars=%d est=%d tokens=%s schema_tokens=%s err=%s over=%s",
        name, chars, schema_chars, est, tostring(tok), tostring(stok), err, tostring(over)))
end

if not MODEL then
    verdict.emit("partial:context-meter:" .. #files .. ":est-only", 1,
        "  why: no METER_URL, so tokens are the router's ceil(chars/3) estimate, not a count")
end
if measured == 0 then
    verdict.emit("refused:context-meter:nothing-measured", 1,
        "  why: every /apply-template or /tokenize call failed (" .. failures .. " bodies)\n"
        .. "  remedy: llama-server needs --jinja for /apply-template")
end
table.sort(ratios)
local sum = 0
for _, r in ipairs(ratios) do sum = sum + r end
print(string.format("calibration: model=%s bodies=%d chars_per_token=%.3f (%.3f..%.3f)",
    MODEL, measured, sum / #ratios, ratios[1], ratios[#ratios]))


-- The router's estimate for one body under a calibration entry (B-W1 formula),
-- and its error against the exact count over a set of bodies. Every error is
-- labelled by the set it was measured on: `fit` (the bodies the entry was
-- fitted on: in-sample, it shows the formula CAN fit) or `heldout` (bodies
-- the fit never saw: what a router refusal may rest on).
local function predict(m, b)
    local schema_tokens = 0
    if b.ntools > 0 then
        schema_tokens = m.tool_base_tokens + b.ntools * m.per_tool_tokens + b.schema_chars / m.chars_per_token
    end
    return (b.chars - b.schema_chars) / m.chars_per_token + schema_tokens
end
local function error_summary(m, set, label)
    local sum, worst, names = 0, 0, {}
    for _, b in ipairs(set) do
        local e = (predict(m, b) - b.tokens) * 100 / b.tokens
        print(string.format("%s: %s exact=%d predicted=%.0f err=%+.1f%%", label, b.name, b.tokens, predict(m, b), e))
        sum, worst = sum + math.abs(e), math.max(worst, math.abs(e))
        names[#names + 1] = b.name
    end
    return { bodies = #set, mean_abs_err_pct = math.floor(sum / #set * 10 + 0.5) / 10,
        max_abs_err_pct = math.floor(worst * 10 + 0.5) / 10, body_names = names }
end
-- ── METER_CALIBRATION_OUT: the router's calibration file (B-W1, #2103) ──
-- The router estimates a turn as
--   schema_tokens = tool_base_tokens + n_tools * per_tool_tokens + schema_chars / chars_per_token
--   tokens        = (chars - schema_chars) / chars_per_token + schema_tokens
-- chars_per_token is the mean prose rate over the bodies (schema removed on
-- both sides). The two tool terms are what the chat template adds around
-- tools beyond their JSON: measured with 0, 1, 2 and 4 copies of one tool on
-- an otherwise fixed turn, overhead(n) = t(n) - t(0) - schema_chars(n)/cpt,
-- fitted as base + n * per_tool by least squares over n = 1, 2, 4.
local CAL_OUT = env.get("METER_CALIBRATION_OUT") or ""
if CAL_OUT ~= "" then
    if #prose == 0 then
        verdict.emit("refused:context-meter:calibration-no-prose", 1,
            "  why: no body gave a prose rate; calibration needs at least one measured body")
    end
    local cpt = 0
    for _, r in ipairs(prose) do cpt = cpt + r end
    cpt = cpt / #prose
    local msgs = { { role = "user", content = "Open the file the user names." } }
    local function tools_n(n)
        local t = {}
        for i = 1, n do
            t[i] = { type = "function", ["function"] = { name = "read_" .. i, description = "Read a file from the project.",
                parameters = { type = "object", properties = { filePath = { type = "string", description = "Path of the file to read" } },
                    required = { "filePath" } } } }
        end
        return t
    end
    local t0, e0 = exact_tokens(msgs, {})
    if not t0 then verdict.emit("refused:context-meter:calibration-tokenize-failed", 1, "  why: " .. tostring(e0)) end
    local xs, ys = {}, {}
    for _, n in ipairs({ 1, 2, 4 }) do
        local tools = tools_n(n)
        local tn, e = exact_tokens(msgs, tools)
        if not tn then verdict.emit("refused:context-meter:calibration-tokenize-failed", 1, "  why: " .. tostring(e)) end
        local overhead = (tn - t0) - js_len(json.encode(tools)) / cpt
        xs[#xs + 1], ys[#ys + 1] = n, overhead
        print(string.format("calibration-tools: n=%d tokens=%d over_bare=%d overhead=%.1f", n, tn, tn - t0, overhead))
    end
    local mx, my = 0, 0
    for i = 1, #xs do mx, my = mx + xs[i], my + ys[i] end
    mx, my = mx / #xs, my / #ys
    local sxy, sxx = 0, 0
    for i = 1, #xs do sxy, sxx = sxy + (xs[i] - mx) * (ys[i] - my), sxx + (xs[i] - mx) ^ 2 end
    local per_tool = sxy / sxx
    local base = my - per_tool * mx
    local id = env.get("METER_MODEL_ID") or MODEL
    local doc = { models = {} }
    -- fs.read RAISES on a missing file, so a first calibration starts empty
    local okr, raw = pcall(fs.read, CAL_OUT)
    local okp, prev = pcall(json.parse, (okr and raw) or "")
    if okp and type(prev) == "table" and type(prev.models) == "table" then doc = prev end
    doc.models[id] = {
        chars_per_token = math.floor(cpt * 1000 + 0.5) / 1000,
        tool_base_tokens = math.floor(base + 0.5),
        per_tool_tokens = math.floor(per_tool + 0.5),
        measured = string.format("context-meter.lua over %d bodies, template+tokenizer of %s", #prose, MODEL),
    }
    -- in-sample: the bodies this entry was fitted on. A refusal must not rest on
    -- it; see heldout (METER_VALIDATE).
    doc.models[id].fit = error_summary(doc.models[id], bodies, "fit")
    doc.models[id].heldout = nil
    fs.write(CAL_OUT, json.encode(doc) .. "\n")
    print(string.format("calibration-file: %s model=%s chars_per_token=%.3f tool_base_tokens=%d per_tool_tokens=%d",
        CAL_OUT, id, cpt, math.floor(base + 0.5), math.floor(per_tool + 0.5)))
end

-- ── METER_VALIDATE=<calibration file>: held-out error ──────────────────
-- Scores an existing entry on THIS run's bodies, which must be ones the entry
-- was not fitted on (refused when a body name is in the entry's fit set), and
-- records the result as `heldout` beside `fit`.
local VAL = env.get("METER_VALIDATE") or ""
if VAL ~= "" then
    local okr, raw = pcall(fs.read, VAL)
    local okp, doc = pcall(json.parse, (okr and raw) or "")
    local id = env.get("METER_MODEL_ID") or MODEL
    local m = okp and type(doc) == "table" and type(doc.models) == "table" and doc.models[id]
    if type(m) ~= "table" then
        verdict.emit("refused:context-meter:validate-no-entry:" .. tostring(id), 1,
            "  why: " .. VAL .. " has no calibration entry for this model; calibrate first (METER_CALIBRATION_OUT)")
    end
    local fitted = {}
    for _, nm in ipairs((m.fit or {}).body_names or {}) do fitted[nm] = true end
    for _, b in ipairs(bodies) do
        if fitted[b.name] then
            verdict.emit("refused:context-meter:validate-not-held-out:" .. b.name, 1,
                "  why: " .. b.name .. " is one of the bodies this entry was fitted on; held-out error needs unseen bodies")
        end
    end
    m.heldout = error_summary(m, bodies, "heldout")
    fs.write(VAL, json.encode(doc) .. "\n")
    print(string.format("heldout: model=%s bodies=%d mean_abs_err=%.1f%% max_abs_err=%.1f%% (fit: mean %.1f%%)",
        id, m.heldout.bodies, m.heldout.mean_abs_err_pct, m.heldout.max_abs_err_pct, (m.fit or {}).mean_abs_err_pct or -1))
end
if failures > 0 then
    verdict.emit("partial:context-meter:" .. measured .. "/" .. #files .. ":tokenize:" .. MODEL, 1,
        "  why: " .. failures .. " bodies could not be measured; the calibration covers the rest only")
end
verdict.emit("ok:context-meter:" .. measured .. ":tokenize:" .. MODEL, 0)
