#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2805-6etw
-- inputs: scripts/lua/check-nix-builder-e2e.lua scripts/nix-toolbox.sh lib/lua/common/proc.lua images/default/ca-path.txt
-- @env PATH HOME TMPDIR TILLANDSIAS_PLAN_BIN TILLANDSIAS_SCRIPT_RUNNER_BIN
--
-- test-check-nix-builder-e2e.lua — the skip ladder of scripts/lua/check-nix-builder-e2e.lua.
-- A stub nix cache script (TILLANDSIAS_NIX_CACHE_SCRIPT) answers `status`; each
-- arm asserts the verdict and exit code. The build itself (podman plus nix, minutes)
-- is not run: --dry-run stops before it, and arm 5 asserts that it does.
--
--   1 cache says "stopped"          -> ok:nix-e2e:skip:cache-unreachable, rc 0
--   2 cache script exits 1          -> the same (a failed status is not "running")
--   3 cache script does not exist   -> the same
--   4 cache says "running", --dry-run -> ok:nix-e2e:dry-run:prereqs-met, rc 0
--   5 arm 4 reached neither the image build nor the nix build: their stderr
--     announcements are absent (a recording podman stub cannot be used: the nix
--     rung itself needs the real podman to reach the toolbox)
--
-- Needs a usable nix (asked of scripts/nix-toolbox.sh, as the check does); on a
-- host without one every arm would read skip:no-nix, so the fixture skips by name.
--
-- GRAMMAR ok:check-nix-builder-e2e:<n> arms | violation:check-nix-builder-e2e:<n>-failed
--       | skip:check-nix-builder-e2e:no-nix | refused:...:no-plan-binary

local fixture = require "common.fixture"
local T = fixture.new("check-nix-builder-e2e")
local ROOT = fixture.repo_root()
local PLAN = fixture.plan_binary()
if not PLAN or PLAN == "" then T:refuse("no-plan-binary: set TILLANDSIAS_PLAN_BIN or build target/release/tillandsias-plan") end
local W = T:scratch()

local function exe(name, body)
    fs.write(W.rel .. "/" .. name, body)
    T:must{ "chmod", "+x", W.abs .. "/" .. name }
    return W.abs .. "/" .. name
end
local STOPPED = exe("cache-stopped", "#!/usr/bin/env bash\necho stopped\n")
local FAILS = exe("cache-fails", "#!/usr/bin/env bash\nexit 1\n")
local RUNNING = exe("cache-running", "#!/usr/bin/env bash\ncase \"$1\" in status) echo running ;; *) : ;; esac\n")

local function e2e(cache, args)
    local a = { PLAN, "script", "run", ROOT .. "/scripts/lua/check-nix-builder-e2e.lua", "--" }
    for _, x in ipairs(args or {}) do a[#a + 1] = x end
    a.cwd = ROOT; a.timeout_ms = 300000; a.refusal_ok = true
    a.env = { PATH = env.get("PATH") or "/usr/bin:/bin", HOME = env.get("HOME") or "",
        TILLANDSIAS_NIX_CACHE_SCRIPT = cache, TILLANDSIAS_PLAN_BIN = PLAN }
    local r = T:run(a)
    return text.trim(r.stdout or ""), r.code, r.stderr or ""
end

local o1, c1, e1 = e2e(STOPPED)
if o1 == "ok:nix-e2e:skip:no-nix" then T:skip("no-nix") end

T:arm("1 a cache that says stopped skips cache-unreachable, rc 0",
    o1 == "ok:nix-e2e:skip:cache-unreachable" and c1 == 0, ("got=%q rc=%s err=%q"):format(o1, c1, e1))
local o2, c2 = e2e(FAILS)
T:arm("2 a cache script that exits 1 skips cache-unreachable, rc 0",
    o2 == "ok:nix-e2e:skip:cache-unreachable" and c2 == 0, ("got=%q rc=%s"):format(o2, c2))
local o3, c3 = e2e(W.abs .. "/no-such-cache")
T:arm("3 an absent cache script skips cache-unreachable, rc 0",
    o3 == "ok:nix-e2e:skip:cache-unreachable" and c3 == 0, ("got=%q rc=%s"):format(o3, c3))
local o4, c4, e4 = e2e(RUNNING, { "--dry-run" })
T:arm("4 a running cache with --dry-run reports prereqs-met, rc 0",
    o4 == "ok:nix-e2e:dry-run:prereqs-met" and c4 == 0, ("got=%q rc=%s err=%q"):format(o4, c4, e4))
T:arm("5 --dry-run reached neither the image build nor the nix build",
    not e4:find("Building builder image", 1, true) and not e4:find("Running nix build", 1, true), e4)
T:finish()
