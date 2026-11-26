-- @env PATH HOME
-- @trace order:795-imz3, order:1538-pwdr, order:2410-g5vq
--
-- test-if-not-pipeline-guard.lua — check-no-spawn-in-if-not.lua refuses an `if !` over a spawn
-- pipeline and allows the safe alternatives. Ported from the .sh of the same name (2410-g5vq).
-- The .sh read ANY non-zero exit on the pipeline fixture as "refused", so a guard that could not
-- run at all passed arm 1; each arm here reads the guard's own verdict line.
--   1 `if ! printf … | grep -q …` is refused, by verdict
--   2 `if ! grep -q … <<<…` (a here-string, no pipe) passes
--   3 the `case $'\n'…` idiom passes
-- Scratch is inside the repository (the runner's fs is repo-rooted) and removed by T:scratch().
--
-- Usage: tillandsias-plan script run scripts/lua/test-if-not-pipeline-guard.lua
-- Verdict: ok:if-not-pipeline-guard-shape:<n> arms | violation:...

local fixture = require "common.fixture"
local T = fixture.new("if-not-pipeline-guard-shape")
local CHECK = "scripts/lua/check-no-spawn-in-if-not.lua"
local d = T:scratch()
local function guard(name, body)
    fs.write(d.rel .. "/" .. name, "#!/usr/bin/env bash\n" .. body)
    local r = T:run{ fixture.plan_binary(), "script", "run", CHECK, "--", d.rel .. "/" .. name, timeout_ms = 60000, refusal_ok = true }
    return r.code, (r.stdout or "") .. (r.stderr or "")
end
local c, o = guard("fail_fixture.sh", 'if ! printf "%s" "foo" | grep -q "foo"; then\n    exit 1\nfi\n')
T:arm("1 a pipeline under if ! is refused", c == 1 and text.contains(o, "refused:no-spawn-in-if-not:"), "rc=" .. tostring(c) .. " " .. o:sub(1, 300))
c, o = guard("pass_fixture1.sh", 'if ! grep -q "foo" <<<"foo"; then\n    exit 1\nfi\n')
T:arm("2 a here-string under if ! passes", c == 0 and text.contains(o, "ok:no-spawn-in-if-not"), "rc=" .. tostring(c) .. " " .. o:sub(1, 300))
c, o = guard("pass_fixture2.sh", "case $'\\n'foo'\\n' in\n    *$'\\n'foo'\\n'*) ;;\n    *) exit 1 ;;\nesac\n")
T:arm("3 the case idiom passes", c == 0 and text.contains(o, "ok:no-spawn-in-if-not"), "rc=" .. tostring(c) .. " " .. o:sub(1, 300))
T:finish()
