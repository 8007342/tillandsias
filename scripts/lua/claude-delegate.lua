#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME CLAUDE_DELEGATE_MODEL CLAUDE_DELEGATE_EFFORT CLAUDE_DELEGATE_BIN ANTHROPIC_API_KEY CLAUDE_CONFIG_DIR
-- @trace spec:methodology-accountability
--
-- claude-delegate.lua — delegate a bounded, low-risk, READ-ONLY task to
-- Claude Code, defaulting to Haiku. Ported from scripts/claude-delegate.sh:
-- same modes, prompt, flags and environment knobs. The delegate's output is
-- printed as it was; the runner then needs one verdict line LAST, so a json
-- caller drops the final line before parsing.
--
-- Usage:
--   tillandsias-plan script run scripts/lua/claude-delegate.lua -- audit "task"
--   tillandsias-plan script run scripts/lua/claude-delegate.lua -- patch-draft "task"
--   tillandsias-plan script run scripts/lua/claude-delegate.lua -- json "task"
--
-- Environment:
--   CLAUDE_DELEGATE_MODEL   model alias/name, default: haiku
--   CLAUDE_DELEGATE_EFFORT  effort level, default: low
--   CLAUDE_DELEGATE_BIN     the claude CLI, default: claude (a fixture's stub)
--
-- Verdict: ok:claude-delegate:<mode> | refused:claude-delegate:usage (exit 2)
--        | could-not-run:claude-delegate:rc=<n> (exit 1)

local USAGE = [[Usage:
  tillandsias-plan script run scripts/lua/claude-delegate.lua -- audit "task"
  tillandsias-plan script run scripts/lua/claude-delegate.lua -- patch-draft "task"
  tillandsias-plan script run scripts/lua/claude-delegate.lua -- json "task"

Environment:
  CLAUDE_DELEGATE_MODEL   Model alias/name, default: haiku
  CLAUDE_DELEGATE_EFFORT  Effort level, default: low]]

local MODES = {
    audit = { "text", "Read-only audit. Do not edit files. Return concise findings with path:line references and residual uncertainty." },
    ["patch-draft"] = { "text", "Read-only patch draft. Do not edit files. Return a minimal unified diff and a short rationale. Do not commit." },
    json = { "json", "Read-only structured analysis. Do not edit files. Return compact JSON with keys: findings, evidence_refs, suggested_next_actions." },
}

local args = arg or {}
local mode = args[1] or ""
local parts = {}
for i = 2, #args do parts[#parts + 1] = args[i] end
local task = table.concat(parts, " ")
local m = MODES[mode]
if mode == "" or task == "" or not m then
    print(USAGE)
    verdict.emit("refused:claude-delegate:usage — a mode (audit|patch-draft|json) and a task are required", 2)
end

local function nonempty(v, d) if v == nil or v == "" then return d end return v end
local model = nonempty(env.get("CLAUDE_DELEGATE_MODEL"), "haiku")
local effort = nonempty(env.get("CLAUDE_DELEGATE_EFFORT"), "low")
local bin = nonempty(env.get("CLAUDE_DELEGATE_BIN"), "claude")

local prompt = table.concat({
    "You are a Claude Haiku delegate working inside the Tillandsias repository.",
    "You are not alone in the codebase. Do not revert unrelated changes. Do not commit.",
    "The primary agent owns methodology, architecture, verification, integration, and final decisions.",
    "",
    "Mode: " .. mode,
    "Instructions: " .. m[2],
    "",
    "Task:",
    task,
    "" }, "\n")

local r = proc.run{ argv = { bin, "--print", "--model", model, "--effort", effort,
        "--output-format", m[1], "--permission-mode", "default", "--allowedTools", "Read,Grep,Glob" },
    stdin = prompt, timeout_ms = 1800000 }
local out = r.stdout or ""
if out ~= "" then print((out:gsub("\n$", ""))) end
local err = r.stderr or ""
if err ~= "" then print((err:gsub("\n$", ""))) end
if r.code ~= 0 then
    verdict.emit("could-not-run:claude-delegate:rc=" .. tostring(r.code or "spawn-failed") .. " — " .. bin .. " did not complete", 1)
end
verdict.emit("ok:claude-delegate:" .. mode, 0)
