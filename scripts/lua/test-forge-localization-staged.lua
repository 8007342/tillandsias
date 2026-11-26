-- @env PATH HOME
-- @trace order:792-7bt5, order:2410-g5vq, spec:default-image
--
-- test-forge-localization-staged.lua — every localized asset the forge DISPATCHES to is STAGED by
-- both image paths. Ported from the .sh of the same name (2410-g5vq).
--
-- WHY (792-7bt5). 440 lines of translated help lived outside the build context and were staged
-- by nothing, and the nix path staged 2 of 17 locale bundles and no help at all.
--   1 each images/default/help-<xx>.sh is COPYed by the Containerfile and cp'd by flake.nix
--   2 help.sh dispatches to help-${_LOCALE}.sh under the directory both paths stage into
--   3 flake.nix stages EVERY locale bundle (a glob), not a hand list
--   4 no stray copy of the help dispatcher exists outside images/default
-- Proof in a built artifact (ls inside the image) was run by hand on yoga 2026-09-29; this pins
-- the staging so a new translation cannot ship unstaged.
--
-- Usage: tillandsias-plan script run scripts/lua/test-forge-localization-staged.lua
-- Verdict: ok:forge-localization-staged:<n> arms | violation:...

local fixture = require "common.fixture"
local T = fixture.new("forge-localization-staged")
local CF, FL = fs.read("images/default/Containerfile"), fs.read("flake.nix")

-- Does `b` appear as a word on a COPY line (right after `COPY ` or after whitespace)?
local function copied(b)
    for l in (CF .. "\n"):gmatch("([^\n]*)\n") do
        if l:match("^COPY") then
            for w in l:gmatch("%S+") do if w == b then return true end end
        end
    end
    return false
end
local n, miss = 0, {}
for _, f in ipairs(fs.list("images/default") or {}) do
    local b = f:match("([^/]+)$")
    if b:match("^help%-.+%.sh$") then
        n = n + 1
        if not copied(b) then miss[#miss + 1] = "Containerfile does not COPY " .. b end
        if not FL:find("/usr/local/share/tillandsias/" .. b, 1, true) then miss[#miss + 1] = "flake.nix does not stage " .. b end
    end
end
T:arm("1 at least 4 translated help files, each staged by both paths", n >= 4 and #miss == 0, n .. " files; " .. table.concat(miss, "; "))
T:arm("2 help.sh dispatches under /usr/local/share/tillandsias",
    text.contains(fs.read("images/default/help.sh"), "/usr/local/share/tillandsias/help-${_LOCALE}.sh"))
T:arm("3 flake.nix stages every locale bundle", FL:find("cp ${forgeLocales}/*.sh ./etc/tillandsias/locales/", 1, true) ~= nil)
local stray = {}
for _, f in ipairs(fs.list("scripts") or {}) do
    local b = f:match("([^/]+)$")
    if b:match("^help.*%.sh$") then stray[#stray + 1] = b end
end
T:arm("4 no stray help dispatcher outside images/default", #stray == 0, table.concat(stray, " "))
T:finish()
