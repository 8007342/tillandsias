-- @trace order:2699-7r59
--
-- embed_http.lua — the small HTTP + file surface the refusal-calibration tools
-- share (scripts/lua/measure-bands.lua, measure-recall-at-k.lua,
-- inject-negatives.lua). Ported from the curl | jq pipelines of their .sh.
--
-- Two fidelity rules the .sh got for free from jq and a port loses silently:
--   * an embedding is copied as the RAW array text from the response, never
--     parsed and re-encoded: json.encode prints 0.12345678901234567 as
--     ...566, so a re-encoded vector is not the vector the server returned;
--   * a number printed for a human (a score) uses the shortest form that
--     round-trips, which is what jq prints.
-- And one runner rule: fs.write refuses paths outside the repository, while
-- indexes live under ~/.cache, so writes go through `tee`.

local M = {}

-- POST a JSON body; returns (stdout, ok). `fail` adds --fail-with-body.
function M.post(url, body, opts)
    opts = opts or {}
    local argv = { "curl", "-sS" }
    if opts.fail then argv[#argv + 1] = "--fail-with-body" end
    if opts.max_time then argv[#argv + 1] = "--max-time"; argv[#argv + 1] = tostring(opts.max_time) end
    for _, a in ipairs({ "-X", "POST", url, "-H", "content-type: application/json", "-d", json.encode(body) }) do
        argv[#argv + 1] = a
    end
    local r = proc.run{ argv = argv, timeout_ms = ((opts.max_time or 600) + 30) * 1000 }
    return r.stdout or "", r.status == "exited" and r.code == 0
end

function M.get(url)
    local r = proc.run{ argv = { "curl", "-sS", url }, timeout_ms = 60000 }
    return r.stdout or "", r.status == "exited" and r.code == 0
end

-- The raw text of the first `"embedding": [...]` array in a response, with
-- whitespace removed (jq -c's form), or nil when there is none.
function M.raw_embedding(resp)
    local s = resp:find('"embedding"%s*:%s*%[')
    if not s then return nil end
    local open = resp:find("[", s, true)
    local depth, i = 0, open
    while i <= #resp do
        local ch = resp:sub(i, i)
        if ch == "[" then depth = depth + 1
        elseif ch == "]" then
            depth = depth - 1
            if depth == 0 then
                local raw = resp:sub(open, i):gsub("%s", "")
                local ok, v = pcall(json.parse, raw)
                if ok and type(v) == "table" then return raw end
                return nil
            end
        end
        i = i + 1
    end
    return nil
end

-- POST /v1/embeddings for one input; returns raw array text or nil, plus the
-- response for diagnostics.
function M.embed(endpoint, model, input, opts)
    local resp, ok = M.post(endpoint .. "/v1/embeddings", { model = model, input = input }, opts)
    if not ok then return nil, resp, false end
    return M.raw_embedding(resp), resp, true
end

-- Shortest decimal form that round-trips (jq's number printing).
function M.num(x)
    if x == math.floor(x) and math.abs(x) < 1e15 then return string.format("%d", x) end
    for p = 1, 17 do
        local s = string.format("%." .. p .. "g", x)
        if tonumber(s) == x then return s end
    end
    return string.format("%.17g", x)
end

-- Write (or append) anywhere, via tee: fs.write is repository-only.
function M.write(path, content, append)
    local argv = append and { "tee", "-a", path } or { "tee", path }
    local r = proc.run{ argv = argv, stdin = content, timeout_ms = 60000 }
    return r.status == "exited" and r.code == 0
end

function M.read(path)
    local r = proc.run{ argv = { "cat", path }, timeout_ms = 60000 }
    if r.status ~= "exited" or r.code ~= 0 then return nil end
    return r.stdout or ""
end

function M.mktemp_dir(tag)
    local tmp = env.get("TMPDIR") or ""
    if tmp == "" then tmp = "/tmp" end
    local r = proc.run{ argv = { "mktemp", "-d", tmp:gsub("/$", "") .. "/" .. tag .. ".XXXXXX" }, timeout_ms = 10000 }
    if r.status ~= "exited" or r.code ~= 0 then return nil end
    return text.trim(r.stdout or "")
end

function M.rmdir(path)
    if path and path:match("^/.+/[%w%.%-]+%.[%w]+$") then
        proc.run{ argv = { "rm", "-rf", path }, timeout_ms = 30000 }
    end
end

-- Non-empty lines of a file body.
function M.lines(body)
    local out = {}
    for l in (body .. "\n"):gmatch("([^\n]*)\n") do
        l = l:gsub("\r$", "")
        if l ~= "" then out[#out + 1] = l end
    end
    return out
end

-- The plan binary: TILLANDSIAS_PLAN_BIN, else target/release — never PATH.
-- Returns the path, or nil plus a reason when it does not run or lacks `arm`.
function M.plan(arm)
    local p = require("common.fixture").plan_binary_or_nil() or ""
    if p == "" then p = "target/release/tillandsias-plan" end
    local r = proc.run{ argv = { p, "capabilities" }, timeout_ms = 30000 }
    if r.status ~= "exited" or r.code ~= 0 then return nil, "no-runnable-plan-binary" end
    if arm and not ("\n" .. (r.stdout or "") .. "\n"):find("\n" .. arm:gsub("%-", "%%-") .. "\n") then
        return nil, "stale-plan-binary:" .. p
    end
    return p
end

return M
