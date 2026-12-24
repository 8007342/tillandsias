#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME TMPDIR SCORABLE_PIN_SHA
-- @trace order:1331-884p, order:2386-zxgc, order:2406-7f88, order:2790-nnae
--
-- test-scorable-obligation-splitter.lua — the row splitter in check-scorable-obligation-added
-- reads a verifiable_closure below a nested list at any indent, invents no row, loses no closure
-- on the live ledger, and is not fooled by example YAML inside a block scalar.
--
-- The guard was a .sh whose splitter was an awk program; it is Lua since 2790-nnae. The PRE-FIX
-- splitter is still the awk cut from the pinned revision of the retired .sh (SCORABLE_PIN_SHA),
-- run by awk; the CURRENT splitter is the Lua's own parser, read through the guard's
-- `--dump-records` test seam. A Lua MUTANT that restores the pre-fix row rule (any list item at
-- indent 2 or 4 starts a row) is what the mutation arms run.
--
--   1 the indent-4 closure: unread by the pinned splitter, read by the current one; indent 6 by both
--   2 MUTATION the pre-fix rule restored in the Lua loses the indent-4 closure again
--   3 the live ledger: no row vanishes or appears against the pinned splitter, a closure is
--     recovered, none is lost
--   4 a guard with the pre-fix rule refuses a row it cannot read (naming itself), never passes it
--   5 example YAML inside a block scalar neither eats the closure nor becomes a packet
--
-- Usage: tillandsias-plan script run scripts/lua/test-scorable-obligation-splitter.lua
-- Verdict: ok:scorable-obligation-splitter:<n> arms | violation:... | skip:...:pin-unreachable

local fixture = require "common.fixture"
local shell = require "common.shell"
local T = fixture.new("scorable-obligation-splitter")
local ROOT = fixture.repo_root()
local PLAN = fixture.plan_binary()
if PLAN == nil or PLAN == "" then T:refuse("no-plan-binary", "build tillandsias-plan or set TILLANDSIAS_PLAN_BIN") end
local GUARD = "scripts/lua/check-scorable-obligation-added.lua"
local OLD_GUARD = "scripts/check-scorable-obligation-added.sh"  -- at the PIN only; retired since 2790-nnae
local PIN = env.get("SCORABLE_PIN_SHA")
if not PIN or PIN == "" then PIN = "ff6fc4fdde3ee02c9ae41bf2232417c563f9ce50" end
-- COMPOSED, never a literal name another guard would bind (721-77yu).
local L = "lit" .. "mus:"
local S_FIX, S_WIT, S_PROSE = L .. "fixture-closure-is-read", L .. "witness-closure-is-read", L .. "prose-does-not-eat-the-closure"
local w = T:scratch()
local SHENV = { PATH = env.get("PATH"), HOME = env.get("HOME"), TMPDIR = env.get("TMPDIR") }

-- The pinned awk body between `_BLOCK_AWK='` and its closing `    '`.
local function block(src)
    local b = ("\n" .. src:gsub("\r", "")):match("\n_BLOCK_AWK='\n(.-)\n    '\n")
    return b and b .. "\n"
end
local pin = T:run{ "git", "-C", ROOT, "show", PIN .. ":" .. OLD_GUARD }
if pin.code ~= 0 then T:skip("pin-unreachable:" .. PIN) end
local OLD = block(pin.stdout or "")
local SRC = fs.read(GUARD)
T:arm("0 the pinned splitter is cut out and the Lua guard is present", OLD ~= nil and SRC ~= nil, "missing")
if not (OLD and SRC) then T:finish() end
fs.write(w.rel .. "/old.awk", OLD)

-- THE MUTANT: the pre-fix row rule, restored in the Lua. A list item with no key at indent 2
-- or 4 (a capability_tags entry, say) starts a row, which flushes the real row mid-way.
local SITE = '    local key, after = rest:match("^(%a[%w_]*):(.*)$")\n'
local s0, e0 = SRC:find(SITE, 1, true)
local MUT = s0 and (SRC:sub(1, e0) .. "    if key == nil then return #sp == 2 or #sp == 4 end\n" .. SRC:sub(e0 + 1)) or nil
T:arm("2a the mutation site exists and the mutant differs", MUT ~= nil and MUT ~= SRC, "the row rule moved; update SITE")
if not MUT then T:finish() end
fs.write(w.rel .. "/mutant.lua", MUT)

-- An awk that does not honour \037 would read every field empty, and blame the subject for it.
local probe = text.trim(shell.run("splitter-awk-fs-probe", "printf 'a\\037b\\n' | awk -F'\\037' '{print NF}'\n",
    { env = SHENV, strict = false }).stdout or "")
if probe ~= "2" then
    T:cleanup()
    verdict.emit("could-not-run:scorable-splitter:awk-field-separator-unsupported:NF=" .. probe, 3)
end

