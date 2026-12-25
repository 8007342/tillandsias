#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH
-- @trace order:2728-sj4h, spec:default-image
--
-- test-lib-common-tail-builtins.lua — the cut/tr/head tails in lib-common.sh
-- that became bash builtins or one fork (2728-sj4h, paying forge-helper-shell),
-- run SIDE BY SIDE with the pre-port pipelines on the same inputs. The
-- pre-port text is lib-common.sh at the parent of the commit that added
-- _tail_flat (HEAD while uncommitted).
--
--   1 PREMISE  the touched functions fork cut/tr/head 9 more times before the
--              port than after it (else new is compared to new)
--   2 FIELD    `| { read -r _h _ || :; printf ... }` equals `| cut -d' ' -f1`
--              over 5 inputs (a sha256sum line, a shasum line, empty, ...)
--   3 VERSION  read <(...) + ${have//[[:space:]]/} equals
--              `| head -n 1 | tr -d '[:space:]'` over 5 --version outputs
--   4 FLAT     the lib's _tail_flat equals `tail -n | tr '\n' ' ' | cut -c1-300`
--              over 6 ASCII files (absent, empty, no trailing newline, long)
--   5 PIN      the $(<file) read + expansion equals `tr -d ' \t\r\n' <file`
--              over 5 cli-version files (absent included)
--   6 MUTANT   a _tail_flat without the sentinel drops tr's trailing space
--              and disagrees on a three-line file
--
-- Usage: tillandsias-plan script run scripts/lua/test-lib-common-tail-builtins.lua
-- Verdict: ok:lib-common-tail-builtins:<n> arms | violation:... | skip:...

local fixture = require "common.fixture"
local T = fixture.new("lib-common-tail-builtins")
local SH = fixture.which("bash") or fixture.posix_shell()
local ROOT = fixture.repo_root()
local LIB = "images/default/lib-common.sh"

local added = text.trim(T:run{ "git", "log", "-n", "1", "--format=%H", "-S_tail_flat() {", "--", LIB, cwd = ROOT }.stdout or "")
local pre_ref = added ~= "" and (added .. "^") or "HEAD"
local pr = T:run{ "git", "show", pre_ref .. ":" .. LIB, cwd = ROOT }
if pr.code ~= 0 then T:skip("no-pre-port-lib:" .. pre_ref .. " (shallow clone?)") end
local PRE, NOW = pr.stdout, fs.read(LIB)

local TOUCHED = { "_forge_experts_source_hash", "opencode_render_contract_cached", "_require_harness",
    "ensure_openspec_pinned" }
-- claude_run_locked_refresh() ( ... ) is a subshell body: cut to the first ")" at column 0
local function cut_paren(lib, name)
    return ("\n" .. lib):match("\n(" .. name .. "%(%) %(\n.-\n%)\n)") or T:refuse("no-subject", name)
end

-- `name() {` (a trailing comment allowed) ... the first `}` at column 0
local function cut(lib, name)
    return ("\n" .. lib):match("\n(" .. name:gsub("[%-%.]", "%%%0") .. "%(%) {[^\n]*\n.-\n}\n)")
end
local function cut_all(lib, names)
    local out = {}
    for _, n in ipairs(names) do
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
                if w == "cut" or w == "tr" or w == "head" then n = n + 1 end
            end
        end
    end
    return n
end
local old_n, new_n = forks(cut_all(PRE, TOUCHED) .. cut_paren(PRE, "claude_run_locked_refresh")), forks(cut_all(NOW, TOUCHED) .. cut_paren(NOW, "claude_run_locked_refresh") .. cut_all(NOW, { "_tail_flat" }))
T:arm("1 PREMISE pre-port " .. pre_ref .. " forks cut/tr/head 9 more times than the port",
    old_n - new_n == 9, "old=" .. old_n .. " new=" .. new_n)

local W = T:scratch("tail")
local D = W.abs
local function sh(body)
    local r = T:run{ SH, "-s", cwd = D, timeout_ms = 30000,
        env = { PATH = env.get("PATH") or "/usr/bin:/bin", HOME = D, LC_ALL = "C" }, stdin = body .. "\n" }
    return text.trim(r.stdout or "") .. (r.code ~= 0 and ("|rc=" .. r.code .. "|" .. (r.stderr or "")) or "")
end

-- each case: a shell producer; the body compares old and new and prints same|diff:<k>
local function parity(label, cases, old, new)
    local lines = {}
    for k, prod in ipairs(cases) do
        lines[#lines + 1] = "p() { " .. prod .. "; }"
        lines[#lines + 1] = "a=\"$(" .. old .. ")\"; " .. new .. "; [ \"$a\" = \"$b\" ] && echo same || echo \"diff:" .. k .. ":[$a]:[$b]\""
    end
    local o = sh(table.concat(lines, "\n"))
    local ok = true
    for l in (o .. "\n"):gmatch("([^\n]*)\n") do if l ~= "same" then ok = false end end
    T:arm(label, ok and select(2, o:gsub("same", "")) == #cases, o)
end

parity("2 FIELD read-first-field equals cut -d' ' -f1 over 5 inputs", {
    "printf 'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855  -\\n'",
    "printf 'abc123  /tmp/x y\\n'", "printf ''", "printf 'onlyfield\\n'", "printf 'nonl  file'" },
    "p | cut -d' ' -f1", "b=\"$(p | { read -r _h _ || :; printf '%s' \"$_h\"; })\"")

parity("3 VERSION read <(...) and strip equals head -n 1 | tr -d '[:space:]' over 5 outputs", {
    "printf '1.2.3\\n'", "printf '  opencode 0.4.1 \\nsecond line\\n'", "printf ''", "printf 'v9\\tbeta\\r\\n'",
    "printf 'no newline'" },
    "p | head -n 1 | tr -d '[:space:]'", "have=keep; IFS= read -r have < <(p) || true; b=\"${have//[[:space:]]/}\"")

-- 4 FLAT
local FLAT = cut(NOW, "_tail_flat") or T:refuse("no-subject", "_tail_flat")
local long = string.rep("0123456789", 40)
fs.write(W.rel .. "/empty", "")
fs.write(W.rel .. "/one", "only line\n")
fs.write(W.rel .. "/three", "a\nb\nc\n")
fs.write(W.rel .. "/five", "1\n2\n3\n4\n5\n")
fs.write(W.rel .. "/nonl", "x\ny")
fs.write(W.rel .. "/long", long .. "\n" .. long .. "\n")
local flat_body = FLAT .. "\nfor f in absent empty one three five nonl long; do\n"
    .. "  a=\"$(tail -3 \"$f\" 2>/dev/null | tr '\\n' ' ' | cut -c1-300)\"; b=\"$(_tail_flat 3 \"$f\")\"\n"
    .. "  [ \"$a\" = \"$b\" ] && echo same || echo \"diff:$f:[$a]:[$b]\"\ndone"
local fo = sh(flat_body)
T:arm("4 FLAT _tail_flat equals tail|tr|cut over 7 files", fo == string.rep("same\n", 7):sub(1, -2), fo)

-- 5 PIN
fs.write(W.rel .. "/pin1", "0.9.1\n")
fs.write(W.rel .. "/pin2", " 1.0.0 \r\n")
fs.write(W.rel .. "/pin3", "")
fs.write(W.rel .. "/pin4", "2.3\t4\n\n")
local po = sh("for f in pin1 pin2 pin3 pin4 absent; do\n"
    .. "  a=\"$(tr -d ' \\t\\r\\n' <\"$f\" 2>/dev/null)\"\n"
    .. "  { pin=\"$(<\"$f\")\"; } 2>/dev/null || pin=\"\"; b=\"${pin//[$' \\t\\r\\n']/}\"\n"
    .. "  [ \"$a\" = \"$b\" ] && echo same || echo \"diff:$f:[$a]:[$b]\"\ndone")
T:arm("5 PIN $(<file) read equals tr -d over 5 files", po == string.rep("same\n", 5):sub(1, -2), po)

-- 6 MUTANT
local MUT = FLAT:gsub("; printf x%)", ")"):gsub("\n    t=\"%${t%%x}\"", "")
local mo = sh(MUT .. "\na=\"$(tail -3 three 2>/dev/null | tr '\\n' ' ' | cut -c1-300)\"; b=\"$(_tail_flat 3 three)\"\n"
    .. "[ \"$a\" = \"$b\" ] && echo same || echo differ")
T:arm("6 MUTANT a sentinel-less _tail_flat disagrees on a three-line file", MUT ~= FLAT and mo == "differ",
    "mutated=" .. tostring(MUT ~= FLAT) .. " out=" .. mo)

T:finish()
