#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH
-- @trace order:2721-dr8r, spec:default-image
--
-- test-lib-common-field-builtins.lua — lib-common.sh's field extractions that
-- forked awk, sed or grep, after they became bash builtins (2721-dr8r, paying
-- forge-helper-shell), run SIDE BY SIDE with the pre-port functions on the
-- same inputs. The pre-port text is lib-common.sh at the parent of the commit
-- that added _seed_yaml_value (HEAD while that is still uncommitted). Every
-- external the functions reach (git, df, the claude probes) is a shell
-- FUNCTION stub, so both sides read identical inputs and nothing real runs.
--
--   1 PREMISE   the pre-port functions fork awk/sed/grep at these sites and
--               the ported ones do not (else the comparison is new against new)
--   2 SEED      resolve_forge_seed_branch over 13 discipline files: same line
--   3 GENUS     export_project_env over 12 config.toml files: the pinned genus
--               (judged against GENUS_WANT, not the host-run pre-port text, 2739-6x83)
--               and traces
--   4 DF        forge_src_budget_report over 6 df outputs: same rc and text
--   5 CLAUDE    claude_record_refresh_current / claude_refresh_is_current over
--               5 version lines: same recorded version, same verdict
--   6 MUTANT    a _seed_yaml_value that does not end the section at the next
--               top-level key disagrees with the pre-port awk
--
-- Usage: tillandsias-plan script run scripts/lua/test-lib-common-field-builtins.lua
-- Verdict: ok:lib-common-field-builtins:<n> arms | violation:... | skip:...

local fixture = require "common.fixture"
local T = fixture.new("lib-common-field-builtins")
local SH = fixture.which("bash") or fixture.posix_shell()
local ROOT = fixture.repo_root()
local LIB = "images/default/lib-common.sh"

local added = text.trim(T:run{ "git", "log", "-n", "1", "--format=%H", "-S_seed_yaml_value() {", "--", LIB, cwd = ROOT }.stdout or "")
local pre_ref = added ~= "" and (added .. "^") or "HEAD"
local pr = T:run{ "git", "show", pre_ref .. ":" .. LIB, cwd = ROOT }
if pr.code ~= 0 then T:skip("no-pre-port-lib:" .. pre_ref .. " (shallow clone?)") end
local PRE, NOW = pr.stdout, fs.read(LIB)

local FNS = { "resolve_forge_seed_branch", "export_project_env", "forge_src_budget_report",
    "claude_record_refresh_current", "claude_refresh_is_current", "claude_record_curl_last_good" }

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

