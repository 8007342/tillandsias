#!/usr/bin/env -S tillandsias-plan script run
-- @env TILLANDSIAS_ORDER_CITATIONS_ROOT
-- @read-env TILLANDSIAS_ORDER_CITATIONS_ROOT
-- @trace order:1234-zade, order:2321-feiw, order:2704-s7k5, order:2720-xw65, spec:spec-traceability
--
-- check-order-citations-resolve.lua — PORTED from check-order-citations-resolve.sh
-- (1118-fqfk carry). Every `@trace order:<id>` must name a packet that exists.
--
-- WHY THIS EXISTS. validate-traces.lua detects GHOST TRACES for `spec:` and does
-- not look at `order:` at all, although the documented annotation carries both.
-- Order UNIQUENESS is gated among filed packets; order EXISTENCE is not, so a
-- citation into the ledger, which is how a reader gets from code to the
-- reasoning behind it, would have no resolver.
--
-- An INVENTED SUFFIX on a real order reads as a legitimate sub-designation, so
-- a reader follows it and lands on nothing, or on the wrong packet. Ten such
-- citations landed in one night on 2026-09-16 and every gate passed them.
--
-- ARCHIVED PACKETS RESOLVE, deliberately: an order does not stop existing when
-- its row is archived.
--
-- RATCHET, not a sweep. The ids in DECLARED are reported without refusing.
-- Removing one after fixing it is the intended direction; adding one is not.
--
-- ORDER 1274-cbk7: the ledger value may be a QUOTED scalar (`order: "X"`), and
-- both spellings are read.
--
-- The tree is TILLANDSIAS_ORDER_CITATIONS_ROOT when set (the fixture's scratch
-- trees), else the repository root. `/usr/bin/grep` as in validate-traces.lua:
-- the shell `grep` may be a wrapper. Native Windows has no such path: there grep
-- and find are PATH's, as Git's bash resolves them (2321-feiw).
--
-- VERDICTS (one line, stdout):
--   ok:order-citations-resolve:<cited> checked, <declared> declared
--   violation:order-citations-unresolvable:<n>
--   blocked:order-citations-resolve:no-ledger-orders-found
--   blocked:order-citations-resolve:no-citations-found
--   blocked:order-citations-resolve:no-grep-or-find  (native Windows without Git's tools)
--   blocked:citation-pending:<order>:<ref>[,...]   exit 2: every unresolved citation is filed on an open origin/work/* ref (2704-s7k5)

-- Known-unresolvable, declared 2026-09-17. Remove an entry when it is fixed.
local DECLARED = { ["1184-u5mg"] = true, ["723-b9cn"] = true }

local root = env.get("TILLANDSIAS_ORDER_CITATIONS_ROOT")
if root == "" then root = nil end
local fixture = require "common.fixture"
local GREP, FIND = "/usr/bin/grep", "find"
if fixture.posix_shell() ~= "bash" then -- native Windows: no /usr/bin, and System32 has another find
    GREP, FIND = fixture.which("grep"), fixture.which("find")
    if not GREP or not FIND then
        verdict.emit("blocked:order-citations-resolve:no-grep-or-find", 2)
    end
end
local CITE_ROOTS = { "scripts/", "crates/", "images/", "methodology/" }

-- The pattern goes on stdin (-f -). Measured on msys: as an argument from this native
-- runner the citation pattern matched nothing (0 cited, ok); on stdin, all of them.
local function grep(pattern, args)
    local argv = { GREP, "-f", "-" }
    for _, a in ipairs(args) do argv[#argv + 1] = a end
    local r = proc.run{ argv = argv, cwd = root, stdin = pattern }
    return text.lines(r.stdout or "")
end

-- Top-level *.sh files, which the shell original reached as ./*.sh.
local function top_level_sh()
    local r = proc.run{ argv = { FIND, ".", "-maxdepth", "1", "-name", "*.sh", "-type", "f" }, cwd = root }
    local out = {}
    for _, l in ipairs(text.lines(r.stdout or "")) do
        if l ~= "" then out[#out + 1] = l end
    end
    table.sort(out)
    return out
end

local DECL = '^[[:space:]]*-?[[:space:]]*order: "?[0-9]{3,4}-[a-z0-9]{4}"?'
local known = {}
local known_n = 0
for _, src in ipairs({ { "plan/index.yaml", "plan/index.d/" }, { "plan/archive/" } }) do
    local args = { "-rhoE" }
    for _, p in ipairs(src) do args[#args + 1] = p end
    for _, l in ipairs(grep(DECL, args)) do
        local id = l:match('order: "?([0-9]+%-[a-z0-9]+)"?')
        if id and not known[id] then
            known[id] = true
            known_n = known_n + 1
        end
    end
end
if known_n == 0 then
    verdict.emit("blocked:order-citations-resolve:no-ledger-orders-found — the ledger read produced nothing, which is a broken instrument rather than a clean tree", 2)
end

local function cite_args(extra)
    local args = extra
    for _, d in ipairs(CITE_ROOTS) do args[#args + 1] = d end
    for _, f in ipairs(top_level_sh()) do args[#args + 1] = f end
    return args
end

-- ORDER 2720-xw65: EVERY order on an @trace line, not only those within 60 characters
-- of @trace. The window (no quote, at most 60 characters) keeps a quoted "@trace"
-- from claiming an order far along its line, and it now applies PER HOP: each further
-- order counts when it is within 60 non-quote characters of the one before. #2160
-- cited an unfiled order eighth on such a line, past the old single window, and passed.
local CITE = '@trace[^"]{0,60}order:[0-9]{3,4}-[a-z0-9]{4}([^"]{0,60}order:[0-9]{3,4}-[a-z0-9]{4})*'
local cited, cited_list = {}, {}
for _, l in ipairs(grep(CITE, cite_args({ "-rhoE" }))) do
    for id in l:gmatch("order:([0-9][0-9][0-9][0-9]?%-[a-z0-9][a-z0-9][a-z0-9][a-z0-9])") do
        if not cited[id] then
            cited[id] = true
            cited_list[#cited_list + 1] = id
        end
    end
end
table.sort(cited_list)
if #cited_list == 0 and not root then
    verdict.emit("blocked:order-citations-resolve:no-citations-found — this repository cites orders, so an empty read is a broken instrument", 2)
end

local declared_n, unresolved = 0, {}
for _, id in ipairs(cited_list) do
    if not known[id] then
        if DECLARED[id] then declared_n = declared_n + 1 else unresolved[#unresolved + 1] = id end
    end
end

-- ORDER 2704-s7k5: a citation filed on ANOTHER OPEN PR's ref is pending, not
-- invented. #2090 cited 2686-wvip (filed in #2084) and #2100 cited 2690-3msj
-- (filed in #2101); each gated before its filing PR landed and was evicted for a
-- citation that resolved an hour later. When every unresolved citation is
-- declared in the plan fragments of an origin/work/* ref that trunk does not
-- yet contain, the verdict is blocked:citation-pending:<order>:<ref> (exit 2) and the
-- landing queue keeps the candidate for a later run instead of evicting it. A
-- citation found nowhere is still refused. The search is one `git grep` over
-- the work refs' plan/index.d/, and only runs when something is unresolved.
local pending = {}
if #unresolved > 0 then
    local refs = {}
    local fr = proc.run{ argv = { "git", "for-each-ref", "--format=%(refname)", "refs/remotes/origin/work/" }, cwd = root }
    for _, r in ipairs(text.lines(fr.stdout or "")) do if r ~= "" then refs[#refs + 1] = r end end
    if #refs > 0 then
        local pats = {}
        for _, id in ipairs(unresolved) do pats[#pats + 1] = 'order: "?' .. id .. '"?$' end
        local argv = { "git", "grep", "-E", "-l", "-I", "--no-color" }
        for _, p in ipairs(pats) do argv[#argv + 1] = "-e"; argv[#argv + 1] = p end
        for _, r in ipairs(refs) do argv[#argv + 1] = r end
        argv[#argv + 1] = "--"; argv[#argv + 1] = "plan/index.d/"
        local g = proc.run{ argv = argv, cwd = root, timeout_ms = 120000 }
        for _, hit in ipairs(text.lines(g.stdout or "")) do
            local ref, path = hit:match("^(refs/remotes/origin/work/[^:]+):(.+)$")
            if ref then
                local okb, body = pcall(function()
                    return proc.run{ argv = { "git", "show", ref .. ":" .. path }, cwd = root }.stdout or ""
                end)
                for _, id in ipairs(unresolved) do
                    if not pending[id] and okb and (body:find("order: " .. id, 1, true) or body:find('order: "' .. id .. '"', 1, true)) then
                        pending[id] = ref:gsub("^refs/remotes/origin/", "")
                    end
                end
            end
        end
    end
end

local violations, deferred = 0, {}
for _, id in ipairs(unresolved) do
    if pending[id] then
        deferred[#deferred + 1] = id .. ":" .. pending[id]
        log.raw("  pending order citation: " .. id .. " is filed on " .. pending[id] .. ", which trunk does not contain yet")
    else
        violations = violations + 1
        log.raw("  unresolvable order citation: " .. id)
        for _, f in ipairs(grep("order:" .. id, cite_args({ "-rln" }))) do
            if f ~= "" then log.raw("    cited in: " .. f) end
        end
        log.raw("    No packet carries that order. If the suffix was invented on a real")
        log.raw("    order number, a reader following it lands on nothing or on the wrong")
        log.raw("    packet — mint a real id with `tillandsias-plan next-order` and file it,")
        log.raw("    or cite the order that actually exists.")
    end
end

if violations > 0 then
    verdict.emit("violation:order-citations-unresolvable:" .. violations, 1)
end
if #deferred > 0 then
    log.raw("    The citing tree lands after the filing ref; the landing queue re-gates it on a later run.")
    verdict.emit("blocked:citation-pending:" .. table.concat(deferred, ","), 2)
end
verdict.emit("ok:order-citations-resolve:" .. #cited_list .. " checked, " .. declared_n .. " declared", 0)
