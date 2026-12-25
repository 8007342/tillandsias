#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH
-- @trace order:2720-b9aj, spec:default-image, spec:forge-environment-discoverability
--
-- test-mcp-config-overlay.lua — lib-common.sh's apply_{claude,antigravity,
-- copilot}_config_overlay after their jq merge moved to the `mcp-merge` mode of
-- images/default/lua/agent-config-seed.lua (through _apply_mcp_overlay), run
-- SIDE BY SIDE with the pre-port shell on the same files, each in its own
-- scratch HOME. The pre-port text is lib-common.sh at the parent of the commit
-- that added _apply_mcp_overlay (HEAD while that is still uncommitted).
--
--   1 PREMISE   the pre-port bodies fork jq and the ported ones fork none
--               (else the comparison is new against new)
--   2 PARITY    every overlay function x every input: same exit status, same
--               trace lines, the same three files afterwards (JSON compared
--               PARSED: the port writes keys in byte order where jq kept the
--               file's; anything else compared byte for byte). The inputs
--               include a nested server the merge must keep (jq `*` recurses)
--   3 NORUNNER  with no tillandsias-plan the overlay fails, writes nothing, and
--               says so (note:agent-config-seed:no-runner)
--   4 MUTANT    a one-level merge (no recursion) disagrees with the shell on
--               the nested case
--
-- jq is needed only for the pre-port side: without it 2 and 4 cannot run.
-- Usage: tillandsias-plan script run scripts/lua/test-mcp-config-overlay.lua
-- Verdict: ok:mcp-config-overlay:<n> arms | violation:... | skip:...

local fixture = require "common.fixture"
local world = require "common.agent_seed_world"
local T = fixture.new("mcp-config-overlay")
local SH = fixture.posix_shell()
SH = fixture.which(SH) or SH
local ROOT = fixture.repo_root()
local LIB, MOD = "images/default/lib-common.sh", "images/default/lua/agent-config-seed.lua"
local FNS = { "apply_claude_config_overlay", "apply_antigravity_config_overlay", "apply_copilot_config_overlay" }
local STUB = "trace_lifecycle() { printf 'trace:%s:%s\\n' \"$1\" \"$2\"; }\n"

local added = text.trim(T:run{ "git", "log", "-n", "1", "--format=%H", "-S_apply_mcp_overlay() {", "--", LIB, cwd = ROOT }.stdout or "")
local pre_ref = added ~= "" and (added .. "^") or "HEAD"
local pr = T:run{ "git", "show", pre_ref .. ":" .. LIB, cwd = ROOT }
if pr.code ~= 0 then T:skip("no-pre-port-lib:" .. pre_ref .. " (shallow clone?)") end
local PRE = pr.stdout

local function forks_jq(body)
    for _, l in ipairs(text.lines(body or "")) do
        if not l:match("^%s*#") then
            local s = "\n" .. l:gsub("%$%(", "\n"):gsub("[|;`]", "\n"):gsub("&&", "\n")
            for seg in s:gmatch("\n([^\n]*)") do
                if seg:match("^%s*[!%(%{]?%s*jq%f[^%w_%-]") then return true end
            end
        end
    end
    return false
end
local old_jq, new_bad = 0, {}
local NOW = fs.read(LIB)
for _, n in ipairs(FNS) do
    if forks_jq(world.cut(PRE, n)) then old_jq = old_jq + 1 end
end
for _, n in ipairs({ "_apply_mcp_overlay", FNS[1], FNS[2], FNS[3] }) do
    local b = world.cut(NOW, n)
    if not b or forks_jq(b) then new_bad[#new_bad + 1] = n end
end
T:arm("1 PREMISE pre-port " .. pre_ref .. " forks jq in all three; the port in none",
    old_jq == 3 and #new_bad == 0, "old_jq=" .. old_jq .. " new_bad=" .. table.concat(new_bad, ","))

local have_jq = fixture.which("jq") ~= nil
local OLD = world.build(T, FNS, { lib = PRE, wrappers = false, stub = STUB, plan = "" })
local NEW = world.build(T, { "_apply_mcp_overlay", FNS[1], FNS[2], FNS[3] }, { stub = STUB })
if NEW.plan == "" then T:skip("no-plan-binary") end

-- overlay (under .config-overlay/) and user file (under HOME) per function
local SLOTS = {
    { ov = "claude/mcp.json", user = ".claude.json" },
    { ov = "antigravity/mcp_config.json", user = ".gemini/config/mcp_config.json" },
    { ov = "copilot/mcp-config.json", user = ".copilot/mcp-config.json" },
}
local REAL = {}
for i, s in ipairs(SLOTS) do REAL[i] = fs.read("images/default/config-overlay/" .. s.ov) end

local function put(d, rel, c)
    local dir = rel:match("^(.*)/[^/]*$")
    if dir then fs.mkdir(d.rel .. "/" .. dir) end
    fs.write(d.rel .. "/" .. rel, c)
end

-- case = { user = <content or nil>, ov = <content, nil = the real overlay, false = none> }
local function run(W, fn, case, path_override)
    local d = T:scratch()
    for i, s in ipairs(SLOTS) do
        if case.user ~= nil then put(d, s.user, case.user) end
        local ov = case.ov
        if ov == nil then ov = REAL[i] end
        if ov ~= false then put(d, ".config-overlay/" .. s.ov, ov) end
    end
    local r = T:run{ SH, "-s", "--", W.lib, fn, cwd = d.abs, timeout_ms = 60000,
        env_unset = { "TILLANDSIAS_*", "CLAUDE_CONFIG_FILE", "AGY_MCP_CONFIG_FILE", "COPILOT_HOME" },
        env = { PATH = path_override or (W.bin .. ":" .. (env.get("PATH") or "/usr/bin:/bin")),
            FORGE_EXPERTS_BIN_DIR = d.abs .. "/nobin" },
        stdin = 'export HOME="$PWD" TILLANDSIAS_CONFIG_OVERLAY_ROOT="$PWD/.config-overlay"\n'
            .. '. "$1"\n"$2"\necho "rc=$?"\n' }
    local o = { out = r.stdout or "", err = r.stderr or "", files = {} }
    for _, s in ipairs(SLOTS) do
        o.files[s.user] = fs.exists(d.rel .. "/" .. s.user) and fs.read(d.rel .. "/" .. s.user) or nil
    end
    return o
end

local function deq(a, b)
    if type(a) ~= type(b) then return false end
    if type(a) ~= "table" then return a == b end
    if (getmetatable(a) == nil) ~= (getmetatable(b) == nil) then return false end
    for k, v in pairs(a) do if not deq(v, b[k]) then return false end end
    for k in pairs(b) do if a[k] == nil then return false end end
    return true
end
local function same_file(a, b)
    if a == b then return true end
    if a == nil or b == nil then return false end
    local oa, ja = pcall(json.parse, a)
    local ob, jb = pcall(json.parse, b)
    return oa and ob and deq(ja, jb)
end
local function same(o, n)
    if o.out ~= n.out then return false, "out old=[" .. o.out .. "] new=[" .. n.out .. "] err=" .. n.err end
    for _, s in ipairs(SLOTS) do
        if not same_file(o.files[s.user], n.files[s.user]) then
            return false, s.user .. " old=[" .. tostring(o.files[s.user]) .. "] new=[" .. tostring(n.files[s.user]) .. "]"
        end
    end
    return true
end

local NESTED = '{"oauthAccount": {"accountUuid": "keep-me"}, "z": [1, null], '
    .. '"mcpServers": {"forge-plan": {"command": "/old", "env": {"KEEP": "1"}}, "custom": {"command": "c"}}}\n'
local CASES = {
    { "absent", {} },
    { "empty", { user = "" } },
    { "not-json", { user = "nope\n" } },
    { "array", { user = "[1]\n" } },
    { "no-servers", { user = '{"a": 1}\n' } },
    { "servers-null", { user = '{"a": 1, "mcpServers": null}\n' } },
    { "servers-false", { user = '{"mcpServers": false}\n' } },
    { "servers-array", { user = '{"mcpServers": [1]}\n' } },
    { "servers-string", { user = '{"mcpServers": "x"}\n' } },
    { "nested", { user = NESTED } },
    { "overlay-missing", { user = '{"a": 1}\n', ov = false } },
    { "overlay-empty", { user = '{"a": 1}\n', ov = "" } },
    { "overlay-not-json", { user = '{"a": 1}\n', ov = "{oops" } },
    { "overlay-servers-array", { user = '{"a": 1}\n', ov = '{"mcpServers": []}\n' } },
    { "overlay-deep", { user = NESTED, ov = '{"mcpServers": {"forge-plan": {"env": {"NEW": "2"}, "args": ["x"]}}}\n' } },
}

local NESTED_CASE = CASES[#CASES][2]
if not have_jq then
    out.line("note:mcp-config-overlay:parity-skipped:no-jq (the pre-port side forks jq)")
else
    local bad, n, applied = {}, 0, 0
    for _, case in ipairs(CASES) do
        for _, fn in ipairs(FNS) do
            local o = run(OLD, fn, case[2])
            if o.out:find("MCP overlay applied", 1, true) then applied = applied + 1 end
            local ok, why = same(o, run(NEW, fn, case[2]))
            n = n + 1
            if not ok then bad[#bad + 1] = case[1] .. "/" .. fn .. ": " .. why end
        end
    end
    T:arm("2 PARITY " .. n .. " overlay x input runs agree with the pre-port shell",
        -- and the old side really merged (two failing worlds agree too):
        -- absent, empty, no-servers, null, false, nested, overlay-deep
        #bad == 0 and n == #CASES * #FNS and applied == 7 * #FNS,
        "applied=" .. applied .. " " .. table.concat(bad, " || "))
end

-- 3 NORUNNER: PATH with no tillandsias-plan at all (only the tools bash needs)
local NONE = world.build(T, { "_apply_mcp_overlay", FNS[1] }, { stub = STUB, plan = "" })
local bare = T:scratch("bare-bin")
for _, tool in ipairs({ "mkdir", "dirname", "mktemp", "chmod", "mv", "rm" }) do
    local p = fixture.which(tool)
    if p then T:must{ "ln", "-sf", p, bare.abs .. "/" .. tool } end
end
local KEEP = '{"keep": "me"}\n'
local nr = run(NONE, FNS[1], { user = KEEP }, NONE.bin .. ":" .. bare.abs)
T:arm("3 NORUNNER fails, writes nothing, names it", nr.out:find("rc=1", 1, true) ~= nil
    and nr.files[".claude.json"] == KEEP and nr.err:find("note:agent-config-seed:no-runner", 1, true) ~= nil,
    "out=" .. nr.out .. " err=" .. nr.err .. " file=" .. tostring(nr.files[".claude.json"]))

-- 4 MUTANT: merge one level only
if have_jq then
    local mut, k = fs.read(MOD):gsub(
        "if is_object%(a%[k%]%) and is_object%(v%) then merge%(a%[k%], v%) else a%[k%] = v end", "a[k] = v")
    local MUT = world.build(T, { "_apply_mcp_overlay", FNS[1] }, { stub = STUB })
    fs.write(MUT.dir.rel .. "/lua/agent-config-seed.lua", mut)
    local agree = same(run(OLD, FNS[1], NESTED_CASE), run(MUT, FNS[1], NESTED_CASE))
    T:arm("4 MUTANT a one-level merge is caught", k == 1 and not agree, "substitutions=" .. k)
else
    out.line("note:mcp-config-overlay:mutant-skipped:no-jq")
end

T:finish()
