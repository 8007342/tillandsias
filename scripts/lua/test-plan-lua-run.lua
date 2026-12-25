#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2770-4fk6
-- @env PATH HOME TMPDIR
--
-- test-plan-lua-run.lua — plan_lua_run (scripts/plan-binary-probe.sh), THE
-- launcher for a Lua script, refuses a host that cannot run it BY NAME, and
-- its pilot (local-ci.sh's dead-env check) archives could-not-run instead of
-- the "pass" it archived when the runner never ran.
--
--   A  nothing resolves (TILLANDSIAS_PLAN_BIN names no file): no-plan-binary, rc 3
--   B  the binary predates `script` (a stub): no-script-runner, rc 3
--   C  crate sources newer than the resolved binary (scratch root): stale-plan-binary, rc 3
--   D  a runnable host: the script's own verdict and rc pass through untouched
--   E  the pilot block, cut from the REAL local-ci.sh, under B's stub: archives
--      could-not-run and names no-script-runner
--   F  control for E: the same block with the real binary archives pass
--
-- E and F run the block's own text with local-ci's log/archive functions
-- replaced by printers, so an edit to the block is what they test.
-- Mutation it catches: restoring the old block (archive "pass" unconditionally)
-- fails E.
--
-- GRAMMAR ok:plan-lua-run:<n> arms | violation:plan-lua-run:<n>-failed
local fixture = require "common.fixture"
local T = fixture.new("plan-lua-run")
local ROOT = fixture.repo_root()
local SHL = require "common.shell"
local PLAN = fixture.plan_binary()
if PLAN == "" then T:refuse("no-plan-binary") end
if not fixture.is_abs(PLAN) then PLAN = ROOT .. "/" .. PLAN end
local W = T:scratch("plr")

-- a stub that runs and answers capabilities WITHOUT `script`
local STUB = W.abs .. "/old-plan"
fs.write(W.rel .. "/old-plan", "#!/usr/bin/env bash\n[ \"$1\" = capabilities ] && { echo query; echo check; exit 0; }\nexit 2\n")
T:must{ "chmod", "+x", STUB }

local function sh(root, body, extra)
    local e = { PATH = env.get("PATH"), HOME = env.get("HOME") or W.abs }
    for k, v in pairs(extra or {}) do e[k] = v end
    -- common.shell (2775-rq38): the body runs as a file with empty stdin. strict = false:
    -- the probe and local-ci.sh's block are written for plain bash, and the subject
    -- is THEIR behaviour. Measured: under strict, arms E and F print nothing (the
    -- block's empty greps end it under -e).
    local r = SHL.run("plan-lua-run", ". " .. ROOT .. "/scripts/plan-binary-probe.sh\n" .. body .. "\n",
        { cwd = root, env = e, timeout_ms = 300000, strict = false })
    return r.code, (r.stdout or "") .. (r.stderr or "")
end

-- A
local c, o = sh(ROOT, "plan_lua_run scripts/lua/convergence-log-path.lua -- --root .", { TILLANDSIAS_PLAN_BIN = W.abs .. "/no-such-binary" })
T:arm("A nothing resolves: no-plan-binary, rc 3", c == 3 and o:find("could-not-run:lua-host:convergence-log-path:no-plan-binary", 1, true) ~= nil,
    "rc=" .. tostring(c) .. " " .. o)
-- B
c, o = sh(ROOT, "plan_lua_run scripts/lua/convergence-log-path.lua -- --root .", { TILLANDSIAS_PLAN_BIN = STUB })
T:arm("B a binary without `script`: no-script-runner, rc 3", c == 3 and o:find("could-not-run:lua-host:convergence-log-path:no-script-runner", 1, true) ~= nil,
    "rc=" .. tostring(c) .. " " .. o)
-- C: a scratch root whose target/release binary is OLDER than its crate sources
do
    local R = T:scratch("stale")
    fs.mkdir(R.rel .. "/target"); fs.mkdir(R.rel .. "/target/release")
    fs.mkdir(R.rel .. "/crates"); fs.mkdir(R.rel .. "/crates/tillandsias-plan")
    fs.write(R.rel .. "/target/release/tillandsias-plan",
        "#!/usr/bin/env bash\n[ \"$1\" = capabilities ] && { echo script; exit 0; }\nexit 0\n")
    T:must{ "chmod", "+x", R.abs .. "/target/release/tillandsias-plan" }
    -- touch -t, not -d: BSD touch refuses -d with a bare date (darwin gate red, 2026-12-11)
    T:must{ "touch", "-t", "202001010000", R.abs .. "/target/release/tillandsias-plan" }
    fs.write(R.rel .. "/crates/tillandsias-plan/lib.rs", "// newer than the binary\n")
    fs.write(R.rel .. "/Cargo.lock", "")
    -- 2815-heta: the probe now honours TILLANDSIAS_SCRIPT_RUNNER_BIN, which build.sh
    -- hands every decider; strip it (and PLAN_BIN) so only the stale ./target copy resolves.
    c, o = sh(R.abs, "plan_lua_run scripts/lua/x.lua", { CARGO_TARGET_DIR = "", TILLANDSIAS_SCRIPT_RUNNER_BIN = "", TILLANDSIAS_PLAN_BIN = "" })
    T:arm("C crate sources newer than the binary: stale-plan-binary, rc 3", c == 3 and o:find("could-not-run:lua-host:x:stale-plan-binary", 1, true) ~= nil,
        "rc=" .. tostring(c) .. " " .. o)
end
-- D
c, o = sh(ROOT, "plan_lua_run scripts/lua/convergence-log-path.lua -- --root .", { TILLANDSIAS_PLAN_BIN = PLAN })
local c2, o2 = sh(ROOT, "plan_lua_run scripts/lua/no-such-script-2770.lua", { TILLANDSIAS_PLAN_BIN = PLAN })
T:arm("D a runnable host passes the script's verdict and rc through",
    c == 0 and o:find("ok:check-log-index:", 1, true) ~= nil
        and c2 ~= 0 and c2 ~= nil and not o2:find("lua-host", 1, true),
    "rc=" .. tostring(c) .. " " .. o:sub(1, 200) .. " | missing-script rc=" .. tostring(c2) .. " " .. o2:sub(1, 200))

-- E and F: the pilot block, cut from the real local-ci.sh
local src = fs.read("scripts/local-ci.sh")
local s = src:find('if %[%[ %-f "scripts/lua/check%-dead%-env%-branches%.lua" %]%]; then')
local e = s and src:find("\nfi\n", s, true)
if not (s and e) then T:refuse("pilot-block-not-found", "scripts/local-ci.sh dead-env block moved") end
local block = src:sub(s, e + 3)
local prelude = table.concat({
    "REPO_ROOT=" .. ROOT,
    "log_section() { :; }", "log_skip() { printf 'skip: %s\\n' \"$*\"; }",
    "log_info() { printf 'info: %s\\n' \"$*\"; }",
    "archive_check_log() { printf 'archived:%s:%s\\n' \"$1\" \"$2\"; }",
    "cd \"$REPO_ROOT\"", "" }, "\n")
c, o = sh(ROOT, prelude .. block, { TILLANDSIAS_PLAN_BIN = STUB })
T:arm("E the pilot under a binary without `script` archives could-not-run, naming why",
    o:find("archived:dead-env-branches-advisory:could-not-run", 1, true) ~= nil
        and o:find("no-script-runner", 1, true) ~= nil
        and not o:find("advisory:pass", 1, true),
    o:sub(-400))
c, o = sh(ROOT, prelude .. block, { TILLANDSIAS_PLAN_BIN = PLAN })
T:arm("F control: the pilot with a runnable host archives pass",
    o:find("archived:dead-env-branches-advisory:pass", 1, true) ~= nil, o:sub(-400))

T:finish()
