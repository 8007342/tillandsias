#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME
-- @trace order:1286-4437, order:1437-qza3, order:1437-8c6p
--
-- test-reset-state-contract.lua — the --reset-state CONTRACT, asserted across
-- every platform arm that exists. Lua port of the .sh fixture.
--
-- A SOURCE contract test: the bodies agree on the flag's name, its single
-- opt-out, its shared wording and announce-before-destroy ordering, and no reset
-- body calls a keychain clearer. It boots no VM and destroys nothing, so a green
-- run is NOT "the reset works"; that is a live destructive row on a smoke host.
-- It deliberately does NOT assert "--reset-state destroys more than
-- --reset-guest": true on macOS, false on Windows.
--
-- THE SECOND OPT-OUT'S NAME IS COMPOSED AT RUNTIME AND NEVER WRITTEN WHOLE HERE.
-- litmus:installer-reprovisions-on-install greps crates/ and scripts/ for it and
-- excludes only scripts/test-*.sh, so a whole literal in this file would read
-- as a violation there (FAIL:reads=2, 2026-09-20, against the .sh's control).
-- The positive controls are written under target/plan-scratch, outside both scans.
--
-- Usage: tillandsias-plan script run scripts/lua/test-reset-state-contract.lua
-- Verdict: ok:reset-state-contract:<n> arms | violation:reset-state-contract:<n>-failed

local NAME = "reset-state-contract"
local top = proc.run({ argv = { "git", "rev-parse", "--show-toplevel" }, timeout_ms = 30000 })
local ROOT = text.trim(top.stdout or "")
if top.code ~= 0 or ROOT == "" then verdict.could_not_run(NAME, "git rev-parse --show-toplevel did not answer") end

local CORE = "crates/tillandsias-core/src/reset_state.rs"
local MAC = "crates/tillandsias-macos-tray/src/reset_state.rs"
local MACMAIN = "crates/tillandsias-macos-tray/src/main.rs"
local WIN = "crates/tillandsias-windows-tray/src/main.rs"
local LIN = "crates/tillandsias-headless/src/main.rs"
local WINNOTIFY = "crates/tillandsias-windows-tray/src/notify_icon.rs"
local UUID = "crates/tillandsias-macos-tray/src/installation_uuid.rs"

local passed, failed = 0, {}
local function ok(m) passed = passed + 1; out.line("ok: " .. m) end
local function bad(m) failed[#failed + 1] = m; out.line("FAIL: " .. m) end
local cache = {}
local function src(p)
    if cache[p] == nil then
        local good, s = pcall(fs.read, p)
        if not good then verdict.could_not_run(NAME, "cannot read " .. p) end
        cache[p] = s
    end
    return cache[p]
end
local function has(p, lit) return src(p):find(lit, 1, true) ~= nil end
local function lines(s)
    local t = {}
    for l in (s .. "\n"):gmatch("([^\n]*)\n") do t[#t + 1] = l end
    return t
end
local function is_comment(body)
    return body:match("^%s*//") or body:match("^%s*#") or body:match("^%s*%*")
end

-- ARM 1 — one name.
for _, f in ipairs({ MACMAIN, WIN, LIN }) do
    if has(f, '"--reset-state"') then ok("ARM1 " .. f .. " parses --reset-state")
    else bad("ARM1 " .. f .. ' does not parse the literal "--reset-state"') end
end

-- ARM 2 — one opt-out, and only one: READS, not mentions.
local SECOND_OPTOUT = "TILLANDSIAS_INSTALL" .. "_" .. "SKIP_RESET"
local function scan_reads(paths)
    local argv = { "grep", "-rn", SECOND_OPTOUT, "--include=*.rs", "--include=*.sh", "--include=*.ps1" }
    for _, p in ipairs(paths) do argv[#argv + 1] = p end
    local r = proc.run({ argv = argv, timeout_ms = 60000 })
    local hits = {}
    for l in (r.stdout or ""):gmatch("[^\n]+") do
        local body = l:match("^[^:]*:%d*:(.*)$") or l
        if not is_comment(body) then hits[#hits + 1] = l end
    end
    return hits
end
local hits = scan_reads({ "crates/", "scripts/" })
if #hits > 0 then bad("ARM2 a second opt-out is READ, not merely mentioned: " .. table.concat(hits, " | "))
else ok("ARM2 TILLANDSIAS_DESTRUCTIVE_RESET_OK is the only opt-out (named in prose to forbid it; read nowhere)") end

-- ARM 2b — POSITIVE CONTROL for the comment stripping.
local REL = "target/plan-scratch/reset-state-contract-" .. tostring(time.now_ms())
fs.mkdir(REL)
fs.write(REL .. "/ctl.rs", "fn f() {\n    // " .. SECOND_OPTOUT .. " must not exist\n    let _ = std::env::var(\""
    .. SECOND_OPTOUT .. "\");\n}\n")
local ctl = scan_reads({ ROOT .. "/" .. REL })
local ctl_s = table.concat(ctl, "\n")
if #ctl > 0 and not ctl_s:find("must not exist", 1, true) then
    ok("ARM2b POSITIVE CONTROL — a real read is caught and the comment beside it is not")
else bad("ARM2b the comment-stripping arm cannot discriminate: got '" .. ctl_s .. "'") end
proc.run({ argv = { "rm", "-rf", ROOT .. "/" .. REL }, timeout_ms = 30000 })

-- ARM 3 — the pinned phrase lives in core ONLY, no allowlist.
local PHRASE = "reset skipped by TILLANDSIAS_DESTRUCTIVE_RESET_OK=0"
local r3 = proc.run({ argv = { "grep", "-rlF", "--include=*.rs", "-e", PHRASE, "crates/" }, timeout_ms = 60000 })
local stray = {}
for l in (r3.stdout or ""):gmatch("[^\n]+") do if l ~= CORE then stray[#stray + 1] = l end end
if #stray > 0 then bad("ARM3 the pinned phrase is spelled out outside core: " .. table.concat(stray, " "))
else ok("ARM3 the pinned phrase lives only in " .. CORE .. " (no allowlist)") end

-- ARM 3c — every platform with a skip path REACHES the constant.
for _, f in ipairs({ WINNOTIFY, MAC }) do
    if has(f, "RESET_SKIPPED_LINE") then ok("ARM3c " .. f .. " uses the shared constant")
    else bad("ARM3c " .. f .. " does not reference RESET_SKIPPED_LINE — it either dropped the skip line or re-spelled it") end
end

-- ARM 4 — announce BEFORE destroy in the macOS body (1437-8c6p: the SOFT
-- body's first destructive call is apply_soft_reset).
local A, D
for i, l in ipairs(lines(src(MAC))) do
    if not A and l:find("announce_reset_plan(&d, &p)", 1, true) then A = i end
    if not D and l:sub(1, 21) == "    apply_soft_reset(" then D = i end
end
if A and D and A < D then ok("ARM4 macOS announces (line " .. A .. ") before it destroys (line " .. D .. ")")
else bad("ARM4 macOS announce=" .. tostring(A) .. " destroy=" .. tostring(D) .. " — announcement must come first") end

-- ARM 5 — the anchor tillandsias-vm-uuid is preserved, never cleared (803-49re).
if has(MAC, "PRESERVED_ANCHOR: &str = crate::installation_uuid::KEYCHAIN_ACCOUNT")
    and has(UUID, 'KEYCHAIN_ACCOUNT: &str = "tillandsias-vm-uuid"')
    and has(MAC, "let mut preserved = vec![")
    and not has(MAC, "delete_credential_string(") then
    ok("ARM5 the macOS anchor tillandsias-vm-uuid is preserved, not cleared")
else bad("ARM5 the installation anchor is not provably on the preserved side") end

-- ARM 7 — the constants' PUNCTUATION is part of them (v56.9.20.1 shipped "::").
local cl = lines(src(CORE))
local colon = false
for i, l in ipairs(cl) do
    if l:find("RESET_NO_REPROVISION_PATH: &str", 1, true) then
        for j = i, math.min(i + 2, #cl) do if cl[j]:match(':";%s*$') then colon = true end end
        break
    end
end
if colon then ok("ARM7 the constant still ends in a colon (consumers must NOT add one)")
else bad("ARM7 the constant no longer ends in a colon — every '{} {}' consumer now under-punctuates") end
local r7 = proc.run({ argv = { "grep", "-rlF", "--include=*.rs", "RESET_NO_REPROVISION_PATH,", "crates/" }, timeout_ms = 60000 })
local doubled = {}
for f in (r7.stdout or ""):gmatch("[^\n]+") do
    local fl = lines(src(f))
    for i, l in ipairs(fl) do
        if l:find("RESET_NO_REPROVISION_PATH,", 1, true) then
            for j = math.max(1, i - 1), i do
                if fl[j]:find('"{}: {}"', 1, true) then doubled[#doubled + 1] = f .. ":" .. j end
            end
        end
    end
end
if #doubled > 0 then bad("ARM7 a body adds a second colon to a constant that ends in one: " .. table.concat(doubled, " "))
else ok("ARM7 no body doubles the constant's trailing colon") end

-- ARM 6 — NEGATIVE CONTROL: a deliberately false property is not found.
if has(MACMAIN, '"--reset-the-entire-machine"') then bad("ARM6 negative control matched — the probes are not discriminating")
else ok("ARM6 NEGATIVE CONTROL — a flag that does not exist is not found") end

-- ARM 8 — NO RESET BODY CALLS A KEYCHAIN CLEARER (1437-qza3). Windows is its
-- own packet (1437-3iux): a clearer there is a NAMED PENDING line, not a pass.
local CLEARERS = { "clear_host_vault_credentials", "clear_guest_vault_credentials", "CLEARED_CREDENTIALS" }
local function fn_body(text_, opener)   -- from the opener's line to the first column-0 '}'
    local body, on = {}, false
    for _, l in ipairs(lines(text_)) do
        if not on and l:find(opener, 1, true) then on = true end
        if on then body[#body + 1] = l; if l:sub(1, 1) == "}" then break end end
    end
    return body
end
local function clearer_calls(body)
    local n = 0
    for _, l in ipairs(body) do
        if not (l:match("^%s*//") or l:match("^%s*%*")) then
            for _, c in ipairs(CLEARERS) do if l:find(c, 1, true) then n = n + 1; break end end
        end
    end
    return n
end
for _, s in ipairs({
    { "linux", LIN, "fn run_reset_state(debug: bool)" },
    { "linux", LIN, "fn run_reset_guest(debug: bool)" },
    { "macos", MAC, "pub fn run_reset_state()" },
    { "1437-3iux", WINNOTIFY, "pub fn reset_state_once()" },
}) do
    local owner, file, opener = s[1], s[2], s[3]
    local body = fn_body(src(file), opener)
    if #body == 0 then bad("ARM8 could not find '" .. opener .. "' in " .. file .. " — the probe no longer reaches its subject")
    else
        local calls = clearer_calls(body)
        if calls == 0 then ok("ARM8 " .. file .. " '" .. opener .. "' calls no credential clearer")
        elseif owner == "linux" or owner == "macos" then
            bad("ARM8 " .. file .. " '" .. opener .. "' calls a credential clearer (" .. calls .. " site(s)) — only uninstall may")
        else
            out.line("PENDING(" .. owner .. "): ARM8 " .. file .. " " .. opener .. " still calls a credential clearer ("
                .. calls .. " site(s)) — owned by " .. owner .. ", NOT a pass")
        end
    end
end
-- ARM 8b — POSITIVE CONTROL: the extractor and the pattern catch a clearer call.
local ctl8 = "fn run_reset_state(debug: bool) -> Result<(), String> {\n    let _ = clear_host_vault_credentials(debug);\n}\n"
if clearer_calls(fn_body(ctl8, "fn run_reset_state(debug: bool)")) == 1 then
    ok("ARM8b POSITIVE CONTROL — a clearer call inside a reset body is detected")
else bad("ARM8b the clearer probe cannot see a call it must see") end

if #failed > 0 then verdict.emit("violation:" .. NAME .. ":" .. #failed .. "-failed", 1) end
verdict.emit("ok:" .. NAME .. ":" .. passed .. " arms", 0)
