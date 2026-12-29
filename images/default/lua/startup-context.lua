-- @trace order:2710-q7tg, spec:cheatsheets-license-tiered, spec:default-image
-- @class observing
-- @env STARTUP_CTX_SRC STARTUP_CTX_ROOT STARTUP_CTX_INDEX STARTUP_CTX_PULL STARTUP_CTX_GITIGNORE STARTUP_CTX_TEMPLATE
-- @env TILLANDSIAS_HOST_NAME TILLANDSIAS_HOST_OS TILLANDSIAS_HOST_SOURCE _accel_envelope agent_name _base_detail _base_head _base_state branch _cap_advice _cap_line _disk_line _experts_elapsed _expert_sources _experts_reason _experts_state _experts_status FORGE_EXPERTS_STATE_DIR _hook_line _inference_count _inference_reason _inference_state _inference_status _inference_warm _lane_state _launch_failures _ledger_lag_h _ledger_newest _model_warm_line _pe_advice _pe_line _project_experts_elapsed _project_experts_reason _project_experts_state _project_experts_status project_name _push_branch_line _push_branch_machine _push_line _push_machine _seed TILLANDSIAS_CONTROL_SOCKET TILLANDSIAS_INFERENCE_TIER version
-- @read-env STARTUP_CTX_SRC STARTUP_CTX_ROOT STARTUP_CTX_INDEX STARTUP_CTX_PULL STARTUP_CTX_GITIGNORE STARTUP_CTX_TEMPLATE
--
-- startup-context.lua — the text bodies of lib-common.sh's cheatsheet and
-- context-pack helpers, run by `tillandsias-plan script run --helper`
-- (openspec change forge-lua-helpers). Ported 2710-q7tg to pay the
-- forge-helper-shell items of _read_frontmatter_field, _inject_override_callout,
-- _regen_runtime_index and write_expert_context_pack (awk, sed, tr, grep,
-- find, sort, head, wc). This file READS and PRINTS; the shell keeps every
-- write (`>` / `>>`), so a missing runner changes nothing on disk.
--
--   field <key>       $STARTUP_CTX_SRC's frontmatter scalar <key> (a block
--                     scalar prints its indented lines, one per line); empty
--                     on a miss
--   callout           $STARTUP_CTX_SRC with the `> [!OVERRIDE]` callout after
--                     its frontmatter (before line 1 when it has none)
--   index-append      the lines _regen_runtime_index appends to
--                     $STARTUP_CTX_INDEX for $STARTUP_CTX_ROOT (and, when set,
--                     the pull cache $STARTUP_CTX_PULL); nothing when none
--   gitignore-missing <line>   prints `missing` when $STARTUP_CTX_GITIGNORE is a
--                     file without that exact line
--   size              $STARTUP_CTX_SRC's byte count
--
-- Faithful to the awk it replaces, with two deliberate differences, each
-- pinned by scripts/lua/test-startup-context-render.lua:
--   1 awk -v expanded backslash escapes in the callout's field values; this
--     prints them as written.
--   2 the old index walk followed find's directory order; this one is sorted.

local mode = arg[1] or ""

