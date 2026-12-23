#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH
-- @trace order:2751-de95, spec:default-image
--
-- test-lib-common-case-builtins.lua — eight grep/sed/tr forks in lib-common.sh,
-- now bash-3.2 builtins (2751-de95, paying forge-helper-shell), run SIDE BY
-- SIDE with what they replaced:
--   init_runtime_ca_trust   grep -q '^BEGIN$' / '^END$' (x2) -> read loop + case
--   probe_mirror_reachable  grep -qi 'a\|b\|c' <<<out -> [[ =~ ]] under nocasematch
--   harness_contract_ok     printf | grep -qF flag -> case *"$f"*
--   harness_release_asset   grep -qw avx2 cpuinfo -> $(<f) + [[ =~ ]] word regex
--   opencode_actual_auth_ok sed CSI strip + tr lower + grep -qiF provider ->
--                           right-to-left =~ strip, scans under nocasematch
-- Only bash-3.2 forms: fixtures run lib-common.sh under darwin's /bin/bash 3.2.
--
-- KNOWN DIVERGENCE, out of scope: the CSI strip removes from the RIGHT and
-- re-scans, so a sequence that only forms once an inner one is removed
-- (ESC[1 ESC[0m m) is stripped too, where sed's single left-to-right pass
-- leaves ESC[1m. opencode's `auth list` output does not nest escapes.
--
--   1 PREMISE  the pre-port parent reads 8 more grep/sed/tr sites than the
--              bundle commit (reserved words stripped, as 2748-zf5g's counter)
--   2 PEM      the read loop agrees with the two grep -q over 9 files
--   3 DNS      nocasematch =~ agrees with grep -qi over 8 outputs, and leaves
--              nocasematch as it found it (set and unset)
--   4 FLAG     case *"$f"* agrees with grep -qF over 6 flags x 2 help texts
--   5 AVX2     the word regex agrees with grep -qw over 8 cpuinfo files
--   6 AUTH     strip + nocasematch scans agree with sed | tr | grep over
--              6 outputs x 4 providers, and the stripped text equals sed's
--   7 MUTANT   the provider scan WITHOUT nocasematch disagrees somewhere
--
-- Usage: tillandsias-plan script run scripts/lua/test-lib-common-case-builtins.lua
-- Verdict: ok:lib-common-case-builtins:<n> arms | violation:... | skip:...

local fixture = require "common.fixture"
local T = fixture.new("lib-common-case-builtins")
local SH = fixture.which("bash") or fixture.posix_shell()
local ROOT = fixture.repo_root()
local LIB = "images/default/lib-common.sh"

-- The premise measures THIS bundle: the commit that added the CSI strip
-- against its parent, never the live file, which later bundles shrink.
-- The OLDEST commit changing the literal added it; a later port may remove it.
local adds = text.lines(text.trim(T:run{ "git", "log", "--format=%H",
    "-Slocal _csi_re=", "--", LIB, cwd = ROOT }.stdout or ""))
local bundle = adds[#adds] or ""
if bundle == "" then T:skip("no-bundle-commit (shallow clone?)") end
local pr = T:run{ "git", "show", bundle .. "^:" .. LIB, cwd = ROOT }
local nr = T:run{ "git", "show", bundle .. ":" .. LIB, cwd = ROOT }
if pr.code ~= 0 or nr.code ~= 0 then T:skip("no-pre-port-lib:" .. bundle .. "^ (shallow clone?)") end

local COUNTED = { grep = true, sed = true, tr = true }
local RESERVED = { ["if"] = true, ["elif"] = true, ["while"] = true, ["until"] = true,
    ["then"] = true, ["do"] = true, ["else"] = true, ["time"] = true, ["!"] = true }
local function forks(body)
    local n = 0
    for _, l in ipairs(text.lines(body)) do
        if not l:match("^%s*#") then
            local s = "\n" .. l:gsub("%$%(", "\n"):gsub("[|;`]", "\n"):gsub("&&", "\n")
            for seg in s:gmatch("\n([^\n]*)") do
                local rest = seg:gsub("^%s*[%(%{]?%s*", "")
                while true do
                    local w, tail = rest:match("^(%S+)%s+(.*)$")
                    if w and RESERVED[w] then rest = tail else break end
                end
                local w = rest:match("^([%w_%-]+)")
                if w and COUNTED[w] then n = n + 1 end
            end
        end
    end
    return n
end
local old_n, new_n = forks(pr.stdout), forks(nr.stdout)
T:arm("1 PREMISE " .. bundle:sub(1, 9) .. "^ reads 8 more grep/sed/tr sites than the bundle commit",
    old_n - new_n == 8, "old=" .. old_n .. " new=" .. new_n)

local W = T:scratch("case")
local function sh(body)
    local r = T:run{ SH, "-s", cwd = W.abs, timeout_ms = 30000,
        env = { PATH = env.get("PATH") or "/usr/bin:/bin", HOME = W.abs, LC_ALL = "C" }, stdin = body .. "\n" }
    return text.trim(r.stdout or ""), r.code
end
local function all_same(o, n) return o == string.rep("same\n", n):sub(1, -2) end

-- 2 PEM: printf formats written to files, each judged both ways.
local PEMS = { "-----BEGIN CERTIFICATE-----\\nAAA\\n-----END CERTIFICATE-----\\n",
    "-----BEGIN CERTIFICATE-----\\nAAA\\n-----END CERTIFICATE-----",
    "-----BEGIN CERTIFICATE-----\\nAAA\\n", "AAA\\n-----END CERTIFICATE-----\\n",
    "-----BEGIN CERTIFICATE-----\\r\\n-----END CERTIFICATE-----\\r\\n",
    " -----BEGIN CERTIFICATE-----\\n-----END CERTIFICATE-----\\n", "",
    "junk\\n-----BEGIN CERTIFICATE-----\\nx\\n-----END CERTIFICATE-----\\njunk\\n",
    "-----BEGIN CERTIFICATE-----x\\n-----END CERTIFICATE-----\\n" }
local b2 = {}
for k, p in ipairs(PEMS) do
    b2[#b2 + 1] = ("printf '%s' > pem; "
        .. "if ! grep -q '^-----BEGIN CERTIFICATE-----$' pem || ! grep -q '^-----END CERTIFICATE-----$' pem; then g=1; else g=0; fi; "
        .. "b=1; e=1; while IFS= read -r l || [ -n \"$l\" ]; do case \"$l\" in "
        .. "'-----BEGIN CERTIFICATE-----') b=0 ;; '-----END CERTIFICATE-----') e=0 ;; esac; done <pem || b=1; "
        .. "if [ \"$b\" -ne 0 ] || [ \"$e\" -ne 0 ]; then s=1; else s=0; fi; "
        .. "[ \"$g\" = \"$s\" ] && echo same || echo \"diff:%d:g=$g:s=$s\""):format(p, k)
end
local o2 = sh(table.concat(b2, "\n"))
T:arm("2 PEM the read loop agrees with two grep -q over 9 files", all_same(o2, #PEMS), o2)

-- 3 DNS
local DNS = { "fatal: unable to look up mirror (port 9418)", "ssh: Could not resolve hostname x",
    "git: Name or service not known", "FATAL: UNABLE TO LOOK UP x", "could not RESOLVE host",
    "fatal: repository not found", "", "line1\\nname or service NOT known\\nline3" }
local b3 = {}
for k, out in ipairs(DNS) do
    for _, pre in ipairs({ "shopt -u nocasematch", "shopt -s nocasematch" }) do
        b3[#b3 + 1] = ("%s; o=\"$(printf '%s')\"; "
            .. "grep -qi \"unable to look up\\|Name or service not known\\|Could not resolve\" <<<\"$o\" && g=0 || g=1; "
            .. "shopt -q nocasematch && w=on || w=off; "
            .. "s=1; nc=1; re='unable to look up|Name or service not known|Could not resolve'; "
            .. "shopt -q nocasematch && nc=0; shopt -s nocasematch; [[ $o =~ $re ]] && s=0; "
            .. "[ \"$nc\" -eq 0 ] || shopt -u nocasematch; shopt -q nocasematch && a=on || a=off; "
            .. "[ \"$g\" = \"$s\" ] && [ \"$w\" = \"$a\" ] && echo same || echo \"diff:%d:g=$g:s=$s:$w>$a\""):format(pre, out, k)
    end
end
local o3 = sh(table.concat(b3, "\n"))
T:arm("3 DNS nocasematch =~ agrees with grep -qi over 8 outputs and restores nocasematch",
    all_same(o3, #DNS * 2), o3)

-- 4 FLAG
local FLAGS = { "--model", "-p", "--print", "--a*b", "--[x]", "--absent" }
local HELPS = { "Usage: x [--model M] -p\\n  --print  print\\n  --a*b star", "--a?b\\n--[x] y" }
local b4 = {}
for _, h in ipairs(HELPS) do
    for _, f in ipairs(FLAGS) do
        b4[#b4 + 1] = ("h=\"$(printf '%s')\"; f='%s'; printf '%%s' \"$h\" | grep -qF -- \"$f\" && g=0 || g=1; "
            .. "case \"$h\" in *\"$f\"*) s=0 ;; *) s=1 ;; esac; "
            .. "[ \"$g\" = \"$s\" ] && echo same || echo \"diff:$f:g=$g:s=$s\""):format(h, f)
    end
end
local o4 = sh(table.concat(b4, "\n"))
T:arm("4 FLAG case *\"$f\"* agrees with grep -qF over 6 flags x 2 help texts", all_same(o4, #FLAGS * #HELPS), o4)

-- 5 AVX2
local CPUS = { "flags\\t\\t: fpu avx avx2 fma\\n", "avx2", "flags : avx512f\\n", "flags : xavx2\\n",
    "flags : avx2_x\\n", "flags : avx2-x\\n", "a\\navx2\\nb\\n", "-" }
local b5 = {}
for k, c in ipairs(CPUS) do
    local mk = c == "-" and "rm -f cpu" or ("printf '%s' > cpu"):format(c)
    b5[#b5 + 1] = (mk .. "; grep -qw avx2 cpu 2>/dev/null && g=0 || g=1; "
        .. "ci=\"\"; s=1; w='(^|[^[:alnum:]_])avx2([^[:alnum:]_]|$)'; "
        .. "{ ci=\"$(<cpu)\"; } 2>/dev/null || ci=\"\"; [[ $ci =~ $w ]] && s=0; "
        .. "[ \"$g\" = \"$s\" ] && echo same || echo \"diff:%d:g=$g:s=$s\""):format(k)
end
local o5 = sh(table.concat(b5, "\n"))
T:arm("5 AVX2 the word regex agrees with grep -qw over 8 cpuinfo files", all_same(o5, #CPUS), o5)

-- 6 AUTH, and 7 the same body with nocasematch left off
local AUTHS = { "\\033[1m1 credentials\\033[0m\\n\\033[36mAnthropic\\033[0m api",
    "2 Credentials\\nOpenAI oauth\\nOPENROUTER api", "\\033[2K\\033[1;32m1 credential\\033[m\\nx-ai api",
    "", "anthropic\\n", "\\033[0m" }
local PROVS = { "anthropic", "OpenAI", "openrouter", "x-AI" }
local function auth_body(nocase)
    local b = { "csi=$'^(.*)\\033\\\\[[0-9;]*[[:alpha:]](.*)$'" }
    for k, a in ipairs(AUTHS) do
        b[#b + 1] = ("o=\"$(printf '%s')\"; "
            .. "old=\"$(printf '%%s' \"$o\" | sed $'s/\\033\\\\[[0-9;]*[[:alpha:]]//g' | tr '[:upper:]' '[:lower:]')\"; "
            .. "raw=\"$(printf '%%s' \"$o\" | sed $'s/\\033\\\\[[0-9;]*[[:alpha:]]//g')\"; "
            .. "n=\"$o\"; while [[ $n =~ $csi ]]; do n=\"${BASH_REMATCH[1]}${BASH_REMATCH[2]}\"; done; "
            .. "[ \"$n\" = \"$raw\" ] || echo \"diff:strip:%d\"; "
            .. "re='(^|[^0-9])1 credentials?([^0-9]|$)'; "
            .. "printf '%%s' \"$old\" | grep -Eq \"$re\" && gc=0 || gc=1; "
            .. "%s sc=1; while IFS= read -r l || [ -n \"$l\" ]; do if [[ $l =~ $re ]]; then sc=0; break; fi; done <<<\"$n\"; "
            .. "[ \"$gc\" = \"$sc\" ] && echo same || echo \"diff:cred:%d:g=$gc:s=$sc\"; shopt -u nocasematch"):format(a, k,
            nocase and "shopt -s nocasematch;" or "", k)
        for _, p in ipairs(PROVS) do
            b[#b + 1] = ("p='%s'; printf '%%s' \"$old\" | grep -qF -- \"$(printf '%%s' \"$p\" | tr '[:upper:]' '[:lower:]')\" && g=0 || g=1; "
                .. "%s if [[ $n != *\"$p\"* ]]; then s=1; else s=0; fi; shopt -u nocasematch; "
                .. "[ \"$g\" = \"$s\" ] && echo same || echo \"diff:prov:%d:$p:g=$g:s=$s\""):format(p,
                nocase and "shopt -s nocasematch;" or "", k)
        end
    end
    return table.concat(b, "\n")
end
local o6 = sh(auth_body(true))
T:arm("6 AUTH strip + nocasematch scans agree with sed | tr | grep over 6 outputs x 4 providers",
    all_same(o6, #AUTHS * (1 + #PROVS)), o6)

local o7 = sh(auth_body(false))
T:arm("7 MUTANT the scans without nocasematch disagree with sed | tr | grep somewhere",
    o7:find("diff:", 1, true) ~= nil, o7)

T:finish()
