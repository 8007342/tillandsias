-- @env PATH HOME TILLANDSIAS_PLAN_BIN TILLANDSIAS_SCRIPT_RUNNER_BIN
-- @trace order:2841-wg58
--
-- test-credential-stamp-parity.lua — slice 4 of the check-credential-channel port
-- answers as the .sh does. The reference is the .sh's OWN text, EXTRACTED at test time:
-- _ccc_common_dir, _ccc_stamp_path, _ccc_record_pass, _ccc_seed_remedy_line, _afford,
-- and the body of its `reverify)` case branch, run with _ccc_verdict_with_lane stubbed to
-- the world's verdict (the lane needs TCP; see the module header). Beside it runs
-- scripts/lua/check-credential-channel.lua -- record-pass | reverify-report | print-remedy.
--
-- Compared: the stamp file's bytes, stdout line and exit code (the driver carries them
-- as ok:credential-reverify:rc=<n>:<line>, D1), and stderr bytes. The one clock-dependent
-- line ("It verified <n>s ago") is compared with the number taken out, and each side's
-- number is required to be the world's age within 2 s.
--
-- Output: ok:credential-stamp-parity:<n> | violation:credential-stamp-parity:<n>-failed.

local fixture = require "common.fixture"
local T = fixture.new("credential-stamp-parity")
local ROOT = fixture.repo_root()
local RUNNER = env.get("TILLANDSIAS_SCRIPT_RUNNER_BIN") or env.get("TILLANDSIAS_PLAN_BIN") or ""
if RUNNER == "" then RUNNER = fixture.plan_binary() end
if RUNNER == "" then T:skip("no-plan-binary") end
local BASH = fixture.which("bash")
if not BASH then T:skip("no-bash") end
local SH_SRC = "scripts/check-credential-channel.sh"
local DRIVER = ROOT .. "/scripts/lua/check-credential-channel.lua"
local MODULE = "lib/lua/common/credential_stamp.lua"
local W = T:scratch()
local D = W.abs

