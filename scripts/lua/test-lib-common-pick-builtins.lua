#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH
-- @trace order:2742-wqdc, spec:default-image
--
-- test-lib-common-pick-builtins.lua — lib-common.sh's `$(cat f 2>/dev/null
-- || X)` file reads, now `{ v="$(<f)"; } 2>/dev/null || v=X`, and
-- claude_restore_cached_launcher's `| tail -1`, now ${x##*$'\n'} (2742-wqdc,
-- paying forge-helper-shell), run SIDE BY SIDE with what they replaced. Only
-- bash-3.2 forms are used: fixtures run lib-common.sh functions under darwin's
-- /bin/bash 3.2 (2731-pe98).
--
-- NOT ported, on purpose:
--   claude_version's `| head -1`: lib-common.sh runs under `set -euo
--   pipefail`, so its `|| version="?"` fires when the binary fails after
--   printing; a `read` cannot see that status.
--   `[ "$(cat f)" = x ]` became a local read first: `$(<f 2>/dev/null)` is NOT
--   the read form (a second redirection makes it an empty command).
--   _require_release_harness, the expert/spec-index readers (coordinator).
--
-- Known divergence, by construction and out of scope: a DIRECTORY at the path
-- (cat fails, so X; $(<dir) reads empty with status 0). Every ported path is a
-- stamp, pid, version or lock-holder FILE (the dart SDK's own version file included).
--
--   1 PREMISE  the file forks cat/tail 10 fewer times than before the bundle
--              (whole file: two sites sit in a nested function)
--   2 LAST     ${x##*$'\n'} after sort -V equals sort -V | tail -1 over 5 listings
--   3 SLURP    the read equals `cat f 2>/dev/null || echo X` over 5 file
--              states x 2 fallbacks, including a $(...) path, and prints
--              nothing on stderr
--   4 SET-E    under `set -e`, a failing producer or a missing file leaves the
--              ported lines running
--   5 MUTANT   the tail line without `|| true` aborts under `set -e`
--   6 MUTANT   the read without `{ ...; }` leaks the missing-file error to
--              stderr (the braces are what make 2>/dev/null reach it)
--
-- Usage: tillandsias-plan script run scripts/lua/test-lib-common-pick-builtins.lua
-- Verdict: ok:lib-common-pick-builtins:<n> arms | violation:... | skip:...

local fixture = require "common.fixture"
local T = fixture.new("lib-common-pick-builtins")
local SH = fixture.which("bash") or fixture.posix_shell()
local ROOT = fixture.repo_root()
local LIB = "images/default/lib-common.sh"
local TIP_LITERAL = '{ _last="$(<"$_stamp")"; }'

local added = text.trim(T:run{ "git", "log", "-n", "1", "--format=%H",
    "-SLC_ALL=C sort -V)\" || true", "--", LIB, cwd = ROOT }.stdout or "")
local pre_ref = added ~= "" and (added .. "^") or "HEAD"
local pr = T:run{ "git", "show", pre_ref .. ":" .. LIB, cwd = ROOT }
if pr.code ~= 0 then T:skip("no-pre-port-lib:" .. pre_ref .. " (shallow clone?)") end
local PRE, NOW = pr.stdout, fs.read(LIB)
-- The premise measures THIS bundle: its pre-port parent against the commit
-- that finished it (TIP_LITERAL's), not the live file, which later bundles
-- keep shrinking (2747-uhab broke a whole-file premise that read NOW).
local tip = text.trim(T:run{ "git", "log", "-n", "1", "--format=%H", "-S" .. TIP_LITERAL, "--", LIB, cwd = ROOT }.stdout or "")
if tip ~= "" then
    local tr = T:run{ "git", "show", tip .. ":" .. LIB, cwd = ROOT }
    if tr.code == 0 then NOW = tr.stdout end
end

local function forks(body)
    local n = 0
    for _, l in ipairs(text.lines(body)) do
        if not l:match("^%s*#") then
            local s = "\n" .. l:gsub("%$%(", "\n"):gsub("[|;`]", "\n"):gsub("&&", "\n")
            for seg in s:gmatch("\n([^\n]*)") do
                local w = seg:match("^%s*[!%(%{]?%s*([%w_%-]+)")
                if w == "tail" or w == "cat" then n = n + 1 end
            end
        end
    end
    return n
end
local old_n, new_n = forks(PRE), forks(NOW)
T:arm("1 PREMISE pre-port " .. pre_ref .. " forks cat/tail 10 more times than the port",
    old_n - new_n == 10, "old=" .. old_n .. " new=" .. new_n)

local W = T:scratch("picks")
local function sh(body)
    local r = T:run{ SH, "-s", cwd = W.abs, timeout_ms = 30000,
        env = { PATH = env.get("PATH") or "/usr/bin:/bin", HOME = W.abs, LC_ALL = "C" }, stdin = body .. "\n" }
    return text.trim(r.stdout or ""), r.code, r.stderr or ""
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

-- 5 file states: missing, empty, no newline, newline, trailing blank lines
local SETUP = "rm -rf s; mkdir s; : > s/empty; printf 'abc' > s/plain; printf '4242\\n' > s/nl; "
    .. "printf 'a b\\nc\\n\\n\\n' > s/blank; mkdir s/dir"
local STATES = { "s/missing", "s/empty", "s/plain", "s/nl", "s/blank" }
local body = { SETUP, "n=0" }
for _, st in ipairs(STATES) do
    for _, x in ipairs({ "", "0" }) do
        body[#body + 1] = ("f=%s; a=\"$(cat \"$f\" 2>/dev/null || echo '%s')\"; "
            .. "{ b=\"$(<\"$f\")\"; } 2>/dev/null || b='%s'; "
            .. "{ c=\"$(<\"$(printf %%s \"$f\")\")\"; } 2>/dev/null || c='%s'; "
            .. "[ \"$a\" = \"$b\" ] && [ \"$a\" = \"$c\" ] && n=$((n+1)) || echo \"diff:$f:%s:[$a]:[$b]:[$c]\"")
            :format(st, x, x, x, x)
    end
end
body[#body + 1] = "echo \"same:$n\""
local o3, _, e3 = sh(table.concat(body, "\n"))
T:arm("3 SLURP the read equals cat || echo X over 5 states x 2 fallbacks, silently",
    o3 == "same:10" and e3 == "", o3 .. " stderr=[" .. e3 .. "]")

local o4, c4 = sh("set -e\nw=\"$(false)\" || true; w=\"${w##*$'\\n'}\"\n"
    .. "{ v=\"$(<./no-such-file)\"; } 2>/dev/null || v=0\necho \"reached:[$w][$v]\"")
T:arm("4 SET-E a failing producer and a missing file leave the ported lines running",
    c4 == 0 and o4 == "reached:[][0]", "rc=" .. tostring(c4) .. " out=" .. o4)
local o5, c5 = sh("set -e\nw=\"$(false)\"; w=\"${w##*$'\\n'}\"\necho \"reached:[$w]\"")
T:arm("5 MUTANT without || true the tail line aborts under set -e", c5 ~= 0 and o5 == "",
    "rc=" .. tostring(c5) .. " out=" .. o5)
local o6, _, e6 = sh("v=\"$(<./no-such-file)\" 2>/dev/null || v=0\necho \"[$v]\"")
T:arm("6 MUTANT without braces the read leaks the missing-file error to stderr",
    o6 == "[0]" and e6:find("no-such-file", 1, true) ~= nil, "out=" .. o6 .. " stderr=[" .. e6 .. "]")

T:finish()