-- the external commands at command positions in a body (comments skipped)
local function forks(body)
    local hit = {}
    for _, l in ipairs(text.lines(body)) do
        if not l:match("^%s*#") then
            local s = "\n" .. l:gsub("%$%(", "\n"):gsub("[|;`]", "\n"):gsub("&&", "\n")
            for seg in s:gmatch("\n([^\n]*)") do
                local w = seg:match("^%s*[!%(%{]?%s*([%w_%-]+)")
                if w == "awk" or w == "sed" or w == "grep" then hit[#hit + 1] = w end
            end
        end
    end
    return #hit
end
local old_n, new_n = forks(cut_all(PRE, FNS)), forks(cut_all(NOW, FNS) .. cut_all(NOW, { "_seed_yaml_value" }))
-- awk x2 (seed) + grep, sed (genus) + awk (df) + awk x3 (claude) = 8
T:arm("1 PREMISE pre-port " .. pre_ref .. " forks awk/sed/grep at 8 sites; the port at none",
    old_n == 8 and new_n == 0, "old=" .. old_n .. " new=" .. new_n)

local STUB = table.concat({
    "trace_lifecycle() { printf 'trace:%s:%s\\n' \"$1\" \"$2\"; }",
    -- git: `show <ref>:<path>` serves $SEED_DIR/<ref with / as _> ; show-ref
    -- succeeds for the branches named in $SEED_REFS
    "git() { case \"$1\" in",
    "  show) local f=\"$SEED_DIR/${2%%:*}\"; f=\"${f//origin\\//origin_}\"; [ -f \"$f\" ] && cat \"$f\" ;;",
    "  show-ref) local r=\"${4#refs/remotes/origin/}\"; case \" $SEED_REFS \" in *\" $r \"*) return 0 ;; esac; return 1 ;;",
    "  *) return 2 ;; esac; }",
    "df() { printf '%b' \"$DF_OUT\"; }",
    "claude_probe() { :; }",
    "claude_version() { printf '%b\\n' \"$CV\"; }",
    "claude_refresh_record_file() { printf '%s\\n' \"$REC\"; }",
    "",
}, "\n")

local function build(lib, extra)
    local d = T:scratch("world")
    fs.write(d.rel .. "/lib.sh", STUB .. cut_all(lib, FNS) .. (extra or ""))
    return d.abs .. "/lib.sh"
end
local OLD = build(PRE)
local NEW = build(NOW, cut_all(NOW, { "_seed_yaml_value" }))

local function sh(lib, script, envs)
    local d = T:scratch()
    local e = { PATH = env.get("PATH") or "/usr/bin:/bin", HOME = d.abs }
    for k, v in pairs(envs or {}) do e[k] = v end
    local r = T:run{ SH, "-s", "--", lib, cwd = d.abs, timeout_ms = 30000, env = e,
        env_unset = { "TILLANDSIAS_*", "PROJECT_DIR" },
        stdin = '. "$1"\n' .. (script:gsub("@D@", d.abs)) }
    local o = (r.stdout or "") .. "|err=" .. (r.stderr or "")
    return (o:gsub(d.abs:gsub("%p", "%%%0"), "<D>")), d
end

local function arm_parity(label, cases, runner)
    local bad = {}
    for i, c in ipairs(cases) do
        local o, n = runner(OLD, c), runner(NEW, c)
        if o ~= n then bad[#bad + 1] = "#" .. i .. " old=[" .. o .. "] new=[" .. n .. "]" end
    end
    T:arm(label, #bad == 0, table.concat(bad, " || "))
end

-- 2 SEED
local SEEDS = {
    "integration:\n  forge: forge-next\n  linux: linux-next\n",
    "integration:\n  linux: \"linux-next\"\n",
    "default_branch: 'dev'\n",
    "integration:\n  # c\n  forge: nope\n  linux: linux-next\ndefault_branch: main\n",
    "integration:\nother: x\n  forge: forge-next\ndefault_branch: main",
    "integration:   \n\tforge:\tforge-next  extra\n",
    "integration:\n  forge:\n  linux: linux-next\n",
    "x: 1\n integration:\n  forge: forge-next\ndefault_branch: dev\n",
    "integration: {forge: x}\n  forge: forge-next\n",
    "default_branch:main\n",
    "integration:\n  forge: f\"orge-next'\n",
    "integration:\n#top comment\n  forge: forge-next\n",
    "integration:\n  linux: nope\ninteg: x\nintegration:\n  linux: linux-next\n",
}
local seed_hits = 0
arm_parity("2 SEED resolve_forge_seed_branch agrees over " .. #SEEDS .. " discipline files", SEEDS, function(lib, y)
    local d = T:scratch("seed")
    fs.write(d.rel .. "/origin_main", y)
    local o = sh(lib, 'resolve_forge_seed_branch; echo "rc=$?"\n',
        { SEED_DIR = d.abs, SEED_REFS = "main forge-next linux-next dev" })
    if lib == OLD and o:find("discipline seed", 1, true) then seed_hits = seed_hits + 1 end
    return o
end)

-- 3 GENUS
local GENUS = {
    'genus = "aeranthos"\n', '  genus="x" # c\n', "genus = bare\n", 'genus = "a"\ngenus = "b"\n',
    'genus = ""\ngenus = "b"\n', 'name = "genus = \\"q\\""\n', 'genus = "a" = "b"\n', 'genus = "z"',
    'genus = "a"\n\n', 'genusx = "no"\n', 'genus\t=\t"t"\n', 'genus = "a"\ngenus = ""\n',
}
-- The genus each case exports, as the pre-port grep|sed computed it under GNU
-- sed (where old and port agreed, measured on yoga 2026-12-09). The port is
-- judged against these, not against the pre-port text run on THIS host: under
-- BSD sed (darwin) the pre-port substitution never matches and the raw TOML
-- line comes back (macbookair-macos, 8 of 12 cases), and comparing to it
-- would pin that bug (2739-6x83). A pre-port mismatch is a note, not a fail.
local GENUS_WANT = { "aeranthos", "x", "genus = bare", "a\nb", "\nb", "fallback", "b", "z", "a", "fallback", "t", "a" }
local function genus_run(lib, g)
    return sh(lib, 'mkdir -p "@D@/p/.tillandsias" && printf "%s" "$G" >"@D@/p/.tillandsias/config.toml"\n'
        .. 'PROJECT_DIR="@D@/p" export_project_env; echo "rc=$? genus=[${TILLANDSIAS_PROJECT_GENUS-unset}]"\n',
        { G = g, TILLANDSIAS_PROJECT = "fallback" })
end
do
    local bad, old_off = {}, {}
    for i, g in ipairs(GENUS) do
        local want = "trace:project-env:TILLANDSIAS_PROJECT_PATH=<D>/p\ntrace:project-env:TILLANDSIAS_PROJECT_GENUS="
            .. GENUS_WANT[i] .. "\nrc=0 genus=[" .. GENUS_WANT[i] .. "]\n|err="
        local n = genus_run(NEW, g)
        if n ~= want then bad[#bad + 1] = "#" .. i .. " want=[" .. want .. "] new=[" .. n .. "]" end
        if genus_run(OLD, g) ~= want then old_off[#old_off + 1] = "#" .. i end
    end
    if #old_off > 0 then
        out.line("note: 3 GENUS the pre-port grep|sed misses the pinned genus on this host for "
            .. table.concat(old_off, " ") .. " (BSD sed?); the port is judged against the pinned values only")
    end
    T:arm("3 GENUS export_project_env exports the pinned genus over " .. #GENUS .. " config.toml files",
        #bad == 0 and #GENUS_WANT == #GENUS, table.concat(bad, " || "))
end

-- 4 DF
local H = "Filesystem Size Used Avail Use% Mounted on\\n"
local DFS = { H .. "tmpfs 10G 9.6G 400M 96% /src\\n", H .. "tmpfs 10G 5G 5G 50% /src\\n", H .. "tmpfs 10G 9G\\n",
    H, H .. "tmpfs   10G\t9.9G   1M   99%   /src\\n", H .. "a 1 2 3 95%\\nb 1 2 3 99% /x\\n" }
arm_parity("4 DF forge_src_budget_report agrees over " .. #DFS .. " df outputs", DFS, function(lib, o)
    return sh(lib, 'forge_src_budget_report "@D@"; echo "rc=$?"\n', { DF_OUT = o })
end)

-- 5 CLAUDE
local CVS = { "2.0.14 (Claude Code)", "?", "  3.1 x", "4.0\\tz", "" }
arm_parity("5 CLAUDE record/is-current agree over " .. #CVS .. " version lines", CVS, function(lib, cv)
    return sh(lib, 'REC="@D@/rec"; export REC\nclaude_record_refresh_current bin; echo "rc=$?"\n'
        .. '[ -f "$REC" ] && { read -r v t <"$REC"; echo "v=[$v]"; }\n'
        .. 'claude_refresh_is_current bin; echo "cur=$?"\n'
        .. 'printf "other %s\\n" "$(date +%s)" >"$REC"; claude_refresh_is_current bin; echo "stale=$?"\n', { CV = cv })
end)

-- 6 MUTANT: never leave the section
local mut, k = NOW:gsub('%[%[ %$inb = 1 && "%$line" =~ %^%[%^%[:space:%]#%] %]%] && inb=0\n', "")
local MUTLIB = build(NOW, cut_all(mut, { "_seed_yaml_value" }))
local d6 = T:scratch("seed")
fs.write(d6.rel .. "/origin_main", SEEDS[5])
local env6 = { SEED_DIR = d6.abs, SEED_REFS = "main forge-next linux-next dev" }
local o6 = sh(OLD, 'resolve_forge_seed_branch; echo "rc=$?"\n', env6)
local m6 = sh(MUTLIB, 'resolve_forge_seed_branch; echo "rc=$?"\n', env6)
T:arm("6 MUTANT a section that never ends is caught (and the old side resolved " .. seed_hits .. " seeds)",
    k == 1 and o6 ~= m6 and seed_hits >= 8, "substitutions=" .. k .. " old=" .. o6 .. " mut=" .. m6)

T:finish()
