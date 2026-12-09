-- @env PATH
-- @trace order:2726-g4dr, spec:default-image
--
-- test-lib-common-clock-builtins.lua — lib-common.sh's epoch-clock reads that
-- forked `date +%s` (and one `cut -c1-12`), after they became bash builtins
-- (2726-g4dr, paying forge-helper-shell): `printf -v v '%(%s)T' -1` and
-- `${h:0:12}`. The stamp functions run SIDE BY SIDE with their pre-port text
-- on the same stamp files. The pre-port text is lib-common.sh at the parent of
-- the commit that ported record_update_check (HEAD while uncommitted).
--
--   1 PREMISE   the pre-port lib forks date/cut at 14 sites in the touched
--               functions and the port at none (else new is compared to new)
--   2 STAMP     record_update_check, old and new: one digit line each, within
--               2 s of each other
--   3 VERDICT   needs_update_check, old and new, over 6 stamp files (absent,
--               now, a day minus 1 s, a day plus 1 s, 0, far future): same rc
--   4 MICROS    _forge_now_us without EPOCHREALTIME (kept on date: the bash<5
--               branch has no printf %(..)T): both end in 000000 and
--               agree to the second (±2 s)
--   5 HASH      ${h:0:12} equals `printf %s "$h" | cut -c1-12` over 5 strings
--   6 MUTANT    a port reading '%(%S)T' (seconds of the minute) disagrees
--               with the pre-port needs_update_check on the day-old stamp
--
-- Usage: tillandsias-plan script run scripts/lua/test-lib-common-clock-builtins.lua
-- Verdict: ok:lib-common-clock-builtins:<n> arms | violation:... | skip:...

local fixture = require "common.fixture"
local T = fixture.new("lib-common-clock-builtins")
local SH = fixture.which("bash") or fixture.posix_shell()
local ROOT = fixture.repo_root()
local LIB = "images/default/lib-common.sh"

local added = text.trim(T:run{ "git", "log", "-n", "1", "--format=%H",
    "-Sprintf '%(%s)T\\n' -1 > \"$stamp_file\"", "--", LIB, cwd = ROOT }.stdout or "")
local pre_ref = added ~= "" and (added .. "^") or "HEAD"
local pr = T:run{ "git", "show", pre_ref .. ":" .. LIB, cwd = ROOT }
if pr.code ~= 0 then T:skip("no-pre-port-lib:" .. pre_ref .. " (shallow clone?)") end
local PRE, NOW = pr.stdout, fs.read(LIB)

local TOUCHED = { "_forge_now_us", "_forge_experts_set_state", "forge_experts_state_line", "_generic_project_set_state",
    "generic_project_state_line", "ensure_forge_experts", "ensure_forge_harnesses",
    "needs_update_check", "record_update_check", "claude_record_refresh_current", "claude_refresh_is_current",
    "require_antigravity" }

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

-- `date` / `cut` at command positions in a body (comments skipped)
local function forks(body)
    local n = 0
    for _, l in ipairs(text.lines(body)) do
        if not l:match("^%s*#") then
            local s = "\n" .. l:gsub("%$%(", "\n"):gsub("[|;`]", "\n"):gsub("&&", "\n")
            for seg in s:gmatch("\n([^\n]*)") do
                local w = seg:match("^%s*[!%(%{]?%s*([%w_%-]+)")
                if w == "date" or w == "cut" then n = n + 1 end
            end
        end
    end
    return n
end
-- the TOUCHED bodies also hold sites this port left alone; count the delta
local old_n, new_n = forks(cut_all(PRE, TOUCHED)), forks(cut_all(NOW, TOUCHED))
T:arm("1 PREMISE pre-port " .. pre_ref .. " forks date/cut 14 more times than the port",
    old_n - new_n == 14, "old=" .. old_n .. " new=" .. new_n)

local FNS = { "_forge_now_us", "needs_update_check", "record_update_check" }
local OLD, NEW = cut_all(PRE, FNS), cut_all(NOW, FNS)
local W = T:scratch("clock")
local D = W.abs
local function libfile(name, body)
    fs.write(W.rel .. "/" .. name, body)
    return D .. "/" .. name
