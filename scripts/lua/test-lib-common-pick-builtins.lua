-- @env PATH
-- @trace order:2742-wqdc, spec:default-image
--
-- test-lib-common-pick-builtins.lua — claude_version's `| head -1` and
-- claude_restore_cached_launcher's `| tail -1`, after they became a `read`
-- and a parameter expansion (2742-wqdc, paying forge-helper-shell), run SIDE
-- BY SIDE with the pipelines they replaced. Only bash-3.2 forms are used:
-- fixtures run lib-common.sh functions under darwin's /bin/bash 3.2 (2731-pe98).
--
--   1 PREMISE  the two functions fork head/tail 2 more times before the port
--              than after it (else new is compared to new)
--   2 FIRST    `IFS= read -r v < <(p) || true` then ${v:-?} equals
--              `$(p | head -1)` then ${v:-?} over 6 --version outputs
--   3 LAST     ${x##*$'\n'} over $(p | sort -V) equals `p | sort -V | tail -1`
--              over 5 versions/ listings
--   4 SET-E    under `set -e`, a failing producer leaves both ported lines
--              running with an empty value, as the pipelines' head/tail did
--   5 MUTANT   the read without `|| true` aborts under `set -e` on output
--              with no final newline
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

local TOUCHED = { "claude_version", "claude_restore_cached_launcher" }
local function cut(lib, name)
    return ("\n" .. lib):match("\n(" .. name:gsub("[%-%.]", "%%%0") .. "%(%) {[^\n]*\n.-\n}\n)")
end
local function cut_all(lib)
    local out = {}
    for _, n in ipairs(TOUCHED) do
        local f = cut(lib, n)
        if not f then T:refuse("no-subject", n .. "() is not in the lib text") end
        out[#out + 1] = f
    end
    return table.concat(out)
end
local function forks(body)
    local n = 0
    for _, l in ipairs(text.lines(body)) do
        if not l:match("^%s*#") then
            local s = "\n" .. l:gsub("%$%(", "\n"):gsub("[|;`]", "\n"):gsub("&&", "\n")
            for seg in s:gmatch("\n([^\n]*)") do
                local w = seg:match("^%s*[!%(%{]?%s*([%w_%-]+)")
                if w == "tail" or w == "head" then n = n + 1 end
            end
        end
    end
    return n
end
local old_n, new_n = forks(cut_all(PRE)), forks(cut_all(NOW))
T:arm("1 PREMISE pre-port " .. pre_ref .. " forks head/tail 2 more times than the port",
    old_n - new_n == 2, "old=" .. old_n .. " new=" .. new_n)

local W = T:scratch("picks")
local function sh(body)
    local r = T:run{ SH, "-s", cwd = W.abs, timeout_ms = 30000,
        env = { PATH = env.get("PATH") or "/usr/bin:/bin", HOME = W.abs, LC_ALL = "C" }, stdin = body .. "\n" }
    return text.trim(r.stdout or ""), r.code
end
local function parity(label, outs, old, new)
    local lines = {}
    for k, prod in ipairs(outs) do
        lines[#lines + 1] = "p() { " .. prod .. "; }"
        lines[#lines + 1] = old .. "; " .. new .. "; [ \"$a\" = \"$b\" ] && echo same || echo \"diff:" .. k .. ":[$a]:[$b]\""
    end
    local o = sh(table.concat(lines, "\n"))
    T:arm(label, o == string.rep("same\n", #outs):sub(1, -2), o)
end

parity("2 FIRST read + ${v:-?} equals head -1 + ${v:-?} over 6 --version outputs", {
    "printf '2.1.3 (Claude Code)\\n'", "printf '2.1.3\\nupdate available\\n'", "printf ''",
    "printf 'no newline'", "printf '\\n2.0\\n'", "printf '  lead and trail  \\n'" },
    "a=\"$(p | head -1)\" || a=\"?\"; a=\"${a:-?}\"",
    "b=\"\"; IFS= read -r b < <(p) || true; b=\"${b:-?}\"")
parity("3 LAST ${x##*$'\\n'} after sort -V equals sort -V | tail -1 over 5 listings", {
    "printf '2.1.3\\n2.1.10\\n2.1.9\\n'", "printf '1.0.0\\n'", "printf ''",
    "printf '0.9\\n0.10'", "printf '2.0.0-beta\\n2.0.0\\n'" },
    "a=\"$(p | LC_ALL=C sort -V | tail -1)\"",
    "b=\"$(p | LC_ALL=C sort -V)\" || true; b=\"${b##*$'\\n'}\"")

local o4, c4 = sh("set -e\nv=\"\"; IFS= read -r v < <(false) || true\nw=\"$(false)\" || true; w=\"${w##*$'\\n'}\"\necho \"reached:[$v][$w]\"")
T:arm("4 SET-E failing producers leave both ported lines running under set -e",
    c4 == 0 and o4 == "reached:[][]", "rc=" .. tostring(c4) .. " out=" .. o4)
local o5, c5 = sh("set -e\nv=\"\"; IFS= read -r v < <(printf 'x')\necho \"reached:[$v]\"")
T:arm("5 MUTANT without || true the read aborts under set -e", c5 ~= 0 and o5 == "",
    "rc=" .. tostring(c5) .. " out=" .. o5)

T:finish()
