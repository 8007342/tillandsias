#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME TMPDIR CARGO_TARGET_DIR TILLANDSIAS_PLAN_BIN TILLANDSIAS_SCRIPT_RUNNER_BIN
-- @trace order:1494-kkbi, order:1247-amcu, order:2811-9bwa
--
-- rank-refusal-hits.lua — rank the BARE refusal verdict sites (no affordance) by
-- how often agents ACTUALLY hit them, so 1247-amcu's conversion starts with the
-- refusals that fire, not with the alphabet. Ported from scripts/rank-refusal-hits.sh
-- (2811-9bwa), which is retired.
--
-- WHERE "HOW OFTEN" COMES FROM, and why not gate logs. A green gate log is full of
-- refusal tokens that FIXTURES provoke on purpose (every negative-control arm), so
-- ranking by gate logs puts the best-tested refusals first. What an agent is actually
-- stopped by, it RECORDS: plan ledger events and plan/issues notes quote the verdict.
-- That corpus is the rank. Logs given with --logs are reported in their own column
-- and NEVER enter the rank.
--
-- Input: the per-site audit of scripts/lua/check-refusal-affordance-added.lua -- --audit
-- (`bare <file>:<line> <token>` lines), or --audit-file F.
--
-- Usage: tillandsias-plan script run scripts/lua/rank-refusal-hits.lua --
--            [--top N] [--ledger DIR]... [--audit-file F] [--logs F...]
-- Output: one line per bare TOKEN, ranked by recorded hits (descending), then token
-- (byte order; the .sh sorted ties in the caller's locale):
--   <rank> hits=<recorded> logs=<log-only> sites=<n> <token> <first-site>
-- then the verdict `ok:rank-refusal-hits:tokens=<t> with-hits=<h> sites=<n>` (the .sh printed it without ok:).
-- A token counts every recorded verdict that BEGINS with it, since audit tokens are
-- often a static prefix of a verdict completed at run time; when several bare tokens
-- prefix the same verdict, the LONGEST one owns it (macbookair, 2026-09-29), so a
-- verdict is never counted twice.
-- Refusals: blocked:rank-refusal-hits:no-bare-sites (exit 1),
--           could-not-run:rank-refusal-hits:unknown-argument:<a> (exit 3).

local cp = require "common.proc"

local top_r = cp.run{ argv = { "git", "rev-parse", "--show-toplevel" }, timeout_ms = 30000 }
local ROOT = text.trim(top_r.stdout or "")
if top_r.outcome ~= "ran" or ROOT == "" then
    verdict.emit("could-not-run:rank-refusal-hits:no-repo-root", 3, "  why: git rev-parse --show-toplevel: " .. tostring(top_r.why))
end

-- fs is confined to this repo and wants repo-relative paths
local function rel(p)
    if p:sub(1, #ROOT + 1) == ROOT .. "/" then return p:sub(#ROOT + 2) end
    return p
end

local top, audit_file, ledgers, logs = 0, "", {}, {}
local a, i = arg or {}, 1
while i <= #a do
    local x = a[i]
    if x == "--top" then top = tonumber(a[i + 1] or "0") or 0; i = i + 2
    elseif x == "--ledger" then ledgers[#ledgers + 1] = a[i + 1] or ""; i = i + 2
    elseif x == "--audit-file" then audit_file = a[i + 1] or ""; i = i + 2
    elseif x == "--logs" then
        i = i + 1
        while i <= #a and a[i]:sub(1, 2) ~= "--" do logs[#logs + 1] = a[i]; i = i + 1 end
    else
        verdict.emit("could-not-run:rank-refusal-hits:unknown-argument:" .. x, 3)
    end
end
if #ledgers == 0 then ledgers = { "plan/index.d", "plan/issues" } end

-- the audit
local audit
if audit_file ~= "" then
    audit = fs.read(rel(audit_file))
    if not audit then verdict.emit("could-not-run:rank-refusal-hits:audit-file-unreadable:" .. audit_file, 3) end
else
    local runner = require("common.fixture").plan_binary()
    audit = ""
    if runner ~= "" then
        local r = cp.run{ argv = { runner, "script", "run", "scripts/lua/check-refusal-affordance-added.lua", "--", "--audit" },
            cwd = ROOT, timeout_ms = 600000 }
        audit = r.stdout or ""
    end
end

-- bare sites: token -> count, first site in audit order
local sites, first, tokens_in_order = {}, {}, {}
for _, l in ipairs(text.lines(audit)) do
    local site, tok = l:match("^bare%s+(%S+)%s+(%S+)")
    if site then
        if not sites[tok] then sites[tok] = 0; first[tok] = site; tokens_in_order[#tokens_in_order + 1] = tok end
        sites[tok] = sites[tok] + 1
    end
end
if #tokens_in_order == 0 then
    log.raw("  why: the audit listed no bare verdict sites, which is either a broken audit or a finished conversion, and a rank cannot tell which")
    log.raw("  remedy: run tillandsias-plan script run scripts/lua/check-refusal-affordance-added.lua -- --audit and read its summary line: sites=0 means the audit found nothing to scan")
    verdict.emit("blocked:rank-refusal-hits:no-bare-sites", 1)
end

-- every occurrence of (refused|blocked|violation):[A-Za-z0-9._/:-]+ in s, the way
-- grep -o finds them: anywhere in the line, leftmost first, resuming after each match
local PREFIXES = { "refused:", "blocked:", "violation:" }
local function tokens(s, into)
    for line in (s .. "\n"):gmatch("([^\n]*)\n") do
        local pos = 1
        while true do
            local best, bp = nil, nil
            for _, p in ipairs(PREFIXES) do
                local at = line:find(p, pos, true)
                if at and (not best or at < best) then best, bp = at, p end
            end
            if not best then break end
            local tail = line:match("^[%w%._/:%-]+", best + #bp)
            if tail then
                local t = bp .. tail
                into[t] = (into[t] or 0) + 1
                pos = best + #t
            else
                pos = best + 1
            end
        end
    end
end

-- the recorded corpus: every file under the ledgers, except REPORTS. A pasted ranking
-- or audit quotes every token it lists, so counting it would make each published
-- ranking inflate itself; files carrying this tool's or the audit's summary line are
-- skipped.
local recorded = {}
for _, d in ipairs(ledgers) do
    local files = fs.exists(rel(d)) and fs.walk(rel(d), { suffix = "" }) or {}
    table.sort(files)
    for _, f in ipairs(files) do
        local body = fs.read(f) or ""
        if not body:find("rank-refusal-hits:tokens=", 1, true) and not body:find("audit:refusal-affordance:covered=", 1, true) then
            tokens(body, recorded)
        end
    end
end
local logged = {}
for _, f in ipairs(logs) do tokens(fs.read(rel(f)) or "", logged) end

-- each recorded verdict belongs to the LONGEST bare token it begins with
local function owner(c)
    local best = ""
    for _, t in ipairs(tokens_in_order) do
        if c:sub(1, #t) == t and #t > #best then best = t end
    end
    return best
end
local H, L = {}, {}
for c, n in pairs(recorded) do local o = owner(c); if o ~= "" then H[o] = (H[o] or 0) + n end end
for c, n in pairs(logged) do local o = owner(c); if o ~= "" then L[o] = (L[o] or 0) + n end end

local ranked = {}
for _, t in ipairs(tokens_in_order) do ranked[#ranked + 1] = t end
table.sort(ranked, function(x, y)
    local hx, hy = H[x] or 0, H[y] or 0
    if hx ~= hy then return hx > hy end
    return x < y
end)

local nsites, withhits = 0, 0
for rank, t in ipairs(ranked) do
    nsites = nsites + sites[t]
    if (H[t] or 0) > 0 then withhits = withhits + 1 end
    if top == 0 or rank <= top then
        out.line(("%d hits=%d logs=%d sites=%d %s %s"):format(rank, H[t] or 0, L[t] or 0, sites[t], t, first[t]))
    end
end
-- ok: is the runner's grammar; the rest is the .sh's summary line, which also
-- marks a pasted report so the corpus scan skips it
verdict.emit(("ok:rank-refusal-hits:tokens=%d with-hits=%d sites=%d"):format(#ranked, withhits, nsites), 0)
