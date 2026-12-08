-- @env PATH HOME
-- @trace order:731-d89b, order:758-jw6v, order:770-dyqr, order:754-kptj, order:851-gpb5, order:1321-2ixp, spec:ci-release
--
-- test-script-exec-bits.lua — fixture for scripts/check-script-exec-bits.sh. Ported from
-- scripts/test-script-exec-bits.sh; same scenarios, same lines, same pinned PASS line and
-- verdict token (litmus:script-exec-bit-shape steps 2 and 5 match them).
--
-- THE CONTRACT (from the checker's own header):
--   * a tracked-100644 script with a shebang, invoked BY PATH, is REFUSED
--   * the same script invoked as `bash <path>` is not a defect
--   * the same script SOURCED is not a defect
--   * a script with no shebang is not a candidate at all
--   * a 100755 script invoked by path is fine
--
-- Exercised in both directions, one THROWAWAY repo per scenario in the fixture kit's scratch dir
-- (758-jw6v: an optimisation verified only against a passing tree is verified against the one case
-- that cannot detect a broken checker). The mode is set in the index AND on disk (887-bz88).
-- The scenario count is DERIVED from what ran, never a literal (1321-2ixp).
--
-- Usage: tillandsias-plan script run scripts/lua/test-script-exec-bits.lua
-- Verdict: ok:script-exec-bits-fixture:<n> | violation:script-exec-bits-fixture:<f>-failed
--          (after the .sh's own "FAIL: <f> scenario(s): <names>" line)

local fixture = require "common.fixture"
local T = fixture.new("script-exec-bits")
local BASH = fixture.which("bash")
local CHECK_SRC = fs.read("scripts/check-script-exec-bits.sh")
local AWK_SRC = fs.read("scripts/lib/exec-bits-filter.awk")

local ran, failures = {}, {}
local n = 0

local function new_repo(name)
    n = n + 1
    local d = T:scratch(name)
    fs.mkdir(d.rel .. "/scripts")
    T:must{ "git", "init", "-q", "-b", "main", d.abs }
    T:must{ "git", "-C", d.abs, "config", "user.email", "f@example.invalid" }
    T:must{ "git", "-C", d.abs, "config", "user.name", "fixture" }
    fs.write(d.rel .. "/scripts/check-script-exec-bits.sh", CHECK_SRC)
    fs.write(d.rel .. "/scripts/target.sh", "#!/usr/bin/env bash\necho target\n")
    return d
end
local function check(d)
    local r = T:run{ BASH, "scripts/check-script-exec-bits.sh", cwd = d.abs, timeout_ms = 60000 }
    return r.code, (r.stdout or ""):gsub("\n+$", "")
end

-- scenario(name, want_rc, want, caller_body, mode, caller_path)
local function scenario(name, want_rc, want, body, mode, caller_path)
    mode = mode or "100644"
    caller_path = caller_path or "scripts/caller.sh"
    local d = new_repo(name)
    local dir = caller_path:match("^(.*)/[^/]*$")
    if dir then fs.mkdir(d.rel .. "/" .. dir) end
    -- The checker's helper file (758-jw6v): copying the script but not its dependency would
    -- exercise the missing-dependency path and call it a pass.
    fs.mkdir(d.rel .. "/scripts/lib")
    fs.write(d.rel .. "/scripts/lib/exec-bits-filter.awk", AWK_SRC)
    if caller_path:match("%.ya?ml$") then
        fs.write(d.rel .. "/" .. caller_path, body .. "\n")
    else
        fs.write(d.rel .. "/" .. caller_path, "#!/usr/bin/env bash\n" .. body .. "\n")
    end
    T:must{ "git", "-C", d.abs, "add", "-A" }
    if mode == "100644" then
        T:must{ "git", "-C", d.abs, "update-index", "--chmod=-x", "scripts/target.sh" }
        T:must{ "chmod", "-x", d.abs .. "/scripts/target.sh" }
    else
        T:must{ "git", "-C", d.abs, "update-index", "--chmod=+x", "scripts/target.sh" }
        T:must{ "chmod", "+x", d.abs .. "/scripts/target.sh" }
    end
    local rc, o = check(d)
    ran[#ran + 1] = name
    if rc == want_rc and o:find(want, 1, true) then
        out.line("PASS  " .. name)
    else
        out.line("FAIL  " .. name .. ": want rc=" .. want_rc .. " matching [" .. want .. "], got rc=" .. tostring(rc) .. " [" .. o .. "]")
        failures[#failures + 1] = name
    end
end

local REFUSED, OK = "violation:script-not-executable:1", "ok:script-exec-bits:"
local LIT, WF = "openspec/litmus-tests/litmus-demo.yaml", ".github/workflows/release.yml"

-- 1. THE DEFECT ITSELF.
scenario("bare-invocation-refused", 1, REFUSED, "scripts/target.sh")
-- 2-3. NOT defects: an interpreter at any mode; a sourced library.
scenario("interpreter-prefixed-ok", 0, OK, "bash scripts/target.sh")
scenario("sourced-ok", 0, OK, ". scripts/target.sh")
-- 4. Already executable.
scenario("executable-bare-ok", 0, OK, "scripts/target.sh", "100755")
-- 5. Inside a command substitution (the original defect's shape).
scenario("command-substitution-refused", 1, REFUSED, 'x="$(scripts/target.sh)"; echo "$x"')
-- 6. Piped position.
scenario("after-pipe-refused", 1, REFUSED, "echo hi | scripts/target.sh")
-- 8-10. ORDER 770-dyqr: the non-shell caller surfaces (the 2026-08-16 breach).
scenario("litmus-command-bare-refused", 1, REFUSED, '    command: "scripts/target.sh 2>&1 | tail -1"', "100644", LIT)
scenario("litmus-command-interpreter-ok", 0, OK, '    command: "bash scripts/target.sh 2>&1"', "100644", LIT)
-- ORDER 1321-2ixp: a `test -x` assertion is a requirement for the bit and outranks the exclusion.
scenario("litmus-command-interpreter-but-test-x-refused", 1, REFUSED,
    '    command: "bash -n scripts/target.sh && test -x scripts/target.sh && echo ok"', "100644", LIT)
scenario("bracket-dash-x-refused", 1, REFUSED,
    '    command: "bash scripts/target.sh; [ -x scripts/target.sh ] || exit 1"', "100644", LIT)
-- NARROWNESS CONTROL: interpreter-prefixed with no assertion stays silent at 100644.
scenario("interpreter-without-assertion-still-ok", 0, OK, '    command: "bash scripts/target.sh && echo ok"', "100644", LIT)
scenario("workflow-bare-refused", 1, REFUSED, "          scripts/target.sh --verify", "100644", WF)
-- ORDER 754-kptj: the ./ and env-assignment lead-ins.
scenario("litmus-command-dotslash-refused", 1, REFUSED, '    command: "./scripts/target.sh"', "100644", LIT)
scenario("litmus-command-envprefix-refused", 1, REFUSED, '    command: "LITMUS_PODMAN_MODE=fake ./scripts/target.sh proxy"', "100644", LIT)
-- NARROWNESS CONTROL (pins the outcome, not the mechanism: see the .sh's honest note in git history).
scenario("litmus-command-dotslash-interpreter-ok", 0, OK, '    command: "bash ./scripts/target.sh"', "100644", LIT)

-- 7. The checker must REFUSE when its filter helper is absent.
do
    local d = new_repo("missing-helper")
    fs.write(d.rel .. "/scripts/caller.sh", "#!/usr/bin/env bash\nscripts/target.sh\n")
    T:must{ "git", "-C", d.abs, "add", "-A" }
    T:must{ "git", "-C", d.abs, "update-index", "--chmod=-x", "scripts/target.sh" }
    local rc, o = check(d)
    ran[#ran + 1] = "missing-helper-refuses"
    if rc == 2 and o:find("violation:script-not-executable:0", 1, true) then
        out.line("PASS  missing-helper-refuses")
    else
        out.line("FAIL  missing-helper-refuses: want rc=2 with a violation line, got rc=" .. tostring(rc) .. " [" .. o .. "]")
        failures[#failures + 1] = "missing-helper-refuses"
    end
end

-- portable-xargs (851-gpb5): GNU-only `xargs -r` must not come back.
ran[#ran + 1] = "portable-xargs"
if CHECK_SRC:find("xargs -r", 1, true) then
    out.line("FAIL  portable-xargs: GNU-only 'xargs -r' reappeared in the checker")
    failures[#failures + 1] = "portable-xargs"
else
    out.line("PASS  portable-xargs")
end

T:cleanup()
if #failures > 0 then
    out.line("FAIL: " .. #failures .. " scenario(s): " .. table.concat(failures, " "))
    verdict.emit("violation:script-exec-bits-fixture:" .. #failures .. "-failed", 1)
end
out.line("PASS: script-exec-bits fixture " .. #ran .. "/" .. #ran .. " scenarios green (" .. table.concat(ran, ", ") .. ")")
verdict.emit("ok:script-exec-bits-fixture:" .. #ran, 0)
