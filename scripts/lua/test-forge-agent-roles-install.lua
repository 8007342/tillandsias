-- @trace order:3001-mpym, spec:project-agent-roles
-- @env PATH HOME TMPDIR SystemRoot
--
-- test-forge-agent-roles-install.lua — agent_roles_install
-- (images/default/lib-common.sh) writes a project's agent roles into the
-- harness's own config at forge start, only behind the host-only flag
-- TILLANDSIAS_AGENT_ROLES, and never into the checkout. The real function, the
-- real facts helper and the real `tillandsias-plan roles render --write-to`.
--   1 OFF        no flag (and flag=0): the config is byte-for-byte unchanged, nothing printed
--   2 NO-FILE    flag on, a project with no roles file: unchanged
--   3 OPENCODE   flag on: the local role joins the config on the lemon-delegate model,
--                the image's agents stay, the cloud role is left out with a reason,
--                and the checkout is clean
--   4 CLAUDE     flag on: no cloud model is defined yet, so no file is written and
--                each role's reason is printed; the checkout is clean
--   5 NATIVE     a project agent of the same name keeps the role out
--   6 CALLED     both entrypoints call it after the openspec step
--
-- Usage: tillandsias-plan script run scripts/lua/test-forge-agent-roles-install.lua
-- Verdict: ok:forge-agent-roles-install:<n> arms | violation:forge-agent-roles-install:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("forge-agent-roles-install")
local PLAN = fixture.plan_binary()
if PLAN == "" then T:refuse("no-plan-binary") end
local SH = fixture.posix_shell()

-- The function alone, beside the helper, as the image lays them out.
local lib = fs.read("images/default/lib-common.sh")
local fn = lib:match("\n(agent_roles_install%(%) {\n.-\n}\n)")
if not fn then T:refuse("agent_roles_install not found in lib-common.sh") end
local kit = T:scratch("kit")
fs.mkdir(kit.rel .. "/lua")
fs.write(kit.rel .. "/fn.sh", fn)
fs.write(kit.rel .. "/run.sh", '. "${0%/*}/fn.sh" && agent_roles_install "$@"\n')
fs.write(kit.rel .. "/lua/forge-agent-roles-facts.lua", fs.read("images/default/lua/forge-agent-roles-facts.lua"))

local ROLES = [[
version: 1
roles:
  - name: prover
    purpose: "Proves one lemma."
    prompt: "Prove it."
    tier: cloud-small
    tools: [read, edit, shell]
    budget: { turns: 8 }
  - name: lemma-finder
    purpose: "Finds existing lemmas."
    prompt: "Return names. Never guess one."
    tier: local-small
    tools: [search, experts]
    budget: { turns: 4 }
]]
local OPENCODE = '{"model":"opencode/big-pickle","mcp":{"forge-plan":{}},"agent":'
    .. '{"lemon-delegate":{"model":"lemonade-router/delegate"},"lemon-coder":{"model":"lemonade-router/code"}}}'
local CLAUDE = '{"mcpServers":{"forge-plan":{}}}'