-- ── (a) the .sh's own text ─────────────────────────────────────────────────
local sh_lines = text.lines(fs.read(SH_SRC))
local function extract(name)
    local out, on = {}, false
    for _, l in ipairs(sh_lines) do
        if not on and l:match("^" .. name .. "%(%) *{") then
            on = true
            if l:match("}%s*$") then return l .. "\n" end
        end
        if on then
            out[#out + 1] = l
            if l == "}" then break end
        end
    end
    return on and table.concat(out, "\n") .. "\n" or nil
end
local function branch(label)
    local out, on = {}, false
    for _, l in ipairs(sh_lines) do
        if not on and l == "  " .. label .. ")" then on = true
        elseif on then
            if l == "    ;;" then return table.concat(out, "\n") .. "\n" end
            out[#out + 1] = l
        end
    end
    return nil
end
local parts = {}
for _, f in ipairs{ "_ccc_common_dir", "_ccc_stamp_path", "_ccc_record_pass", "_ccc_seed_remedy_line", "_afford" } do
    local body = extract(f)
    if not body then T:refuse("setup-failed", "could not extract " .. f .. " from " .. SH_SRC) end
    parts[#parts + 1] = body
end
local rev = branch("reverify")
if not rev then T:refuse("setup-failed", "could not extract the reverify) branch from " .. SH_SRC) end
fs.write(W.rel .. "/harness.sh", "set -uo pipefail\n" .. table.concat(parts, "\n")
    .. '_ccc_verdict_with_lane() { printf \'%s\\n\' "$2"; return "$3"; }\n'
    .. 'case "$1" in\n'
    .. '  record-pass) _ccc_record_pass "$2"; exit 0 ;;\n'
    .. '  print-remedy) _ccc_seed_remedy_line; exit 0 ;;\n'
    .. '  reverify-report)\n'
    .. '    set -- "$1" "$2" "$3"\n'
    .. '    _ccc_verdict_with_lane() { printf \'%s\\n\' "$CCC_V"; return "$CCC_RC"; }\n'
    .. '    CCC_V="$2"; CCC_RC="$3"\n'
    .. rev
    .. '    ;;\n'
    .. 'esac\n')

-- ── the world: a scratch repo whose common dir holds the stamp ────────────
local REPO = D .. "/repo"
T:must{ "git", "init", "-q", REPO }
local STAMP = REPO .. "/.git/tillandsias-credential-verified"
local ENV = { PATH = env.get("PATH"), HOME = env.get("HOME"), PWD = REPO }
local function run(argv)
    argv.cwd, argv.env, argv.env_unset = REPO, ENV, { "TILLANDSIAS_*" }
    return T:run(argv)
end
local function stamp(body)
    if body then fs.write(W.rel .. "/repo/.git/tillandsias-credential-verified", body)
    else T:run{ "rm", "-f", STAMP } end
end
local function read_stamp() return (T:run{ "cat", STAMP }.stdout or "") end
local function ages(s) local n = s:match("It verified (%d+)s ago") return tonumber(n) end
local function norm(s) return (s:gsub("It verified %d+s ago", "It verified <n>s ago")) end

-- reverify worlds: verdict, rc, stamp body before, expected stdout, expected rc, age
local now = os.time()
local R = {
    { "a pass is returned and stamped", "ok:git-credential-store", 0, nil, "ok:git-credential-store", 0 },
    { "a failure with no stamp is returned as it came", "missing:no-credential-channel", 1, nil, "missing:no-credential-channel", 1 },
    { "a failure with an empty stamp is returned as it came", "blocked:upstream-auth-stale", 1, "", "blocked:upstream-auth-stale", 1 },
    { "a failure after a numeric stamp died mid-cycle", "missing:no-credential-channel", 1, (now - 3000) .. " ok:git-credential-store\n", "blocked:credential-expired-mid-cycle", 1, 3000 },
    { "a non-numeric stamp reads age unknown", "blocked:upstream-push-unauthorized", 1, "yesterday ok:x\n", "blocked:credential-expired-mid-cycle", 1 },
    { "a stamp with no verdict field reads (ok)", "missing:no-credential-channel", 1, tostring(now - 60) .. "\n", "blocked:credential-expired-mid-cycle", 1, 60 },
}
for _, w in ipairs(R) do
    local name, v, rc, before, want, wrc, age = w[1], w[2], w[3], w[4], w[5], w[6], w[7]
    stamp(before)
    local s = run({ BASH, D .. "/harness.sh", "reverify-report", v, tostring(rc) }) -- native-argv: the .sh's own text is the reference
    local s_stamp = read_stamp()
    stamp(before)
    local l = run({ RUNNER, "script", "run", DRIVER, "--", "reverify-report", v, tostring(rc) })
    local l_stamp = read_stamp()
    local lrc, lv = (text.trim(l.stdout or "")):match("^ok:credential%-reverify:rc=(%d+):(.*)$")
    local sv = text.trim(s.stdout or "")
    local stamp_ok
    if rc == 0 then
        -- both stamped "<epoch> <verdict>": the verdict half equal, the epochs within 2 s
        local se, sr = s_stamp:match("^(%d+) (.*)$"); local le, lr = l_stamp:match("^(%d+) (.*)$")
        stamp_ok = se and le and sr == lr and sr == v .. "\n" or false
        stamp_ok = stamp_ok and math.abs(tonumber(se) - tonumber(le)) <= 2
    else
        stamp_ok = s_stamp == l_stamp
    end
    local age_ok = true
    if age then
        local sa, la = ages(s.stderr or ""), ages(l.stderr or "")
        age_ok = sa and la and math.abs(sa - age) <= 2 and math.abs(la - age) <= 2 or false
    end
    local ok = sv == want and lv == sv and tonumber(lrc) == s.code and s.code == wrc
        and norm(s.stderr or "") == norm(l.stderr or "") and stamp_ok and age_ok
    T:arm("reverify: " .. name .. " (" .. sv .. ")", ok, ("sh=%s rc=%s | lua=%s rc=%s stamp_ok=%s age_ok=%s\n  sh stderr:  [%s]\n  lua stderr: [%s]"):format(
        sv, tostring(s.code), tostring(lv), tostring(lrc), tostring(stamp_ok), tostring(age_ok), s.stderr or "", l.stderr or ""))
end

-- record-pass alone, and print-remedy
stamp(nil)
local s = run({ BASH, D .. "/harness.sh", "record-pass", "ok:host-push-lane:yoga" }) -- native-argv: the reference
local sb = read_stamp(); stamp(nil)
local l = run({ RUNNER, "script", "run", DRIVER, "--", "record-pass", "ok:host-push-lane:yoga" })
local lb = read_stamp()
T:arm("record-pass writes <epoch> <verdict> as the .sh does", sb:match("^%d+ ok:host%-push%-lane:yoga\n$") ~= nil
    and lb:match("^%d+ ok:host%-push%-lane:yoga\n$") ~= nil and s.code == 0, "sh=[" .. sb .. "] lua=[" .. lb .. "]")
s = run({ BASH, D .. "/harness.sh", "print-remedy" }) -- native-argv: the reference
l = run({ RUNNER, "script", "run", DRIVER, "--", "print-remedy" })
local llines = text.lines(l.stdout or "")
T:arm("print-remedy prints the .sh's seed remedy bytes", (s.stdout or "") ~= "" and (s.stdout or "") == (llines[1] or "") .. "\n"
    and llines[2] == "ok:credential-print-remedy", "sh=[" .. (s.stdout or "") .. "] lua=[" .. (l.stdout or "") .. "]")

-- ── teeth: a mutant that prints the salvage line AFTER the remedy must redden parity ──
local src = fs.read(MODULE)
local salv = '    log.raw("    scripts/salvage-dirty-worktree.sh <slug>   # pushes a COPY, cannot touch the worktree")\n'
local mutated, n = src:gsub(salv:gsub("%p", "%%%0"), "", 1)
if n == 1 then mutated, n = mutated:gsub("(    for _, l in ipairs%(M%.SEED_REMEDY%) do log%.raw%(l%) end\n)", "%1" .. salv:gsub("%%", "%%%%"), 1) end
if n ~= 1 then
    T:arm("MUTANT setup: the salvage line is present to move", false, "pattern not found")
else
    fs.write(W.rel .. "/mutant.lua", "-- @env PATH HOME PWD\nlocal M = (function()\n" .. mutated .. "\nend)()\n"
        .. 'local v, rc = M.reverify(arg[2], tonumber(arg[3]))\nverdict.emit("ok:credential-reverify:rc=" .. rc .. ":" .. v, 0)\n')
    stamp((now - 60) .. " ok:x\n")
    local ms = run({ BASH, D .. "/harness.sh", "reverify-report", "missing:no-credential-channel", "1" }) -- native-argv: the reference
    stamp((now - 60) .. " ok:x\n")
    local mm = run({ RUNNER, "script", "run", D .. "/mutant.lua", "--", "reverify-report", "missing:no-credential-channel", "1" })
    T:arm("MUTANT printing the salvage path after the remedy diverges from the .sh (parity has teeth)",
        norm(ms.stderr or "") ~= norm(mm.stderr or "") and text.contains(mm.stdout or "", "blocked:credential-expired-mid-cycle"),
        "mutant stderr matched the .sh")
end

T:finish({ ok = function(k) return "ok:credential-stamp-parity:" .. k end })
