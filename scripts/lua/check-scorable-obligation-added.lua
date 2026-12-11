-- @trace order:2788-ttv7, order:977-448j, order:976-kk6x
-- @env TILLANDSIAS_GATE_DIFF_BASE PATH HOME TMPDIR
--
-- check-scorable-obligation-added.lua — Lua port, STAGE 1, of
-- scripts/check-scorable-obligation-added.sh: refuse a NEWLY FILED packet that
-- carries nothing the centicolon scorer can read. The .sh stays the one every
-- caller runs; scripts/lua/test-scorable-obligation-parity.lua runs both over
-- the same scratch repositories. The rationale (why HARD, what counts as
-- scorable, the fold correction, the parse-failure witness) is in the .sh's
-- header and is not repeated here.
--
-- SAME GRAMMAR, stdout one line, exit code as the .sh:
--   skip:no-new-packets                                  0
--   ok:scorable-obligations:<n> checked                  0
--   violation:scorable-obligation-parse-failure:<n>      1
--   violation:scorable-obligation-missing:<n>            1
-- plus, where the .sh had none (2768-ys8s): git that could not run refuses
--   refused:scorable-obligation:git-could-not-run        1
-- The .sh's `|| true` read a git that never started as "no new packets".
--
-- THE BLOCK PARSER replicates _BLOCK_AWK rule by rule, in order, including the
-- state awk leaves UNINITIALISED: a packet_id reached without a list-item line
-- keeps the previous row's first/buf/unscoreable, and unscoreable starts as ""
-- (which no scorable case matches), exactly as in awk.
--
-- Usage: tillandsias-plan script run scripts/lua/check-scorable-obligation-added.lua [-- <base-ref>]

local cp = require "common.proc"
-- log.raw ends each write with its own newline; strip ours so stderr matches the .sh byte for byte.
local function err(s) log.raw((s:gsub("\n$", ""))) end

local BASE = (arg or {})[1]
if BASE == nil or BASE == "" then BASE = env.get("TILLANDSIAS_GATE_DIFF_BASE") end
if BASE == nil or BASE == "" then BASE = "origin/linux-next" end

local function git(...)
    local r = cp.run{ argv = { "git", ... }, timeout_ms = 120000 }
    if r.outcome == "could-not-run" then
        err("  why: git " .. table.concat({ ... }, " ") .. " could not run (" .. tostring(r.why) .. "), so no added fragment was judged\n")
        err("  remedy: make git runnable here and re-run; this is not 'no new packets'\n")
        verdict.emit("refused:scorable-obligation:git-could-not-run", 1)
    end
    -- "failed" (a bad base, say) contributes nothing, as the .sh's `|| true` did.
    return r.outcome == "ran" and (r.stdout or "") or ""
end

