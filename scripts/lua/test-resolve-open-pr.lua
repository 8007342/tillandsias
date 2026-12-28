#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:601-462g, order:2312-psb3, spec:ci-release
--
-- test-resolve-open-pr.lua — the open-PR resolver (scripts/lua/resolve-open-pr.lua, ported from the .sh)
-- with a stub gh injected through $GH. With NO open PR, `gh pr list --jq
-- '.[0].number'` prints the literal `null` and exits 0; the runbook once read
-- that as a PR number and announced `PR #null`. Hermetic: nothing touches
-- GitHub. Ported from test-resolve-open-pr.sh (2312-psb3).
--
--   1 no-pr-null-output          `null`, rc 0 -> blocked:open-pr:none-open
--   2 no-pr-empty-output         "", rc 0     -> blocked:open-pr:none-open
--   3 gh-failed                  "", rc 1     -> blocked:open-pr:gh-failed (retryable, apart)
--   4 pr-resolves                POSITIVE CONTROL: 81 -> ok:open-pr:81
--   5 trailing-newline-tolerated "81\n"       -> ok:open-pr:81
--
-- GRAMMAR ok:open-pr-resolver:6 arms | violation:open-pr-resolver:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("open-pr-resolver")
local ROOT = fixture.repo_root()
local PLAN = fixture.plan_binary()
local W = T:scratch()
-- The stub's paths are baked in, not passed as STUB_* env: the Lua runner hands the
-- resolver's children only the variables it declares, so an env-driven stub would
-- never see them (and arms 1-3 would pass by accident on a stub that cannot run).
fs.write(W.rel .. "/gh", "#!/usr/bin/env bash\nprintf '%s\\n' \"$*\" > '" .. W.abs .. "/argv'\ncat '"
    .. W.abs .. "/out'\nexit \"$(cat '" .. W.abs .. "/rc')\"\n")
T:must{ "chmod", "+x", W.abs .. "/gh" }

local function case(name, out, rc, want_rc, want)
    fs.write(W.rel .. "/out", out)
    fs.write(W.rel .. "/rc", tostring(rc))
    local r = proc.run{ argv = { PLAN, "script", "run", ROOT .. "/scripts/lua/resolve-open-pr.lua", "--", "main", "linux-next" }, timeout_ms = 30000,
        env = { GH = W.abs .. "/gh" } }
    local got = text.trim((r.stdout or "") .. (r.stderr or ""))
    local code = (r.status == "exited") and r.code or -1
    T:arm(name, code == want_rc and got == want, "exit=" .. code .. " expected=" .. want_rc .. " out='" .. got .. "'")
end

case("1 no-pr-null-output", "null", 0, 1, "blocked:open-pr:none-open:linux-next->main")
case("2 no-pr-empty-output", "", 0, 1, "blocked:open-pr:none-open:linux-next->main")
case("3 gh-failed", "", 1, 1, "blocked:open-pr:gh-failed:linux-next->main")
case("4 pr-resolves", "81", 0, 0, "ok:open-pr:81")
-- 5: the command substitution already strips a trailing LF, so a bare "81\n" passed with the
-- resolver's tr removed (lenovinha, 2292-62a5). Leading space and CR survive $(...): only tr clears them.
case("5 surrounding-whitespace-tolerated", " 81\r\n", 0, 0, "ok:open-pr:81")
local argv = fs.read(W.rel .. "/argv") or ""
T:arm("6 the stub was asked for base main and head linux-next",
    text.contains(argv, "--base main ") and text.contains(argv, "--head linux-next "), "argv=" .. argv)
T:finish()
