-- @env PATH HOME CARGO_TARGET_DIR
-- @trace spec:init-command, spec:cli-diagnostics, order:1277-g5k9, order:2410-g5vq
--
-- test-spawn-failure-names-program.lua — ORDER 1277-g5k9. Ported from the .sh of the same name
-- (2410-g5vq).
--
-- WHAT THIS PINS. "Failed to spawn build process: program not found" named neither the program nor
-- the PATH it searched, so the operator's transcript on esme (v56.9.19.2) carried EIGHT identical
-- lines for ONE absent podman. One cause read as eight.
--   1 the spawn failure names the program and where it looked, and a non-NotFound failure keeps
--     its original wording (the negative control)
--   2 the collapse is STRICT: only a real spawn miss is collapsible, so a build's own stderr
--     cannot be swallowed and the per-image list survives
-- Each arm is one --exact unit test, and must report exactly 1 passed: a renamed test matching
-- nothing exits 0 and would otherwise read as a pass. WHY UNIT TESTS: the condition is "the
-- executable is absent", and both dropped facts (io::ErrorKind::NotFound and the program name)
-- are at the mapping, so the mapping is where they are asserted.
--
-- Usage: tillandsias-plan script run scripts/lua/test-spawn-failure-names-program.lua
-- Verdict: ok:spawn-failure-names-program:2 arms | violation:... | skip:spawn-failure-names-program:no-cargo
-- The skip is NOT a pass: a caller wanting enforcement installs a toolchain and re-runs.

local fixture = require "common.fixture"
local T = fixture.new("spawn-failure-names-program")
if not fixture.which("cargo") then verdict.emit("skip:spawn-failure-names-program:no-cargo", 0) end
for i, arm in ipairs{ "a_spawn_failure_names_the_program_and_the_path", "only_a_real_spawn_miss_is_collapsible" } do
    local r = T:run{ "cargo", "test", "-p", "tillandsias-headless", "--offline", "--bin", "tillandsias", "--", "--exact", "tests::" .. arm,
        timeout_ms = 1200000, env = { CARGO_TARGET_DIR = env.get("CARGO_TARGET_DIR") }, refusal_ok = true }
    local out = (r.stdout or "") .. "\n" .. (r.stderr or "")
    T:arm(i .. " " .. arm, r.code == 0 and out:find("test result: ok%. 1 passed") ~= nil, "rc=" .. tostring(r.code) .. " " .. out:sub(-500))
end
T:finish()
