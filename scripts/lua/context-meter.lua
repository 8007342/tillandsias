-- @trace order:2685-8mn5
-- @env METER_URL METER_INPUT METER_BUDGET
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

local measured, ratios, failures = 0, {}, 0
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
if failures > 0 then
    verdict.emit("partial:context-meter:" .. measured .. "/" .. #files .. ":tokenize:" .. MODEL, 1,
        "  why: " .. failures .. " bodies could not be measured; the calibration covers the rest only")
end
verdict.emit("ok:context-meter:" .. measured .. ":tokenize:" .. MODEL, 0)
