#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH
-- @trace order:2748-zf5g, spec:default-image
--
-- test-lib-common-tally-builtins.lua — six lib-common.sh forks, now bash-3.2
-- builtins (2748-zf5g, paying forge-helper-shell), run SIDE BY SIDE with what
-- they replaced:
--   forge_tillandsia_species      cat "$f" -> printf '%s\n' "$(<"$f")"
--                                 (its one caller is $(...))
--   ensure_forge_harnesses        ${HOSTNAME:-$(cat /etc/hostname)} -> a read
--   harness_missing_fatal         | tail -n 12 then | sed 's/^/  /' -> one
--                                 bash-3.2 array loop (two forks)
--   _pull_cache_evict_lru_if_over_cap  | cut -f2- -> ${f#*$'\t'} per line
--   populate_hot_paths            $(tail -n 1 err) -> $(<err) + ${x##*$'\n'}
-- The same bundle fixes the counter itself (check-carried-obligations.lua
-- now reads a command after if/elif/while/until/then/do/else/time), so this
-- premise strips those words too.
--
-- Known divergence, by construction and out of scope: an err file ENDING in
-- blank lines (tail -n 1 prints the blank; $(...) strips it first). cp's
-- stderr does not end that way.
--
--   1 PREMISE  the bundle removes 6 cat/tail/sed/cut forks
--   2 SPECIES  $(printf + $(<f)) equals $(cat f) over 4 file contents
--   3 HOST     the read equals ${HOSTNAME:-$(cat f)} over HOSTNAME set/empty
--              x file present/missing
--   4 LAST12   the array loop equals | tail -n 12 | sed 's/^/  /' over
--              0, 1, 12, 13 and 30 lines
--   5 CUT      ${f#*$'\t'} equals cut -f2- over 4 lines
--   6 TAIL1    ${x##*$'\n'} over $(<err) equals tail -n 1 over 4 err files
--   7 MUTANT   the loop keeping 13 (an off-by-one) disagrees with tail -n 12
--
-- Usage: tillandsias-plan script run scripts/lua/test-lib-common-tally-builtins.lua
-- Verdict: ok:lib-common-tally-builtins:<n> arms | violation:... | skip:...

local fixture = require "common.fixture"
local T = fixture.new("lib-common-tally-builtins")
local SH = fixture.which("bash") or fixture.posix_shell()
local ROOT = fixture.repo_root()
local LIB = "images/default/lib-common.sh"
local FIRST_LITERAL = "f=\"${f#*$'\\t'}\""
local TIP_LITERAL = FIRST_LITERAL

local added = text.trim(T:run{ "git", "log", "-n", "1", "--format=%H", "-S" .. FIRST_LITERAL, "--", LIB, cwd = ROOT }.stdout or "")
local pre_ref = added ~= "" and (added .. "^") or "HEAD"
local pr = T:run{ "git", "show", pre_ref .. ":" .. LIB, cwd = ROOT }
if pr.code ~= 0 then T:skip("no-pre-port-lib:" .. pre_ref .. " (shallow clone?)") end
local PRE, NOW = pr.stdout, fs.read(LIB)
-- Measure THIS bundle: the pre-port parent against the commit that finished it.
local tip = text.trim(T:run{ "git", "log", "-n", "1", "--format=%H", "-S" .. TIP_LITERAL, "--", LIB, cwd = ROOT }.stdout or "")
if tip ~= "" then
    local tr = T:run{ "git", "show", tip .. ":" .. LIB, cwd = ROOT }
    if tr.code == 0 then NOW = tr.stdout end
end

local COUNTED = { cat = true, tail = true, sed = true, cut = true }
local RESERVED = { ["if"] = true, ["elif"] = true, ["while"] = true, ["until"] = true,
    ["then"] = true, ["do"] = true, ["else"] = true, ["time"] = true }
local function forks(body)
    local n = 0
    for _, l in ipairs(text.lines(body)) do
        if not l:match("^%s*#") then
            local s = "\n" .. l:gsub("%$%(", "\n"):gsub("[|;`]", "\n"):gsub("&&", "\n")
            for seg in s:gmatch("\n([^\n]*)") do
                local rest = seg
                while true do
                    local nxt = rest:match("^%s*[!%(%{]%s*(.*)$")
                    if not nxt then
                        local kw, after = rest:match("^%s*(%a+)%s+(.*)$")
                        if kw and RESERVED[kw] then nxt = after end
                    end
                    if not nxt or nxt == rest then break end
                    rest = nxt
                end
                local w = rest:match("^%s*([%w_%-]+)")
                if w and COUNTED[w] then n = n + 1 end
            end
        end
    end
    return n
end
local old_n, new_n = forks(PRE), forks(NOW)
T:arm("1 PREMISE pre-port " .. pre_ref .. " forks cat/tail/sed/cut 6 more times than the port",
    old_n - new_n == 6, "old=" .. old_n .. " new=" .. new_n)

local W = T:scratch("tally")
local function sh(body)
    local r = T:run{ SH, "-s", cwd = W.abs, timeout_ms = 30000,
        env = { PATH = env.get("PATH") or "/usr/bin:/bin", HOME = W.abs, LC_ALL = "C" }, stdin = body .. "\n" }
    return text.trim(r.stdout or ""), r.code
end
local function all_same(o, n) return o == string.rep("same\n", n):sub(1, -2) end
local function cmp_line(tag) return "[ \"$a\" = \"$b\" ] && echo same || echo \"diff:" .. tag .. ":[$a]:[$b]\"" end

-- 2 SPECIES
local SPEC = { "'aeranthos\\n'", "'ionantha'", "'stricta\\n\\n\\n'", "'a\\nb\\n'" }
local b2 = {}
for k, c in ipairs(SPEC) do
    b2[#b2 + 1] = ("printf %s > sp; a=\"$(cat sp)\"; b=\"$(printf '%%s\\n' \"$(<sp)\")\"; %s"):format(c, cmp_line(k))
end
local o2 = sh(table.concat(b2, "\n"))
T:arm("2 SPECIES $(printf + $(<f)) equals $(cat f) over 4 contents", all_same(o2, #SPEC), o2)

-- 3 HOST (the path is a stand-in for /etc/hostname)
local b3 = {}
for _, hn in ipairs({ "set-host", "" }) do
    for _, present in ipairs({ true, false }) do
        b3[#b3 + 1] = (present and "printf 'file-host\\n' > hn" or "rm -f hn") .. "; HOSTNAME='" .. hn .. "'; "
            .. "a=\"${HOSTNAME:-$(cat hn 2>/dev/null)}\"; "
            .. "b=\"${HOSTNAME:-}\"; [ -n \"$b\" ] || { b=\"$(<hn)\"; } 2>/dev/null || b=\"\"; "
            .. cmp_line(hn .. ":" .. tostring(present))
    end
end
local o3 = sh(table.concat(b3, "\n"))
T:arm("3 HOST the read equals ${HOSTNAME:-$(cat f)} over 2 x 2 states", all_same(o3, 4), o3)

-- 4 LAST12 and 7 MUTANT
local function last12(keep)
    return "b=\"$( { got=\"$(grep -F 'harness |' lc 2>/dev/null)\" || got=\"\"; [ -n \"$got\" ] || exit 0; "
        .. "_hl=(); while IFS= read -r _l; do _hl[${#_hl[@]}]=\"$_l\"; done <<<\"$got\"; "
        .. "_i=$(( ${#_hl[@]} > " .. keep .. " ? ${#_hl[@]} - " .. keep .. " : 0 )); "
        .. "while [ \"$_i\" -lt \"${#_hl[@]}\" ]; do printf '  %s\\n' \"${_hl[_i]}\"; _i=$((_i + 1)); done; } 2>&1)\""
end
local function b4(keep)
    local b = {}
    for _, n in ipairs({ 0, 1, 12, 13, 30 }) do
        b[#b + 1] = ": > lc; i=1; while [ $i -le " .. n .. " ]; do printf '[lifecycle] harness | line %s  \\\\ x\\n' $i >> lc; "
            .. "printf 'other %s\\n' $i >> lc; i=$((i+1)); done; "
            .. "a=\"$( { got=\"$(grep -F 'harness |' lc 2>/dev/null | tail -n 12)\" || got=\"\"; [ -n \"$got\" ] || exit 0; "
            .. "printf '%s\\n' \"$got\" | sed 's/^/  /'; } 2>&1)\"; " .. last12(keep) .. "; " .. cmp_line(n)
    end
    return table.concat(b, "\n")
end
local o4 = sh(b4(12))
T:arm("4 LAST12 the array loop equals tail -n 12 | sed 's/^/  /' over 0/1/12/13/30 lines", all_same(o4, 5), o4)

-- 5 CUT
local LINES = { "'1765.5\\t/c/a'", "'1765.5\\t/c/with\\ttab'", "'no-tab-line'", "'1\\t'" }
local b5 = {}
for k, l in ipairs(LINES) do
    b5[#b5 + 1] = ("x=\"$(printf %s)\"; a=\"$(printf '%%s\\n' \"$x\" | cut -f2-)\"; b=\"${x#*$'\\t'}\"; %s"):format(l, cmp_line(k))
end
local o5 = sh(table.concat(b5, "\n"))
T:arm("5 CUT ${f#*$'\\t'} equals cut -f2- over 4 lines", all_same(o5, #LINES), o5)

-- 6 TAIL1
local ERRS = { nil, "'cp: cannot stat x\\n'", "'one\\ntwo\\nthree\\n'", "'no newline'" }
local b6 = {}
for k = 1, 4 do
    local e = ERRS[k]
    b6[#b6 + 1] = (e and ("printf %s > err"):format(e) or "rm -f err") .. "; "
        .. "a=\"$(tail -n 1 err 2>/dev/null || true)\"; { b=\"$(<err)\"; } 2>/dev/null || b=\"\"; b=\"${b##*$'\\n'}\"; " .. cmp_line(k)
end
local o6 = sh(table.concat(b6, "\n"))
T:arm("6 TAIL1 ${x##*$'\\n'} over $(<err) equals tail -n 1 over 4 err files", all_same(o6, 4), o6)

local o7 = sh(b4(13))
T:arm("7 MUTANT keeping 13 lines disagrees with tail -n 12", o7:find("diff:", 1, true) ~= nil, o7)

T:finish()
