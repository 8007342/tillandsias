#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH
-- @trace order:2747-uhab, spec:default-image
--
-- test-lib-common-auth-builtins.lua — eight lib-common.sh forks, now bash-3.2
-- builtins (2747-uhab, paying forge-helper-shell), run SIDE BY SIDE with what
-- they replaced:
--   opencode_auth_contract_ok  jq probe JSON -> printf -v; grep -qF literal ->
--                              case; grep -Eq credentials line -> =~ line scan
--   opencode_actual_auth_ok    grep -Eq credentials line -> =~ line scan;
--                              tr-lowered provider -> grep -qiF <<<output
--   _pull_cache_evict_lru_if_over_cap  du -sm | awk '{print $1}' (x2) -> read
--   start_src_room_recorder    $(cat pidfile) -> $(<pidfile)
-- Only bash-3.2 forms: fixtures run lib-common.sh under darwin's /bin/bash 3.2.
--
-- COUNTER BLIND SPOT, stated so nobody books it as a port: the provider check
-- became `if ! grep -qiF -- "$p" <<<"$out"` (a here-string, which the sigpipe
-- guard asks for). That grep STILL FORKS, but neither this premise nor
-- check-carried-obligations.lua reads a command after `if !`, so both count it
-- gone. The counter falls by 9; real forks fall by 8.
--
--   1 PREMISE  the counter reads 9 fewer jq/grep/tr/awk/cat sites (8 real)
--   2 JSON     printf -v builds the probe JSON jq -Rsc built (pinned bytes;
--              side by side with jq when jq is on PATH)
--   3 LINE-ERE the =~ line scan agrees with printf | grep -Eq over 10
--              outputs x 2 counts
--   4 LITERAL  case *x* agrees with grep -qF over the same outputs
--   5 PROVIDER grep -qiF <<<lowercased output agrees with tr-lowered
--              grep -qF over 5 providers x 3 outputs
--   6 DU       read agrees with du -sm | awk '{print $1}' on a dir and a
--              missing one
--   7 MUTANT   a QUOTED "$re" (literal match in bash >= 3.2) disagrees with
--              grep -Eq, so the scan really is the regex one
--
-- Usage: tillandsias-plan script run scripts/lua/test-lib-common-auth-builtins.lua
-- Verdict: ok:lib-common-auth-builtins:<n> arms | violation:... | skip:...

local fixture = require "common.fixture"
local T = fixture.new("lib-common-auth-builtins")
local SH = fixture.which("bash") or fixture.posix_shell()
local ROOT = fixture.repo_root()
local LIB = "images/default/lib-common.sh"
local TIP_LITERAL = 'grep -qiF -- "$provider" <<<'

local added = text.trim(T:run{ "git", "log", "-n", "1", "--format=%H",
    "-Sprintf -v probe_content", "--", LIB, cwd = ROOT }.stdout or "")
