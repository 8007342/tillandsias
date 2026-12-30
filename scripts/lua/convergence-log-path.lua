#!/usr/bin/env -S tillandsias-plan script run
-- @env TILLANDSIAS_CHECK_LOG_INDEX
-- @trace spec:ci-release, spec:meta-orchestration, order:888-vgs8, order:2741-u47a
--
-- convergence-log-path.lua — the Lua port of scripts/convergence-log-path.sh
-- (2741-u47a): one answer to "where does the convergence check log live". The
-- rule and the one-time legacy adoption are inlined below.
--
-- Usage: tillandsias-plan script run scripts/lua/convergence-log-path.lua [-- --root <checkout>]
-- Verdict (the ONLY stdout line): ok:check-log-index:<absolute path>
--   | could-not-run:check-log-index:<why> (exit 3)
-- A caller takes the path with ${line#ok:check-log-index:}. An adoption note
-- goes to stderr, as the shell original's did.

-- 888-vgs8 / 2741-u47a: where the check log lives. Inlined (not a lib/ require)
-- because fixtures run this script inside scratch checkouts that carry no lib/.
-- TILLANDSIAS_CHECK_LOG_INDEX wins verbatim; else <root>/.cache/convergence/
-- check-logs.jsonl, adopting a legacy target/ index ONCE by copy.
local function count_lines(s)
    local n = 0
    for _ in (s or ""):gmatch("[^\n]*\n") do n = n + 1 end
    if s and #s > 0 and s:sub(-1) ~= "\n" then n = n + 1 end
    return n
end

local function resolve_check_log_index(root)
    local override = env.get("TILLANDSIAS_CHECK_LOG_INDEX")
    if override and override ~= "" then return override, nil end
    local index = root .. "/.cache/convergence/check-logs.jsonl"
    local legacy = root .. "/target/convergence/check-logs.jsonl"
    if not fs.exists(index) and fs.exists(legacy) then
        local body = fs.read(legacy)
        local ok = body ~= nil and pcall(fs.mkdir, root .. "/.cache/convergence")
            and pcall(fs.write, index, body)
        if ok then
            return index, "note:check-log-index:adopted-legacy:" .. count_lines(body)
        end
        -- The path is still the right one, and the next writer creates it.
        return index, "warn:check-log-index:adopt-failed:" .. legacy .. " -> " .. index
    end
    return index, nil
end

local args = arg or {}
local root
for i = 1, #args do
    if args[i] == "--root" then root = args[i + 1] end
end
if not root or root == "" then
    local r = proc.run{ argv = { "git", "rev-parse", "--show-toplevel" }, timeout_ms = 10000 }
    root = text.trim(r.stdout or "")
    if r.code ~= 0 or root == "" then
        verdict.emit("could-not-run:check-log-index:checkout root unreachable", 3)
    end
end
local path, note = resolve_check_log_index(root)
if note then log.raw(note .. "\n") end
verdict.emit("ok:check-log-index:" .. path, 0)
