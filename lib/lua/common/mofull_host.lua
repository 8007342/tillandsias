-- @trace order:2779-h9hn
--
-- common/mofull_host.lua — the MO-FULL ledger's host label, ONE implementation
-- for both its writer (scripts/lua/mo-full-attest.lua record/host) and its
-- checker (scripts/lua/check-mo-full-attestations.lua), so they cannot drift
-- (the reason the .sh's `host` subcommand existed). MO_FULL_HOST if set, else
-- `forge` inside the forge, else the short node name, lowercased.
--
--   local label, toplevel = require("common.mofull_host").label(dir)
--
-- Callers declare MO_FULL_HOST and TILLANDSIAS_ETC_HOSTNAME in @env.
local G = require "common.git"
local M = {}

local function getenv(k)
    local ok, v = pcall(env.get, k)
    if not ok or v == nil or v == "" then return nil end
    return v
end

function M.label(dir)
    local h = getenv("MO_FULL_HOST")
    local top = G.run({ "rev-parse", "--show-toplevel" }, { cwd = dir, timeout_ms = 10000 })
    local root = (top.outcome == "ran" and text.trim(top.stdout or "")) or dir or "."
    if h then return h, root end
    if proc.run{ argv = { "test", "-f", root .. "/.forge-startup-context.md" }, timeout_ms = 5000 }.code == 0 then return "forge", root end
    for _, argv in ipairs{ { "hostname", "-s" }, { "hostname" }, { "uname", "-n" } } do
        local r = proc.run{ argv = argv, timeout_ms = 5000 }
        local v = r.status == "exited" and r.code == 0 and text.trim(r.stdout or "") or ""
        if v ~= "" then h = v; break end
    end
    if not h then
        local r = proc.run{ argv = { "cat", getenv("TILLANDSIAS_ETC_HOSTNAME") or "/etc/hostname" }, timeout_ms = 5000 }
        h = text.trim(((r.stdout or "") .. "\n"):match("([^\n]*)\n") or "")
    end
    return (h:match("^([^.]*)") or ""):lower(), root
end

return M