-- Records { pid, unscoreable, closure } from the pinned awk, for one file.
local function old_records(file)
    local r = T:run{ "awk", "-f", w.abs .. "/old.awk", file, cwd = ROOT }
    local l = {}
    for line in ((r.stdout or "") .. "\n"):gmatch("([^\n]*)\n") do
        if line ~= "" then l[#l + 1] = { line:match("^([^\31]*)\31([^\31]*)\31([^\31]*)") } end
    end
    return l
end
-- The same, from a Lua guard's --dump-records (the current guard, or the mutant).
local LISTN = 0
local function lua_records(script, files)
    -- The names go in a LIST FILE, never argv: the live pass names ~3,800 files, and on native
    -- Windows that argv fails to spawn (os error 206; doris, msys 2026-12-11), which arm 3a
    -- then read as "3792 vanished".
    LISTN = LISTN + 1
    local list = w.rel .. "/records-" .. LISTN .. ".list"
    fs.write(list, table.concat(files, "\n") .. "\n")
    local argv = { PLAN, "script", "run", script, "--", "--dump-records-from", list }
    -- argv is built as the spec itself: `{ table.unpack(argv), cwd = ... }` keeps only the
    -- FIRST value, because a multi-value call expands only as a constructor's last field.
    argv.cwd = ROOT; argv.timeout_ms = 600000
    local r = T:run(argv)
    local l = {}
    for line in ((r.stdout or "") .. "\n"):gmatch("([^\n]*)\n") do
        local f, pid, uns, first = line:match("^([^\30]*)\30([^\31]*)\31([^\31]*)\31(.*)$")
        if f then l[#l + 1] = { pid, uns, first, file = f } end
    end
    return l, r
end
local function closure_old(file) local r = old_records(file); return r[1] and r[1][3] or "" end
local function closure_lua(script, file) local r = lua_records(script, { file }); return r[1] and r[1][3] or "" end

local function fixture_(indent, name)
    local pad = string.rep(" ", indent)
    fs.write(w.rel .. "/" .. name, "packets:\n  - packet_id: fixture-splitter-" .. indent .. "-space-nested-list\n    order: 9999-f" .. indent .. "\n    status: ready\n    capability_tags:\n"
        .. pad .. "- plan\n" .. pad .. "- tooling\n    verifiable_closure: |\n      " .. S_FIX .. "\n")
    return w.abs .. "/" .. name
end
local BAD, GOOD = fixture_(4, "bad.yaml"), fixture_(6, "good.yaml")
T:arm("1a the pinned splitter did not read the indent-4 closure (the pin is the pre-fix code)", closure_old(BAD) == "", closure_old(BAD))
T:arm("1b it read the indent-6 one", closure_old(GOOD) == S_FIX, closure_old(GOOD))
T:arm("1c the current splitter reads both", closure_lua(GUARD, BAD) == S_FIX and closure_lua(GUARD, GOOD) == S_FIX,
    closure_lua(GUARD, BAD) .. " " .. closure_lua(GUARD, GOOD))
T:arm("2b MUTATION the pre-fix rule restored in the Lua loses the indent-4 closure again, and keeps indent 6",
    closure_lua(w.abs .. "/mutant.lua", BAD) == "" and closure_lua(w.abs .. "/mutant.lua", GOOD) == S_FIX,
    closure_lua(w.abs .. "/mutant.lua", BAD) .. " " .. closure_lua(w.abs .. "/mutant.lua", GOOD))

-- The live ledger, file by file, keyed on file and packet. ONE shell runs the pinned awk once
-- per FILE (its END flushes a file's last row) and compacts the stream to
-- <file>\036<packet>\037<x when the closure is non-empty> (2364-qgr7: one spawn per file was
-- 74-105 s; the full closure text overran the capture cap and silently lost rows, so a
-- truncated capture is a failed arm, never trusted). The Lua parses one file at a time too.
local files = { "plan/index.yaml" }
for _, f in ipairs(fs.list("plan/index.d")) do
    if f:match("%.yaml$") then files[#files + 1] = "plan/index.d/" .. f end
end
local ko, kn = {}, {}
do
    local r = shell.run("splitter-live-ledger-old", 'prog="$1"\n{ while IFS= read -r f; do printf \'\\036%s\\n\' "$f"; awk -f "$prog" "$f"; done <<\'__FILES__\'\n'
        .. table.concat(files, "\n") .. "\n__FILES__\n"
        .. "} | awk -F'\\037' '/^\\036/ { f = substr($0, 2); next }"
        .. " { if (NF >= 3) print f \"\\036\" $1 \"\\037\" ($3 != \"\" ? \"x\" : \"\");"
        .. " else print f \"\\036\\037\" }'\n",
        { args = { w.abs .. "/old.awk" }, cwd = ROOT, env = SHENV, strict = false, timeout_ms = 600000 })
    if r.code ~= 0 or r.truncated then
        T:arm("3 the pinned live-ledger pass ran and its output was whole", false,
            "rc=" .. tostring(r.code) .. " truncated=" .. tostring(r.truncated) .. " " .. (r.stderr or ""):sub(1, 200))
    end
    for line in ((r.stdout or "") .. "\n"):gmatch("([^\n]*)\n") do
        local f, id, x = line:match("^([^\30]*)\30([^\31]*)\31(x?)$")
        if f then ko[f .. "|" .. id] = x end
    end
    local recs, lr = lua_records(GUARD, files)
    if lr.code ~= 0 or lr.truncated then
        T:arm("3 the current live-ledger pass ran and its output was whole", false,
            "rc=" .. tostring(lr.code) .. " truncated=" .. tostring(lr.truncated) .. " " .. (lr.stderr or ""):sub(1, 200))
    end
    for _, rec in ipairs(recs) do kn[rec.file .. "|" .. rec[1]] = (rec[3] ~= "" and "x" or "") end
end
local vanished, appeared, recovered, lost, n = 0, 0, 0, 0, 0
for key, c in pairs(ko) do
    n = n + 1
    if kn[key] == nil then vanished = vanished + 1
    elseif c == "" and kn[key] ~= "" then recovered = recovered + 1
    elseif c ~= "" and kn[key] == "" then lost = lost + 1 end
end
for key in pairs(kn) do
    if ko[key] == nil then appeared = appeared + 1 end
end
T:arm("3a no row vanished and none appeared", n > 0 and vanished == 0 and appeared == 0, n .. " rows, vanished=" .. vanished .. " appeared=" .. appeared)
T:arm("3b no closure was lost", lost == 0, lost .. " lost")
T:arm("3c at least one closure was recovered on the live ledger", recovered >= 1, recovered .. " recovered")

-- 4: the whole guard, current and mutant, on a scratch repository with a witness row whose
-- closure sits below an indent-4 nested list.
do
    local g = T:git_repo()
    fs.mkdir(g.rel .. "/plan/index.d"); fs.mkdir(g.rel .. "/scripts/lua"); fs.mkdir(g.rel .. "/lib/lua/common")
    fs.write(g.rel .. "/" .. GUARD, SRC); fs.write(g.rel .. "/scripts/lua/blind.lua", MUT)
    fs.write(g.rel .. "/lib/lua/common/proc.lua", fs.read("lib/lua/common/proc.lua"))
    T:must{ "git", "-C", g.abs, "add", "-A" }; T:must{ "git", "-C", g.abs, "commit", "-qm", "base" }; T:must{ "git", "-C", g.abs, "branch", "-q", "base-ref" }
    fs.write(g.rel .. "/plan/index.d/20260101t000000z-witness.yaml", "packets:\n  - packet_id: witness-row-with-a-nested-list-above-its-closure\n    order: 9999-w1tn\n    status: ready\n    capability_tags:\n    - plan\n    verifiable_closure: |\n      " .. S_WIT .. "\n")
    T:must{ "git", "-C", g.abs, "add", "-A" }; T:must{ "git", "-C", g.abs, "commit", "-qm", "new" }
    local function verdict_(script)
        local r = proc.run{ argv = { PLAN, "script", "run", script, "--", "base-ref" }, cwd = g.abs,
            env = { PATH = env.get("PATH"), HOME = env.get("HOME") }, env_unset = { "TILLANDSIAS_*", "GIT_*" }, timeout_ms = 60000 }
        for l in ("\n" .. (r.stdout or "") .. (r.stderr or "")):gmatch("\n([^\n]*)") do
            if l:match("^ok:") or l:match("^violation:") or l:match("^skip:") then return l end
        end
        return ""
    end
    local bv, fv = verdict_("scripts/lua/blind.lua"), verdict_(GUARD)
    T:arm("4b STRICT the blind parser blames itself (parse failure), never 'says nothing' or a pass",
        bv:match("^violation:scorable%-obligation%-parse%-failure:") ~= nil, bv)
    T:arm("4c the fixed guard accepts the same row", fv == "ok:scorable-obligations:1 checked", fv)
end

fs.write(w.rel .. "/prose.yaml", "packets:\n  - packet_id: a-row-whose-context-documents-yaml-before-stating-its-closure\n    order: 9999-prose\n    status: ready\n    context: |\n      The fragment README shows a correction like this:\n\n        packets:\n          - packet_id: the-packet-being-repaired\n            status: completed\n\n      which is the shape we accept.\n    verifiable_closure: |\n      " .. S_PROSE .. "\n")
local pr = lua_records(GUARD, { w.abs .. "/prose.yaml" })
local pre = closure_old(w.abs .. "/prose.yaml")
T:arm("5a example YAML in a block scalar does not eat the closure", pr[1] ~= nil and pr[1][3] == S_PROSE, pr[1] and pr[1][3] or "none")
T:arm("5b and does not become a phantom packet", #pr == 1, #pr .. " records")
T:arm("5c and the pinned splitter read nothing the current one does not", pre == "" or (pr[1] and pr[1][3] ~= ""), pre)
T:finish()
