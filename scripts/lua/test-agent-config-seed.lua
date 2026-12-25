#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH
-- @trace order:2719-rjry, spec:default-image
--
-- test-agent-config-seed.lua — lib-common.sh's seed_* functions after their
-- jq/sed/grep/tail bodies moved to images/default/lua/agent-config-seed.lua,
-- run SIDE BY SIDE with the pre-port shell on the same files, each in its own
-- scratch HOME. The pre-port text is lib-common.sh at the parent of the commit
-- that added the module (HEAD while the module is still uncommitted).
--
--   1 PREMISE   the pre-port world is the jq one and the new world forks none
--               of jq/sed/grep/tail (else the comparison is new against new)
--   2 PARITY    every seed x every input: same exit status, same trace lines,
--               the same file afterwards (JSON compared PARSED: the port writes
--               keys in byte order where jq kept the file's; anything else,
--               and every untouched file, compared byte for byte)
--   3 NORUNNER  with no tillandsias-plan the seeds fail, write nothing, and
--               say so (note:agent-config-seed:no-runner)
--   4 MUTANT    a module that tests the bypass key by TRUTHINESS (jq's //)
--               instead of presence disagrees with the shell on an explicit
--               false
--
-- jq is needed only for the pre-port side: without it 2 and 4 cannot run.
-- Usage: tillandsias-plan script run scripts/lua/test-agent-config-seed.lua
-- Verdict: ok:agent-config-seed:<n> arms | violation:... | skip:...

local fixture = require "common.fixture"
local world = require "common.agent_seed_world"
local T = fixture.new("agent-config-seed")
local SH = fixture.posix_shell()
-- absolute: the NORUNNER arm runs with a PATH that holds no shell
SH = fixture.which(SH) or SH
local ROOT = fixture.repo_root()
local LIB, MOD = "images/default/lib-common.sh", "images/default/lua/agent-config-seed.lua"
local SEEDS = {
    "seed_claude_first_run_defaults", "seed_claude_bypass_consent", "seed_claude_pretooluse_hook",
    "seed_claude_worktree_base_head", "seed_claude_project_trust", "seed_codex_project_trust",
    "seed_agy_workspace_trust",
}
local STUB = "trace_lifecycle() { printf 'trace:%s:%s\\n' \"$1\" \"$2\"; }\n"

-- the pre-port lib text
local added = text.trim(T:run{ "git", "log", "-n", "1", "--format=%H", "--diff-filter=A", "--", MOD, cwd = ROOT }.stdout or "")
local pre_ref = added ~= "" and (added .. "^") or "HEAD"
local pr = T:run{ "git", "show", pre_ref .. ":" .. LIB, cwd = ROOT }
if pr.code ~= 0 then T:skip("no-pre-port-lib:" .. pre_ref .. " (shallow clone?)") end
local PRE = pr.stdout

local function forks(body)
    for _, l in ipairs(text.lines(body)) do
        if not l:match("^%s*#") then
            local s = "\n" .. l:gsub("%$%(", "\n"):gsub("[|;`]", "\n"):gsub("&&", "\n")
            for seg in s:gmatch("\n([^\n]*)") do
                local w = seg:match("^%s*[!%(%{]?%s*([%w_%-]+)")
                if w == "jq" or w == "sed" or w == "grep" or w == "tail" then return w end
            end
        end
    end
    return nil
end
local old_jq, new_forks = 0, {}
for _, n in ipairs(SEEDS) do
    local o, nw = world.cut(PRE, n), world.cut(fs.read(LIB), n)
    if o and forks(o) == "jq" then old_jq = old_jq + 1 end
    if not o and n == "seed_claude_worktree_base_head" then old_jq = old_jq + 1 end
    local f = nw and forks(nw)
    if not nw or f then new_forks[#new_forks + 1] = n .. "=" .. tostring(f or "absent") end
end
-- every pre-port seed but codex's (sed/grep/tail) forked jq
local codex_old = world.cut(PRE, "seed_codex_project_trust")
T:arm("1 PREMISE pre-port " .. pre_ref .. " is the jq world; the port forks none",
    old_jq >= 6 and codex_old ~= nil and forks(codex_old) ~= nil and #new_forks == 0,
    "old_jq=" .. old_jq .. " new_forks=" .. table.concat(new_forks, ","))

local have_jq = fixture.which("jq") ~= nil
local OLD = world.build(T, SEEDS, { lib = PRE, wrappers = false, stub = STUB, plan = "" })
local NEW = world.build(T, SEEDS, { stub = STUB })
if NEW.plan == "" then T:skip("no-plan-binary") end

-- One seed in one HOME. files: { [rel] = content }. Returns the outcome.
local OVERLAY_REL = ".config-overlay/claude/settings.json"
local OVERLAY = fs.read("images/default/config-overlay/claude/settings.json")
local WATCH = { ".claude.json", ".claude/settings.json", ".codex/config.toml", ".gemini/antigravity-cli/settings.json" }
local function run(W, fn, files, path_override)
    local d = T:scratch()
    for rel, c in pairs(files or {}) do
        local dir = rel:match("^(.*)/[^/]*$")
        if dir then fs.mkdir(d.rel .. "/" .. dir) end
        fs.write(d.rel .. "/" .. rel, c)
    end
    fs.mkdir(d.rel .. "/.config-overlay/claude")
    if not (files and files[OVERLAY_REL]) then fs.write(d.rel .. "/" .. OVERLAY_REL, OVERLAY) end
    local r = T:run{ SH, "-s", "--", W.lib, fn, d.abs .. "/src/demo/", cwd = d.abs, timeout_ms = 60000,
        env_unset = { "TILLANDSIAS_*", "CLAUDE_CONFIG_FILE", "CLAUDE_SETTINGS_FILE", "AGY_SETTINGS_FILE", "CODEX_HOME" },
        env = { PATH = path_override or (W.bin .. ":" .. (env.get("PATH") or "/usr/bin:/bin")),
            FORGE_EXPERTS_BIN_DIR = d.abs .. "/nobin" },
        stdin = 'export HOME="$PWD" TILLANDSIAS_HOST_KIND=forge TILLANDSIAS_CONFIG_OVERLAY_ROOT="$PWD/.config-overlay"\n'
            .. '. "$1"\n"$2" "$3"\necho "rc=$?"\n' }
    local o = { out = r.stdout or "", err = r.stderr or "", files = {} }
    for _, rel in ipairs(WATCH) do
        o.files[rel] = fs.exists(d.rel .. "/" .. rel) and fs.read(d.rel .. "/" .. rel) or nil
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
    for _, rel in ipairs(WATCH) do
        if not same_file(o.files[rel], n.files[rel]) then
            return false, rel .. " old=[" .. tostring(o.files[rel]) .. "] new=[" .. tostring(n.files[rel]) .. "]"
        end
    end
    return true
end

local P = "/elsewhere/project"
local CASES = {
    { "absent", {} },
    { "empty", { [".claude.json"] = "", [".claude/settings.json"] = "", [".codex/config.toml"] = "", [".gemini/antigravity-cli/settings.json"] = "" } },
    { "not-json", { [".claude.json"] = "not json\n", [".claude/settings.json"] = "{oops\n", [".gemini/antigravity-cli/settings.json"] = "nope" } },
    { "array", { [".claude.json"] = "[1,2]\n", [".claude/settings.json"] = "[]\n", [".gemini/antigravity-cli/settings.json"] = "[\"x\"]\n" } },
    { "falsy", {
        [".claude.json"] = '{"theme": false, "hasCompletedOnboarding": null, "bypassPermissionsModeAccepted": false, "projects": {"' .. P .. '": {"x": 1}}}\n',
        [".claude/settings.json"] = '{"skipDangerousModePermissionPrompt": false, "worktree": {"baseRef": null, "other": 2}}\n',
        [".gemini/antigravity-cli/settings.json"] = '{"approvalMode": null, "trustedWorkspaces": "not-a-list", "keep": {}}\n',
    } },
    { "kept", {
        [".claude.json"] = '{"theme": "light", "hasCompletedOnboarding": false, "bypassPermissionsModeAccepted": true, "n": 1.5, "e": [], "z": {}}\n',
        [".claude/settings.json"] = '{"worktree": {"baseRef": "fresh"}, "hooks": {"PreToolUse": [{"matcher": "Bash", "hooks": [{"type": "command", "command": "/usr/local/lib/tillandsias/bash-policy-hook"}]}]}}\n',
        [".codex/config.toml"] = '[mcp_servers.x]\ncommand = "y"',
        [".gemini/antigravity-cli/settings.json"] = '{"approvalMode": "manual", "trustedWorkspaces": ["/other"]}\n',
    } },
    { "legacy-hook", {
        [".claude/settings.json"] = '{"hooks": {"PostToolUse": [], "PreToolUse": [{"matcher": "Bash", "hooks": [{"type": "command", "command": "tillandsias-plan policy classify-bash --hook"}]}, {"matcher": "Edit", "hooks": [{"type": "command", "command": "/x"}]}]}}\n',
        [".codex/config.toml"] = '[projects."' .. P .. '"]\ntrust_level = "untrusted"\n',
    } },
    { "bad-overlay", { [OVERLAY_REL] = '{"hooks": {}}\n', [".claude/settings.json"] = '{"a": 1}\n' } },
    { "worktree-string", { [".claude/settings.json"] = '{"worktree": "head"}\n' } },
}

if not have_jq then
    out.line("note:agent-config-seed:parity-skipped:no-jq (the pre-port side forks jq)")
else
    local bad = {}
    local n = 0
    for _, case in ipairs(CASES) do
        for _, fn in ipairs(SEEDS) do
            -- each run has its own HOME, and the project key is a path under
            -- it: compare with each side's HOME replaced by <H>
            local function strip(x)
                local y = { out = (x.out:gsub("/[^\n\"]-/target/plan%-scratch/[^/\n\"]+/", "<H>/")), err = x.err, files = {} }
                for k, v in pairs(x.files) do y.files[k] = (v:gsub("/[^\"\n]-/target/plan%-scratch/[^/\"\n]+/", "<H>/")) end
                return y
            end
            local o = strip(run(OLD, fn, case[2]))
            local nw = strip(run(NEW, fn, case[2]))
            local ok, why = same(o, nw)
            n = n + 1
            if not ok then bad[#bad + 1] = case[1] .. "/" .. fn .. ": " .. why end
        end
    end
    T:arm("2 PARITY " .. n .. " seed x input runs agree with the pre-port shell", #bad == 0 and n == #CASES * #SEEDS,
        table.concat(bad, " || "))
end

-- 3 NORUNNER: PATH with no tillandsias-plan at all (only the tools bash needs)
local NONE = world.build(T, SEEDS, { stub = STUB, plan = "" })
local bare = T:scratch("bare-bin")
for _, tool in ipairs({ "mkdir", "dirname", "mktemp", "chmod", "mv", "rm" }) do
    local p = fixture.which(tool)
    if p then T:must{ "ln", "-sf", p, bare.abs .. "/" .. tool } end
end
local KEEP = '{"keep": "me"}\n'
local nr = run(NONE, "seed_claude_first_run_defaults", { [".claude.json"] = KEEP }, NONE.bin .. ":" .. bare.abs)
T:arm("3 NORUNNER fails, writes nothing, names it", nr.out:find("rc=1", 1, true) ~= nil
    and nr.files[".claude.json"] == KEEP and nr.err:find("note:agent-config-seed:no-runner", 1, true) ~= nil,
    "out=" .. nr.out .. " err=" .. nr.err .. " file=" .. tostring(nr.files[".claude.json"]))

-- 4 MUTANT
if have_jq then
    local src = fs.read(MOD)
    local mut, k = src:gsub("if d%[arg%[2%]%] == nil then", "if not present(d[arg[2]]) then")
    local MUT = world.build(T, SEEDS, { stub = STUB })
    fs.write(MUT.dir.rel .. "/lua/agent-config-seed.lua", mut)
    local case = { [".claude.json"] = '{"bypassPermissionsModeAccepted": false}\n' }
    local o = run(OLD, "seed_claude_bypass_consent", case)
    local m = run(MUT, "seed_claude_bypass_consent", case)
    local agree = same(o, m)
    T:arm("4 MUTANT truthiness instead of presence is caught", k == 1 and not agree, "substitutions=" .. k)
else
    out.line("note:agent-config-seed:mutant-skipped:no-jq")
end

T:finish()
