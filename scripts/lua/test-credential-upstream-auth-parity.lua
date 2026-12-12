-- @env PATH HOME TILLANDSIAS_PLAN_BIN TILLANDSIAS_SCRIPT_RUNNER_BIN
-- @trace order:2827-d6pu
--
-- test-credential-upstream-auth-parity.lua — slice 1 of the check-credential-channel
-- port is byte-identical to the .sh. On each recorded world it runs
--   (a) the .sh's OWN forge_upstream_auth_verdict, with the helpers it calls
--       (_ccc_timeout, _afford), EXTRACTED from scripts/check-credential-channel.sh
--       at test time, never copied, so an edit to the .sh is compared, not frozen;
--   (b) scripts/lua/check-credential-channel.lua -- upstream-auth <src>, the module;
-- and requires the same stdout verdict, the same exit code and the same stderr bytes.
--
-- Worlds: a scratch repo carries the refs refs/tillandsias/upstream-auth/<...>; a fake
-- podman (reading its scenario from files, since the runner scrubs a child's env,
-- 2029-39bt) answers ps/images/run, and runs `exec <ctr> <cmd...>` as <cmd...> so the
-- host lane's podman-exec source reads the same repo.
--
-- Output: ok:/FAIL: per world, then ok:credential-upstream-auth-parity:<n> |
-- violation:credential-upstream-auth-parity:<n>-failed (the litmus reads it).

local fixture = require "common.fixture"
local T = fixture.new("credential-upstream-auth-parity")
local ROOT = fixture.repo_root()
local RUNNER = env.get("TILLANDSIAS_SCRIPT_RUNNER_BIN") or env.get("TILLANDSIAS_PLAN_BIN") or ""
if RUNNER == "" then RUNNER = fixture.plan_binary() end
if RUNNER == "" then T:skip("no-plan-binary") end
local BASH = fixture.which("bash")
if not BASH then T:skip("no-bash") end
local SH_SRC = "scripts/check-credential-channel.sh"
local DRIVER = ROOT .. "/scripts/lua/check-credential-channel.lua"
local MODULE = "lib/lua/common/credential_upstream_auth.lua"
local W = T:scratch()
local D = W.abs

-- ── (a) the .sh's own function text ───────────────────────────────────────
local function extract(src, name)
    local out, on = {}, false
    for _, l in ipairs(text.lines(src)) do
        if not on and l:match("^" .. name:gsub("%-", "%%-") .. "%(%) *{") then on = true end
        if on then
            out[#out + 1] = l
            if l == "}" or l:match("^" .. name .. "%(%) *{.*}%s*$") then break end
        end
    end
    return on and table.concat(out, "\n") .. "\n" or nil
end
local sh_text = fs.read(SH_SRC)
local parts = {}
for _, f in ipairs{ "_ccc_timeout", "_afford", "forge_upstream_auth_verdict" } do
    local body = extract(sh_text, f)
    if not body then T:refuse("setup-failed", "could not extract " .. f .. " from " .. SH_SRC) end
    parts[#parts + 1] = body
end
fs.write(W.rel .. "/harness.sh", "set -uo pipefail\n" .. table.concat(parts, "\n")
    .. 'forge_upstream_auth_verdict "$1"\nexit $?\n')

-- ── the world: a repo carrying the refs, and a fake podman ────────────────
local REPO = D .. "/mirror"
T:must{ "git", "init", "-q", REPO }
T:must{ "git", "-C", REPO, "-c", "user.email=t@t", "-c", "user.name=t", "commit", "-q", "--allow-empty", "-m", "seed" }
fs.mkdir(W.rel .. "/bin"); fs.mkdir(W.rel .. "/scen")
fs.write(W.rel .. "/bin/podman", [[#!/bin/sh
S="$(dirname "$0")/../scen"
rd() { [ -f "$S/$1" ] && cat "$S/$1"; return 0; }
case "$1" in
  --version) echo "podman version fixture" ;;
  exec) shift 2; exec "$@" ;;
  ps) case " $* " in *" -a "*) rd any ;; *) rd running ;; esac ;;
  images) rd images ;;
  run) rd ls ;;
  *) exit 1 ;;
