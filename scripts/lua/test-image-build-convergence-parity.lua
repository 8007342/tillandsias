#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME TMPDIR
-- @trace order:2765-38p7, spec:init-incremental-builds, spec:litmus-framework
--
-- test-image-build-convergence-parity.lua — PARITY while both exist (order
-- 2765-38p7, PR 1 of 2). Runs scripts/test-image-build-convergence.sh and
-- scripts/lua/test-image-build-convergence.lua on the SAME world and requires
-- the same outcome: both converge, or both refuse. Reads the .sh from the
-- worktree while it exists, else from the parent of the commit that deleted it.
--
-- A green run alone proves little: both subjects could be accepting anything.
-- So most worlds are BROKEN on purpose, and each must be refused by BOTH:
--   1 proxy, the real tree                      -> both converge
--   2 git, the real tree                        -> both converge (router needs a
--                                                 host linker for its sidecar)
--   3 an unsupported image name                 -> both refuse
--   4 the fake podman fails every `build`       -> both refuse
--   5 build-image.sh always forces a rebuild    -> both refuse ("second invocation skips")
--   6 build-image.sh drops its --squash flag    -> both refuse (the squash-new policy)
-- Worlds 5 and 6 are an UNCOMMITTED edit in a scratch worktree of HEAD, run
-- from there, so they also exercise each subject's carry-the-diff step.
-- After every run: the live checkout is untouched and no worktree leaked.
--
-- Verdict: ok:image-build-convergence-parity:<n> arms | violation:...:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("image-build-convergence-parity")
local PLAN, ROOT = fixture.plan_binary(), fixture.repo_root()
if PLAN == "" then T:refuse("no-plan-binary") end
if not fixture.is_abs(PLAN) then PLAN = ROOT .. "/" .. PLAN end
local SH = fixture.posix_shell()
local SH_REL = "scripts/test-image-build-convergence.sh"
local LUA_REL = "scripts/lua/test-image-build-convergence.lua"
local CONVERGED = "ok: image build convergence sequence"

local old_src, old_from = nil, "worktree"
if fs.exists(SH_REL) then old_src = fs.read(SH_REL) else
    local del = text.trim(T:run{ "git", "log", "-1", "--format=%H", "--diff-filter=D", "--", SH_REL, cwd = ROOT }.stdout or "")
    if del == "" then T:skip("no .sh and no commit deleting it (shallow clone?)") end
    local r = T:run{ "git", "show", del .. "^:" .. SH_REL, cwd = ROOT }
    if r.code ~= 0 then T:skip("cannot read " .. SH_REL .. " at " .. del:sub(1, 9) .. "^") end
    old_src, old_from = r.stdout, del:sub(1, 9) .. "^"
end
local W = T:scratch("conv")
fs.write(W.rel .. "/old.sh", old_src)

local function worktrees() return #text.lines(T:run{ "git", "worktree", "list", cwd = ROOT }.stdout or "") end
local function live_state()
    return (T:run{ "git", "status", "--porcelain", cwd = ROOT }.stdout or "") .. (T:run{ "git", "rev-parse", "HEAD", cwd = ROOT }.stdout or "")
end
local WT_BEFORE, LIVE_BEFORE = worktrees(), live_state()

-- Run both in <root> (the live checkout, or a scratch worktree), same env.
-- The .sh resolves its ROOT from its own path, so it runs from <root>/scripts.
local function both(root, image, extra)
    local e = { PATH = env.get("PATH") or "/usr/bin:/bin", HOME = env.get("HOME") or W.abs, TMPDIR = env.get("TMPDIR"),
        LITMUS_PODMAN_MODE = "fake", TILLANDSIAS_PLAN_BIN = PLAN }
    for k, v in pairs(extra or {}) do e[k] = v end
    local shpath = root .. "/scripts/.parity-old-convergence.sh"
    T:must{ "cp", W.abs .. "/old.sh", shpath }
    local a = T:run{ SH, shpath, image, cwd = root, env = e, timeout_ms = 300000 }
    T:must{ "rm", "-f", shpath }
    local le = {}
    for k, v in pairs(e) do le[k] = v end
    le.TILLANDSIAS_REPO_ROOT = root
    -- the Lua from the LIVE checkout, rooted in <root>: a scratch worktree of
    -- HEAD may not hold it yet (an uncommitted port), and running a missing
    -- file answers could-not-run, a "refusal" that proves nothing
    local b = T:run{ PLAN, "script", "run", ROOT .. "/" .. LUA_REL, "--", image, cwd = root, env = le, timeout_ms = 300000 }
    local function conv(r) return r.code == 0 and ((r.stdout or "") .. (r.stderr or "")):find(CONVERGED, 1, true) ~= nil end
    local fa, fb = (a.stdout or "") .. (a.stderr or ""), (b.stdout or "") .. (b.stderr or "")
    return { ok = conv(a), code = a.code, full = fa, tail = fa:sub(-600) },
        { ok = conv(b), code = b.code, full = fb, tail = fb:sub(-600) }
