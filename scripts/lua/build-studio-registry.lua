#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:1860-auhm, spec:web-studio-lane
--
-- build-studio-registry.lua — evaluate images/studio/registry.lua (pure data,
-- empty environment) and write it as crates/tillandsias-headless/data/studios.json,
-- which the launcher embeds, and its copy images/studio/studios.json, which
-- the studio images ship for the front (1861-nmpp: a build context cannot
-- reach crates/). The output is canonical (sorted keys, two-space
-- indent, this file's own encoder), so a re-run is byte-identical:
--   tillandsias-plan script run scripts/lua/build-studio-registry.lua             (write)
--   tillandsias-plan script run scripts/lua/build-studio-registry.lua -- --check  (verify)
-- Verdicts: ok:studio-registry:written:<n> | ok:studio-registry:fresh:<n> |
--           violation:studio-registry:stale (exit 1) | refused:studio-registry:<why> (exit 1)

local SRC = "images/studio/registry.lua"
local OUT = "crates/tillandsias-headless/data/studios.json"
local IMAGE_COPY = "images/studio/studios.json"
local check = false
for _, a in ipairs(arg or {}) do
    if a == "--check" then check = true end
end

local text = fs.read(SRC)
if not text then verdict.emit("refused:studio-registry:unreadable:" .. SRC, 1) end
local chunk, err = load(text, "=" .. SRC, "t", {})
if not chunk then verdict.emit("refused:studio-registry:parse:" .. tostring(err), 1) end
local okc, reg = pcall(chunk)
if not okc or type(reg) ~= "table" then verdict.emit("refused:studio-registry:eval:" .. tostring(reg), 1) end

-- Shape checks: a field the launcher reads must be present and typed.
local REQUIRED = { id = "string", name = "string", brief = "string", license = "string",
                   frameworks = "table", entry = "table", port = "number",
                   save_adapter = "string", write_allowlist = "table",
                   status = "string", packet = "string" }
local seen = {}
for i, s in ipairs(reg.studios or {}) do
    for k, t in pairs(REQUIRED) do
        if type(s[k]) ~= t then
            verdict.emit("refused:studio-registry:studio-" .. i .. ":" .. k .. "-not-" .. t, 1)
        end
    end
    -- 2026-ggu8: affordances are what an agent chooses by when no option is
    -- [Recommended], so a studio without them cannot be chosen well. Each is
    -- required and non-empty. 2041-jb57: so is `egress`, the studio's egress
    -- tiers (check-egress-declarations.lua judges the tier names).
    for _, k in ipairs({ "good_for", "not_for", "egress" }) do
        if type(s[k]) ~= "table" or table.is_empty(s[k]) then
            verdict.emit("refused:studio-registry:studio-" .. i .. ":" .. k .. "-missing-or-empty", 1)
        end
        for _, v in ipairs(s[k]) do
            if type(v) ~= "string" or v == "" then
                verdict.emit("refused:studio-registry:studio-" .. i .. ":" .. k .. "-not-strings", 1)
            end
        end
    end
    if type(s.edits) ~= "string" or s.edits == "" then
        verdict.emit("refused:studio-registry:studio-" .. i .. ":edits-missing-or-empty", 1)
    end
    if seen[s.id] then verdict.emit("refused:studio-registry:duplicate:" .. s.id, 1) end
    seen[s.id] = true
    if not s.id:match("^[a-z][a-z0-9-]*$") then verdict.emit("refused:studio-registry:bad-id:" .. s.id, 1) end
    if s.save_adapter ~= "endpoint" and s.save_adapter ~= "own-writer" then
        verdict.emit("refused:studio-registry:save-adapter:" .. s.id, 1)
    end
    if s.status ~= "planned" and s.status ~= "ready" then
        verdict.emit("refused:studio-registry:status:" .. s.id, 1)
    end
    -- 1921-2krx: a sibling runs its own image next to the forge and never
    -- touches the checkout, so it names its image and allows no write.
    local kind = s.kind or "forge"
    if kind ~= "forge" and kind ~= "sibling" then
        verdict.emit("refused:studio-registry:kind:" .. s.id, 1)
    end
    if kind == "sibling" then
        if type(s.image) ~= "string" or not s.image:match("^[a-z][a-z0-9-]*$") then
            verdict.emit("refused:studio-registry:sibling-without-image:" .. s.id, 1)
        end
        if not table.is_empty(s.write_allowlist) then
            verdict.emit("refused:studio-registry:sibling-writes-the-checkout:" .. s.id, 1)
        end
    elseif s.image ~= nil then
        verdict.emit("refused:studio-registry:image-on-a-forge-studio:" .. s.id, 1)
    end
    -- 2055-grzz: port 0 means TOOLS-ONLY (no window), which only a sibling can
    -- be, and only with the MCP tools that drive it; a windowed studio lists none.
    if s.tools ~= nil and type(s.tools) ~= "table" then
        verdict.emit("refused:studio-registry:studio-" .. i .. ":tools-not-table", 1)
    end
    local tools = s.tools or {}
    for _, t in ipairs(tools) do
        if type(t) ~= "string" or not t:match("^[a-z]+%.[a-z_]+$") then
            verdict.emit("refused:studio-registry:bad-tool-name:" .. s.id, 1)
        end
    end
    if s.port == 0 then
        if kind ~= "sibling" then verdict.emit("refused:studio-registry:windowless-forge-studio:" .. s.id, 1) end
        if table.is_empty(tools) then verdict.emit("refused:studio-registry:windowless-without-tools:" .. s.id, 1) end
        if not table.is_empty(s.entry) then verdict.emit("refused:studio-registry:windowless-with-entry:" .. s.id, 1) end
    elseif not table.is_empty(tools) then
        verdict.emit("refused:studio-registry:tools-on-a-windowed-studio:" .. s.id, 1)
    end
end
if seen.silex then verdict.emit("refused:studio-registry:silex-is-not-offered", 1) end
if #(reg.studios or {}) == 0 then verdict.emit("refused:studio-registry:empty", 1) end

local function is_array(t)
    if table.is_empty(t) then return true end
    local n = 0
    for _ in pairs(t) do n = n + 1 end
    return n == #t
end

local function enc(v, ind)
    local t = type(v)
    if t == "string" then
        return '"' .. v:gsub('[%c"\\]', function(c)
            local m = { ['"'] = '\\"', ['\\'] = '\\\\', ['\n'] = '\\n', ['\t'] = '\\t' }
            return m[c] or string.format("\\u%04x", c:byte())
        end) .. '"'
    elseif t == "number" then
        return (math.type and math.type(v) == "integer") and tostring(v) or string.format("%d", v)
    elseif t == "boolean" then
        return tostring(v)
    elseif t == "table" then
        local pad, inner = string.rep("  ", ind), string.rep("  ", ind + 1)
        if is_array(v) then
            if #v == 0 then return "[]" end
            local parts = {}
            for _, x in ipairs(v) do parts[#parts + 1] = inner .. enc(x, ind + 1) end
            return "[\n" .. table.concat(parts, ",\n") .. "\n" .. pad .. "]"
        end
        local keys = {}
        for k in pairs(v) do keys[#keys + 1] = k end
        table.sort(keys)
        local parts = {}
        for _, k in ipairs(keys) do parts[#parts + 1] = inner .. enc(k, ind + 1) .. ": " .. enc(v[k], ind + 1) end
        return "{\n" .. table.concat(parts, ",\n") .. "\n" .. pad .. "}"
    end
    verdict.emit("refused:studio-registry:unencodable:" .. t, 1)
end

local body = enc(reg, 0) .. "\n"
local n = #reg.studios
if check then
    if fs.read(OUT) == body and fs.read(IMAGE_COPY) == body then
        verdict.emit("ok:studio-registry:fresh:" .. n, 0)
    end
    out.line("  why: " .. OUT .. " or " .. IMAGE_COPY .. " does not match " .. SRC)
    out.line("  remedy: tillandsias-plan script run scripts/lua/build-studio-registry.lua")
    verdict.emit("violation:studio-registry:stale", 1)
end
fs.mkdir("crates/tillandsias-headless/data")
fs.write(OUT, body)
fs.write(IMAGE_COPY, body)
verdict.emit("ok:studio-registry:written:" .. n, 0)
