#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:721-77yu, order:2706-pxc6
-- @env PATH HOME TILLANDSIAS_PIN_SCAN_DIR TILLANDSIAS_LITMUS_DIR TILLANDSIAS_LITMUS_BINDINGS
--
-- check-litmus-pin-claims.lua — a `litmus:<name>` written in a script is a
-- claim that a named litmus test verifies it. Refuse a claim no litmus test
-- declares (it reads as verification and supplies none), and one whose test
-- exists but no spec binds (it executes in no suite). Ported from
-- scripts/check-litmus-pin-claims.sh; same corpus, rules, messages, verdicts.
--
-- CORPUS: *.sh and *.c under TILLANDSIAS_PIN_SCAN_DIR (default scripts), byte
-- sorted. Every `litmus:[a-z0-9-]+` on a line is a claim, except a token that
-- ends the line with a trailing `-` (a name wrapped across lines; counted as
-- `wrapped`, not a claim). Write a synthetic name ASSEMBLED, never as a literal.
-- NAMES: `name: litmus:<n>` lines in TILLANDSIAS_LITMUS_DIR/*.yaml (default
-- openspec/litmus-tests). BINDINGS: `- litmus:<n>` list items in
-- TILLANDSIAS_LITMUS_BINDINGS (default openspec/litmus-bindings.yaml); with no
-- bindings file the bound test is skipped, as the .sh did.
--
--   ok:litmus-pin-claims:<n> checked                0
--   violation:litmus-pin-unresolvable:<n>           1  (each REFUSED on stderr)
--   violation:litmus-pin-unbound:<n>                1

local function err(s) io.stderr:write(s .. "\n") end
local function getenv(k, d) local v = env.get(k) or ""; if v == "" then return d end; return v end
local SCAN_DIR = getenv("TILLANDSIAS_PIN_SCAN_DIR", "scripts")
local LITMUS_DIR = getenv("TILLANDSIAS_LITMUS_DIR", "openspec/litmus-tests")
local BINDINGS = getenv("TILLANDSIAS_LITMUS_BINDINGS", "openspec/litmus-bindings.yaml")

local function isdir(p) return proc.run{ argv = { "test", "-d", p }, timeout_ms = 5000 }.code == 0 end
local function read(p)
    local ok, b = pcall(fs.read, p)
    if ok and b then return b end
    local r = proc.run{ argv = { "cat", p }, timeout_ms = 30000 }
    if r.status == "exited" and r.code == 0 then return r.stdout or "" end
    return nil
end
local function lines(s)
    local out = {}
    for l in (s .. "\n"):gmatch("([^\n]*)\n") do out[#out + 1] = l end
    if out[#out] == "" then out[#out] = nil end
    return out
end
local function find(dir, args)
    local argv = { "find", dir }
    for _, a in ipairs(args) do argv[#argv + 1] = a end
    local r = proc.run{ argv = argv, timeout_ms = 120000 }
    local t = {}
    for _, l in ipairs(lines(r.stdout or "")) do if l ~= "" then t[#t + 1] = l end end
    table.sort(t) -- LC_ALL=C sort
    return t
end

if not isdir(SCAN_DIR) or not isdir(LITMUS_DIR) then
    err("  note: nothing to check (" .. SCAN_DIR .. " or " .. LITMUS_DIR .. " absent)")
    verdict.emit("ok:litmus-pin-claims:0 checked", 0)
end

local existing = {}
for _, f in ipairs(find(LITMUS_DIR, { "-maxdepth", "1", "-name", "*.yaml" })) do
    for _, l in ipairs(lines(read(f) or "")) do
        local n = l:match("^name: litmus:(.*)$")
        if n then existing[n] = true end
    end
end
local bound, have_bindings = {}, false
local bb = read(BINDINGS)
if bb then
    for _, l in ipairs(lines(bb)) do
        local n = l:match("^%s*%-%s+litmus:([a-z0-9%-]+)")
        if n then bound[n] = true; have_bindings = true end
    end
end

local checked, unresolvable, unbound, wrapped = 0, 0, 0, 0
local corpus = find(SCAN_DIR, { "-type", "f", "(", "-name", "*.sh", "-o", "-name", "*.c", ")" })
for _, f in ipairs(corpus) do
    for _, line in ipairs(lines(read(f) or "")) do
        if line:find("litmus:[a-z0-9%-]") then
            for tok in line:gmatch("litmus:([a-z0-9%-]+)") do
                if tok:sub(-1) == "-" and line:sub(-(#tok + 7)) == "litmus:" .. tok then
                    wrapped = wrapped + 1
                else
                    checked = checked + 1
                    if not existing[tok] then
                        unresolvable = unresolvable + 1
                        err("REFUSED: " .. f .. " claims litmus:" .. tok .. " — no litmus test declares that name.")
                        err("         The claim reads as verification and supplies none.")
                    elseif have_bindings and not bound[tok] then
                        unbound = unbound + 1
                        err("REFUSED: " .. f .. " claims litmus:" .. tok .. " — the test exists but no spec binds it in")
                        err("         " .. BINDINGS .. ", so it executes in no suite. Add it to a spec's litmus_tests.")
                    end
                end
            end
        end
    end
end
if wrapped > 0 then err("  note: " .. wrapped .. " line-wrapped token(s) skipped (not claims)") end
if unresolvable > 0 then verdict.emit("violation:litmus-pin-unresolvable:" .. unresolvable, 1) end
if unbound > 0 then verdict.emit("violation:litmus-pin-unbound:" .. unbound, 1) end
verdict.emit("ok:litmus-pin-claims:" .. checked .. " checked", 0)
