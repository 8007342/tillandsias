#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:792-7bt5, spec:default-image
--
-- test-forge-localization-staged.lua — every localized asset the forge
-- DISPATCHES to is STAGED by both image paths (792-7bt5: 440 lines of
-- translated help lived outside the build context and were staged by nothing,
-- and the nix path staged 2 of 17 locale bundles and no help at all).
-- Lua port of the .sh fixture; pure file reads.
--   1 each images/default/help-<xx>.sh is COPYed by the Containerfile and staged by flake.nix
--   2 help.sh dispatches to help-${_LOCALE}.sh under the directory both paths stage into
--   3 flake.nix stages EVERY locale bundle (a glob), not a hand list
--   4 no stray copy of the help dispatcher exists under scripts/
--
-- Usage: tillandsias-plan script run scripts/lua/test-forge-localization-staged.lua [-- <root>]
-- Verdict: ok:forge-localization-staged:<n> arms | violation:forge-localization-staged:<n>-failed

local NAME = "forge-localization-staged"
local ROOT = (arg and arg[1] and arg[1] ~= "") and arg[1] or "."

local passed, failed = 0, {}
local function arm(name, cond, got)
    if cond then passed = passed + 1; out.line("ok:   " .. name)
    else out.line("FAIL: " .. name .. " — " .. tostring(got)); failed[#failed + 1] = name end
end
local function rd(rel)
    local ok, s = pcall(fs.read, ROOT .. "/" .. rel)
    return ok and s or nil
end
local function basenames(dir, pat)
    local base = (ROOT == "." and dir) or (ROOT .. "/" .. dir)
    local ok, walked = pcall(fs.walk, base)
    local found = {}
    if not ok or not walked then return found end
    -- fs.walk answers paths without a leading "./"; normalise both sides.
    local prefix = (base:gsub("^%./", "")) .. "/"
    for _, f in ipairs(walked) do
        f = f:gsub("^%./", "")
        local rel = f:sub(#prefix + 1)
        if f:sub(1, #prefix) == prefix and not rel:find("/", 1, true) and rel:match(pat) then
            found[#found + 1] = rel
        end
    end
    table.sort(found)
    return found
end

local CF, FL, HELP = rd("images/default/Containerfile"), rd("flake.nix"), rd("images/default/help.sh")
if not CF or not FL or not HELP then
    verdict.could_not_run(NAME, "cannot read Containerfile, flake.nix or help.sh under " .. ROOT)
end

-- A word on a COPY line: right after `COPY ` or after whitespace, followed by whitespace or end.
local function copied(b)
    for _, l in ipairs(text.lines(CF)) do
        if l:sub(1, 5) == "COPY " then
            for w in l:sub(6):gmatch("%S+") do if w == b then return true end end
        end
    end
    return false
end

local helps, missing = basenames("images/default", "^help%-.+%.sh$"), {}
for _, b in ipairs(helps) do
    if not copied(b) then missing[#missing + 1] = "Containerfile does not COPY " .. b end
    if not FL:find("/usr/local/share/tillandsias/" .. b, 1, true) then
        missing[#missing + 1] = "flake.nix does not stage " .. b
    end
end
arm("1 " .. #helps .. " translated help files, each staged by both paths",
    #helps >= 4 and #missing == 0,
    #helps < 4 and ("found " .. #helps .. " (want >= 4)") or table.concat(missing, "; "))
arm("2 help.sh dispatches under /usr/local/share/tillandsias",
    HELP:find("/usr/local/share/tillandsias/help-${_LOCALE}.sh", 1, true) ~= nil, "dispatch path changed")
arm("3 flake.nix stages every locale bundle",
    FL:find("cp ${forgeLocales}/*.sh ./etc/tillandsias/locales/", 1, true) ~= nil, "a hand list of locale bundles")
local stray = basenames("scripts", "^help.*%.sh$")
arm("4 no stray help dispatcher outside images/default", #stray == 0, "stray: " .. table.concat(stray, " "))

if #failed > 0 then verdict.emit("violation:" .. NAME .. ":" .. #failed .. "-failed", 1) end
verdict.emit("ok:" .. NAME .. ":" .. passed .. " arms", 0)
