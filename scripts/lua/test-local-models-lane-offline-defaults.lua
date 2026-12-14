#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH
-- @trace order:2690-asxv, order:2573-lmlb, spec:default-image
--
-- test-local-models-lane-offline-defaults.lua — the Local Models lane works
-- offline: its OpenCode config has NO cloud default, and the windows profile
-- bounds chat models at a ctx OpenCode's first turn fits.
--   1 NEGATIVE   the shipped overlay, as is, HAS a cloud default (the check
--                below would go red on it), so arm 2 proves a rewrite
--   2 LANE       the REAL local_models_offline_defaults (lib-local-models.sh)
--                on a copy of the overlay: model and small_model are
--                lemonade-router/auto, default_agent is the local router, and
--                cloud agents are still present (selectable)
--   3 CAP-OFF    a CAP file saying local_chat:false leaves the config byte-identical
--   4 WIRED      the OpenCode entrypoint calls it in the local-models lane
--   5 CTX        the windows profile's chat_ctx_size is >= 65536 (OpenCode's
--                first turn is ~42.3k tokens by the router's chars/3+2048 rule)
--
-- Usage: tillandsias-plan script run scripts/lua/test-local-models-lane-offline-defaults.lua
-- Verdict: ok:local-models-lane-offline-defaults:5 arms | violation:...:<n>-failed

local NAME = "local-models-lane-offline-defaults"
local top = proc.run({ argv = { "git", "rev-parse", "--show-toplevel" }, timeout_ms = 30000 })
local ROOT = text.trim(top.stdout or "")
if top.code ~= 0 or ROOT == "" then verdict.could_not_run(NAME, "git rev-parse --show-toplevel did not answer") end
local SH = require("common.fixture").posix_shell()
if not SH then verdict.could_not_run(NAME, "no POSIX shell") end
local node = proc.run({ argv = { "node", "--version" }, timeout_ms = 10000 })
if node.code ~= 0 then verdict.could_not_run(NAME, "node is not installed on this host") end

local passed, failed = 0, {}
local function arm(name, cond, got)
    if cond then passed = passed + 1; out.line("ok:   " .. name)
    else out.line("FAIL: " .. name .. " — got: " .. tostring(got)); failed[#failed + 1] = name end
end
local function rd(p) local ok, s = pcall(fs.read, p); return ok and s or "" end
local function pj(s) local ok, v = pcall(json.parse, s); return (ok and type(v) == "table") and v or {} end
local function cloud(v) return type(v) ~= "string" or not v:find("^lemonade%-router/") end

local OVERLAY = "images/default/config-overlay/opencode/config.json"
local REL = "target/plan-scratch/lm-offline-" .. tostring(time.now_ms())
local ABS = ROOT .. "/" .. REL
fs.mkdir(REL)

local shipped = pj(rd(OVERLAY))
arm("1 NEGATIVE the shipped overlay has a cloud default (the lane must rewrite it)",
    cloud(shipped.model) or cloud(shipped.small_model), tostring(shipped.model) .. " " .. tostring(shipped.small_model))

local function run(cfg_rel, cap)
    fs.write(REL .. "/go.sh", table.concat({
        "#!/usr/bin/env bash",
        'source "$1/images/default/lib-local-models.sh" >/dev/null 2>&1',
        'TILLANDSIAS_CAPABILITY_FILE="$3" local_models_offline_defaults "$2"',
    }, "\n") .. "\n")
    return proc.run({ argv = { SH, ABS .. "/go.sh", ROOT, ROOT .. "/" .. cfg_rel, cap }, timeout_ms = 60000 })
end

fs.write(REL .. "/c2.json", rd(OVERLAY))
local r2 = run(REL .. "/c2.json", ABS .. "/no-cap.json")
local c2 = pj(rd(REL .. "/c2.json"))
local agents = c2.agent or {}
arm("2 LANE model and small_model are local, default agent is the local router, cloud agents stay selectable",
    not cloud(c2.model) and not cloud(c2.small_model) and c2.default_agent == "Router LemonadeLocal"
        and agents["cloud-big-pickle"] ~= nil,
    tostring(c2.model) .. " " .. tostring(c2.small_model) .. " " .. tostring(c2.default_agent) .. " | " .. (r2.stdout or "") .. (r2.stderr or ""))

fs.write(REL .. "/c3.json", rd(OVERLAY))
fs.write(REL .. "/cap.json", '{"local_chat": false}\n')
run(REL .. "/c3.json", ABS .. "/cap.json")
arm("3 CAP-OFF CAP local_chat:false leaves the config byte-identical", rd(REL .. "/c3.json") == rd(OVERLAY), "changed")

local ep = rd("images/default/entrypoint-forge-opencode.sh")
arm("4 WIRED the entrypoint calls local_models_offline_defaults in the local-models lane",
    ep:find("local_models_offline_defaults /home/forge/.config/opencode/config.json", 1, true) ~= nil, "not called")

local roles = pj(rd("images/default/local-models-roles.json"))
local ctx = ((roles.profiles or {}).windows or {}).chat_ctx_size or 0
arm("5 CTX windows chat_ctx_size >= 65536", ctx >= 65536, tostring(ctx))

proc.run({ argv = { "rm", "-rf", ABS } })
if #failed > 0 then verdict.emit("violation:" .. NAME .. ":" .. #failed .. "-failed", 1) end
verdict.emit("ok:" .. NAME .. ":" .. passed .. " arms", 0)
