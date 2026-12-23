#!/usr/bin/env -S tillandsias-plan script run
-- @env TILLANDSIAS_TEST_BASELINE_ROOT TILLANDSIAS_TEST_KNOWN_RED
-- @stdin 67108864
-- @trace spec:ci-release, order:2763-gz9t
--
-- check-test-baseline.lua — a RATCHET over a `cargo test` transcript: does this
-- run's FAILURE SET differ from the failure set written down and accepted in
-- scripts/test-known-red.txt? Ported from scripts/check-test-baseline.sh
-- (2763-gz9t, shell-to-lua): every verdict line, exit and stderr report is the
-- .sh's. scripts/lua/test-check-test-baseline.lua runs its scenarios against
-- this file AND the pre-port .sh side by side.
--
-- WHY IT EXISTS (measured 2026-08-19..20). An archive sweep moved 550 packets
-- and five gates stayed green while seven `cargo test -p tillandsias-plan --lib`
-- tests went red; none of the five ran cargo test. A green cargo run is also
-- not enough on its own: a known red that nobody wrote down hides the next one.
-- So the gate compares SETS, keyed <binary>::<test> so the same test name in
-- another binary is never covered by an entry for the first:
--   new-red    failed and not listed      -> fail (this change broke it, or nobody said)
--   stale      listed and passed          -> fail (a fixed test must stop being tolerated)
--   tolerated  listed and failed          -> reported, not failing
-- A transcript with NO test results refuses: a suite that did not run is not a
-- suite that passed. A missing list refuses rather than reading as empty.
--
-- GRAMMAR (one line on stdout):
--   ok:test-baseline:ran=<n> new-red=0 tolerated=<n> stale=0                    exit 0
--   fail:test-baseline:ran=<n> new-red=<n> tolerated=<n> stale=<n> first=<key>  exit 1
--   fail:test-baseline:usage=... | unreadable-transcript=<p> | missing-known-red=<p>
--     | no-test-results=<p>                                                     exit 2
--
-- NAMED DIFFERENCES from the .sh: `--help` prints the usage line then
-- ok:check-test-baseline-help (the runner requires a verdict); a relative
-- --from/--list path resolves against the repository root, not the caller's
-- cwd (every caller passes an absolute path); a transcript larger than the
-- door's read cap refuses as unreadable rather than being judged in part.
--
-- Usage: tillandsias-plan script run scripts/lua/check-test-baseline.lua -- --from <cargo-test-output|-> [--list <known-red-file>]

local USAGE = "scripts/check-test-baseline.sh --from <cargo-test-output> [--list <known-red-file>]"
local function trim(s) return text.trim(s or "") end
local function run(argv) return proc.run({ argv = argv, timeout_ms = 60000 }) end

local ROOT = env.get("TILLANDSIAS_TEST_BASELINE_ROOT") or ""
if ROOT == "" then
    local top = run({ "git", "rev-parse", "--show-toplevel" })
    ROOT = top.code == 0 and trim(top.stdout) or "."
end
local KNOWN_RED = env.get("TILLANDSIAS_TEST_KNOWN_RED") or ""
if KNOWN_RED == "" then KNOWN_RED = ROOT .. "/scripts/test-known-red.txt" end
local TRANSCRIPT = ""

local args = arg or {}
local i = 1
while i <= #args do
    local a = args[i]
    if a == "--from" or a == "--list" then
        if i + 1 > #args then verdict.emit("fail:test-baseline:usage=" .. USAGE, 2) end
        if a == "--from" then TRANSCRIPT = args[i + 1] else KNOWN_RED = args[i + 1] end
        i = i + 2
    elseif a == "-h" or a == "--help" then
        out.line("usage: " .. USAGE)
        verdict.emit("ok:check-test-baseline-help", 0)
    else
        verdict.emit("fail:test-baseline:usage=" .. USAGE, 2)
    end
end
if TRANSCRIPT == "" then verdict.emit("fail:test-baseline:usage=" .. USAGE, 2) end

-- Whole-file reads go through cat: the transcript lives under target/ or a
-- caller's temp dir, outside what fs.* may read. A truncated read is refused.
local function slurp(p)
    local r = run({ "cat", "--", p })
    if r.code ~= 0 or r.truncated then return nil end
    return r.stdout or ""
end
local body
if TRANSCRIPT == "-" then
    body = stdin.read()
    if body == nil then verdict.emit("fail:test-baseline:unreadable-transcript=-", 2) end
