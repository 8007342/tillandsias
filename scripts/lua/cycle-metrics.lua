-- @env PATH HOME TMPDIR TILLANDSIAS_CYCLE_START_TS TILLANDSIAS_SKIP_MIN_RUNS TILLANDSIAS_SKIP_FLOOR_MS TILLANDSIAS_CYCLE_METRICS_SKIP_TRACES TILLANDSIAS_PLAN_BIN TILLANDSIAS_EXPERT_USAGE_LOG TILLANDSIAS_EXPERT_HEALTH_LOG TILLANDSIAS_EXPERT_USAGE_WINDOW_BYTES TILLANDSIAS_MCP_SURFACE_STAMP TILLANDSIAS_MCP_SURFACE_MAX_AGE TILLANDSIAS_CYCLE_METRICS_SKIP_GRADE TILLANDSIAS_CYCLE_FLOW_LOG TILLANDSIAS_TIMING_LOG TILLANDSIAS_TOKENS_LOG TILLANDSIAS_RECUR_WINDOW_DAYS TILLANDSIAS_METRICS_SPLIT_TMP
-- @trace order:2795-8mav, order:2796-cetj, order:2797-6bei, order:2798-sws2, order:2791-iwvg
--
-- cycle-metrics.lua — the Lua port of scripts/cycle-metrics.sh, built slice by
-- slice (R7, umbrella 2791-iwvg). Nothing calls it yet; scripts/cycle-metrics.sh
-- stays the report until slice 4 (2798-sws2) composes every slice and repoints
-- the callers.
--
--   slice 1 (2795-8mav):  experts: experts_substitution: mcp: mcp_outage: expert_accuracy:
--   slice 2 (2796-cetj):  flow: timing: centicolon: tokens: token_recur: token_max:
--   slice 3 (2797-6bei):  repeat: recur: skippable: plan: repo: verdict:
--
-- Usage: tillandsias-plan script run scripts/lua/cycle-metrics.lua [-- --no-experts] [--recur-window-days N]

local experts = require "common.metrics_experts"
local flow = require "common.metrics_flow"
local recurrence = require "common.metrics_recurrence"
local argv = arg or {}
local no_experts = false
local short = false -- --experts-only and --no-repo-scan end the report after the tokens lines, as the .sh does (2798-sws2)
for _, a in ipairs(argv) do
    if a == "--no-experts" then no_experts = true end
    if a == "--experts-only" or a == "--no-repo-scan" then short = true end
end
-- the split guard runs before any line, as in the .sh (2798-sws2)
local split = flow.split_guard(experts.repo_root())
if split then verdict.emit(split, 2) end
for _, l in ipairs(experts.lines{ no_experts = no_experts }) do out.line(l) end
local root = experts.repo_root()
local plan = experts.plan_binary()
for _, l in ipairs(flow.lines{ root = root, plan = plan, argv = argv }) do out.line(l) end
local timing = env.get("TILLANDSIAS_TIMING_LOG")
if timing == nil or timing == "" then timing = experts.default_log(root, "tillandsias-timing.jsonl") end
if short then verdict.emit("ok:cycle-metrics:slices=1,2,3:short", 0) end
for _, l in ipairs(recurrence.lines{ root = root, plan = plan, argv = argv, stats = experts.stats, timing_log = timing }) do out.line(l) end
verdict.emit("ok:cycle-metrics:slices=1,2,3", 0)
