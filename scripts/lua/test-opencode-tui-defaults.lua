#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2823-myv4
--
-- test-opencode-tui-defaults.lua — the OpenCode and Local Models lanes open
-- with thinking, timestamps and generic tool output shown (operator
-- 2026-12-11), and a choice the user made in OpenCode's settings survives the
-- next launch. Runs the REAL seed block cut from entrypoint-forge-opencode.sh
-- (the Local Models entrypoint execs that script) against temp kv.json files.
--
-- Arms:
--   1 FRESH  no kv.json: all four keys are seeded to visible
--   2 KEEP   timestamps "hide" already set: it stays "hide", the rest seed
--   3 OTHER  an unrelated key the user has is kept
--
-- Usage: tillandsias-plan script run scripts/lua/test-opencode-tui-defaults.lua
-- Verdict: ok:opencode-tui-defaults:<n> arms | violation:opencode-tui-defaults:<n>-failed

local NAME = "opencode-tui-defaults"
local top = proc.run({ argv = { "git", "rev-parse", "--show-toplevel" }, timeout_ms = 30000 })
local ROOT = text.trim(top.stdout or "")
if top.code ~= 0 or ROOT == "" then verdict.could_not_run(NAME, "git rev-parse --show-toplevel did not answer") end

local node = proc.run({ argv = { "node", "--version" }, timeout_ms = 15000 })
if node.code ~= 0 then verdict.could_not_run(NAME, "node not on PATH (the seed block is node)") end

local src = fs.read("images/default/entrypoint-forge-opencode.sh")
if not src then verdict.could_not_run(NAME, "entrypoint-forge-opencode.sh not readable") end
local at = src:find("TUI detail defaults", 1, true)
local js = at and src:match("node %-e '(.-)'", at)
if not js or not js:find("thinking_mode", 1, true) then
    verdict.emit("violation:" .. NAME .. ":seed-block-not-found", 1)
end

local passed, failed = 0, {}
local function arm(name, cond, got)
    if cond then passed = passed + 1; out.line("ok:   " .. name)
    else out.line("FAIL: " .. name .. " — got: " .. tostring(got)); failed[#failed + 1] = name end
end

local REL = "target/plan-scratch/opencode-tui-defaults-" .. tostring(time.now_ms())
local ABS = ROOT .. "/" .. REL
fs.mkdir(REL)

local function seed(name, initial)
    if initial then fs.write(REL .. "/" .. name, initial) end
    local r = proc.run({ argv = { "node", "-e", js, ABS .. "/" .. name }, timeout_ms = 30000 })
    local okr, body = pcall(fs.read, REL .. "/" .. name)
    local ok, kv = pcall(json.parse, okr and body or "")
    if r.code ~= 0 or not ok or type(kv) ~= "table" then return nil, "rc=" .. tostring(r.code) .. " " .. (r.stderr or "") end
    return kv
end

local a = seed("fresh.json", nil) or {}
arm("1 FRESH all four keys seeded visible",
    a.thinking_mode == "show" and a.timestamps == "show"
        and a.generic_tool_output_visibility == true and a.tool_details_visibility == true,
    json.encode(a))

local b = seed("keep.json", '{"timestamps":"hide"}') or {}
arm("2 KEEP a user's hide survives and the rest seed",
    b.timestamps == "hide" and b.thinking_mode == "show" and b.generic_tool_output_visibility == true,
    json.encode(b))

local c = seed("other.json", '{"theme":"tokyonight"}') or {}
arm("3 OTHER an unrelated user key is kept", c.theme == "tokyonight" and c.thinking_mode == "show", json.encode(c))

proc.run({ argv = { "rm", "-rf", ABS } })
if #failed > 0 then verdict.emit("violation:" .. NAME .. ":" .. #failed .. "-failed", 1) end
verdict.emit("ok:" .. NAME .. ":" .. passed .. " arms", 0)
