-- @env PATH HOME TILLANDSIAS_PLAN_BIN TILLANDSIAS_SCRIPT_RUNNER_BIN
-- @trace order:2846-zu9e
--
-- test-credential-forge-channel-parity.lua — slice 6 of the check-credential-channel port
-- answers as the .sh does. The reference is the .sh's OWN text, EXTRACTED at test time:
-- the `if [ "${TILLANDSIAS_HOST_KIND:-}" = "forge" ]` block of credential_channel_verdict,
-- wrapped in a function that answers rc 99 when the block does not run (the .sh falls
-- through to the host arms there), plus the helpers it calls (_ccc_timeout, _afford,
-- forge_upstream_auth_verdict, _ccc_emit_missing). Beside it runs the module through a
-- scratch wrapper (this slice adds no driver verb; see the module header).
--
-- Compared: the answer line, the exit code and the stderr bytes.
-- Output: ok:credential-forge-channel-parity:<n> | violation:...:<n>-failed.

local fixture = require "common.fixture"
local T = fixture.new("credential-forge-channel-parity")
local ROOT = fixture.repo_root()
local RUNNER = env.get("TILLANDSIAS_SCRIPT_RUNNER_BIN") or env.get("TILLANDSIAS_PLAN_BIN") or ""
if RUNNER == "" then RUNNER = fixture.plan_binary() end
if RUNNER == "" then T:skip("no-plan-binary") end
local BASH = fixture.which("bash")
if not BASH then T:skip("no-bash") end
if not fixture.which("timeout") then T:skip("no-timeout") end
local SH_SRC = "scripts/check-credential-channel.sh"
local MODULE = "lib/lua/common/credential_forge_channel.lua"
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
local function forge_block()
    local out, on = {}, false
    for _, l in ipairs(sh_lines) do
        if not on and l == '  if [ "${TILLANDSIAS_HOST_KIND:-}" = "forge" ]; then' then on = true end
        if on then
            out[#out + 1] = l
            if l == "  fi" then return table.concat(out, "\n") .. "\n" end
        end
    end
    return nil
end
local parts = {}
for _, f in ipairs{ "_ccc_timeout", "_afford", "forge_upstream_auth_verdict", "_ccc_emit_missing" } do
    local body = extract(f)
    if not body then T:refuse("setup-failed", "could not extract " .. f .. " from " .. SH_SRC) end
    parts[#parts + 1] = body
end
local block = forge_block()
if not block then T:refuse("setup-failed", "could not extract the forge block of credential_channel_verdict from " .. SH_SRC) end
fs.write(W.rel .. "/harness.sh", "set -uo pipefail\n" .. table.concat(parts, "\n")
    .. "forge_branch() {\n" .. block .. "  return 99\n}\n"
    .. 'out="$(forge_branch)" && rc=0 || rc=$?\nprintf "%s\\n" "$out"\nexit "$rc"\n')
local ENVS = "PWD TILLANDSIAS_HOST_KIND TILLANDSIAS_CRED_SKIP_MIRROR_PROBE TILLANDSIAS_CRED_AUTH_PROBE_URL TILLANDSIAS_CRED_SKIP_AUTH_PROBE TILLANDSIAS_CRED_AUTH_MAX_AGE"
local function wrapper(modsrc)
    return "-- @env PATH HOME " .. ENVS .. "\n" .. modsrc
        .. 'local v, rc = M.verdict()\nif v == nil then verdict.emit("ok:credential-forge:rc=99:", 0) end\n'
        .. 'verdict.emit("ok:credential-forge:rc=" .. rc .. ":" .. v, 0)\n'
end
fs.write(W.rel .. "/wrapper.lua", wrapper('local M = require("common.credential_forge_channel")\n'))

-- ── the world: a checkout whose origin we set, and a verdict source ────────
local REPO, SRC = D .. "/proj", D .. "/verdicts"
T:must{ "git", "init", "-q", REPO }
T:must{ "git", "init", "-q", SRC }
T:must{ "git", "-C", SRC, "-c", "user.email=t@t", "-c", "user.name=t", "commit", "-q", "--allow-empty", "-m", "seed" }
local now = os.time()
local function verdicts(ref)
    local have = T:run{ "git", "-C", SRC, "for-each-ref", "--format=%(refname)", "refs/tillandsias/" }.stdout or ""
    for _, r in ipairs(text.lines(have)) do if r ~= "" then T:must{ "git", "-C", SRC, "update-ref", "-d", r } end end
    if ref then T:must{ "git", "-C", SRC, "update-ref", "refs/tillandsias/upstream-auth/" .. ref, "HEAD" } end
end
local function origin(url)
    T:run{ "git", "-C", REPO, "remote", "remove", "origin" }
    if url then T:must{ "git", "-C", REPO, "remote", "add", "origin", url } end
end
local function run(script, envx)
    local e = { PATH = env.get("PATH"), HOME = env.get("HOME"), PWD = REPO }
    for k, v in pairs(envx or {}) do e[k] = v end
    local s = T:run{ BASH, D .. "/harness.sh", cwd = REPO, env = e, env_unset = { "TILLANDSIAS_*" } } -- native-argv: the .sh's own text is the reference
    local l = T:run{ RUNNER, "script", "run", script, cwd = REPO, env = e, env_unset = { "TILLANDSIAS_*" } }
    return s, l
end
local function same(name, envx, want, wrc)
    local s, l = run(D .. "/wrapper.lua", envx)
    local sv = text.trim(s.stdout or "")
    local lrc, lv = (text.trim(l.stdout or "")):match("^ok:credential%-forge:rc=(%d+):(.*)$")
    local ok = sv == want and s.code == wrc and lv == sv and tonumber(lrc) == s.code and (s.stderr or "") == (l.stderr or "")
    T:arm(name .. " (" .. (sv ~= "" and sv or "<falls through>") .. ", rc " .. tostring(s.code) .. ")", ok,
        ("sh=[%s] rc=%s | lua=[%s] rc=%s raw=[%s]\n  sh stderr:  [%s]\n  lua stderr: [%s]"):format(
        sv, tostring(s.code), tostring(lv), tostring(lrc), text.trim(l.stdout or ""), s.stderr or "", l.stderr or ""))
end

local F = { TILLANDSIAS_HOST_KIND = "forge" }
local function with(t) local r = {} for k, v in pairs(F) do r[k] = v end for k, v in pairs(t) do r[k] = v end return r end
origin("git://git-proj/proj")
same("not a forge: the branch does not run", {}, "", 99)
same("a host kind other than forge", { TILLANDSIAS_HOST_KIND = "host" }, "", 99)
origin(nil)
same("a forge with no origin", F, "missing:no-credential-channel", 1)
origin("https://github.com/8007342/tillandsias.git")
same("a forge whose origin is not the mirror", F, "missing:no-credential-channel", 1)
origin("git://git-/x")
same("the glob's * may be empty: git://git-/x is a mirror URL", with{ TILLANDSIAS_CRED_SKIP_MIRROR_PROBE = "1" }, "ok:forge-git-mirror", 0)
origin("git://git-proj/")
same("git://git-proj/ (nothing after the slash) is a mirror URL", with{ TILLANDSIAS_CRED_SKIP_MIRROR_PROBE = "1" }, "ok:forge-git-mirror", 0)
origin("git://gitproj/x")
same("git://gitproj/x (no dash) is not", with{ TILLANDSIAS_CRED_SKIP_MIRROR_PROBE = "1" }, "missing:no-credential-channel", 1)
origin("git://tillandsias-git/proj")
same("the pre-rename git://tillandsias-git/ mirror", with{ TILLANDSIAS_CRED_SKIP_MIRROR_PROBE = "1" }, "ok:forge-git-mirror", 0)
origin("git://git-proj/proj")
verdicts("authorized/" .. (now - 60))
same("skip seam with an authorized verdict source", with{ TILLANDSIAS_CRED_SKIP_MIRROR_PROBE = "1", TILLANDSIAS_CRED_AUTH_PROBE_URL = SRC }, "ok:forge-git-mirror", 0)
verdicts("denied/permission/" .. (now - 60))
same("skip seam with a denied verdict source", with{ TILLANDSIAS_CRED_SKIP_MIRROR_PROBE = "1", TILLANDSIAS_CRED_AUTH_PROBE_URL = SRC }, "blocked:upstream-push-unauthorized", 1)
origin("git://git-nonexistent.invalid/proj")
same("an unreachable mirror (.invalid never resolves)", F, "missing:no-credential-channel", 1)
same("an unreachable mirror even with the emergency valve", with{ TILLANDSIAS_CRED_SKIP_AUTH_PROBE = "1" }, "missing:no-credential-channel", 1)

-- ── teeth: a mutant that accepts any git:// origin must redden parity ──
local src = fs.read(MODULE)
local mutated, n = src:gsub('if u:sub%(1, 10%) == "git://git%-" and', 'if u:sub(1, 6) == "git://" and', 1)
if n ~= 1 then
    T:arm("MUTANT setup: the mirror-URL rule is present to widen", false, "pattern not found")
else
    fs.write(W.rel .. "/mutant.lua", wrapper("local M = (function()\n" .. mutated .. "\nend)()\n"))
    origin("git://gitproj/x")
    local s, m = run(D .. "/mutant.lua", with{ TILLANDSIAS_CRED_SKIP_MIRROR_PROBE = "1" })
    T:arm("MUTANT accepting any git:// origin answers ok where the .sh says missing (parity has teeth)",
        text.trim(s.stdout or "") == "missing:no-credential-channel" and text.contains(m.stdout or "", "rc=0:ok:forge-git-mirror"),
        "sh=" .. (s.stdout or "") .. " mutant=" .. (m.stdout or "") .. (m.stderr or ""))
end

T:finish({ ok = function(k) return "ok:credential-forge-channel-parity:" .. k end })
