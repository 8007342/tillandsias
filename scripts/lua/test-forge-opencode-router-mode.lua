-- @env PATH
-- @trace order:2550-lrtr, spec:inference-policy-router
--
-- test-forge-opencode-router-mode.lua — every forge ships the local OpenCode
-- router (FORGE-ROUTER-1, req 7c3e91a2) and the "Router LemonadeLocal" mode,
-- and the mode fails SOFT: it is always listed, and when Lemonade cannot be
-- reached it answers with why instead of vanishing.
--   1 OVERLAY   config.json carries provider lemonade-router (openai-compatible,
--               http://127.0.0.1:13306/v1, model auto) and the primary agent
--               "Router LemonadeLocal" on lemonade-router/auto, statically
--               (not added by a probe), with Build/Plan defaults untouched
--   2 ROUTER    images/default/opencode-router.mjs binds 127.0.0.1 only, takes
--               its upstream from TILLANDSIAS_LEMONADE_URL, serves /health, and
--               names no model-download path
--   3 IMAGE     the Containerfile COPYs the router into the image
--   4 WIRED     the OpenCode entrypoint starts the router after the overlay
--   5 UNAVAIL   probe-gated local agents absent: the router mode is still in
--               the config (lemonade_opencode_config leaves it in place)
--   6 FAILSOFT  live: node runs the router against an unreachable Lemonade;
--               /health answers, and a chat completion (plain and streamed)
--               is a 200 whose text says Lemonade is unreachable. Skipped
--               (named, not passed) when node is not on PATH.
--
-- Usage: tillandsias-plan script run scripts/lua/test-forge-opencode-router-mode.lua
-- Verdict: ok:forge-opencode-router-mode:<n> arms | violation:forge-opencode-router-mode:<n>-failed

local NAME = "forge-opencode-router-mode"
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

local OVERLAY = "images/default/config-overlay/opencode/config.json"
local overlay = rd(OVERLAY)
if not overlay then verdict.could_not_run(NAME, OVERLAY .. " unreadable") end
local ok, cfg = pcall(json.parse, overlay)
if not ok or type(cfg) ~= "table" then verdict.could_not_run(NAME, OVERLAY .. " is not JSON") end

-- 1 overlay
local prov = (cfg.provider or {})["lemonade-router"] or {}
local agent = (cfg.agent or {})["Router LemonadeLocal"] or {}
arm("1 OVERLAY lemonade-router provider (auto) + primary agent \"Router LemonadeLocal\", defaults kept",
    prov.npm == "@ai-sdk/openai-compatible" and (prov.options or {}).baseURL == "http://127.0.0.1:13306/v1"
        and (prov.models or {}).auto ~= nil
        and agent.mode == "primary" and agent.model == "lemonade-router/auto"
        and cfg.default_agent == "build" and cfg.model == "opencode/big-pickle",
    "provider=" .. json.encode(prov) .. " agent=" .. json.encode(agent))

-- 2 router source
local ROUTER = "images/default/opencode-router.mjs"
local src = rd(ROUTER) or ""
arm("2 ROUTER loopback-only, upstream from TILLANDSIAS_LEMONADE_URL, /health, no download path",
    src ~= "" and src:find('"127.0.0.1"', 1, true) ~= nil and src:find("0.0.0.0", 1, true) == nil
        and src:find("TILLANDSIAS_LEMONADE_URL", 1, true) ~= nil and src:find("/health", 1, true) ~= nil
        and src:find("13306", 1, true) ~= nil
        and src:find("/pull", 1, true) == nil and src:find("/install", 1, true) == nil,
    ROUTER .. " bytes=" .. #src)

-- 3 image
local cf = rd("images/default/Containerfile") or ""
arm("3 IMAGE Containerfile copies the router",
    cf:find("COPY opencode-router.mjs /usr/local/lib/tillandsias/opencode-router.mjs", 1, true) ~= nil, "no COPY line")

-- 4 wired
local ep = rd("images/default/entrypoint-forge-opencode.sh") or ""
local s_ovl = ep:find("\napply_opencode_config_overlay", 1, true)
local s_rt = ep:find("\nopencode_router_start", 1, true)
local lib = rd("images/default/lib-local-models.sh") or ""
arm("4 WIRED entrypoint starts the router after the overlay; lib defines it",
    s_ovl and s_rt and s_rt > s_ovl and lib:find("opencode_router_start()", 1, true) ~= nil,
    tostring(s_ovl) .. "/" .. tostring(s_rt))

-- 5 the probe-gated generator leaves the mode alone when Lemonade is down
local REL = "target/plan-scratch/opencode-router-" .. tostring(time.now_ms())
local ABS = ROOT .. "/" .. REL
fs.mkdir(REL)
fs.write(REL .. "/cfg.json", overlay)
fs.write(REL .. "/drive.sh", table.concat({
    "#!/usr/bin/env bash",
    'lib="$1"; shift',
    '. "$lib"',
    'lemonade_opencode_config "$@"',
}, "\n") .. "\n")
local r5 = proc.run({ argv = { "env", "TILLANDSIAS_LEMONADE_URL=http://127.0.0.1:1/api/v1", "TILLANDSIAS_PLAN_BIN=" .. PLAN,
    "bash", ABS .. "/drive.sh", ROOT .. "/images/default/lib-local-models.sh", ABS .. "/cfg.json" }, timeout_ms = 60000 })
local c5 = rd(REL .. "/cfg.json") or ""
arm("5 UNAVAIL router mode survives an unreachable Lemonade",
    r5.code == 0 and c5:find('"Router LemonadeLocal"', 1, true) ~= nil, "code=" .. tostring(r5.code))

-- 6 live fail-soft
local node = proc.run({ argv = { "node", "--version" }, timeout_ms = 15000 })
if node.code ~= 0 or src == "" then
    skipped[#skipped + 1] = "6 FAILSOFT (node not on PATH or router absent)"
    out.line("skip: 6 FAILSOFT — node not on PATH or router absent")
else
    local port = tostring(20000 + (time.now_ms() % 20000))
    fs.write(REL .. "/live.sh", table.concat({
        "#!/usr/bin/env bash",
        'router="$1"; port="$2"',
        'OPENCODE_ROUTER_PORT="$port" TILLANDSIAS_LEMONADE_URL=http://127.0.0.1:1/api/v1 node "$router" 2>/dev/null &',
        'pid=$!',
        'for i in $(seq 1 50); do curl -fsS -m 1 "http://127.0.0.1:$port/health" >/dev/null 2>&1 && break; sleep 0.1; done',
        'echo "HEALTH:$(curl -sS -m 3 "http://127.0.0.1:$port/health")"',
        'echo "PLAIN:$(curl -sS -m 10 -w " HTTP%{http_code}" -H "content-type: application/json" -d \'{"model":"auto","messages":[{"role":"user","content":"hi"}]}\' "http://127.0.0.1:$port/v1/chat/completions")"',
        'echo "STREAM:$(curl -sS -m 10 -w " HTTP%{http_code}" -H "content-type: application/json" -d \'{"model":"auto","stream":true,"messages":[{"role":"user","content":"hi"}]}\' "http://127.0.0.1:$port/v1/chat/completions" | tr "\\n" " ")"',
        'kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null; exit 0',
    }, "\n") .. "\n")
    local r6 = proc.run({ argv = { require("common.fixture").posix_shell(), ABS .. "/live.sh", ROOT .. "/" .. ROUTER, port }, timeout_ms = 60000 })
    local o = r6.stdout or ""
    local plain = o:match("PLAIN:([^\n]*)") or ""
    local stream = o:match("STREAM:([^\n]*)") or ""
    arm("6 FAILSOFT live: /health ok; plain and streamed completions are 200 and say Lemonade is unreachable",
        o:find('HEALTH:{"status":"ok"', 1, true) ~= nil
            and plain:find("HTTP200", 1, true) ~= nil and plain:find("Lemonade is unreachable", 1, true) ~= nil
            and plain:find('"chat.completion"', 1, true) ~= nil
            and stream:find("HTTP200", 1, true) ~= nil and stream:find("Lemonade is unreachable", 1, true) ~= nil
            and stream:find("data: [DONE]", 1, true) ~= nil,
        o .. (r6.stderr or ""))
end

proc.run({ argv = { "rm", "-rf", ABS } })
if #failed > 0 then verdict.emit("violation:" .. NAME .. ":" .. #failed .. "-failed", 1) end
verdict.emit("ok:" .. NAME .. ":" .. passed .. " arms" .. (#skipped > 0 and (" (skipped: " .. table.concat(skipped, "; ") .. ")") or ""), 0)
