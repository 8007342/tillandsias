#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME TILLANDSIAS_EXEC_BITS_RUNNER
-- @trace order:731-d89b, order:758-jw6v, order:770-dyqr, order:754-kptj, order:851-gpb5, order:1321-2ixp, order:2754-yygq, spec:ci-release
--
-- test-script-exec-bits.lua — fixture for scripts/lua/check-script-exec-bits.lua, ported from
-- scripts/check-script-exec-bits.sh + scripts/lib/exec-bits-filter.awk by 2754-yygq. Same
-- scenarios, same lines, same pinned PASS line and verdict token (litmus:script-exec-bit-shape
-- steps 2 and 5 match them).
--
-- THE CONTRACT (from the checker's own header):
--   * a tracked-100644 script with a shebang, invoked BY PATH, is REFUSED
--   * the same script invoked as `bash <path>` is not a defect
--   * the same script SOURCED is not a defect
--   * a script with no shebang is not a candidate at all
--   * a 100755 script invoked by path is fine
--
-- One THROWAWAY repo per scenario (758-jw6v). The mode is set in the index AND on disk
-- (887-bz88). The scenario count is DERIVED from what ran, never a literal (1321-2ixp).
--
-- PARITY (2754-yygq): every scenario also runs the pre-port .sh and its awk filter (read
-- from the checkout while they exist, else from the parent of the commit that deleted
-- them) on the same repo; `lua-sh-parity` requires rc and stdout to agree every time.
--
-- Usage: tillandsias-plan script run scripts/lua/test-script-exec-bits.lua
-- Verdict: ok:script-exec-bits-fixture:<n> | violation:script-exec-bits-fixture:<f>-failed
--          (after the "FAIL: <f> scenario(s): <names>" line)

local fixture = require "common.fixture"
local T = fixture.new("script-exec-bits")
local BASH = fixture.which("bash")
local PB = env.get("TILLANDSIAS_EXEC_BITS_RUNNER")
if PB == nil or PB == "" then PB = fixture.plan_binary() end
if PB == "" then verdict.emit("could-not-run:script-exec-bits-fixture:no-plan-binary", 3) end
local LUA_PATH = "scripts/lua/check-script-exec-bits.lua"
local CHECK_SRC = fs.read(LUA_PATH)
local SH_PATH, AWK_PATH = "scripts/check-script-exec-bits.sh", "scripts/lib/exec-bits-filter.awk"
local function pre_port(p)
    if fs.exists(p) then return fs.read(p) end
    local del = text.trim(T:run{ "git", "log", "-n", "1", "--format=%H", "--diff-filter=D", "--", p }.stdout or "")
    local r = del ~= "" and T:run{ "git", "show", del .. "^:" .. p } or { code = 1 }
    if r.code ~= 0 then T:skip("no-pre-port:" .. p .. " (shallow clone?)") end
    return r.stdout
end
local OLD_SH, OLD_AWK = pre_port(SH_PATH), pre_port(AWK_PATH)

local ran, failures = {}, {}
local mismatches, compared = {}, 0
local n = 0

local function new_repo(name)
    n = n + 1
    local d = T:scratch(name)
    fs.mkdir(d.rel .. "/scripts/lua")
    fs.mkdir(d.rel .. "/scripts/lib")
    T:must{ "git", "init", "-q", "-b", "main", d.abs }
    T:must{ "git", "-C", d.abs, "config", "user.email", "f@example.invalid" }
    T:must{ "git", "-C", d.abs, "config", "user.name", "fixture" }
    fs.write(d.rel .. "/" .. LUA_PATH, CHECK_SRC)
    -- the pre-port pair, for parity; committed like any other file, so both
    -- checkers judge the same tree (the .sh is a 100644 shebang script nobody
    -- invokes by path, as the guard copy always was)
    fs.write(d.rel .. "/" .. SH_PATH, OLD_SH)
    fs.write(d.rel .. "/" .. AWK_PATH, OLD_AWK)
    fs.write(d.rel .. "/scripts/target.sh", "#!/usr/bin/env bash\necho target\n")
    return d
end
local function check(d)
    local r = T:run{ PB, "script", "run", d.abs .. "/" .. LUA_PATH, cwd = d.abs, timeout_ms = 60000,
        env = { PATH = env.get("PATH"), HOME = env.get("HOME") } }
    local o = T:run{ BASH, SH_PATH, cwd = d.abs, timeout_ms = 60000 }
    compared = compared + 1
    if r.code ~= o.code or (r.stdout or "") ~= (o.stdout or "") then
        mismatches[#mismatches + 1] = d.rel .. ": lua rc=" .. tostring(r.code) .. " [" .. text.trim(r.stdout or "")
            .. "] sh rc=" .. tostring(o.code) .. " [" .. text.trim(o.stdout or "") .. "]"
    end
    return r.code, (r.stdout or ""):gsub("\n+$", "")
end
-- scenario(name, want_rc, want, caller_body, mode, caller_path)
local function scenario(name, want_rc, want, body, mode, caller_path)
    mode = mode or "100644"
    caller_path = caller_path or "scripts/caller.sh"
    local d = new_repo(name)
    local dir = caller_path:match("^(.*)/[^/]*$")
    if dir then fs.mkdir(d.rel .. "/" .. dir) end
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


-- 887-bz88: executable in the INDEX, not in the WORKTREE (a temp-file rewrite drops
-- the bit before staging): refused, naming chmod +x, not update-index.
local WANT_COMPARED = 16
if not fixture.keeps_modes() then
    out.line("skip: worktree-only-nonexec-refused: this host keeps no unix file modes (Windows)")
    WANT_COMPARED = WANT_COMPARED - 1
else
    local d = new_repo("worktree-only-nonexec")
    fs.write(d.rel .. "/scripts/caller.sh", "#!/usr/bin/env bash\nscripts/target.sh\n")
    T:must{ "git", "-C", d.abs, "add", "-A" }
    T:must{ "git", "-C", d.abs, "update-index", "--chmod=+x", "scripts/target.sh" }
    T:must{ "chmod", "-x", d.abs .. "/scripts/target.sh" }
    local rc, o = check(d)
    ran[#ran + 1] = "worktree-only-nonexec-refused"
    if rc == 1 and o:find(REFUSED, 1, true) then
        out.line("PASS  worktree-only-nonexec-refused")
    else
        out.line("FAIL  worktree-only-nonexec-refused: want rc=1 [" .. REFUSED .. "], got rc=" .. tostring(rc) .. " [" .. o .. "]")
        failures[#failures + 1] = "worktree-only-nonexec-refused"
    end
end

-- PARITY over every scenario above.
ran[#ran + 1] = "lua-sh-parity"
if #mismatches == 0 and compared >= WANT_COMPARED then
    out.line("PASS  lua-sh-parity (" .. compared .. " scenarios, rc and stdout identical)")
else
    out.line("FAIL  lua-sh-parity: compared=" .. compared .. " " .. table.concat(mismatches, " | "))
    failures[#failures + 1] = "lua-sh-parity"
end

T:cleanup()
if #failures > 0 then
    out.line("FAIL: " .. #failures .. " scenario(s): " .. table.concat(failures, " "))
    verdict.emit("violation:script-exec-bits-fixture:" .. #failures .. "-failed", 1)
end
out.line("PASS: script-exec-bits fixture " .. #ran .. "/" .. #ran .. " scenarios green (" .. table.concat(ran, ", ") .. ")")
verdict.emit("ok:script-exec-bits-fixture:" .. #ran, 0)