end
local n = 0
-- <why_lua>/<why_sh>: for a refusal, the text each subject must give, so a
-- refusal for some OTHER reason (a missing file, a crash) cannot pass for it
local function world(name, root, image, want, extra, why_lua, why_sh)
    n = n + 1
    local a, b = both(root, image, extra)
    local lua_ok = b.ok == want and (want or b.full:find(why_lua, 1, true) ~= nil)
    local sh_ok = a.ok == b.ok and (want or a.full:find(why_sh, 1, true) ~= nil)
    T:arm(n .. " " .. name .. ": the Lua " .. (want and "converges" or ("refuses with " .. why_lua)), lua_ok,
        "lua rc=" .. tostring(b.code) .. " " .. b.tail)
    T:arm(n .. " " .. name .. " (parity with the .sh at " .. old_from .. (want and "" or (", which says " .. why_sh)) .. ")", sh_ok,
        "sh ok=" .. tostring(a.ok) .. " rc=" .. tostring(a.code) .. " [" .. a.tail .. "] | lua ok=" .. tostring(b.ok) .. " [" .. b.tail .. "]")
end

world("proxy, the real tree", ROOT, "proxy", true)
world("git, the real tree", ROOT, "git", true)
world("an unsupported image name", ROOT, "no-such-image", false, nil, "violation:image-build-convergence:unsupported-image", "unsupported convergence image")
world("the fake podman fails every build", ROOT, "proxy", false, { LITMUS_FAKE_PODMAN_FAIL_ON = "build" },
    "violation:image-build-convergence:build-image-failed", "injected failure on 'build'")

-- A scratch worktree of HEAD for the mutated worlds (never the live checkout).
local MW = W.abs .. "/mut"
T:must{ "git", "-C", ROOT, "worktree", "add", "-q", "--detach", MW, "HEAD" }
local function mutate(from, to)
    T:must{ "git", "-C", MW, "checkout", "--", "scripts/build-image.sh" }
    local p = W.rel .. "/mut/scripts/build-image.sh"
    local src = fs.read(p)
    local s, e = src:find(from, 1, true)
    if not s then return false end
    fs.write(p, src:sub(1, s - 1) .. to .. src:sub(e + 1))
    -- fs.write drops the exec bit; restore it, or the edit is ALSO a mode
    -- change and the subject dies on "Permission denied", not on the mutation
    T:must{ "chmod", "+x", W.abs .. "/mut/scripts/build-image.sh" }
    return true
end
T:arm("5 PREMISE the always-force mutation applies", mutate("\nFLAG_FORCE=false\n", "\nFLAG_FORCE=true\n"))
world("build-image.sh always forces a rebuild", MW, "proxy", false, nil,
    "violation:image-build-convergence:second-invocation-skips", "second invocation skips expected 1")
T:arm("6 PREMISE the drop-squash mutation applies", mutate("BUILD_ARGS+=(--squash --label", "BUILD_ARGS+=(--label"))
world("build-image.sh drops its --squash flag", MW, "proxy", false, nil,
    "violation:image-build-convergence:squash-count", "expected exactly one standalone --squash token")
T:run{ "git", "-C", ROOT, "worktree", "remove", "--force", MW }
T:run{ "git", "-C", ROOT, "worktree", "prune" }

T:arm("no worktree leaked (count " .. WT_BEFORE .. " before)", worktrees() == WT_BEFORE, "after=" .. worktrees())
T:arm("the live checkout is untouched", live_state() == LIVE_BEFORE, "status changed")
T:finish()