esac
]])
T:must{ "chmod", "+x", D .. "/bin/podman" }
-- a PATH with no podman at all, for the no-podman world
fs.mkdir(W.rel .. "/nopod")
for _, t in ipairs{ "git", "date", "head", "grep", "timeout", "cat", "dirname", "sh" } do
    local p = fixture.which(t)
    if p then T:must{ "ln", "-s", p, D .. "/nopod/" .. t } end
end

local now = os.time()
local function world(refs, scen)
    local have = T:run{ "git", "-C", REPO, "for-each-ref", "--format=%(refname)", "refs/tillandsias/" }.stdout or ""
    for _, r in ipairs(text.lines(have)) do if r ~= "" then T:must{ "git", "-C", REPO, "update-ref", "-d", r } end end
    for _, r in ipairs(refs) do
        local ref = r:gsub("NOW%-(%d+)", function(n) return tostring(now - tonumber(n)) end)
        T:must{ "git", "-C", REPO, "update-ref", "refs/tillandsias/upstream-auth/" .. ref, "HEAD" }
    end
    T:must{ "rm", "-rf", D .. "/scen" }; fs.mkdir(W.rel .. "/scen")
    for k, v in pairs(scen or {}) do fs.write(W.rel .. "/scen/" .. k, v .. "\n") end
end

local function both(src, path)
    path = path or (D .. "/bin:/usr/bin:/bin")
    local e = { PATH = path, HOME = env.get("HOME") }
    local s = T:run{ BASH, D .. "/harness.sh", src, cwd = ROOT, env = e, env_unset = { "TILLANDSIAS_*" } } -- native-argv: the .sh's own function is the reference
    local l = T:run{ RUNNER, "script", "run", DRIVER, "--", "upstream-auth", src, cwd = ROOT, env = e, env_unset = { "TILLANDSIAS_*" } }
    return s, l
end
local function same(name, src, path, want)
    local s, l = both(src, path)
    local sv, lv = text.trim(s.stdout or ""), text.trim(l.stdout or "")
    local ok = sv == lv and s.code == l.code and (s.stderr or "") == (l.stderr or "") and (not want or sv == want)
    local got = ("sh=%s rc=%s | lua=%s rc=%s"):format(sv, tostring(s.code), lv, tostring(l.code))
    if not ok and (s.stderr or "") ~= (l.stderr or "") then
        got = got .. "\n  sh stderr:  " .. (s.stderr or ""):gsub("\n", "\n              ") .. "\n  lua stderr: " .. (l.stderr or ""):gsub("\n", "\n              ")
    end
    T:arm(name .. " (" .. sv .. ")", ok, got)
end

local P = {   -- published worlds: refs, expected verdict
    { "authorized, fresh", { "authorized/NOW-60" }, "ok:forge-git-mirror" },
    { "local-only, fresh", { "local-only/NOW-60" }, "ok:forge-git-mirror" },
    { "denied/permission", { "denied/permission/NOW-60" }, "blocked:upstream-push-unauthorized" },
    { "denied/unauthenticated", { "denied/unauthenticated/NOW-60" }, "blocked:upstream-push-unauthorized" },
    { "denied/sso", { "denied/sso/NOW-60" }, "blocked:upstream-push-unauthorized" },
    { "denied with no reason (pre-809-w2xy shape)", { "denied/NOW-60" }, "blocked:upstream-push-unauthorized" },
    { "denied with an unknown reason", { "denied/brand-new-reason/NOW-60" }, "blocked:upstream-push-unauthorized" },
    { "no-credential", { "no-credential/NOW-60" }, "blocked:upstream-no-credential" },
    { "agent-unauthenticated", { "agent-unauthenticated/NOW-60" }, "blocked:upstream-agent-unauthenticated" },
    { "error/no-local-heads", { "error/no-local-heads/NOW-60" }, "blocked:upstream-auth-error" },
    { "error/unresolvable-head", { "error/unresolvable-head/NOW-60" }, "blocked:upstream-auth-error" },
    { "error/transport", { "error/transport/NOW-60" }, "blocked:upstream-auth-error" },
    { "an unknown state", { "mystery/NOW-60" }, "blocked:upstream-auth-error" },
    { "stale authorized (older than 900s)", { "authorized/NOW-5000" }, "blocked:upstream-auth-stale" },
    { "the NEWEST wins: a newer denied over an older authorized", { "authorized/NOW-300", "denied/permission/NOW-60" }, "blocked:upstream-push-unauthorized" },
    { "the newest wins the other way", { "denied/permission/NOW-300", "authorized/NOW-60" }, "ok:forge-git-mirror" },
    { "a tie keeps the first seen", { "authorized/NOW-60", "denied/sso/NOW-60" }, nil },
    { "malformed refs are ignored (non-numeric epoch, empty state)", { "authorized/notanumber", "denied/permission/NOW-60" }, "blocked:upstream-push-unauthorized" },
}
for _, w in ipairs(P) do world(w[2]); same(w[1], REPO, nil, w[3]) end

