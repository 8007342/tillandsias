#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME TILLANDSIAS_FALSE_PASS_OUT
-- @trace spec:spec-traceability
--
-- scan-litmus-false-pass.lua — ORDER 870-fv7k. Ported from
-- scripts/scan-litmus-false-pass.sh: same safety allowlist, same counts, same
-- report file and the same two `scan:` lines, then a verdict line. The .sh
-- needed yq, which a stock macOS host does not have; this reads the litmus
-- YAML with the runner's own yaml.parse, so it runs on every host.
--
-- Find litmus steps that would be reported OK on a command that FAILED,
-- because the expectation matches output the command printed on its way to
-- failing.
--
-- WHAT IT MEASURED, first run (lenovinha, 2026-08-24): 2026 steps carried an
-- expectation; 887 were safe to execute read-only; 856 exited 0, 28 exited
-- non-zero and would correctly be reported FAIL, and ONE exited non-zero while
-- still matching its expectation (litmus:methodology-accountability-shape step
-- 4, fixed in the same commit as the original script).
--
-- TWO LIMITS, both deliberate:
--   1. IT SEES LESS THAN HALF THE CORPUS. A step runs only when its command is
--      built from a strict allowlist of read-only constructs; everything else
--      is SKIPPED and counted, so the report says what it did not look at.
--   2. IT APPROXIMATES THE MATCHER. It applies the runner's fallback
--      (case-insensitive fixed-string containment, all that remains since
--      1252-znbn) but does not read assert_exit / assert_output_* fields, which
--      the runner adjudicates first. Confirm every hit against the real runner
--      (scripts/run-litmus-test.sh) before believing it.
--
-- Read-only: it executes candidate commands (each under a 10 s budget) but
-- writes nothing to the tree. Advisory: no caller gates on it, exit 0 always.
--
-- Usage:   tillandsias-plan script run scripts/lua/scan-litmus-false-pass.lua
-- Report:  $TILLANDSIAS_FALSE_PASS_OUT, inside the checkout (default
--          target/litmus-false-pass/report.txt; the .sh defaulted to $TMPDIR),
--          one `<file>\t[step N]\trc=<n>\texpected=<text>` line per mis-pass
-- Verdict: ok:litmus-false-pass:0 mis-pass of <ran> run
--        | advisory:litmus-false-pass:<n> mis-pass of <ran> run — see <report>

local SH = require("common.fixture").posix_shell()
local top = proc.run{ argv = { "git", "rev-parse", "--show-toplevel" }, timeout_ms = 30000 }
local ROOT = text.trim(top.stdout or "")
if top.code ~= 0 or ROOT == "" then
    verdict.emit("could-not-run:litmus-false-pass:not-a-checkout", 0)
end

-- The runner's fs.write is confined to the checkout, so the scratch step file
-- and the default report live under target/ (git-ignored) instead of $TMPDIR.
fs.mkdir(ROOT .. "/target/litmus-false-pass")
local OUT = env.get("TILLANDSIAS_FALSE_PASS_OUT")
if OUT == nil or OUT == "" then OUT = ROOT .. "/target/litmus-false-pass/report.txt" end
local CMD_FILE = ROOT .. "/target/litmus-false-pass/step.sh"

-- Refuse anything that could mutate the host, the tree, or the network; then
-- require it to look like a read-only assertion chain. Same list as the .sh.
local DENY = { "podman", "docker", "toolbox", "curl", "wget", "rm ", "rm-", "mv ", "cp ", "install",
    "cargo", "build.sh", "git push", "git commit", "git checkout", "git reset", "git clean",
    "tee ", ">", "sudo", "systemctl", "kill", "chmod", "chown", "mkdir", "touch", "sed -i", "perl -pi",
    -- Added in the port: a real agent harness under a fresh HOME can open a
    -- sign-in window, and `open`/osascript drive the desktop. Never run those.
    "claude", "codex", "agy", "opencode", "gemini", "osascript", "open ", "tillandsias-tray", "--exec-guest" }
local function is_safe(c)
    for _, d in ipairs(DENY) do if c:find(d, 1, true) then return false end end
    return c:find("grep", 1, true) or c:find("test ", 1, true) or c:find("[ ", 1, true)
end

local function str(v) if type(v) == "string" then return v end return nil end

local names = fs.list(ROOT .. "/openspec/litmus-tests") or {}
table.sort(names)
local total, skipped, ran, mispass, honest_fail, pass = 0, 0, 0, 0, 0, 0
local report = {}
for _, name in ipairs(names) do
    if name:match("%.yaml$") then
        local rel = "openspec/litmus-tests/" .. name
        local ok, doc = pcall(yaml.parse, fs.read(ROOT .. "/" .. rel))
        local steps = ok and type(doc) == "table" and type(doc.critical_path) == "table" and doc.critical_path or {}
        for i, step in ipairs(steps) do
            local cmd = type(step) == "table" and str(step.command) or nil
            local exp = type(step) == "table" and str(step.expected_behavior) or nil
            if cmd and cmd ~= "" and exp and exp ~= "" then
                total = total + 1
                if not is_safe(cmd) then
                    skipped = skipped + 1
                else
                    ran = ran + 1
                    -- A file, not `bash -s`: a step whose command reads stdin
                    -- would otherwise eat its own script.
                    fs.write(CMD_FILE, cmd .. "\n")
                    -- posix_shell(): bare "bash" resolves to WSL's bash.exe on native Windows (2246-fkea)
                    local r = proc.run{ argv = { SH, CMD_FILE }, cwd = ROOT, stdin = "", timeout_ms = 10000 }
                    local rc = (r.status == "timed_out") and 124 or (r.code or 127)
                    if rc == 0 then
                        pass = pass + 1
                    else
                        local out = ((r.stdout or "") .. (r.stderr or "")):lower()
                        if out:find(exp:lower(), 1, true) then
                            mispass = mispass + 1
                            report[#report + 1] = string.format("%s\t[step %d]\trc=%d\texpected=%s", rel, i, rc, exp)
                        else
                            honest_fail = honest_fail + 1
                        end
                    end
                end
            end
        end
    end
end
if fs.exists(CMD_FILE) then proc.run{ argv = { "rm", "-f", CMD_FILE }, timeout_ms = 10000 } end
fs.write(OUT, #report > 0 and (table.concat(report, "\n") .. "\n") or "")

print(string.format("scan: total_steps_with_expectation=%d ran=%d skipped_unsafe=%d", total, ran, skipped))
print(string.format("scan: exit0=%d nonzero_and_reported_fail=%d NONZERO_BUT_WOULD_REPORT_OK=%d", pass, honest_fail, mispass))
if mispass == 0 then
    verdict.emit(string.format("ok:litmus-false-pass:0 mis-pass of %d run", ran), 0)
end
verdict.emit(string.format("advisory:litmus-false-pass:%d mis-pass of %d run — see %s", mispass, ran, OUT), 0)
