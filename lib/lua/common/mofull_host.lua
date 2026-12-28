-- @trace order:2779-h9hn, order:756-hn3a, order:743-mgf3
--
-- common/mofull_host.lua — the MO-FULL ledger's host label, ONE implementation
-- for its writer (scripts/lua/mo-full-attest.lua record/host) and its checker
-- (scripts/lua/check-mo-full-attestations.lua), so the two cannot drift.
-- MO_FULL_HOST if set, else `forge` inside the forge, else the node name.
--
--   local label = require("common.mofull_host").label(dir, arg[0])
--
-- THE NODE NAME IS NOT RE-IMPLEMENTED HERE. It comes from
-- scripts/agent-identity.sh's tillandsias_node_name, the probe the agent id
-- also uses (743-mgf3: one implementation, so the ledger label and the agent
-- id cannot disagree). The probe is found beside the INVOKING script
-- (script_path, normally arg[0]: <checkout>/scripts/lua/<name>.lua), not in
-- the caller's repo, which may be a fixture with no scripts/. A probe that
-- cannot run yields "" and the checker refuses that as host-unresolved.
--
-- Callers declare MO_FULL_HOST and TILLANDSIAS_ETC_HOSTNAME in @env.
local G = require "common.git"
local SH = require "common.shell"
local M = {}

local function getenv(k)
    local ok, v = pcall(env.get, k)
    if not ok or v == nil or v == "" then return nil end
    return v
end

-- the checkout holding the invoking script: absolute, or nil meaning the
-- runner's root (a relative arg[0] is relative to it)
local function checkout_of(script_path)
    local co = script_path and script_path:match("^(.*)/scripts/lua/[^/]+%.lua$")
    if co and (co:sub(1, 1) == "/" or co:match("^%a:[/\\]")) then return co end
    return nil
end

function M.node_name(script_path)
    local e = { PATH = getenv("PATH") }
    e.TILLANDSIAS_ETC_HOSTNAME = getenv("TILLANDSIAS_ETC_HOSTNAME")
    local r = SH.run("node-name", '. scripts/agent-identity.sh\ntillandsias_node_name\n',
        { cwd = checkout_of(script_path), env = e, strict = false, timeout_ms = 15000 })
    if r.outcome ~= "ran" then return "" end
    return text.trim(((r.stdout or "") .. "\n"):match("([^\n]*)\n") or "")
end

function M.label(dir, script_path)
    local h = getenv("MO_FULL_HOST")
    local top = G.run({ "rev-parse", "--show-toplevel" }, { cwd = dir, timeout_ms = 10000 })
    local root = (top.outcome == "ran" and text.trim(top.stdout or "")) or dir or "."
    if h then return h, root end
    if proc.run{ argv = { "test", "-f", root .. "/.forge-startup-context.md" }, timeout_ms = 5000 }.code == 0 then return "forge", root end
    return M.node_name(script_path), root
end

return M
