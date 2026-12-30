#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME TILLANDSIAS_SCRIPT_RUNNER_BIN
-- @trace order:3074-nr74
--
-- test-forge-claude-session-start.lua — the forge Claude session starts with the
-- project's plan/resume.md first section (order 3074-nr74).
--
--   1 FRESH     `sessionstart` on a missing settings.json writes the overlay,
--               SessionStart entry included
--   2 MERGE     on a settings.json with only a PreToolUse hook and another key,
--               SessionStart is added and both are kept
--   3 ONCE      a second run answers keep
--   4 HOOK      `policy session-start --hook` in a project with plan/resume.md
--               answers additionalContext with its first section and the pointer
--   5 SILENT    with no plan/resume.md it prints nothing and exits 0
--
-- Usage: tillandsias-plan script run scripts/lua/test-forge-claude-session-start.lua
-- Verdict: ok:forge-claude-session-start:<n> arms | violation:... | could-not-run:...

local fixture = require "common.fixture"
local T = fixture.new("forge-claude-session-start")
local ROOT = fixture.repo_root()
local PLAN = env.get("TILLANDSIAS_SCRIPT_RUNNER_BIN") or ""
if PLAN == "" then PLAN = fixture.plan_binary() end
if PLAN ~= "" and not PLAN:find("^/") and not PLAN:find("^%a:[/\\]") then PLAN = ROOT .. "/" .. PLAN:gsub("^%./", "") end
if PLAN == "" or not (T:run{ PLAN, "policy", "session-start", "--hook", stdin = "{}", timeout_ms = 30000 }).status then
    verdict.could_not_run("forge-claude-session-start", "no tillandsias-plan resolves (cargo build --release -p tillandsias-plan)")
end
local W = T:scratch("ss")
local OVERLAY = ROOT .. "/images/default/config-overlay/claude/settings.json"
local MOD = ROOT .. "/images/default/lua/agent-config-seed.lua"

local function seed(file)
    local e = { PATH = env.get("PATH") or "/usr/bin:/bin", AGENT_SEED_OVERLAY = OVERLAY, AGENT_SEED_FILE = file or "" }
    local r = T:run{ PLAN, "script", "run", "--helper", MOD, "--", "sessionstart", env = e, timeout_ms = 60000 }
    return text.trim(r.stdout or ""), r.code
end
local function has_ss(s)
    local ok, v = pcall(json.parse, s)
    return ok and type(v) == "table" and type(v.hooks) == "table" and type(v.hooks.SessionStart) == "table"
        and #v.hooks.SessionStart == 1 and v or nil
end

local out1, rc1 = seed(nil)
T:arm("1 FRESH a missing settings.json gets the overlay with its SessionStart entry", rc1 == 0 and has_ss(out1) ~= nil, "rc=" .. tostring(rc1) .. " " .. out1:sub(1, 200))

local f2 = W.abs .. "/settings.json"
fs.write(W.rel .. "/settings.json", '{"theme": "dark", "hooks": {"PreToolUse": [{"matcher": "Bash", "hooks": [{"type": "command", "command": "/usr/local/lib/tillandsias/bash-policy-hook"}]}]}}')
local out2, rc2 = seed(f2)
local v2 = has_ss(out2)
T:arm("2 MERGE SessionStart is added; PreToolUse and other keys are kept",
    rc2 == 0 and v2 ~= nil and v2.theme == "dark" and type(v2.hooks.PreToolUse) == "table" and #v2.hooks.PreToolUse == 1,
    "rc=" .. tostring(rc2) .. " " .. out2:sub(1, 300))

fs.write(W.rel .. "/settings.json", out2)
local out3 = seed(f2)
T:arm("3 ONCE a second run answers keep", out3 == "keep", out3:sub(1, 200))

fs.mkdir(W.rel .. "/proj/plan")
-- its own repository: the root lookup stops at the nearest checkout, not this one
T:run{ "git", "init", "-q", W.abs .. "/proj", env = { PATH = env.get("PATH") or "/usr/bin:/bin", HOME = W.abs, GIT_CONFIG_NOSYSTEM = "1" } }
fs.write(W.rel .. "/proj/plan/resume.md", "# Where to pick up (2026-12-24)\n\n## Session 9\nnext: prove lemma X\n\n## Session 8\nolder\n")
local h = T:run{ PLAN, "policy", "session-start", "--hook", stdin = json.encode({ cwd = W.abs .. "/proj" }), timeout_ms = 30000 }
local okh, vh = pcall(json.parse, text.trim(h.stdout or ""))
local ctx = okh and type(vh) == "table" and type(vh.hookSpecificOutput) == "table" and vh.hookSpecificOutput.additionalContext or ""
T:arm("4 HOOK the first section and the pointer, nothing older",
    h.code == 0 and ctx:find("prove lemma X", 1, true) ~= nil and ctx:find("plan/resume.md; ask plan_answer", 1, true) ~= nil
        and ctx:find("Session 8", 1, true) == nil, "rc=" .. tostring(h.code) .. " " .. (h.stdout or ""):sub(1, 300))

fs.mkdir(W.rel .. "/bare")
T:run{ "git", "init", "-q", W.abs .. "/bare", env = { PATH = env.get("PATH") or "/usr/bin:/bin", HOME = W.abs, GIT_CONFIG_NOSYSTEM = "1" } }
fs.write(W.rel .. "/bare/README", "x\n")
local s = T:run{ PLAN, "policy", "session-start", "--hook", stdin = json.encode({ cwd = W.abs .. "/bare" }), timeout_ms = 30000 }
T:arm("5 SILENT no plan/resume.md: nothing on stdout, exit 0", s.code == 0 and text.trim(s.stdout or "") == "",
    "rc=" .. tostring(s.code) .. " " .. (s.stdout or ""):sub(1, 200))

T:finish()
