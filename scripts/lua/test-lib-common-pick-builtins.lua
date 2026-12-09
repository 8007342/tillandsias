-- @env PATH
-- @trace order:2742-wqdc, spec:default-image
--
-- test-lib-common-pick-builtins.lua — claude_restore_cached_launcher's
-- `| tail -1`, after it became ${x##*$'\n'} (2742-wqdc, paying
-- forge-helper-shell), run SIDE BY SIDE with the pipeline it replaced. Only
-- bash-3.2 forms are used: fixtures run lib-common.sh functions under darwin's
-- /bin/bash 3.2 (2731-pe98).
--
-- claude_version's `| head -1` was NOT ported: lib-common.sh runs under
-- `set -euo pipefail`, so its `|| version="?"` fires when the binary fails
-- after printing, and a `read` cannot see that status. Both callers of
-- claude_restore_cached_launcher run it under `|| true`, so set -e is off
-- inside it and the `|| true` on the substitution changes nothing there.
--
--   1 PREMISE  the function forks tail once more before the port than after
--              it (else new is compared to new)
--   2 LAST     ${x##*$'\n'} over $(p | sort -V) equals `p | sort -V | tail -1`
--              over 5 versions/ listings
--   3 SET-E    under `set -e`, a failing producer leaves the ported line
--              running with an empty value
--   4 MUTANT   the same line without `|| true` aborts under `set -e`
--
-- Usage: tillandsias-plan script run scripts/lua/test-lib-common-pick-builtins.lua
-- Verdict: ok:lib-common-pick-builtins:<n> arms | violation:... | skip:...

local fixture = require "common.fixture"
local T = fixture.new("lib-common-pick-builtins")
local SH = fixture.which("bash") or fixture.posix_shell()
local ROOT = fixture.repo_root()
local LIB = "images/default/lib-common.sh"

local added = text.trim(T:run{ "git", "log", "-n", "1", "--format=%H",
    "-SLC_ALL=C sort -V)\" || true", "--", LIB, cwd = ROOT }.stdout or "")
local pre_ref = added ~= "" and (added .. "^") or "HEAD"
local pr = T:run{ "git", "show", pre_ref .. ":" .. LIB, cwd = ROOT }
if pr.code ~= 0 then T:skip("no-pre-port-lib:" .. pre_ref .. " (shallow clone?)") end
local PRE, NOW = pr.stdout, fs.read(LIB)

local NAME = "claude_restore_cached_launcher"
local function cut(lib)
    local f = ("\n" .. lib):match("\n(" .. NAME .. "%(%) {[^\n]*\n.-\n}\n)")
    if not f then T:refuse("no-subject", NAME .. "() is not in the lib text") end
    return f
end
local function forks(body)
    local n = 0
    for _, l in ipairs(text.lines(body)) do
        if not l:match("^%s*#") then
            local s = "\n" .. l:gsub("%$%(", "\n"):gsub("[|;`]", "\n"):gsub("&&", "\n")
            for seg in s:gmatch("\n([^\n]*)") do
                if seg:match("^%s*[!%(%{]?%s*([%w_%-]+)") == "tail" then n = n + 1 end
            end
        end
    end
    return n
end
local old_n, new_n = forks(cut(PRE)), forks(cut(NOW))
T:arm("1 PREMISE pre-port " .. pre_ref .. " forks tail once more than the port",
    old_n - new_n == 1, "old=" .. old_n .. " new=" .. new_n)

local W = T:scratch("picks")
local function sh(body)
    local r = T:run{ SH, "-s", cwd = W.abs, timeout_ms = 30000,
        env = { PATH = env.get("PATH") or "/usr/bin:/bin", HOME = W.abs, LC_ALL = "C" }, stdin = body .. "\n" }
    return text.trim(r.stdout or ""), r.code
end

local OUTS = { "printf '2.1.3\\n2.1.10\\n2.1.9\\n'", "printf '1.0.0\\n'", "printf ''",
    "printf '0.9\\n0.10'", "printf '2.0.0-beta\\n2.0.0\\n'" }
local lines = {}
for k, prod in ipairs(OUTS) do
    lines[#lines + 1] = "p() { " .. prod .. "; }"
    lines[#lines + 1] = "a=\"$(p | LC_ALL=C sort -V | tail -1)\"; b=\"$(p | LC_ALL=C sort -V)\" || true; b=\"${b##*$'\\n'}\"; "
        .. "[ \"$a\" = \"$b\" ] && echo same || echo \"diff:" .. k .. ":[$a]:[$b]\""
end
local o2 = sh(table.concat(lines, "\n"))
T:arm("2 LAST ${x##*$'\\n'} after sort -V equals sort -V | tail -1 over 5 listings",
    o2 == string.rep("same\n", #OUTS):sub(1, -2), o2)

local o3, c3 = sh("set -e\nw=\"$(false)\" || true; w=\"${w##*$'\\n'}\"\necho \"reached:[$w]\"")
T:arm("3 SET-E a failing producer leaves the ported line running under set -e",
    c3 == 0 and o3 == "reached:[]", "rc=" .. tostring(c3) .. " out=" .. o3)
local o4, c4 = sh("set -e\nw=\"$(false)\"; w=\"${w##*$'\\n'}\"\necho \"reached:[$w]\"")
T:arm("4 MUTANT without || true the line aborts under set -e", c4 ~= 0 and o4 == "",
    "rc=" .. tostring(c4) .. " out=" .. o4)

T:finish()
