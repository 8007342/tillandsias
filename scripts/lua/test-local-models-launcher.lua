#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH
-- @trace order:2573-lmlb, spec:simplified-tray-ux, spec:default-image
--
-- test-local-models-launcher.lua — the "Local Models" launcher (operator
-- direction 2026-12-04): OpenCode on the host's Lemonade models, auto-approve
-- on (--auto, the other harnesses' "yolo"), the local router as its default
-- agent. Reads the source and runs the REAL lane functions in
-- images/default/lib-local-models.sh and lua/local-models.lua, with no network:
--   1 MENU        host-shell, the Linux tray and the Windows tray carry an entry
--                 labelled exactly "Local Models" (agent.local-models / .local-models)
--   2 LAUNCH      headless maps --local-models to its own entrypoint; the PTY
--                 maps the agent to --local-models
--   3 IMAGE       entrypoint-forge-local-models.sh exists, sets the lane and runs
--                 the OpenCode entrypoint; the Containerfile copies it; the
--                 OpenCode entrypoint passes --auto in that lane
--   4 DEFAULT     local-models.lua default-agent sets default_agent to
--                 "Router LemonadeLocal" and keeps the rest of the config
--   5 LINUX-URL   no relay and no URL: the lane uses http://inference:13305/api/v1
--   6 WIN-REASON  relay transport, Lemonade unreachable: ONE note: line saying
--                 Lemonade is not reachable, no CPU fallback, the URL unchanged
--   7 LINUX-FB    no relay, Lemonade unreachable, the forge's ollama answers:
--                 the lane falls back to it and the note says so
-- Red before 2573-lmlb: every arm fails.
--
-- Usage: tillandsias-plan script run scripts/lua/test-local-models-launcher.lua
-- Verdict: ok:local-models-launcher:7 arms | violation:local-models-launcher:<n>-failed

local NAME = "local-models-launcher"
local top = proc.run({ argv = { "git", "rev-parse", "--show-toplevel" }, timeout_ms = 30000 })
local ROOT = text.trim(top.stdout or "")
if top.code ~= 0 or ROOT == "" then verdict.could_not_run(NAME, "git rev-parse --show-toplevel did not answer") end
local PLAN = require("common.fixture").plan_binary()
if PLAN == nil or PLAN == "" then verdict.could_not_run(NAME, "no plan binary to run lua/local-models.lua with") end
local SH = require("common.fixture").posix_shell()
local LIB = ROOT .. "/images/default/lib-local-models.sh"
local LUA = ROOT .. "/images/default/lua/local-models.lua"

local REL = "target/plan-scratch/local-models-launcher-" .. tostring(time.now_ms())
local ABS = ROOT .. "/" .. REL
local passed, failed = 0, {}
local function arm(name, cond, got)
    if cond then passed = passed + 1; out.line("ok:   " .. name)
    else out.line("FAIL: " .. name .. " — got: " .. tostring(got)); failed[#failed + 1] = name end
end
local function rd(rel) local ok, s = pcall(fs.read, rel); return ok and s or "" end
local function has_all(src, needles)
    local miss = {}
    for _, n in ipairs(needles) do if not src:find(n, 1, true) then miss[#miss + 1] = n end end
    return #miss == 0, table.concat(miss, " | ")
end

-- 1 menu
local ms = rd("crates/tillandsias-host-shell/src/menu_state.rs")
local ma = rd("crates/tillandsias-host-shell/src/menu_action.rs")
local tray = rd("crates/tillandsias-headless/src/tray/mod.rs")
local ni = rd("crates/tillandsias-windows-tray/src/notify_icon.rs")
local ok1a, m1a = has_all(ms, { 'AGENT_LOCAL_MODELS: &str = "agent.local-models"', 'VERB_LOCAL_MODELS: &str = "local-models"',
    '(ids::VERB_LOCAL_MODELS, "\\u{1F34B} Local Models")', 'SelectedAgent::LocalModels => "Local Models"' })
local ok1b, m1b = has_all(ma, { '.local-models', "SelectedAgent::LocalModels" })
local ok1c, m1c = has_all(tray, { 'LeafAction::LocalModels => "\\u{1F34B} Local Models"', '"local-models" =>' })
local ok1d, m1d = has_all(ni, { "SelectedAgent::LocalModels" })
arm('1 MENU every tray has an entry labelled "Local Models" (🍋 on the Linux tray)', ok1a and ok1b and ok1c and ok1d,
    table.concat({ m1a, m1b, m1c, m1d }, " ; "))

-- 2 launch
local main = rd("crates/tillandsias-headless/src/main.rs")
local pty = rd("crates/tillandsias-host-shell/src/pty/mod.rs")
local ok2a, m2a = has_all(main, { '("--local-models", ForgeAgentMode::LocalModels)',
    '"/usr/local/bin/entrypoint-forge-local-models.sh"', '"--local-models",' })
local ok2b, m2b = has_all(pty, { 'SelectedAgent::LocalModels => "--local-models"' })
arm("2 LAUNCH --local-models selects its own entrypoint; the PTY passes it", ok2a and ok2b, m2a .. " ; " .. m2b)

-- 3 image
local ep = rd("images/default/entrypoint-forge-local-models.sh")
local cf = rd("images/default/Containerfile")
local oc = rd("images/default/entrypoint-forge-opencode.sh")
local ok3a, m3a = has_all(ep, { "TILLANDSIAS_OPENCODE_LANE=local-models", "/usr/local/bin/entrypoint-forge-opencode.sh" })
local ok3b, m3b = has_all(cf, { "COPY entrypoint-forge-local-models.sh /usr/local/bin/entrypoint-forge-local-models.sh" })
local ok3c, m3c = has_all(oc, { "local_models_lane_prepare", "local_models_default_agent", "--auto" })
arm("3 IMAGE the lane's entrypoint ships and runs OpenCode with --auto and the router default", ok3a and ok3b and ok3c,
    m3a .. " ; " .. m3b .. " ; " .. m3c)

fs.mkdir(REL)
fs.write(REL .. "/oc.json", json.encode({ ["$schema"] = "https://opencode.ai/config.json", default_agent = "build", permission = "allow" }))
fs.write(REL .. "/ollama.json", json.encode({ object = "list", data = { { id = "qwen2.5:0.5b", object = "model" } } }))
fs.write(REL .. "/drive.sh", table.concat({
    "#!/usr/bin/env bash",
    'lib="$1"; mode="$2"; shift 2',
    '. "$lib"',
    'case "$mode" in',
    '    (prepare) local_models_lane_prepare; echo "state=${LOCAL_MODELS_STATE:-}"; echo "url=${TILLANDSIAS_LEMONADE_URL:-}" ;;',
    '    (default) local_models_default_agent "$@" ;;',
    'esac',
}, "\n") .. "\n")
local function run(mode, args, env)
    local argv = { "env", "-u", "TILLANDSIAS_LEMONADE_URL", "-u", "TILLANDSIAS_LEMONADE_TRANSPORT", "TILLANDSIAS_PLAN_BIN=" .. PLAN,
        "TILLANDSIAS_LOCAL_FALLBACK_URL=http://127.0.0.1:1/v1", "TILLANDSIAS_LOCAL_MODELS_PROBE_TIMEOUT=2" }
    for _, e in ipairs(env or {}) do argv[#argv + 1] = e end
    for _, a in ipairs({ SH, ABS .. "/drive.sh", LIB, mode }) do argv[#argv + 1] = a end
    for _, a in ipairs(args or {}) do argv[#argv + 1] = a end
    return proc.run({ argv = argv, timeout_ms = 60000 })
end
local function notes(s)
    local n = {}
    for l in ((s or "") .. "\n"):gmatch("([^\n]*)\n") do
        if l:match("^note:local%-models:") then n[#n + 1] = l end
    end
    return n
end

-- 4 default agent
local r4 = run("default", { ABS .. "/oc.json" })
local okj, cfg = pcall(json.parse, rd(REL .. "/oc.json"))
if not okj or type(cfg) ~= "table" then cfg = {} end
arm('4 DEFAULT default_agent is "Router LemonadeLocal", the rest kept',
    r4.code == 0 and cfg.default_agent == "Router LemonadeLocal" and cfg.permission == "allow",
    "code=" .. tostring(r4.code) .. " " .. json.encode(cfg) .. " out=" .. (r4.stdout or "") .. (r4.stderr or ""))

-- 5 linux default URL (the probe fails offline; only the chosen URL matters,
-- and the closed fallback leaves it in place)
local r5 = run("prepare", {}, { "TILLANDSIAS_LOCAL_MODELS_LINUX_URL=http://127.0.0.1:1/api/v1" })
local r5b = rd("images/default/lib-local-models.sh")
arm("5 LINUX-URL no relay and no URL: the lane picks the Linux inference URL (default inference:13305)",
    (r5.stdout or ""):find("url=http://127.0.0.1:1/api/v1", 1, true) ~= nil
        and r5b:find('LOCAL_MODELS_LINUX_DEFAULT_URL="http://inference:13305/api/v1"', 1, true) ~= nil,
    "out=" .. (r5.stdout or "") .. " err=" .. (r5.stderr or ""))

-- 6 windows: relay transport, unreachable, a fallback that WOULD answer
local r6 = run("prepare", {}, { "TILLANDSIAS_LEMONADE_TRANSPORT=relay", "TILLANDSIAS_LEMONADE_URL=http://127.0.0.1:1/api/v1",
    "LOCAL_MODELS_FALLBACK_ANSWER=" .. ABS .. "/ollama.json" })
local n6 = notes(r6.stdout)
arm("6 WIN-REASON one note: saying Lemonade is not reachable, no CPU fallback, URL unchanged",
    r6.code == 0 and #n6 == 1 and n6[1]:find("lemonade-not-reachable", 1, true) ~= nil
        and (r6.stdout or ""):find("state=none", 1, true) ~= nil
        and (r6.stdout or ""):find("url=http://127.0.0.1:1/api/v1", 1, true) ~= nil,
    "out=" .. (r6.stdout or "") .. " err=" .. (r6.stderr or ""))

-- 7 linux fallback
local r7 = run("prepare", {}, { "TILLANDSIAS_LEMONADE_URL=http://127.0.0.1:1/api/v1",
    "TILLANDSIAS_LOCAL_FALLBACK_URL=http://inference.test:11434/v1", "LOCAL_MODELS_FALLBACK_ANSWER=" .. ABS .. "/ollama.json" })
local n7 = notes(r7.stdout)
arm("7 LINUX-FB unreachable Lemonade, ollama answers: the lane uses it and says so",
    r7.code == 0 and #n7 == 1 and n7[1]:find("CPU ollama", 1, true) ~= nil
        and (r7.stdout or ""):find("state=fallback", 1, true) ~= nil
        and (r7.stdout or ""):find("url=http://inference.test:11434/v1", 1, true) ~= nil,
    "out=" .. (r7.stdout or "") .. " err=" .. (r7.stderr or ""))

proc.run({ argv = { "rm", "-rf", ABS } })
if #failed > 0 then verdict.emit("violation:" .. NAME .. ":" .. #failed .. "-failed", 1) end
verdict.emit("ok:" .. NAME .. ":" .. passed .. " arms", 0)
