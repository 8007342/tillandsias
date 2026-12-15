#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2870-5zz8, spec:forge-environment-discoverability
-- Operator 2026-12-14, after reading a local-model agent's forge transcript:
-- it probed `gh auth status` again and again, called `tillandsias-plan --help`
-- (rc 2, "unknown subcommand"), prefixed every git command with
-- CI=true GIT_TERMINAL_PROMPT=0 GIT_PAGER=cat ..., ran `hostname` (not
-- installed), and waited for a RULING after its READY was on trunk.
--   1 forge-quick-intro.md states each of those facts
--   2 the OpenCode entrypoint exports the non-interactive defaults, keeping
--     any value that arrived from outside
--   3 `tillandsias-plan --help` answers on stdout with rc 0 and lists commands
--
-- USAGE   tillandsias-plan script run scripts/lua/test-forge-facts-affordances.lua
-- GRAMMAR ok:forge-facts-affordances:<n> arms | violation:forge-facts-affordances:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("forge-facts-affordances")

local INTRO = "images/default/config-overlay/opencode/instructions/forge-quick-intro.md"
local ENTRY = "images/default/entrypoint-forge-opencode.sh"
local intro = fs.read(INTRO) or ""
local entry = fs.read(ENTRY) or T:refuse("no-entrypoint:" .. ENTRY)
local function has(s, needle) return s:find(needle, 1, true) ~= nil end

local missing = {}
for _, n in ipairs{ "No `gh`", "push-plan-fragments-to-trunk.sh", "report and stop",
                    "`hostname` is not", "tillandsias-plan --help", "tillandsias-plan script",
                    "non-interactive", "./build.sh --floor" } do
    if not has(intro, n) then missing[#missing + 1] = n end
end
T:arm("1 the quick intro states the forge facts", #missing == 0, table.concat(missing, ","))

local gaps = {}
for _, v in ipairs{ "GIT_TERMINAL_PROMPT", "GCM_INTERACTIVE", "GIT_PAGER", "PAGER", "GIT_EDITOR", "GIT_MERGE_AUTOEDIT" } do
    if not entry:find("\nexport " .. v .. "=\"%${" .. v .. ":%-") then gaps[#gaps + 1] = v end
end
T:arm("2 the entrypoint exports non-interactive defaults, outside values kept", #gaps == 0, table.concat(gaps, ","))

local plan = fixture.plan_binary()
if plan == "" then T:refuse("no-plan-binary") end
local r = T:run{ plan, "--help", timeout_ms = 30000 }
T:arm("3 tillandsias-plan --help answers rc 0 on stdout with its commands",
    r.code == 0 and has(r.stdout or "", "this binary can do:"),
    "rc=" .. tostring(r.code) .. " stdout=" .. tostring(r.stdout):sub(1, 80))

T:finish()
