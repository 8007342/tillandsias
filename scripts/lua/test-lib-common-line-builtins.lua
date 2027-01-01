#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH
-- @trace order:2738-x9yj, spec:default-image
--
-- test-lib-common-line-builtins.lua — lib-common.sh's `| tail -n 1`,
-- `| tail -1 | tr -d '@'` and `| head -n1` line picks, after they became
-- parameter expansions (2738-x9yj, paying forge-helper-shell), run SIDE BY
-- SIDE with the pipelines they replaced. Only bash-3.2 expansions are used
-- (${x##*$'\n'}, ${x%%$'\n'*}, ${x//@/}): fixtures run lib-common.sh functions
-- under darwin's /bin/bash 3.2 (2731-pe98).
--
--   1 PREMISE  the touched functions fork tail/head/tr 6 more times before the
--              port than after it (else new is compared to new)
--   2 LAST     ${x##*$'\n'} over $(producer) equals `producer | tail -n 1` over
--              6 outputs (one line, several, none, no final newline, ...)
--   3 FIRST    ${x%%$'\n'*} equals `producer | head -n1` over the same 6
--   4 NPMVER   the harness_record_last_good pick equals
--              `grep -oE '@[0-9][^ ]*' | tail -1 | tr -d '@'` over 5 npm ls outputs
--   5 SET-E    under `set -e`, a failing producer leaves the ported line
--              running (rc 0, empty value), as the pipeline's tail did
--   6 MUTANT   the same line without `|| true` aborts under `set -e`
--
-- Known divergence, by construction and out of scope: output ENDING in blank
-- lines (tail -n 1 prints the blank line; $(...) strips it first). No --version
-- or corpus `root` output ends that way.
--
-- Usage: tillandsias-plan script run scripts/lua/test-lib-common-line-builtins.lua
-- Verdict: ok:lib-common-line-builtins:<n> arms | violation:... | skip:...

local fixture = require "common.fixture"
local T = fixture.new("lib-common-line-builtins")
local SH = fixture.which("bash") or fixture.posix_shell()
local ROOT = fixture.repo_root()
local LIB = "images/default/lib-common.sh"

local added = text.trim(T:run{ "git", "log", "-n", "1", "--format=%H",
    "-Sver=\"${ver##*$'\\n'}\"; ver=\"${ver//@/}\"", "--", LIB, cwd = ROOT }.stdout or "")
local pre_ref = added ~= "" and (added .. "^") or "HEAD"
local pr = T:run{ "git", "show", pre_ref .. ":" .. LIB, cwd = ROOT }
if pr.code ~= 0 then T:skip("no-pre-port-lib:" .. pre_ref .. " (shallow clone?)") end
local PRE, NOW = pr.stdout, fs.read(LIB)
-- Measure THIS bundle (2738-x9yj): the pre-port parent against the commit that
-- added the port, not the live file, which later bundles keep shrinking
-- (2748-zf5g removed populate_hot_paths' other tail and broke a NOW premise).
if added ~= "" then
    local tr = T:run{ "git", "show", added .. ":" .. LIB, cwd = ROOT }
    if tr.code == 0 then NOW = tr.stdout end
end

local TOUCHED = { "start_expert_serve_fail_soft", "harness_record_last_good", "ensure_openspec_pinned", "populate_hot_paths" }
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
                if w == "tail" or w == "head" or w == "tr" then n = n + 1 end
            end
        end
    end
    return n
end
local old_n, new_n = forks(cut_all(PRE)), forks(cut_all(NOW))
T:arm("1 PREMISE pre-port " .. pre_ref .. " forks tail/head/tr 6 more times than the port",
    old_n - new_n == 6, "old=" .. old_n .. " new=" .. new_n)

local W = T:scratch("lines")
local function sh(body)
    local r = T:run{ SH, "-s", cwd = W.abs, timeout_ms = 30000,
        env = { PATH = env.get("PATH") or "/usr/bin:/bin", HOME = W.abs, LC_ALL = "C" }, stdin = body .. "\n" }
    return text.trim(r.stdout or ""), r.code
end

local OUTS = { "printf '1.2.3\\n'", "printf 'warn: x\\n0.9.1\\n'", "printf ''", "printf 'a\\nb\\nc'",
    "printf '/srv/corpus/root\\n'", "printf 'only line no newline'" }
local function parity(label, outs, old, new)
    local lines = {}
    for k, prod in ipairs(outs) do
        lines[#lines + 1] = "p() { " .. prod .. "; }"
        lines[#lines + 1] = "a=\"$(" .. old .. ")\"; " .. new .. "; [ \"$a\" = \"$b\" ] && echo same || echo \"diff:" .. k .. ":[$a]:[$b]\""
    end
    local o = sh(table.concat(lines, "\n"))
    T:arm(label, o == string.rep("same\n", #outs):sub(1, -2), o)
end
parity("2 LAST ${x##*$'\\n'} equals tail -n 1 over 6 outputs", OUTS,
    "p | tail -n 1", "b=\"$(p)\" || true; b=\"${b##*$'\\n'}\"")
parity("3 FIRST ${x%%$'\\n'*} equals head -n1 over 6 outputs", OUTS,
    "p | head -n1", "b=\"$(p)\" || true; b=\"${b%%$'\\n'*}\"")
parity("4 NPMVER the last-good pick equals grep|tail -1|tr -d @ over 5 npm ls outputs", {
    "printf '/usr/local/lib\\n`-- opencode-ai@0.4.1\\n'",
    "printf '/usr/local/lib\\n+-- a@1.0.0\\n`-- b@2.3.4-beta.1\\n'",
    "printf '/usr/local/lib\\n`-- (empty)\\n'", "printf ''", "printf 'x@1.2.3 y@4.5.6'" },
    "p | grep -oE '@[0-9][^ ]*' | tail -1 | tr -d '@'",
    "b=\"$(p | grep -oE '@[0-9][^ ]*')\" || true; b=\"${b##*$'\\n'}\"; b=\"${b//@/}\"")

local o5, c5 = sh("set -e\nhave=\"$(false)\" || true; have=\"${have##*$'\\n'}\"\necho \"reached:[$have]\"")
T:arm("5 SET-E a failing producer leaves the ported line running under set -e",
    c5 == 0 and o5 == "reached:[]", "rc=" .. tostring(c5) .. " out=" .. o5)
local o6, c6 = sh("set -e\nhave=\"$(false)\"; have=\"${have##*$'\\n'}\"\necho \"reached:[$have]\"")
T:arm("6 MUTANT without || true the line aborts under set -e", c6 ~= 0 and o6 == "",
    "rc=" .. tostring(c6) .. " out=" .. o6)

T:finish()
