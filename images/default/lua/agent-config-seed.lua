-- @trace order:2719-rjry, spec:default-image
-- @class observing
-- @env AGENT_SEED_FILE AGENT_SEED_OVERLAY
-- @read-env AGENT_SEED_FILE AGENT_SEED_OVERLAY
--
-- agent-config-seed.lua — the JSON and TOML edits of lib-common.sh's seed_*
-- functions (the forge's claude/codex/agy first-run, consent, hook and trust
-- seeds), run by `tillandsias-plan script run --helper` (openspec change
-- forge-lua-helpers). Ported 2719-rjry to pay their forge-helper-shell items
-- (jq, sed, grep, tail). This file READS $AGENT_SEED_FILE (and, for the hook,
-- $AGENT_SEED_OVERLAY) and PRINTS; the shell keeps every write (mktemp, chmod,
-- mv), so a missing runner changes nothing on disk.
--
-- Output is one of:
--   the whole new document (JSON, pretty) or the text to APPEND (codex TOML)
--   `keep`        nothing to change; the shell leaves the file alone
--   `not-object`  the file exists, is non-empty and is not a JSON object
--   `bad-overlay` the overlay is unusable (pretooluse: no .hooks.PreToolUse
--                 array; mcp-merge: no .mcpServers object)
--
--   first-run                 .hasCompletedOnboarding // true, .theme // "dark"
--   bypass <key>              <key>: true unless the key is PRESENT (has(),
--                             so an explicit false stays false)
--   worktree-base             .worktree.baseRef = "head" unless it is set
--   claude-trust <dir>        .projects[<dir>].hasTrustDialogAccepted = true
--   agy-trust <dir>           .approvalMode // "auto"; <dir> appended to
--                             .trustedWorkspaces when absent
--   pretooluse                append the overlay's PreToolUse entry (dropping
--                             the pre-1750 classify-bash one); keep when its
--                             command is already there
--   codex-trust <dir>         the `[projects."<dir>"]` table to append, or keep
--   mcp-merge                 the overlay's .mcpServers merged (jq `*`) into the
--                             file's; the overlay itself for a fresh file
--   md-block                  (2886-j7yf) the overlay is a Markdown block
--                             between `<!-- tillandsias:<name>:begin ...-->` and
--                             `<!-- tillandsias:<name>:end -->` lines; the file
--                             (a CLAUDE.md) with that block replaced in place,
--                             or appended when absent; keep when identical
--
-- One deliberate difference from jq: json.encode writes keys in byte order,
-- where jq kept the file's order. The VALUES are the same; the fixture
-- scripts/lua/test-agent-config-seed.lua compares them parsed, side by side.

local mode = arg[1] or ""

local function read(path)
    if not path or path == "" then return nil end
    -- ABSENCE IS THE SHELL'S CALL: it passes the path only for a non-empty
    -- file (`[ -s ]`, as the jq bodies tested). @read-env widens fs.read but
    -- not fs.exists, and a missing file reads as a refusal, so a failed read
    -- here is an error, never a fresh document that would overwrite a config
    -- this could not see.
    local ok, s = pcall(fs.read, path)
    if ok then return s end
    error("agent-config-seed.lua: cannot read " .. path .. ": " .. tostring(s))
end

-- jq's truthiness: null and false are "absent" to `//`. This door has no
-- json.null: json.parse gives a JSON null as a userdata (measured: type
-- "userdata", and `v == json.null` false because json.null is nil), and no
-- other JSON value is one.
local function present(v) return v ~= nil and v ~= false and type(v) ~= "userdata" end