local pre_ref = added ~= "" and (added .. "^") or "HEAD"
local pr = T:run{ "git", "show", pre_ref .. ":" .. LIB, cwd = ROOT }
if pr.code ~= 0 then T:skip("no-pre-port-lib:" .. pre_ref .. " (shallow clone?)") end
local PRE, NOW = pr.stdout, fs.read(LIB)
-- The premise measures THIS bundle: its pre-port parent against the commit
-- that finished it (TIP_LITERAL's), not the live file, which later bundles
-- keep shrinking (2747-uhab broke a whole-file premise that read NOW).
-- The OLDEST commit changing the literal is the one that added it; 2751-de95
-- removed it again, and a newest-first -n 1 picked that removal.
local tips = text.lines(text.trim(T:run{ "git", "log", "--format=%H", "-S" .. TIP_LITERAL, "--", LIB, cwd = ROOT }.stdout or ""))
local tip = tips[#tips] or ""
if tip ~= "" then
    local tr = T:run{ "git", "show", tip .. ":" .. LIB, cwd = ROOT }
    if tr.code == 0 then NOW = tr.stdout end
end

local COUNTED = { jq = true, grep = true, tr = true, awk = true, cat = true }
local function forks(body)
    local n = 0
    for _, l in ipairs(text.lines(body)) do
        if not l:match("^%s*#") then
            local s = "\n" .. l:gsub("%$%(", "\n"):gsub("[|;`]", "\n"):gsub("&&", "\n")
            for seg in s:gmatch("\n([^\n]*)") do
                local w = seg:match("^%s*[!%(%{]?%s*([%w_%-]+)")
                if w and COUNTED[w] then n = n + 1 end
            end
        end
    end
    return n
end
local old_n, new_n = forks(PRE), forks(NOW)
T:arm("1 PREMISE pre-port " .. pre_ref .. " reads 9 fewer jq/grep/tr/awk/cat sites (8 real forks) than the port",
    old_n - new_n == 9, "old=" .. old_n .. " new=" .. new_n)

local W = T:scratch("auth")
local function sh(body)
    local r = T:run{ SH, "-s", cwd = W.abs, timeout_ms = 30000,
        env = { PATH = env.get("PATH") or "/usr/bin:/bin", HOME = W.abs, LC_ALL = "C" }, stdin = body .. "\n" }
    return text.trim(r.stdout or ""), r.code
end
local function all_same(o, n) return o == string.rep("same\n", n):sub(1, -2) end

-- 2 JSON
local KEYS = { "tillandsias-probe-123-456-1765330000123456789", "tillandsias-probe-0-1-1765330000N",
    "tillandsias-probe-32767-99999-1765330000" }
local jq = fixture.which("jq")
local b2 = {}
for k, key in ipairs(KEYS) do
    local want = '{"tillandsias-contract-probe":{"type":"api","key":"' .. key .. '"}}'
    b2[#b2 + 1] = ("printf -v b '{\"tillandsias-contract-probe\":{\"type\":\"api\",\"key\":\"%%s\"}}' '%s'; "
        .. "w='%s'; [ \"$b\" = \"$w\" ] || echo \"diff:pin:%d:[$b]\"; "):format(key, want, k)
    if jq then
        b2[#b2] = b2[#b2] .. ("a=\"$(printf '%%s' '%s' | jq -Rsc '{\"tillandsias-contract-probe\":{type:\"api\",key:.}}')\"; "
            .. "[ \"$a\" = \"$b\" ] || echo \"diff:jq:%d:[$a]:[$b]\"; "):format(key, k)
    end
    b2[#b2] = b2[#b2] .. "echo same"
end
local o2 = sh(table.concat(b2, "\n"))
T:arm("2 JSON printf -v builds the probe JSON jq -Rsc built (" .. (jq and "jq side by side" or "pinned only: no jq") .. ")",
    all_same(o2, #KEYS), o2)

-- 3/4/7 over the same outputs
local OUTS = { "1 credential", "  11 credentials", "x1 credentials", "a\\n1 credentials\\nb", "",
    "2 credentials", "1 credentialsx", "nocount", "found 2 credentials\\n", "tillandsias-contract-probe 1 credential" }
local function scan(quoted)
    local re = quoted and '"$re"' or "$re"
    return "s=1; while IFS= read -r line || [ -n \"$line\" ]; do if [[ $line =~ " .. re
        .. " ]]; then s=0; break; fi; done <<<\"$o\""
end
local function body(new_scan)
    local b = {}
    for k, out in ipairs(OUTS) do
        for _, c in ipairs({ "1", "2" }) do
            b[#b + 1] = ("o=\"$(printf '%s')\"; re=\"(^|[^0-9])%s credentials?([^0-9]|\\$)\"; "
                .. "printf '%%s' \"$o\" | grep -Eq \"$re\" && g=0 || g=1; %s; "
                .. "[ \"$g\" = \"$s\" ] && echo same || echo \"diff:%d:%s:g=$g:s=$s\"")
                :format(out, c, new_scan, k, c)
        end
    end
    return table.concat(b, "\n")
end
local o3 = sh(body(scan(false)))
T:arm("3 LINE-ERE the =~ line scan agrees with grep -Eq over 10 outputs x 2 counts", all_same(o3, #OUTS * 2), o3)

local b4 = {}
for k, out in ipairs(OUTS) do
    b4[#b4 + 1] = ("o=\"$(printf '%s')\"; printf '%%s' \"$o\" | grep -qF tillandsias-contract-probe && g=0 || g=1; "
        .. "case \"$o\" in *tillandsias-contract-probe*) s=0 ;; *) s=1 ;; esac; "
        .. "[ \"$g\" = \"$s\" ] && echo same || echo \"diff:%d\""):format(out, k)
end
local o4 = sh(table.concat(b4, "\n"))
T:arm("4 LITERAL case *x* agrees with grep -qF over 10 outputs", all_same(o4, #OUTS), o4)

-- 5 PROVIDER
local PROVS = { "anthropic", "OpenAI", "OpenRouter", "x-AI", "google" }
local NOUTS = { "1 credentials\\nanthropic api\\n", "openrouter  api\\nopenai oauth", "x-ai api" }
local b5 = {}
for _, out in ipairs(NOUTS) do
    for _, p in ipairs(PROVS) do
        b5[#b5 + 1] = ("n=\"$(printf '%s')\"; p='%s'; "
            .. "printf '%%s' \"$n\" | grep -qF -- \"$(printf '%%s' \"$p\" | tr '[:upper:]' '[:lower:]')\" && g=0 || g=1; "
            .. "grep -qiF -- \"$p\" <<<\"$n\" && s=0 || s=1; "
            .. "[ \"$g\" = \"$s\" ] && echo same || echo \"diff:$p:g=$g:s=$s\""):format(out, p)
    end
end
local o5 = sh(table.concat(b5, "\n"))
T:arm("5 PROVIDER grep -qiF agrees with tr-lowered grep -qF over 5 providers x 3 outputs",
    all_same(o5, #PROVS * #NOUTS), o5)

-- 6 DU
local o6 = sh("mkdir -p d/e; printf 'xyz' > d/e/f\nfor r in d no-such-dir; do "
    .. "a=\"$(du -sm \"$r\" 2>/dev/null | awk '{print $1}')\"; "
    .. "b=\"\"; { read -r b _ || :; } < <(du -sm \"$r\" 2>/dev/null); "
    .. "[ \"$a\" = \"$b\" ] && echo same || echo \"diff:$r:[$a]:[$b]\"; done")
T:arm("6 DU read agrees with du -sm | awk on a dir and a missing one", all_same(o6, 2), o6)

local o7 = sh(body(scan(true)))
T:arm("7 MUTANT a quoted \"$re\" disagrees with grep -Eq somewhere", o7:find("diff:", 1, true) ~= nil, o7)

T:finish()