else
    if run({ "test", "-f", TRANSCRIPT }).code ~= 0 or run({ "test", "-r", TRANSCRIPT }).code ~= 0 then
        verdict.emit("fail:test-baseline:unreadable-transcript=" .. TRANSCRIPT, 2)
    end
    body = slurp(TRANSCRIPT)
    if body == nil then verdict.emit("fail:test-baseline:unreadable-transcript=" .. TRANSCRIPT, 2) end
end
if run({ "test", "-f", KNOWN_RED }).code ~= 0 then
    verdict.emit("fail:test-baseline:missing-known-red=" .. KNOWN_RED, 2)
end
-- What the .sh names a transcript read from stdin (its temp copy) is not
-- reproducible; the Lua names it "-".

-- Parse: the binary label from `Running <path> (<deps path>)` / `Doc-tests <crate>`,
-- one result per `test <name> ... <ok|FAILED|ignored>` line.
local label, ran = "?", 0
local failed, passed_raw = {}, {}
local RESULTS = { ok = true, FAILED = true, ignored = true }
local function result_at(line)
    -- The LEFTMOST " ... " whose next word starts ok|FAILED|ignored.
    local from = 1
    while true do
        local s, e = line:find(" ... ", from, true)
        if not s then return nil end
        local rest = line:sub(e + 1)
        if rest:sub(1, 2) == "ok" or rest:sub(1, 6) == "FAILED" or rest:sub(1, 7) == "ignored" then
            return line:sub(1, s - 1), rest
        end
        from = s + 1
    end
end
for line in (body .. "\n"):gmatch("([^\n]*)\n") do
    if line:match("^%s*Running ") then
        local b = line:match("(%S+)%s*$") or ""
        b = b:gsub("^%(", ""):gsub("%)$", "")
        local s = b:match("([^/]*)$") or ""
        s = s:gsub("%-[0-9a-f]+$", "")
        if s ~= "" then label = s end
    elseif line:match("^%s*Doc%-tests ") then
        local w = {}
        for tok in line:gmatch("%S+") do w[#w + 1] = tok end
        label = "doc-" .. (w[2] or "")
    elseif line:sub(1, 5) == "test " then
        local name, rest = result_at(line:sub(6))
        if name then
            local res = rest:gsub(",.*$", ""):gsub("%s.*$", "")
            if RESULTS[res] then
                ran = ran + 1
                local key = label .. "::" .. name
                if res == "FAILED" then failed[key] = true
                elseif res == "ok" then passed_raw[key] = true end
            end
        end
    end
end

if ran == 0 then
    log.raw("the transcript contains no test results — a suite that did not run is not a suite that passed")
    verdict.emit("fail:test-baseline:no-test-results=" .. TRANSCRIPT, 2)
end

local known = {}
local kbody = slurp(KNOWN_RED) or ""
for l in (kbody .. "\n"):gmatch("([^\n]*)\n") do
    l = l:gsub("\r$", "")
    if not l:match("^%s*#") then
        l = l:gsub("^%s+", ""):gsub("%s+$", "")
        if l ~= "" then known[l] = true end
    end
end

local function sorted(set)
    local t = {}
    for k in pairs(set) do t[#t + 1] = k end
    table.sort(t)
    return t
end
local new_red, tolerated, stale = {}, {}, {}
for k in pairs(failed) do
    if known[k] then tolerated[k] = true else new_red[k] = true end
end
for k in pairs(passed_raw) do
    if not failed[k] and known[k] then stale[k] = true end
end
new_red, tolerated, stale = sorted(new_red), sorted(tolerated), sorted(stale)

local first = ""
if #new_red > 0 then
    log.raw("NEW FAILURES not in " .. KNOWN_RED .. " — this change broke them, or they broke and nobody said so:")
    for _, k in ipairs(new_red) do log.raw("  new-red: " .. k) end
    first = new_red[1]
end
if #stale > 0 then
    log.raw("STALE ENTRIES in " .. KNOWN_RED .. " — these PASSED in this run and must be deleted from the list:")
    for _, k in ipairs(stale) do log.raw("  stale: " .. k) end
    log.raw("  (a tolerated failure that has been fixed must stop being tolerated, or the")
    log.raw("   next break of that same test is invisible)")
    if first == "" then first = stale[1] end
end
for _, k in ipairs(tolerated) do log.raw("  known-red (tolerated): " .. k) end

if #new_red > 0 or #stale > 0 then
    verdict.emit(string.format("fail:test-baseline:ran=%d new-red=%d tolerated=%d stale=%d first=%s",
        ran, #new_red, #tolerated, #stale, first), 1)
end
verdict.emit(string.format("ok:test-baseline:ran=%d new-red=0 tolerated=%d stale=0", ran, #tolerated), 0)