world({ "authorized/NOW-60" })
same("host lane: podman-exec:<ctr>:<dir> reads the same refs", "podman-exec:tillandsias-git-x:" .. REPO, nil, "ok:forge-git-mirror")
world({ "denied/sso/NOW-60" })
same("host lane: a denied verdict through podman-exec", "podman-exec:tillandsias-git-x:" .. REPO, nil, "blocked:upstream-push-unauthorized")

local U = {   -- unpublished worlds: which precondition the CAUSE names
    { "unpublished, mirror running with the probe", { running = "localhost/tillandsias-git:v1", ls = "probe-upstream-auth\nother" } },
    { "unpublished, mirror running WITHOUT the probe", { running = "localhost/tillandsias-git:v1", ls = "other" } },
    { "unpublished, container stopped", { any = "tillandsias-git-x Exited (0) 2 hours ago" } },
    { "unpublished, image only", { images = "docker.io/x:1\nlocalhost/tillandsias-git:v1" } },
    { "unpublished, no image", {} },
}
for _, w in ipairs(U) do world({}, w[2]); same(w[1], REPO, nil, "blocked:upstream-auth-unpublished") end
world({})
same("unpublished, no podman on PATH", REPO, D .. "/nopod", "blocked:upstream-auth-unpublished")

-- ── teeth: a mutant module that drops the sso REASON line must redden parity ──
local src = fs.read(MODULE)
local mutated, n = src:gsub("sso = 15, ", "", 1)
if n ~= 1 then
    T:arm("MUTANT setup: the sso mapping is present to remove", false, "pattern not found")
else
    -- the mutant is a self-contained driver: the module text, then the driver's call
    local drv = "-- @env PATH HOME TILLANDSIAS_CRED_AUTH_MAX_AGE\nlocal M = (function()\n" .. mutated .. "\nend)()\n"
        .. "local v, rc = M.verdict(arg[2]); verdict.emit(v, rc)\n"
    fs.write(W.rel .. "/mutant.lua", drv)
    world({ "denied/sso/NOW-60" })
    local e = { PATH = D .. "/bin:/usr/bin:/bin", HOME = env.get("HOME") }
    local s = T:run{ BASH, D .. "/harness.sh", REPO, cwd = ROOT, env = e, env_unset = { "TILLANDSIAS_*" } } -- native-argv: the reference
    local m = T:run{ RUNNER, "script", "run", D .. "/mutant.lua", "--", "upstream-auth", REPO, cwd = ROOT, env = e, env_unset = { "TILLANDSIAS_*" } }
    T:arm("MUTANT without the sso REASON mapping diverges from the .sh (parity has teeth)", (s.stderr or "") ~= (m.stderr or "")
        and text.trim(m.stdout or "") == "blocked:upstream-push-unauthorized", "mutant stderr matched the .sh: " .. (m.stderr or ""))
end

T:finish({ ok = function(k) return "ok:credential-upstream-auth-parity:" .. k end })