local function lines_of(s)
    -- awk's records: split on \n, and a final \n ends the last record rather
    -- than opening an empty one.
    local t = {}
    if s == "" then return t end
    for l in (s:sub(-1) == "\n" and s or s .. "\n"):gmatch("([^\n]*)\n") do t[#t + 1] = l end
    return t
end

local function read(path)
    if not path or path == "" then return nil end
    local ok, s = pcall(fs.read, path)
    if ok then return s end
    return nil
end

-- _read_frontmatter_field's awk, line for line.
local BLOCK = { ["|"] = true, [">"] = true, ["|-"] = true, ["|+"] = true, [">-"] = true, [">+"] = true }
local function field(content, key)
    local out = {}
    local ls = lines_of(content or "")
    if ls[1] ~= "---" then return out end
    local multiline = false
    for i = 2, #ls do
        local l = ls[i]
        if l == "---" then break end
        if multiline then
            local rest = l:match("^[ \t]+(.*)$")
            if not rest then break end
            out[#out + 1] = rest
        else
            local k = l:match("^([A-Za-z_][A-Za-z0-9_]*)[ \t]*:")
            if k and k == key then
                local v = l:match("^[^:]*:[ \t]*(.*)$") or ""
                if BLOCK[v] then
                    multiline = true
                else
                    out[#out + 1] = v
                    break
                end
            end
        end
    end
    return out
end

-- $(...) strips trailing newlines; `tr '\n' ' ' | sed 's/[[:space:]]\+$//'`
-- folds the lines and strips trailing whitespace.
local function folded(vals) return (table.concat(vals, " "):gsub("%s+$", "")) end
local function joined(vals) return (table.concat(vals, "\n"):gsub("\n+$", "")) end

local function callout(content)
    local c = table.concat({
        "> [!OVERRIDE]",
        "> **shadows_forge_default**: " .. joined(field(content, "shadows_forge_default")),
        ">",
        "> **override_reason**: " .. folded(field(content, "override_reason")),
        "> **override_consequences**: " .. folded(field(content, "override_consequences")),
        "> **override_fallback**: " .. folded(field(content, "override_fallback")),
    }, "\n")
    local out, state, emitted = {}, "pre", false
    for n, l in ipairs(lines_of(content)) do
        if state == "pre" then
            if n == 1 and l == "---" then
                out[#out + 1] = l; state = "fm"
            else
                out[#out + 1] = c; out[#out + 1] = l; state = "body"; emitted = true
            end
        elseif state == "fm" then
            out[#out + 1] = l
            if l == "---" then state = "after-fm" end
        elseif state == "after-fm" then
            out[#out + 1] = c; out[#out + 1] = l; state = "body"; emitted = true
        else
            out[#out + 1] = l
        end
    end
    if state == "after-fm" and not emitted then out[#out + 1] = c end
    return out
end

-- The description awk: the first `**Use when**:` line outside frontmatter
-- (every `---` toggles it, as the awk did), else the first `# ` title.
local function description(content)
    local in_fm = false
    for _, l in ipairs(lines_of(content)) do
        if l == "---" then
            in_fm = not in_fm
        elseif not in_fm and l:find("^%*%*Use when%*%*:") then
            return (l:gsub("^%*%*Use when%*%*:[ \t]*", ""))
        end
    end
    for _, l in ipairs(lines_of(content)) do
        local t = l:match("^# (.*)$")
        if t then return t end
    end
    return ""
end

-- grep -qE "^- X([[:space:]]|$)" over the index's lines.
local function listed(index_lines, x)
    local p = "- " .. x
    for _, l in ipairs(index_lines) do
        if l == p or (l:sub(1, #p) == p and l:sub(#p + 1, #p + 1):match("%s")) then return true end
    end
    return false
end

local function index_append()
    local root = (env.get("STARTUP_CTX_ROOT") or ""):gsub("/+$", "")
    local index_text = read(env.get("STARTUP_CTX_INDEX"))
    if root == "" or not index_text then return {} end
    local idx = lines_of(index_text)
    local out = {}
    local function add(l) out[#out + 1] = l; idx[#idx + 1] = l end
    for _, f in ipairs(fs.walk(root, { suffix = ".md" })) do
        local rel = f:sub(#root + 2)
        if not (rel == "INDEX.md" or rel == "TEMPLATE.md" or rel:find("/INDEX%.md$")) then
            local base = rel:match("([^/]*)$")
            local no_cat = rel:match("^[^/]*/(.*)$") or rel
            if not (listed(idx, rel) or listed(idx, no_cat) or listed(idx, base)) then
                local content = read(f) or ""
                local tier = field(content, "tier")[1] or ""
                local shadows = field(content, "shadows_forge_default")[1] or ""
                local committed = field(content, "committed_for_project")[1] or ""
                local badge
                if shadows ~= "" then
                    badge = "[bundled, project-committed]"
                elseif committed == "true" or tier == "pull-on-demand" then
                    badge = "[pull-on-demand: project-committed]"
                else
                    badge = "[project-committed]"
                end
                local desc = description(content)
                add(desc ~= "" and ("- " .. rel .. " " .. badge .. " — " .. desc) or ("- " .. rel .. " " .. badge))
            end
        end
    end
    local pull = (env.get("STARTUP_CTX_PULL") or ""):gsub("/+$", "")
    if pull ~= "" then
        local ok, rows = pcall(fs.walk, pull, { suffix = ".md" })
        if ok and #rows > 0 then
            local header = "## pulled"
            if not table.concat(idx, "\n"):find(header, 1, true) then
                add(""); add(header); add("")
            end
            for _, p in ipairs(rows) do
                local rel = p:sub(#pull + 2)
                if not table.concat(idx, "\n"):find("- " .. rel .. " ", 1, true) then
                    add("- " .. rel .. " [pulled]")
                end
            end
        end
    end
    return out
end

-- ── render: the .forge-startup-context.md heredoc, as a template ──
-- startup-context.md.tmpl is inject_startup_context's former heredoc body,
-- unescaped (\` \$ \\ and backslash-newline applied, as bash applied them).
-- Expansions, with bash's meanings (unset and empty alike): $name, ${name},
-- ${name:-word}, ${name:+word}; a word may hold further expansions.
-- STARTUP_CTX_GENERATED is the render time, UTC to the minute.
local function utc_minute(t)
    local days, secs = t // 86400, t % 86400
    local z = days + 719468
    local era = (z >= 0 and z or z - 146096) // 146097
    local doe = z - era * 146097
    local yoe = (doe - doe // 1460 + doe // 36524 - doe // 146096) // 365
    local doy = doe - (365 * yoe + yoe // 4 - yoe // 100)
    local mp = (5 * doy + 2) // 153
    local d = doy - (153 * mp + 2) // 5 + 1
    local m = mp < 10 and mp + 3 or mp - 9
    local y = yoe + era * 400 + (m <= 2 and 1 or 0)
    return string.format("%04d-%02d-%02dT%02d:%02dZ", y, m, d, secs // 3600, secs % 3600 // 60)
end

local function render(tmpl, vars)
    local function value(name) local v = vars[name]; return v or "" end
    local function expand(s)
        local outp, i, n = {}, 1, #s
        while i <= n do
            local c = s:sub(i, i)
            if c ~= "$" then
                outp[#outp + 1] = c; i = i + 1
            elseif s:sub(i + 1, i + 1) == "{" then
                -- matching brace, counting nested ${
                local depth, j = 1, i + 2
                while j <= n and depth > 0 do
                    local cj = s:sub(j, j)
                    if cj == "{" and s:sub(j - 1, j - 1) == "$" then depth = depth + 1
                    elseif cj == "}" then depth = depth - 1 end
                    if depth > 0 then j = j + 1 end
                end
                local inner = s:sub(i + 2, j - 1)
                local name, op, word = inner:match("^([A-Za-z_][A-Za-z0-9_]*)(:[-+])(.*)$")
                if not name then name = inner end
                local v = value(name)
                if op == ":-" then outp[#outp + 1] = (v ~= "" and v or expand(word))
                elseif op == ":+" then outp[#outp + 1] = (v ~= "" and expand(word) or "")
                else outp[#outp + 1] = v end
                i = j + 1
            else
                local name = s:match("^[A-Za-z_][A-Za-z0-9_]*", i + 1)
                if name then
                    outp[#outp + 1] = value(name); i = i + 1 + #name
                else
                    outp[#outp + 1] = c; i = i + 1
                end
            end
        end
        return table.concat(outp)
    end
    return expand(tmpl)
end

if mode == "render" then
    local tmpl = read(env.get("STARTUP_CTX_TEMPLATE"))
    if not tmpl then error("startup-context.lua: render: STARTUP_CTX_TEMPLATE unreadable") end
    local vars = { STARTUP_CTX_GENERATED = utc_minute(time.now_ms() // 1000) }
    for name in tmpl:gmatch("%$%{?([A-Za-z_][A-Za-z0-9_]*)") do
        if name ~= "STARTUP_CTX_GENERATED" then vars[name] = env.get(name) end
    end
    -- the heredoc's $(...) dropped trailing newlines only of command output;
    -- the body itself ended at CONTEXT_EOF with one newline, which print adds.
    local r = render(tmpl, vars)
    io.write(r)
elseif mode == "field" and arg[2] then
    for _, v in ipairs(field(read(env.get("STARTUP_CTX_SRC")) or "", arg[2])) do print(v) end
elseif mode == "callout" then
    local content = read(env.get("STARTUP_CTX_SRC"))
    if not content then error("startup-context.lua: callout: STARTUP_CTX_SRC unreadable") end
    for _, l in ipairs(callout(content)) do print(l) end
elseif mode == "index-append" then
    for _, l in ipairs(index_append()) do print(l) end
elseif mode == "gitignore-missing" and arg[2] then
    local g = read(env.get("STARTUP_CTX_GITIGNORE"))
    if g then
        local found = false
        for _, l in ipairs(lines_of(g)) do if l == arg[2] then found = true; break end end
        if not found then print("missing") end
    end
elseif mode == "size" then
    local s = read(env.get("STARTUP_CTX_SRC"))
    print(s and #s or 0)
else
    error("startup-context.lua: usage: field <key> | callout | index-append | gitignore-missing <line> | size")
end