end

local function run(lib, body)
    local p = libfile("lib-" .. tostring(#lib) .. ".sh", lib)
    local r = T:run{ SH, "-s", "--", p, cwd = D, timeout_ms = 30000,
        env = { PATH = env.get("PATH") or "/usr/bin:/bin", HOME = D },
        stdin = 'unset EPOCHREALTIME\n. "$1"\n' .. body .. "\n" }
    return r.code, text.trim(r.stdout or "")
end

-- 2 STAMP
local body2 = 'record_update_check "' .. D .. '/%s/stamp"; cat "' .. D .. '/%s/stamp"'
local _, so = run(OLD, body2:format("old", "old"))
local _, sn = run(NEW, body2:format("new", "new"))
local a, b = tonumber(so:match("^%d+$") or ""), tonumber(sn:match("^%d+$") or "")
T:arm("2 STAMP record_update_check writes one epoch-seconds line, old and new",
    a ~= nil and b ~= nil and math.abs(a - b) <= 2, "old=" .. so .. " new=" .. sn)

-- 3 VERDICT
local now = b or os.time()
local CASES = { absent = false, now = now, day_minus = now - 86399 + 5, day_plus = now - 86401 - 5,
    zero = 0, future = now + 100000 }
local agree, seen = true, {}
local function verdicts(lib)
    local out = {}
    for name, v in pairs(CASES) do
        local f = D .. "/v-" .. name
        local setup = v and ("printf '%s\\n' " .. v .. " > '" .. f .. "'\n") or ("rm -f -- '" .. f .. "'\n")
        local rc = run(lib, setup .. "needs_update_check '" .. f .. "'")
        out[name] = rc
    end
    return out
end
local vo, vn = verdicts(OLD), verdicts(NEW)
for name in pairs(CASES) do
    seen[#seen + 1] = name .. "=" .. tostring(vo[name]) .. "/" .. tostring(vn[name])
    if vo[name] ~= vn[name] then agree = false end
end
table.sort(seen)
T:arm("3 VERDICT needs_update_check, old and new, same rc over 6 stamps", agree, table.concat(seen, " "))

-- 4 MICROS
local _, uo = run(OLD, "_forge_now_us")
local _, un = run(NEW, "_forge_now_us")
local ua, ub = tonumber(uo:match("^(%d+)000000$") or ""), tonumber(un:match("^(%d+)000000$") or "")
T:arm("4 MICROS _forge_now_us without EPOCHREALTIME: whole seconds, old and new agree",
    ua ~= nil and ub ~= nil and math.abs(ua - ub) <= 2, "old=" .. uo .. " new=" .. un)

-- 5 HASH
local _, hs = run("", table.concat({
    "for h in '' abc 0123456789ab 0123456789abc e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855; do",
    "  a=\"$(printf '%s' \"$h\" | cut -c1-12)\"; b=\"${h:0:12}\"; [ \"$a\" = \"$b\" ] && echo same || echo \"diff:$h\"",
    "done" }, "\n"))
T:arm("5 HASH ${h:0:12} equals cut -c1-12 over 5 strings", hs == "same\nsame\nsame\nsame\nsame", hs)

-- 6 MUTANT
local MUT = NEW:gsub("printf %-v now '%%%(%%s%)T' %-1", "printf -v now '%%(%%S)T' -1")
local mo = run(OLD, "printf '%s\\n' " .. (now - 86401 - 5) .. " > '" .. D .. "/m'\nneeds_update_check '" .. D .. "/m'")
local mm = run(MUT, "printf '%s\\n' " .. (now - 86401 - 5) .. " > '" .. D .. "/m'\nneeds_update_check '" .. D .. "/m'")
T:arm("6 MUTANT a '%(%S)T' port disagrees with the pre-port verdict on a day-old stamp",
    MUT ~= NEW and mo ~= mm, "old=" .. tostring(mo) .. " mutant=" .. tostring(mm))

T:finish()
