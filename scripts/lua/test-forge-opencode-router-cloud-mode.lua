-- @env PATH
-- @trace order:2551-rclc, order:2554-acgr, spec:inference-policy-router
--
-- test-forge-opencode-router-cloud-mode.lua — the "Router Cloud + LemonadeLocal"
-- mode (FORGE-ROUTER-1, req 7c3e91a2) and the agent call graph (FORGE-ROUTER-3,
-- req e5a27c19), as the operator approved them on 2026-12-01.
--   1 PRIMARY   the overlay's "Router Cloud + LemonadeLocal" is a primary agent on
--               opencode/big-pickle whose task permission allows only cloud-* and
--               lemon-* subagents
--   2 CLOUD     cloud-big-pickle is a subagent on opencode/big-pickle that may
--               task only lemon-* (cloud may call local)
--   3 LOCAL     lemon-router is a subagent on lemonade-router/auto that may task
--               only lemon-* (siblings) and no agent named lemon-* allows cloud-*
--   4 DEPTH     subagent_depth is 3
--  10 CHAIN     modelled on OpenCode 1.19.6 tool/task.ts (a session at depth d
--               may spawn only while d < subagent_depth) plus each agent's
--               task rules: primary -> cloud -> local -> sibling local is
--               allowed; the sibling spawning again, and local -> cloud, are refused
--   5 SIGNEDOUT the helper, with no OpenAI login in `opencode auth list`, adds no
--               cloud agent and lists only opencode/big-pickle
--   6 SIGNEDIN  with an OpenAI login it adds the LATEST Luna, Terra, Sol, Astra
--               and their -fast variants from `opencode models openai`, each a
--               subagent that may task only lemon-*, and the primary may task them
--   7 NOCRED    the router and the helper name no credential source
--               (auth.json, OPENCODE_AUTH_CONTENT, *_API_KEY)
--   8 ROUTE     live: /v1/route (GET and POST) answers a pick without proxying;
--               with Lemonade unreachable the pick is a cloud agent (the newest Sol when
--               the cloud file lists one, else Big Pickle). Skipped (named, not
--               passed) when node is not on PATH.
--   9 WIRED     the OpenCode entrypoint runs opencode_cloud_agents_config after
--               the auth check; the image copies the helper
--
-- Usage: tillandsias-plan script run scripts/lua/test-forge-opencode-router-cloud-mode.lua
-- Verdict: ok:forge-opencode-router-cloud-mode:<n> arms | violation:forge-opencode-router-cloud-mode:<n>-failed

local NAME = "forge-opencode-router-cloud-mode"
local top = proc.run({ argv = { "git", "rev-parse", "--show-toplevel" }, timeout_ms = 30000 })
local ROOT = text.trim(top.stdout or "")
if top.code ~= 0 or ROOT == "" then verdict.could_not_run(NAME, "git rev-parse --show-toplevel did not answer") end
local PLAN = require("common.fixture").plan_binary()
if PLAN == nil or PLAN == "" then verdict.could_not_run(NAME, "no plan binary") end

