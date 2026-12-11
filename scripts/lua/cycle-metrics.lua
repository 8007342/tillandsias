-- @env PATH HOME TMPDIR TILLANDSIAS_PLAN_BIN TILLANDSIAS_EXPERT_USAGE_LOG TILLANDSIAS_EXPERT_HEALTH_LOG TILLANDSIAS_EXPERT_USAGE_WINDOW_BYTES TILLANDSIAS_MCP_SURFACE_STAMP TILLANDSIAS_MCP_SURFACE_MAX_AGE TILLANDSIAS_CYCLE_METRICS_SKIP_GRADE
-- @trace order:2795-8mav, order:2791-iwvg
--
-- cycle-metrics.lua — the Lua port of scripts/cycle-metrics.sh, built slice by
-- slice (R7, umbrella 2791-iwvg). Nothing calls it yet; scripts/cycle-metrics.sh
-- stays the report until slice 4 (2798-sws2) composes every slice and repoints
-- the callers.
--
--   slice 1 (2795-8mav, here):  experts: experts_substitution: mcp: mcp_outage: expert_accuracy:
--   slice 2 (2796-cetj):        flow: timing: centicolon: tokens:
--   slice 3 (2797-6bei):        repeat: recur: skippable: plan: repo: verdict:
--
-- Usage: tillandsias-plan script run scripts/lua/cycle-metrics.lua [-- --no-experts]

local experts = require "common.metrics_experts"
local no_experts = false
for _, a in ipairs(arg or {}) do if a == "--no-experts" then no_experts = true end end
for _, l in ipairs(experts.lines{ no_experts = no_experts }) do out.line(l) end
verdict.emit("ok:cycle-metrics:slice=1", 0)
