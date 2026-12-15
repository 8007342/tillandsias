#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME
-- @trace order:2609-pqts
--
-- test-forge-lane-logs-credential-guard-verdict.lua — ORDER 2609-pqts. The
-- prompted forge lane prints the Credential Channel Guard's verdict itself, once,
-- and never a secret.
--
-- MEASURED (yolanda, v56.12.5.1 Windows §4, 2026-12-05): the 35-line lane log held
-- zero guard or credential lines, so the attest's credential step was INFERRED
-- from the clone succeeding. The verdict reached the log only if the agent chose
-- to echo it.
--
-- USE, NOT MENTION. The real forge_print_credential_guard_verdict is EXTRACTED
-- from images/default/lib-common.sh and EXECUTED by bash against a scratch
-- project whose scripts/check-credential-channel.sh is a stub. Sourcing all of
-- lib-common.sh would run the forge's setup on this host.
--   1 VERDICT     a guard ending in a verdict prints exactly ONE credential-guard
--                 line carrying that verdict and the guard's rc
--   2 NO SECRET   NEGATIVE CONTROL: a guard whose last line IS a planted token,
--                 and whose stderr carries it too, prints `unparseable` and the
--                 token appears nowhere in the output
--   3 PREFIXED    a token inside the verdict alphabet (ok:ghp_...) is still
--                 refused: the alphabet alone is not the secret check
--   4 ABSENT      a project with no guard says so by name, never silence
--   5 WIRED       the entrypoint's PROMPTED branch calls it before the agent's exec
--
-- Usage: tillandsias-plan script run scripts/lua/test-forge-lane-logs-credential-guard-verdict.lua
-- Verdict: ok:forge-lane-logs-credential-guard-verdict:<n> arms | violation:...

local fixture = require "common.fixture"
local T = fixture.new("forge-lane-logs-credential-guard-verdict")
local LIB = "images/default/lib-common.sh"
local ENTRY = "images/default/entrypoint-forge-opencode.sh"
local BASH = fixture.which("bash")
if not BASH then T:refuse("no-bash", "the forge entrypoint is bash; no bash on PATH to run it") end

local function lines(s)
    local t = {}
    for l in ((s or "") .. "\n"):gmatch("([^\n]*)\n") do t[#t + 1] = l end
    return t
end
-- The function, from its opener to the first column-0 `}`.
local FN
do
    local src = fs.read(LIB)
    if not src then T:refuse("no-lib", LIB .. " is missing") end
    local out_, on = {}, false
    for _, l in ipairs(lines(src)) do
        if not on and l == "forge_print_credential_guard_verdict() {" then on = true end
        if on then out_[#out_ + 1] = l; if l == "}" then break end end
    end
    if #out_ == 0 then
        T:arm("the helper exists in " .. LIB, false, "forge_print_credential_guard_verdict() not found")
        T:finish()
    end
    FN = table.concat(out_, "\n") .. "\n"
end

local TOKEN = "ghp_" .. string.rep("Zq7", 12)   -- token-SHAPED, not a credential
local W = T:scratch()
fs.write(W.rel .. "/fn.sh", FN)
fs.write(W.rel .. "/drive.sh", '. "$1"\nforge_print_credential_guard_verdict "$2"\n')
local function project(name, guard_body)
    local p = W.rel .. "/" .. name
    fs.mkdir(p .. "/scripts")
    if guard_body then fs.write(p .. "/scripts/check-credential-channel.sh", guard_body) end
    return W.abs .. "/" .. name
end
local function run(dir)
    local r = T:run{ BASH, W.abs .. "/drive.sh", W.abs .. "/fn.sh", dir, timeout_ms = 90000 }
    return (r.stdout or "") .. (r.stderr or "")
end
local function guard_lines(out)
    local g = {}
    for _, l in ipairs(lines(out)) do if l:sub(1, 17) == "credential-guard:" then g[#g + 1] = l end end
    return g
end

-- 1
local o = run(project("verdict",
    'echo "[check-credential-channel] probing the mirror" >&2\necho "some progress"\necho "blocked:upstream-no-credential"\nexit 1\n'))
local g = guard_lines(o)
T:arm("1 VERDICT a guard's verdict is printed once, with its rc",
    #g == 1 and g[1] == "credential-guard: blocked:upstream-no-credential rc=1", table.concat(g, " | ") .. " [" .. o .. "]")

-- 2
o = run(project("secret", 'echo "' .. TOKEN .. '" >&2\necho "' .. TOKEN .. '"\n'))
g = guard_lines(o)
T:arm("2 NO SECRET (negative control) a token-shaped last line prints `unparseable` and appears nowhere",
    #g == 1 and g[1]:find("credential-guard: unparseable", 1, true) == 1 and not o:find(TOKEN, 1, true), o)

-- 3
o = run(project("prefixed", 'echo "ok:' .. TOKEN .. '"\n'))
g = guard_lines(o)
T:arm("3 PREFIXED a token inside the verdict alphabet is still refused",
    #g == 1 and g[1]:find("unparseable", 1, true) ~= nil and not o:find(TOKEN, 1, true), o)

-- 4
o = run(project("absent", nil))
g = guard_lines(o)
T:arm("4 ABSENT a project with no guard says so by name",
    #g == 1 and g[1]:find("credential-guard: absent", 1, true) == 1, o)

-- 5: the prompted branch, from its `if` to the harness-supervisor exec.
local esrc = fs.read(ENTRY) or ""
local call_at, exec_at, in_branch = nil, nil, false
for i, l in ipairs(lines(esrc)) do
    if l == 'if [ -n "${TILLANDSIAS_OPENCODE_PROMPT:-}" ]; then' then in_branch = true
    elseif in_branch then
        if not call_at and l:match("^%s+forge_print_credential_guard_verdict ") then call_at = i end
        if l:match("^%s+exec /usr/local/bin/harness%-supervisor opencode") then exec_at = i; break end
    end
end
T:arm("5 WIRED the prompted branch prints the verdict before the agent's exec",
    call_at ~= nil and exec_at ~= nil and call_at < exec_at, "call=" .. tostring(call_at) .. " exec=" .. tostring(exec_at))

T:finish()