-- json.parse marks its arrays (json.array's metatable); an unmarked table is
-- an object.
local function is_object(v) return type(v) == "table" and getmetatable(v) == nil end

local function is_array(v) return type(v) == "table" and getmetatable(v) ~= nil end

-- The file as jq saw it: nil when absent or EMPTY (`[ -s ]` false), the
-- parsed value otherwise, or false when it does not parse.
local function doc()
    local s = read(env.get("AGENT_SEED_FILE"))
    if not s or s == "" then return nil end
    local ok, v = pcall(json.parse, s)
    if not ok then return false end
    return v
end

local function emit(v) print(json.encode(v, { pretty = true })) end

local function strip_slashes(d)
    while d ~= "/" and d:sub(-1) == "/" do d = d:sub(1, -2) end
    return d
end

if mode == "first-run" then
    local d = doc()
    if is_object(d) then
        if not present(d.hasCompletedOnboarding) then d.hasCompletedOnboarding = true end
        if not present(d.theme) then d.theme = "dark" end
        emit(d)
    else
        emit({ hasCompletedOnboarding = true, theme = "dark" })
    end
elseif mode == "bypass" and arg[2] then
    local d = doc()
    if is_object(d) then
        if d[arg[2]] == nil then d[arg[2]] = true end
        emit(d)
    else
        emit({ [arg[2]] = true })
    end
elseif mode == "worktree-base" then
    local d = doc()
    if d == nil then
        emit({ worktree = { baseRef = "head" } })
    elseif not is_object(d) then
        print("not-object")
    else
        local w = d.worktree
        if is_object(w) and present(w.baseRef) then
            print("keep")
        else
            -- jq's `(.worktree // {}) + {...}` errors on a present non-object
            if present(w) and not is_object(w) then error("agent-config-seed.lua: worktree-base: .worktree is not an object") end
            if not is_object(w) then w = {} end
            w.baseRef = "head"
            d.worktree = w
            emit(d)
        end
    end
elseif mode == "claude-trust" and arg[2] then
    local dir = strip_slashes(arg[2])
    local d = doc()
    if not is_object(d) then d = {} end
    -- jq's `(x // {}) + {...}` errors on a present non-object; so does this
    local p = present(d.projects) and d.projects or {}
    if not is_object(p) then error("agent-config-seed.lua: claude-trust: .projects is not an object") end
    local e = present(p[dir]) and p[dir] or {}
    if not is_object(e) then error("agent-config-seed.lua: claude-trust: .projects[dir] is not an object") end
    e.hasTrustDialogAccepted = true
    p[dir] = e
    d.projects = p
    emit(d)
elseif mode == "agy-trust" and arg[2] then
    local dir = strip_slashes(arg[2])
    local d = doc()
    if d == nil then
        emit({ approvalMode = "auto", trustedWorkspaces = json.array({ dir }) })
    elseif not is_object(d) then
        print("not-object")
    else
        if not present(d.approvalMode) then d.approvalMode = "auto" end
        local t = d.trustedWorkspaces
        if not is_array(t) then t = json.array() end
        local found = false
        for _, v in ipairs(t) do if v == dir then found = true; break end end
        if not found then t[#t + 1] = dir end
        d.trustedWorkspaces = t
        emit(d)
    end
elseif mode == "pretooluse" then
    local os_ = read(env.get("AGENT_SEED_OVERLAY"))
    local okp, ov = pcall(json.parse, os_ or "")
    local ovp = okp and is_object(ov) and is_object(ov.hooks) and ov.hooks.PreToolUse
    if not is_array(ovp) then
        print("bad-overlay")
        return
    end
    local d = doc()
    if d == nil then
        emit(ov)
        return
    end
    if not is_object(d) then
        print("not-object")
        return
    end
    local function commands(entry)
        local out = {}
        if is_object(entry) and is_array(entry.hooks) then
            for _, h in ipairs(entry.hooks) do
                if is_object(h) and present(h.command) then out[#out + 1] = h.command end
            end
        end
        return out
    end
    -- jq: $ov[0].hooks.PreToolUse[0].hooks[0].command, whatever it is
    local e0 = ovp[1]
    local h0 = is_object(e0) and is_array(e0.hooks) and e0.hooks[1] or nil
    local want = is_object(h0) and present(h0.command) and h0.command or nil
    local hooks = is_object(d.hooks) and d.hooks or nil
    local cur = hooks and is_array(hooks.PreToolUse) and hooks.PreToolUse or nil
    if cur and want ~= nil then
        for _, e in ipairs(cur) do
            for _, c in ipairs(commands(e)) do
                if c == want then print("keep"); return end
            end
        end
    end
    local merged = json.array()
    for _, e in ipairs(cur or {}) do
        local legacy = false
        for _, c in ipairs(commands(e)) do
            if type(c) == "string" and c:find("^tillandsias%-plan policy classify%-bash") then legacy = true end
        end
        if not legacy then merged[#merged + 1] = e end
    end
    for _, e in ipairs(ovp) do merged[#merged + 1] = e end
    hooks = hooks or {}
    hooks.PreToolUse = merged
    d.hooks = hooks
    emit(d)
elseif mode == "codex-trust" and arg[2] then
    local key = strip_slashes(arg[2]):gsub("\\", "\\\\"):gsub('"', '\\"')
    local cfg = read(env.get("AGENT_SEED_FILE"))
    if cfg and cfg:find('[projects."' .. key .. '"]', 1, true) then
        print("keep")
    else
        local lead = (cfg and cfg ~= "" and cfg:sub(-1) ~= "\n") and "\n" or ""
        io.write(lead .. '\n[projects."' .. key .. '"]\ntrust_level = "trusted"\n')
    end
elseif mode == "mcp-merge" then
    -- apply_{claude,antigravity,copilot}_config_overlay (2720-b9aj):
    --   jq -e 'type == "object" and (.mcpServers | type == "object")' overlay
    --   jq -s '.[0] * {mcpServers: ((.[0].mcpServers // {}) * .[1].mcpServers)}'
    -- and, for an absent or empty file, the overlay itself. jq's `*` is a
    -- recursive merge: objects on both sides merge key by key, anything else
    -- takes the right-hand value.
    local okp, ov = pcall(json.parse, read(env.get("AGENT_SEED_OVERLAY")) or "")
    if not (okp and is_object(ov) and is_object(ov.mcpServers)) then
        print("bad-overlay")
        return
    end
    local d = doc()
    if d == nil then
        emit(ov)
        return
    end
    -- `.[0].mcpServers // {}` then `*` errors on a present non-object, as the
    -- file not being an object does: both are jq failing, which the shell
    -- reported as one "config invalid".
    local cur = is_object(d) and (present(d.mcpServers) and d.mcpServers or {}) or nil
    if not is_object(cur) then
        print("not-object")
        return
    end
    local function merge(a, b)
        for k, v in pairs(b) do
            if is_object(a[k]) and is_object(v) then merge(a[k], v) else a[k] = v end
        end
        return a
    end
    d.mcpServers = merge(cur, ov.mcpServers)
    emit(d)
elseif mode == "md-block" then
    local block = read(env.get("AGENT_SEED_OVERLAY"))
    block = block and block:gsub("%s+$", "") or ""
    local name = block:match("^<!%-%- tillandsias:([%w%-]+):begin")
    if not name or not block:find("<!-- tillandsias:" .. name .. ":end -->", 1, true) then
        print("bad-overlay")
        return
    end
    local cur = read(env.get("AGENT_SEED_FILE")) or ""
    local b_at = cur:find("<!-- tillandsias:" .. name .. ":begin", 1, true)
    local end_mark = "<!-- tillandsias:" .. name .. ":end -->"
    local e_at = b_at and cur:find(end_mark, b_at, true)
    local out
    if b_at and e_at then
        if cur:sub(b_at, e_at + #end_mark - 1) == block then
            print("keep")
            return
        end
        out = cur:sub(1, b_at - 1) .. block .. cur:sub(e_at + #end_mark)
    else
        local head = cur:gsub("%s+$", "")
        out = head == "" and block or (head .. "\n\n" .. block)
    end
    io.write(out:gsub("%s+$", "") .. "\n")
else
    error("agent-config-seed.lua: usage: first-run | bypass <key> | worktree-base | claude-trust <dir> | agy-trust <dir> | pretooluse | codex-trust <dir> | mcp-merge | md-block")
end
