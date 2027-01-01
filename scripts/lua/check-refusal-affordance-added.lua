#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:1470-v67y, order:2754-yygq, spec:methodology-accountability
-- @env TILLANDSIAS_AFFORDANCE_BASE TILLANDSIAS_GATE_DIFF_BASE
--
-- check-refusal-affordance-added.lua — a NEW refusal must say why it refused
-- and what would make it not a refusal (1247-amcu criteria 1 and 2). PORTED
-- from scripts/check-refusal-affordance-added.sh (2754-yygq); the rule, the
-- windows, the scope and the grammar are unchanged, and
-- scripts/lua/test-refusal-affordance-parity.lua runs both on the same trees.
--
-- THE OPERATOR RULING (2026-09-17): "Errors alone are not useful, they should
-- all include the 'affordance' of why this was an error, and what would make
-- this not an error." The fleet is agents: a bare `violation:<token>` gives an
-- agent no next action, so it either stops or invents one.
--
-- WHAT COUNTS AS A REFUSAL: a line that EMITS (echo / printf / say / die /
-- _error / fail / warn / log) a `refused:`, `blocked:` or `violation:` verdict
-- token. A line that only MATCHES one (case arms, grep patterns, comments)
-- emits nothing.
--
-- WHAT COUNTS AS ITS AFFORDANCE, from BACK lines before the verdict line to
-- WINDOW lines after it:
--   * a call to an affordance helper: any word containing `afford` followed by
--     whitespace (the fleet convention is `_afford "<why>" "<remedy>"`); or
--   * both a why and a remedy in the text: `why` and one of `remedy`,
--     `WHAT TO DO`, `to clear`, `fix:` (case-insensitive); or
--   * `affordance-ok: <reason>` on the verdict line or the line above it, for a
--     verdict only a PROGRAM reads. The reason is required.
-- Every test is judged ONE LINE AT A TIME, as grep judged it: a pattern run over
-- the joined window would let [[:space:]] match a newline and widen the rule.
--
-- DIFF-SCOPED: only lines this change ADDS (tracked and untracked scripts/*.sh,
-- build.sh). Fixtures (scripts/test-*.sh) print verdicts as EXPECTATIONS and
-- are skipped.
--
--   ok:refusal-affordance-added:<n> checked
--   violation:refusal-affordance-added:<n>        (exit 1; each site on stderr)
--   ok:refusal-affordance-added:base-unavailable  (no base ref; nothing judged)
--
-- --audit: every verdict SITE in the standing tree, one line each
--   covered <file>:<line> <token>   |   bare <file>:<line> <token>
-- then `audit:refusal-affordance:covered=<c> bare=<b> sites=<n>`, then
-- `ok:refusal-affordance-audit:<n> sites` (the runner's verdict line; every
-- reader counts the `covered `/`bare ` rows). PER SITE, not per file.
--
-- Usage: tillandsias-plan script run scripts/lua/check-refusal-affordance-added.lua [-- --audit]

local NAME = "refusal-affordance-added"
local WINDOW, BACK = 8, 3
local EMIT = "(echo|printf|say|die|_error|fail|warn|log)[^#]*(refused|blocked|violation):[a-z0-9]"
local TOKEN = "(refused|blocked|violation):[a-z0-9][a-z0-9:_.-]*"
local OK_MARK = "affordance-ok:[[:space:]]*[^[:space:]]"
local HELPER = "[A-Za-z_]*afford[A-Za-z_]*[[:space:]]"
local WHY = "(?i)why"
local REMEDY = "(?i)remedy|what to do|to clear|fix:"

local function envs(k) local v = env.get(k); if v == nil or v == "" then return nil end; return v end
local base_ref = envs("TILLANDSIAS_AFFORDANCE_BASE") or envs("TILLANDSIAS_GATE_DIFF_BASE") or "origin/linux-next"

local function git(...)
    local r = proc.run{ argv = { "git", ... }, timeout_ms = 120000 }
    return r.code == 0, r.stdout or ""
end
local function lines(s)
    local t = {}
    if s == nil or s == "" then return t end
    if s:sub(-1) ~= "\n" then s = s .. "\n" end
    for l in s:gmatch("([^\n]*)\n") do t[#t + 1] = l end
    return t
end
local cache = {}
local function file_lines(f)
    if cache[f] == nil then
        local ok, b = pcall(fs.read, f)
        cache[f] = ok and lines(b) or {}
    end
    return cache[f]
end

-- any line of f in [from, to] matches re
local function any_line(L, from, to, re)
    for i = math.max(from, 1), math.min(to, #L) do
        if text.is_match(L[i], re) then return true end
    end
    return false
end

local function covered(L, ln)
    if any_line(L, ln > 1 and ln - 1 or 1, ln, OK_MARK) then return true end
    local from, to = ln > BACK and ln - BACK or 1, ln + WINDOW
    if any_line(L, from, to, HELPER) then return true end
    return any_line(L, from, to, WHY) and any_line(L, from, to, REMEDY)
end

local function emits(t)
    t = t:gsub("^%s+", "")
    if t:sub(1, 1) == "#" then return false end
    return text.is_match(t, EMIT)
end

local function token(line)
    local s, e = text.find(line, TOKEN)
    return s and line:sub(s, e) or ""
end

local function in_scope(f)
    if f:match("^scripts/test%-.*%.sh$") then return false end
    return f:match("^scripts/.*%.sh$") ~= nil or f == "build.sh"
end

local args = arg or {}
if args[1] == "--audit" then
    local c, b = 0, 0
    local _, listing = git("ls-files", "--", "scripts/*.sh", "build.sh")
    for _, f in ipairs(lines(listing)) do
        if f ~= "" and in_scope(f) and fs.exists(f) then
            local L = file_lines(f)
            for ln, l in ipairs(L) do
                if emits(l) then
                    if covered(L, ln) then
                        c = c + 1; out.line("covered " .. f .. ":" .. ln .. " " .. token(l))
                    else
                        b = b + 1; out.line("bare " .. f .. ":" .. ln .. " " .. token(l))
                    end
                end
            end
        end
    end
    out.line("audit:refusal-affordance:covered=" .. c .. " bare=" .. b .. " sites=" .. (c + b))
    verdict.emit("ok:refusal-affordance-audit:" .. (c + b) .. " sites", 0)
end

if not git("rev-parse", "--verify", "--quiet", base_ref) then
    log.raw("  note: base ref '" .. base_ref .. "' unavailable — added-line enforcement skipped\n")
    verdict.emit("ok:" .. NAME .. ":base-unavailable", 0)
end

local seen, files = {}, {}
local _, changed = git("diff", "--name-only", "--diff-filter=AM", base_ref, "--", "scripts/*.sh", "build.sh")
local _, untracked = git("ls-files", "--others", "--exclude-standard", "--", "scripts/*.sh", "build.sh")
for _, src in ipairs({ changed, untracked }) do
    for _, f in ipairs(lines(src)) do
        if f ~= "" and not seen[f] then seen[f] = true; files[#files + 1] = f end
    end
end
table.sort(files)

-- The line numbers a unified -U0 diff adds, in the new file's numbering.
local function added_lines(f)
    local nums, n = {}, 0
    local _, d = git("diff", "-U0", base_ref, "--", f)
    for _, l in ipairs(lines(d)) do
        if l:sub(1, 2) == "@@" then
            n = tonumber(l:match("^@@ %S+ %+(%d+)")) or 0
        elseif l:sub(1, 3) == "+++" then
            -- header
        elseif l:sub(1, 1) == "+" then
            nums[#nums + 1] = n; n = n + 1
        end
    end
    return nums
end

local checked, violations = 0, 0
for _, f in ipairs(files) do
    if fs.exists(f) and in_scope(f) then
        checked = checked + 1
        local L = file_lines(f)
        local nums
        if git("ls-files", "--error-unmatch", "--", f) then
            nums = added_lines(f)
        else
            nums = {}
            for i = 1, #L do nums[i] = i end
        end
        for _, ln in ipairs(nums) do
            local l = L[ln] or ""
            if emits(l) and not covered(L, ln) then
                violations = violations + 1
                log.raw("REFUSED: " .. f .. ":" .. ln .. " adds a refusal with no affordance: " .. token(l) .. "\n"
                    .. "  why: a bare verdict tells an agent it is stuck without telling it how to stop\n"
                    .. "       being stuck (operator ruling 2026-09-17, 1247-amcu).\n"
                    .. "  remedy: within " .. BACK .. " lines before it or " .. WINDOW .. " after, say WHY (the rule that\n"
                    .. "       refused) and the REMEDY (what clears it). The fleet helper, if the script\n"
                    .. "       lacks it: _afford() { printf '  why: %s\\n  remedy: %s\\n' \"$1\" \"$2\" >&2; }\n"
                    .. "       then: _afford \"<why>\" \"<remedy>\". For a token only a PROGRAM reads,\n"
                    .. "       mark the line instead: # affordance-ok: <which caller prints the remedy>.\n")
            end
        end
    end
end

if violations > 0 then
    log.raw("  why: each site above emits a refusal verdict with no why/remedy near it (1247-amcu)\n"
        .. "  remedy: add the affordance each REFUSED block names, then re-run this check\n")
    verdict.emit("violation:" .. NAME .. ":" .. violations, 1)
end
verdict.emit("ok:" .. NAME .. ":" .. checked .. " checked", 0)