local passed, failed, skipped = 0, {}, {}
local function arm(name, cond, got)
    if cond then passed = passed + 1; out.line("ok:   " .. name)
    else out.line("FAIL: " .. name .. " — got: " .. tostring(got)); failed[#failed + 1] = name end
end
local function rd(rel) local ok, s = pcall(fs.read, rel); return ok and s or nil end
local function task_of(a) return ((a or {}).permission or {}).task or {} end
local function only(t, allowed)
    if t["*"] ~= "deny" then return false end
    for k, v in pairs(t) do
        if k ~= "*" then
            if v ~= "allow" then return false end
            local hit = false
            for _, a in ipairs(allowed) do if k == a then hit = true end end
            if not hit then return false end
        end
    end
    for _, a in ipairs(allowed) do if t[a] ~= "allow" then return false end end
    return true
end

local OVERLAY = "images/default/config-overlay/opencode/config.json"
local overlay = rd(OVERLAY)
if not overlay then verdict.could_not_run(NAME, OVERLAY .. " unreadable") end
local ok, cfg = pcall(json.parse, overlay)
if not ok or type(cfg) ~= "table" then verdict.could_not_run(NAME, OVERLAY .. " is not JSON") end
local agents = cfg.agent or {}

local MODE = "Router Cloud + LemonadeLocal"
local prim = agents[MODE] or {}
arm("1 PRIMARY \"" .. MODE .. "\" on opencode/big-pickle, task only cloud-* and lemon-*",
    prim.mode == "primary" and prim.model == "opencode/big-pickle"
        and only(task_of(prim), { "cloud-*", "lemon-*" })
        and (prim.prompt or ""):find("/v1/route", 1, true) ~= nil,
    json.encode(prim))

local cbp = agents["cloud-big-pickle"] or {}
arm("2 CLOUD cloud-big-pickle subagent may task only lemon-*",
    cbp.mode == "subagent" and cbp.model == "opencode/big-pickle" and only(task_of(cbp), { "lemon-*" }),
    json.encode(cbp))

local lr = agents["lemon-router"] or {}
local bad3 = {}
for n, a in pairs(agents) do
    if n:sub(1, 6) == "lemon-" and task_of(a)["cloud-*"] ~= nil then bad3[#bad3 + 1] = n end
end
arm("3 LOCAL lemon-router subagent may task only lemon-*; no local agent may task cloud-*",
    lr.mode == "subagent" and lr.model == "lemonade-router/auto" and only(task_of(lr), { "lemon-*" }) and #bad3 == 0,
    json.encode(lr) .. " bad=" .. table.concat(bad3, ","))

arm("4 DEPTH subagent_depth is 3", cfg.subagent_depth == 3, tostring(cfg.subagent_depth))

-- 5/6 helper
local HELPER = "images/default/lua/opencode-cloud-agents.lua"
local REL = "target/plan-scratch/opencode-cloud-" .. tostring(time.now_ms())
local ABS = ROOT .. "/" .. REL
fs.mkdir(REL)
fs.write(REL .. "/cfg.json", overlay)
fs.write(REL .. "/auth-out.txt", "\27[0m┌  Credentials ~/.local/share/opencode/auth.json\n│\n●  Google \27[90mapi\n│\n└  1 credentials\n")
fs.write(REL .. "/auth-in.txt", "┌  Credentials\n│\n●  OpenAI \27[90moauth\n│\n●  Google api\n└  2 credentials\n")
fs.write(REL .. "/models.txt", table.concat({
    "openai/gpt-5.6-luna", "openai/gpt-5.6-luna-fast", "openai/gpt-5.6-terra", "openai/gpt-5.6-terra-fast",
    "openai/gpt-5.6-sol", "openai/gpt-5.6-sol-fast", "openai/gpt-6-astra", "openai/gpt-6-astra-fast",
    "openai/gpt-6-luna", "openai/gpt-6-luna-fast", "openai/gpt-6-sol", "openai/gpt-6-sol-fast",
    "openai/gpt-6.1-sol", "openai/gpt-6.1-sol-fast", "openai/gpt-6.1-terra", "openai/gpt-6.1-terra-fast",
    "openai/gpt-6.2-astra", "openai/gpt-6.2-astra-fast", "openai/gpt-6.2-sol", "openai/gpt-6.2-sol-fast",
    "openai/gpt-4.1", "openai/gpt-6.10-solar",
}, "\n") .. "\n")
local function helper(auth)
    local r = proc.run({ argv = { "env", "OPENCODE_CONFIG_FILE=" .. ABS .. "/cfg.json",
        "OPENCODE_AUTH_LIST_FILE=" .. ABS .. "/" .. auth, "OPENCODE_MODELS_FILE=" .. ABS .. "/models.txt",
        "OPENCODE_CLOUD_LIST_OUT=" .. ABS .. "/cloud-" .. auth,
        PLAN, "script", "run", "--helper", ROOT .. "/" .. HELPER }, timeout_ms = 60000 })
    local pok, c = pcall(json.parse, r.stdout or "")
    return (pok and type(c) == "table") and c or nil, r, rd(REL .. "/cloud-" .. auth) or ""
end
local c5, r5, l5 = helper("auth-out.txt")
local cloud5 = {}
for n in pairs((c5 or {}).agent or {}) do if n:sub(1, 6) == "cloud-" then cloud5[#cloud5 + 1] = n end end
arm("5 SIGNEDOUT no OpenAI login: only cloud-big-pickle; cloud list is opencode/big-pickle",
    c5 ~= nil and #cloud5 == 1 and cloud5[1] == "cloud-big-pickle" and text.trim(l5) == "opencode/big-pickle",
    "agents=" .. table.concat(cloud5, ",") .. " list=" .. l5 .. " out=" .. (r5.stdout or ""):sub(1, 200) .. (r5.stderr or ""))

local c6, r6, l6 = helper("auth-in.txt")
local want = { "gpt-6-luna", "gpt-6-luna-fast", "gpt-6.1-terra", "gpt-6.1-terra-fast",
    "gpt-6.2-sol", "gpt-6.2-sol-fast", "gpt-6.2-astra", "gpt-6.2-astra-fast" }
local a6 = (c6 or {}).agent or {}
local miss6, n6 = {}, 0
for _, id in ipairs(want) do
    local a = a6["cloud-" .. id] or {}
    if not (a.mode == "subagent" and a.model == "openai/" .. id and only(task_of(a), { "lemon-*" })) then miss6[#miss6 + 1] = id end
end
for n in pairs(a6) do if n:sub(1, 6) == "cloud-" then n6 = n6 + 1 end end
arm("6 SIGNEDIN latest Luna/Terra/Sol/Astra (+fast) added as cloud subagents; primary unchanged; list carries them",
    c6 ~= nil and #miss6 == 0 and n6 == #want + 1
        and only(task_of(a6[MODE]), { "cloud-*", "lemon-*" })
        and l6:find("openai/gpt-6.2-sol\n", 1, true) ~= nil and l6:find("opencode/big-pickle", 1, true) ~= nil
        and l6:find("gpt-5.6", 1, true) == nil and l6:find("solar", 1, true) == nil,
    "missing=" .. table.concat(miss6, ",") .. " n=" .. n6 .. " list=" .. l6 .. (r6.stderr or ""))

local ROUTER = "images/default/opencode-router.mjs"
local src = rd(ROUTER) or ""
local hsrc = rd(HELPER) or ""
local cred = false
for _, s in ipairs({ src, hsrc }) do
    if s:find("auth.json", 1, true) or s:find("OPENCODE_AUTH_CONTENT", 1, true) or s:find("_API_KEY", 1, true) then cred = true end
end
arm("7 NOCRED router and helper name no credential source", src ~= "" and hsrc ~= "" and not cred, "cred=" .. tostring(cred))

-- 8 live /v1/route
local node = proc.run({ argv = { "node", "--version" }, timeout_ms = 15000 })
if node.code ~= 0 or src == "" then
    skipped[#skipped + 1] = "8 ROUTE (node not on PATH or router absent)"
    out.line("skip: 8 ROUTE — node not on PATH or router absent")
else
    fs.write(REL .. "/cloud.txt", "opencode/big-pickle\nopenai/gpt-6.2-sol\n")
    local port = tostring(20000 + (time.now_ms() % 20000))
    fs.write(REL .. "/route.sh", table.concat({
        "#!/usr/bin/env bash",
        'router="$1"; port="$2"; cloud="$3"',
        'OPENCODE_ROUTER_CLOUD_FILE="$cloud" OPENCODE_ROUTER_PORT="$port" TILLANDSIAS_LEMONADE_URL=http://127.0.0.1:1/api/v1 node "$router" 2>/dev/null &',
        'pid=$!',
        'for i in $(seq 1 50); do curl -fsS -m 1 "http://127.0.0.1:$port/health" >/dev/null 2>&1 && break; sleep 0.1; done',
        'echo "GET:$(curl -sS -m 10 -w " HTTP%{http_code}" "http://127.0.0.1:$port/v1/route")"',
        'echo "POST:$(curl -sS -m 10 -w " HTTP%{http_code}" -H "content-type: application/json" -d \'{"messages":[{"role":"user","content":"hi"}]}\' "http://127.0.0.1:$port/v1/route")"',
        'kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null; exit 0',
    }, "\n") .. "\n")
    local r8 = proc.run({ argv = { require("common.fixture").posix_shell(), ABS .. "/route.sh", ROOT .. "/" .. ROUTER, port, ABS .. "/cloud.txt" }, timeout_ms = 60000 })
    local o = r8.stdout or ""
    local g = o:match("GET:([^\n]*)") or ""
    local p = o:match("POST:([^\n]*)") or ""
    arm("8 ROUTE live: GET and POST /v1/route answer a pick; Lemonade down -> cloud pick (newest Sol when signed in), list offered",
        g:find("HTTP200", 1, true) ~= nil and p:find("HTTP200", 1, true) ~= nil
            and p:find('"agent":"cloud-gpt-6.2-sol"', 1, true) ~= nil and p:find('"target":"cloud"', 1, true) ~= nil
            and p:find("openai/gpt-6.2-sol", 1, true) ~= nil and p:find("chat.completion", 1, true) == nil,
        o .. (r8.stderr or ""))
end

-- 9 wired
local ep = rd("images/default/entrypoint-forge-opencode.sh") or ""
local s_auth = ep:find("\nopencode_actual_auth_ok", 1, true)
local s_cloud = ep:find("\nopencode_cloud_agents_config", 1, true)
local lib = rd("images/default/lib-local-models.sh") or ""
local cf = rd("images/default/Containerfile") or ""
arm("9 WIRED entrypoint runs opencode_cloud_agents_config after the auth check; image ships the helper",
    s_auth and s_cloud and s_cloud > s_auth and lib:find("opencode_cloud_agents_config()", 1, true) ~= nil
        and (cf:find("lua/", 1, true) ~= nil),
    tostring(s_auth) .. "/" .. tostring(s_cloud))

-- 10 chain: walk a call path the way OpenCode 1.19.6 judges it
local function glob_ok(rules, target)
    local verdict_ = rules["*"]
    for pat, v in pairs(rules) do
        if pat ~= "*" and target:sub(1, #pat - 1) == pat:sub(1, -2) then verdict_ = v end
    end
    return verdict_ == "allow"
end
local function path_ok(c, path)
    local depth = cfg.subagent_depth or 1
    for i = 1, #path - 1 do
        local caller = (c.agent or {})[path[i]] or {}
        if (i - 1) >= depth then return false end
        if not glob_ok(task_of(caller), path[i + 1]) then return false end
    end
    return true
end
local cc = c6 or cfg
arm("10 CHAIN primary -> cloud -> local -> sibling allowed; deeper or local -> cloud refused",
    path_ok(cc, { MODE, "cloud-gpt-6.2-sol", "lemon-router", "lemon-router" })
        and path_ok(cc, { MODE, "cloud-big-pickle", "lemon-router", "lemon-router" })
        and not path_ok(cc, { MODE, "cloud-big-pickle", "lemon-router", "lemon-router", "lemon-router" })
        and not path_ok(cc, { MODE, "lemon-router", "cloud-big-pickle" })
        and not path_ok(cc, { MODE, "cloud-big-pickle", "cloud-gpt-6.2-sol" }),
    "subagent_depth=" .. tostring(cfg.subagent_depth))

proc.run({ argv = { "rm", "-rf", ABS } })
if #failed > 0 then verdict.emit("violation:" .. NAME .. ":" .. #failed .. "-failed", 1) end
verdict.emit("ok:" .. NAME .. ":" .. passed .. " arms" .. (#skipped > 0 and (" (skipped: " .. table.concat(skipped, "; ") .. ")") or ""), 0)
