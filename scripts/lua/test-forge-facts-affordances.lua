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

-- 4: every overlay file the OpenCode config or a first_turn_prompt names is
-- copied to that path by the image (2921-xsns: none of the instructions were).
local function uncopied(containerfile)
    local dests = {}
    for src, dst in containerfile:gmatch("\nCOPY config%-overlay/(%S+) /home/forge/%.config%-overlay/(%S+)") do
        if src == dst then dests[#dests + 1] = dst end
    end
    local out, seen = {}, 0
    for _, f in ipairs{ "config-overlay/opencode/config.json", "local-models-roles.json" } do
        for p in fs.read("images/default/" .. f):gmatch('"/home/forge/%.config%-overlay/([^"]+)"') do
            seen = seen + 1
            local ok = false
            for _, d in ipairs(dests) do
                if p == d or (d:sub(-1) == "/" and p:sub(1, #d) == d) then ok = true end
            end
            if not ok or not fs.exists("images/default/config-overlay/" .. p) then out[#out + 1] = p end
        end
    end
    return out, seen
end
local cf = fs.read("images/default/Containerfile"):gsub("\r\n", "\n")
local bad, seen = uncopied(cf)
T:arm("4 the image installs every overlay file OpenCode is pointed at", #bad == 0 and seen >= 12, seen .. " named; missing " .. table.concat(bad, ","))
local cut = cf:gsub("COPY config%-overlay/opencode/instructions/ /home/forge/%.config%-overlay/[^\n]*\n", "")
bad = uncopied(cut)
T:arm("5 MUTATION without the instructions copy arm 4 fails", cut ~= cf and #bad >= 9, tostring(#bad))

local plan = fixture.plan_binary()
if plan == "" then T:refuse("no-plan-binary") end
local r = T:run{ plan, "--help", timeout_ms = 30000 }
T:arm("3 tillandsias-plan --help answers rc 0 on stdout with its commands",
    r.code == 0 and has(r.stdout or "", "this binary can do:"),
    "rc=" .. tostring(r.code) .. " stdout=" .. tostring(r.stdout):sub(1, 80))

T:finish()
