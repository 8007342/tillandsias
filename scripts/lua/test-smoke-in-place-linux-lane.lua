#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2788-ruqk, order:2629-ckw5
-- inputs: skills/smoke-curl-install-and-test-e2e/SKILL.md lib/lua/common/ crates/tillandsias-plan/
-- @env PATH
--
-- test-smoke-in-place-linux-lane.lua — the curl-install smoke skill's in-place
-- section (2629-ckw5) promises every platform "the same steps and the same
-- evidence file names". Linux had no lane until 2788-ruqk. This checks it:
--
--   1 LANES     Windows, macOS and Linux in-place headings all exist
--   2 STEP 3    the Linux lane runs --status-check and requires its
--               `status-check completed` line and exit 0; it calls no --diagnose
--               (the Linux binary has none) and no substrate reset
--   3 EVIDENCE  the Linux lane writes every evidence name the step table lists
--               for steps -1..4
--   4 PARSES    the Linux lane's bash blocks pass bash -n
--   5 MUTANT    the lane with its status-check line removed fails arm 2
--
-- GRAMMAR ok:smoke-in-place-linux-lane:<n> arms | violation:smoke-in-place-linux-lane:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("smoke-in-place-linux-lane")
local SKILL = "skills/smoke-curl-install-and-test-e2e/SKILL.md"
local src = fs.read(SKILL) or ""

local function lane(text_, name)
    local s = text_:find("\n### In-place (non-destructive): " .. name .. "\n", 1, true)
    if not s then return nil end
    local e = text_:find("\n##", s + 10, true)
    return text_:sub(s, (e or #text_ + 1) - 1)
end
local function bash_blocks(sec)
    local out = {}
    for b in (sec or ""):gmatch("```bash\n(.-)\n```") do out[#out + 1] = b end
    return table.concat(out, "\n")
end

T:arm("1 LANES Windows, macOS and Linux in-place lanes all exist",
    lane(src, "Windows") ~= nil and lane(src, "macOS") ~= nil and lane(src, "Linux") ~= nil, "a heading is missing")

local function step3_ok(sec)
    -- commands only: a comment may name what the lane does NOT run
    local b = ("\n" .. bash_blocks(sec)):gsub("\n[ \t]*#[^\n]*", "\n")
    return b:find('"$BIN" --status-check >', 1, true) ~= nil
        and b:find("'^status-check completed$'", 1, true) ~= nil
        and b:find('[ "$SRC" = 0 ]', 1, true) ~= nil
        and not b:find("--diagnose", 1, true) and not b:find("substrate-reset", 1, true)
end
local L = lane(src, "Linux")
T:arm("2 STEP 3 the Linux lane runs --status-check, needs its completion line and exit 0, no --diagnose, no reset",
    L ~= nil and step3_ok(L), "step 3 shape not found in the Linux lane")

local missing = {}
for _, n in ipairs({ "00-run-start.txt", "01-install.log", "01-install-exit.txt", "01-installer.sha256",
                     "01-artifact.sha256", "01-version.txt", "03-status-summary.txt", "04-opencode.log" }) do
    if not bash_blocks(L):find('"$E/' .. n .. '"', 1, true) then missing[#missing + 1] = n end
end
T:arm("3 EVIDENCE the Linux lane writes every step -1..4 evidence name", L ~= nil and #missing == 0,
    "missing: " .. table.concat(missing, ","))

local S = T:scratch("lane")
fs.write(S.rel .. "/lane.sh", bash_blocks(L))
-- native-argv: the lane is a bash block on Linux; this only parses it
local p = T:run{ "bash", "-n", S.abs .. "/lane.sh" }
T:arm("4 PARSES the Linux lane's bash blocks pass bash -n", L ~= nil and p.code == 0, (p.stderr or ""):sub(1, 300))

local mutant, k = (L or ""):gsub('\n"%$BIN" %-%-status%-check >[^\n]*', "\n# mutant")
T:arm("5 MUTANT the lane without its status-check line fails arm 2", k == 1 and not step3_ok(mutant),
    "replaced=" .. k)

T:finish()