-- A checkout (a git repo, roles file committed) and a home with both configs.
local function world(tag, with_roles)
    local d = T:scratch(tag)
    fs.mkdir(d.rel .. "/src"); fs.mkdir(d.rel .. "/home")
    if with_roles then
        fs.mkdir(d.rel .. "/src/.tillandsias")
        fs.write(d.rel .. "/src/.tillandsias/agent-roles.yaml", ROLES)
    end
    fs.write(d.rel .. "/home/opencode.json", OPENCODE)
    fs.write(d.rel .. "/home/claude.json", CLAUDE)
    for _, argv in ipairs{ { "git", "init", "-q" }, { "git", "add", "-A" },
        { "git", "-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "seed" } } do
        argv.cwd = d.abs .. "/src"
        T:must(argv)
    end
    return d
end

local function install(d, harness, flag)
    local env = { PROJECT_DIR = d.abs .. "/src", HOME = d.abs .. "/home", TILLANDSIAS_PLAN_BIN = PLAN,
        TMPDIR = d.abs .. "/home" }
    if flag then env.TILLANDSIAS_AGENT_ROLES = flag end
    local cfg = harness == "opencode" and d.abs .. "/home/opencode.json" or d.abs .. "/home/claude.json"
    local target = harness == "opencode" and cfg or d.abs .. "/home/agents"
    local r = T:run{ SH, kit.abs .. "/run.sh", harness, cfg, target, env = env, env_unset = { "TILLANDSIAS_AGENT_ROLES" } }
    return r.code, (r.stdout or "") .. (r.stderr or "")
end

local function has(s, n) return (s or ""):find(n, 1, true) ~= nil end
local function clean(d)
    local r = T:run{ "git", "status", "--porcelain", cwd = d.abs .. "/src" }
    return r.code == 0 and (r.stdout or "") == ""
end

local d = world("off", true)
local rc1, o1 = install(d, "opencode", nil)
local rc2, o2 = install(d, "opencode", "0")
T:arm("1 OFF the config is unchanged and nothing is printed", rc1 == 0 and rc2 == 0 and o1 == "" and o2 == ""
    and fs.read(d.rel .. "/home/opencode.json") == OPENCODE and not fs.exists(d.rel .. "/home/agents"), o1 .. o2)

d = world("nofile", false)
local rc, o = install(d, "opencode", "1")
T:arm("2 NO-FILE no roles file, nothing written", rc == 0 and o == "" and fs.read(d.rel .. "/home/opencode.json") == OPENCODE, o)

d = world("opencode", true)
rc, o = install(d, "opencode", "1")
local ok, cfg = pcall(json.parse, fs.read(d.rel .. "/home/opencode.json"))
local a = ok and cfg.agent or {}
local finder = a["lemon-lemma-finder"] or {}
T:arm("3 OPENCODE the local role joins on lemon-delegate's model, the rest stays",
    rc == 0 and has(o, "ok:agent-roles:written:") and finder.model == "lemonade-router/delegate" and finder.steps == 4
        and a["lemon-coder"] and a["lemon-delegate"] and cfg.model == "opencode/big-pickle"
        and has(o, "note:agent-role:prover:unavailable:no-cloud-model") and clean(d),
    o .. " agents=" .. json.encode(a):sub(1, 300))

d = world("claude", true)
rc, o = install(d, "claude-code", "1")
T:arm("4 CLAUDE no cloud model yet: no file, each reason printed, checkout clean",
    rc == 0 and not fs.exists(d.rel .. "/home/agents/prover.md") and not fs.exists(d.rel .. "/home/agents/lemma-finder.md")
        and has(o, "note:agent-role:prover:unavailable:no-cloud-model")
        and has(o, "note:agent-role:lemma-finder:unavailable:no-local-model") and clean(d), o)

d = world("native", true)
fs.mkdir(d.rel .. "/src/.opencode"); fs.mkdir(d.rel .. "/src/.opencode/agent")
fs.write(d.rel .. "/src/.opencode/agent/lemma-finder.md", "their own\n")
rc, o = install(d, "opencode", "1")
ok, cfg = pcall(json.parse, fs.read(d.rel .. "/home/opencode.json"))
T:arm("5 NATIVE a project agent of the same name keeps the role out",
    rc == 0 and ok and not (cfg.agent or {})["lemon-lemma-finder"] and has(o, "note:agent-role:lemma-finder:unavailable:native-agent-has-this-name"), o)

local called = true
for _, e in ipairs{ "claude", "opencode" } do
    local text = fs.read("images/default/entrypoint-forge-" .. e .. ".sh")
    called = called and text:find("forge_step_done openspec%-init\n# 3001%-mpym[^\n]*\nagent_roles_install ") ~= nil
end
T:arm("6 CALLED both entrypoints call it after the openspec step", called)
T:finish()