-- ── changed: added vs BASE...HEAD, staged-added, untracked; sort -u ─────────
local seen, changed = {}, {}
for _, out in ipairs({
    git("diff", "--name-only", "--diff-filter=A", BASE .. "...HEAD", "--", "plan/index.d/"),
    git("diff", "--name-only", "--cached", "--diff-filter=A", "--", "plan/index.d/"),
    git("ls-files", "--others", "--exclude-standard", "--", "plan/index.d/"),
}) do
    for l in out:gmatch("[^\n]+") do
        if not seen[l] then seen[l] = true; changed[#changed + 1] = l end
    end
end
table.sort(changed)
if #changed == 0 then verdict.emit("skip:no-new-packets", 0) end

-- ── the block parser (_BLOCK_AWK) ──────────────────────────────────────────
local function last_field(s)
    local last
    for w in s:gmatch("[^ \t]+") do last = w end
    return last or ""
end
local function is_item_start(l)
    -- ^( {0,4})-[ \t]+(packet_id|order):[ \t]*[^ \t]
    local sp, rest = l:match("^( *)%-[ \t]+(.*)$")
    if not sp or #sp > 4 then return false end
    local key, after = rest:match("^(%a[%w_]*):(.*)$")
    if key ~= "packet_id" and key ~= "order" then return false end
    return after:match("^[ \t]*[^ \t]") ~= nil
end
local function is_pid_line(l)
    -- ^[ \t]*-?[ \t]*packet_id:[ \t]*[^ \t]
    return l:match("^[ \t]*%-?[ \t]*packet_id:[ \t]*[^ \t]") ~= nil
end

-- blocks(files) -> list of { pid, unscoreable, first, buf }
local function blocks(files)
    local outl = {}
    local pid, channel, indecl, first, buf, uns, inclosure = "", "", false, "", "", "", false
    local function flush()
        if pid ~= "" then outl[#outl + 1] = { pid = pid, uns = uns, first = first, buf = buf } end
    end
    for _, f in ipairs(files) do
        flush(); pid = ""; channel = ""; indecl = false
        local data = fs.read(f) or ""
        if data ~= "" and data:sub(-1) ~= "\n" then data = data .. "\n" end
        for l in data:gmatch("([^\n]*)\n") do
            local skip = false
            local top = l:match("^([A-Za-z_][A-Za-z0-9_]*):[ \t]*$")
            if top then
                flush(); pid = ""
                channel = top
                indecl = (channel == "packets" or channel == "plan_index")
                skip = true
            end
            if not skip and not indecl then skip = true end
            if not skip then
                if is_item_start(l) then
                    flush(); pid = ""; first = ""; buf = ""; uns = "no"; inclosure = false
                end
                if is_pid_line(l) and pid == "" then pid = last_field(l) end
                if pid == "" then skip = true end
            end
            if not skip then
                buf = buf .. " " .. l
                if l:match("^[ \t]*unscoreable:[ \t]*[^ \t]") then
                    uns = "yes"; inclosure = false
                elseif l:match("^[ \t]*verifiable_closure:[ \t]*[|>]") then
                    inclosure = true
                elseif l:match("^[ \t]*verifiable_closure:[ \t]*[^ \t|>]") then
                    if first == "" then
                        local line = l:gsub("^[ \t]*verifiable_closure:[ \t]*", ""):gsub("[ \t]+$", "")
                        if (#line >= 2 and line:match('^".*"$')) or (#line >= 2 and line:match("^'.*'$")) then
                            line = line:sub(2, -2)
                        end
                        if line ~= "" then first = line end
                    end
                    inclosure = false
                elseif l:match("^[ \t]*[a-z_]+:[ \t]") or l:match("^[ \t]*[a-z_]+:$") then
                    inclosure = false
                elseif inclosure then
                    if first == "" then
                        local line = l:gsub("^[ \t]+", ""):gsub("[ \t]+$", "")
                        if line ~= "" then first = line end
                    end
                end
            end
        end
    end
    flush()
    return outl
end

-- _scorable_p: the .sh's case patterns over "<unscoreable>:<first>", as globs.
local SCORABLE = { "yes:*", "no:litmus:*", "no:scripts/*.sh*", "no:bash scripts/*.sh*", "no:sh scripts/*.sh*",
    "no:cargo test*", "no:cargo run*", "no:./build.sh*", "no:bash ./build.sh*" }
local GLOBS = {}
for i, g in ipairs(SCORABLE) do
    GLOBS[i] = "^" .. g:gsub("[%^%$%(%)%%%.%[%]%+%-%?]", "%%%0"):gsub("%*", ".*") .. "$"
end
local function scorable(u, body)
    local s = u .. ":" .. body
    for _, p in ipairs(GLOBS) do if s:find(p) then return true end end
    return false
end
local function tombstones(whole)
    for _, w in ipairs({ "tombstones", "tombstoning", "will tombstone", "tombstone:" }) do
        if whole:find(w, 1, true) then return true end
    end
    return false
end

local checked, regime_broken, rdetail = 0, 0, ""
local pending = {}
for _, f in ipairs(changed) do
    local data = fs.exists(f) and fs.read(f) or nil
    if data and ("\n" .. data):find("\npackets:") then
        for _, b in ipairs(blocks({ f })) do
            checked = checked + 1
            if scorable(b.uns, b.first) then
                if tombstones(b.buf) then
                    regime_broken = regime_broken + 1
                    rdetail = rdetail .. "  " .. f .. ": packet '" .. b.pid .. "' tombstones an obligation — its score is OUTSIDE the monotone regime and must not be compared with the previous run (977-448j)\n"
                end
            else
                pending[#pending + 1] = { pid = b.pid, f = f, body = b.first }
            end
        end
    end
end

-- The fold: a pending row whose packet is scorable anywhere in the ledger.
local satisfied = {}
if #pending > 0 then
    local fold = {}
    local names = fs.list("plan/index.d") or {}
    table.sort(names)
    for _, n in ipairs(names) do
        if n:match("%.yaml$") then fold[#fold + 1] = "plan/index.d/" .. n end
    end
    if fs.exists("plan/index.yaml") then fold[#fold + 1] = "plan/index.yaml" end
    for _, b in ipairs(blocks(fold)) do
        if scorable(b.uns, b.first) then satisfied[b.pid] = true end
    end
end

-- _row_obligation_line: the parse-failure witness, "<line>:<field>" or nil.
local function split_ws(s)
    local t, i = {}, 1
    while true do
        local a, b = s:find("[ \t]+", i)
        if not a then t[#t + 1] = s:sub(i); break end
        t[#t + 1] = s:sub(i, a - 1)
        i = b + 1
    end
    return t
end
local function row_obligation_line(f, want)
    local data = fs.read(f) or ""
    if data ~= "" and data:sub(-1) ~= "\n" then data = data .. "\n" end
    local inrow, nr = false, 0
    for l in data:gmatch("([^\n]*)\n") do
        nr = nr + 1
        if l:match("^  %- packet_id:") or l:match("^  %- order:") or l:match("^    %- packet_id:") or l:match("^    %- order:") then
            inrow = false
        end
        if l:match("^[ \t]*%-?[ \t]*packet_id:[ \t]*") then
            local F = split_ws(l)
            if F[#F] == want then inrow = true end
        end
        if inrow then
            local field, rest = l:match("^[ \t]*(verifiable_closure):(.*)$")
            if not field then field, rest = l:match("^[ \t]*(unscoreable):(.*)$") end
            if field then
                local empty = rest:match('^[ \t]*$') or rest:match('^[ \t]*""[ \t]*$') or rest:match("^[ \t]*''[ \t]*$")
                if not empty and rest:match("^[ \t]*[^ \t]") then return nr .. ":" .. field end
            end
        end
    end
    return nil
end

local violations, parse_failures, corrected = 0, 0, 0
local detail, pdetail, cdetail = "", "", ""
for _, p in ipairs(pending) do
    local witness = nil
    if p.body == "" then witness = row_obligation_line(p.f, p.pid) end
    if witness then
        parse_failures = parse_failures + 1
        local ln, field = witness:match("^(%d+):(.*)$")
        pdetail = pdetail .. "  " .. p.f .. ":" .. ln .. ": packet '" .. p.pid .. "' carries '" .. field .. "' at that line and this checker did not parse it — the row was NOT evaluated. This is a defect in check-scorable-obligation-added.sh, not in the fragment: do not edit the fragment to satisfy it (1331-884p)\n"
    elseif satisfied[p.pid] then
        corrected = corrected + 1
        cdetail = cdetail .. "  " .. p.f .. ": packet '" .. p.pid .. "' has no obligation in its own bytes; another fragment or the base index supplies one — accepted on the FOLDED packet (1071-adhj)\n"
    else
        violations = violations + 1
        detail = detail .. "  " .. p.f .. ": packet '" .. p.pid .. "' carries no scorable obligation — add a verifiable_closure naming a litmus:<test>, or an explicit 'unscoreable: <reason>' (977-448j). IF THIS PACKET'S DELIVERABLE IS THE TEST ITSELF, pinning a name nothing defines yet will be refused by 885-92iu — use 'unscoreable: unpinnable-until-the-guard-exists', name the future litmus filename in it, and write that litmus in the same commit as the thing it tests (1136-n8sh)\n"
    end
end

if checked == 0 then verdict.emit("skip:no-new-packets", 0) end
if parse_failures > 0 then
    err(pdetail)
    err("  The obligation is IN the fragment at the line named above.\n")
    err("  A row this checker cannot parse must never pass by deferral, and\n")
    err("  must never be reported as a row that says nothing (1331-884p).\n")
    err("  why: " .. parse_failures .. " added plan fragment(s) could not be parsed, so their scoring obligation was never judged\n")
    err("  remedy: fix the YAML at the line named above so the fragment parses, then re-run\n")
    verdict.emit("violation:scorable-obligation-parse-failure:" .. parse_failures, 1)
end
if violations > 0 then
    err(detail)
    err("  A new row that says nothing about how it could be scored is the row\n")
    err("  rung 4 could not backfill. State the pin, or state why there is none.\n")
    err("  why: " .. violations .. " new row(s) say nothing about how they could be scored\n")
    err("  remedy: give each row named above its pin (a litmus or fixture that scores it), or, only when none can exist, unscoreable: <the reason>\n")
    verdict.emit("violation:scorable-obligation-missing:" .. violations, 1)
end
if corrected > 0 then
    err(cdetail)
    err("note:scorable-obligation-by-correction:" .. corrected .. "\n")
end
if regime_broken > 0 then
    err(rdetail)
    err("note:scorable-obligation-regime-broken:" .. regime_broken .. "\n")
end
verdict.emit("ok:scorable-obligations:" .. checked .. " checked", 0)
