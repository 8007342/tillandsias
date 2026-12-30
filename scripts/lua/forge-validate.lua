#!/usr/bin/env -S tillandsias-plan script run
-- @trace spec:default-image, order:732-z8ef, order:756-2jnj, order:2885-2nfw
-- @env FORGE_VALIDATE_CHECK_DIR
-- @env-profile cargo net-egress podman session vault
--
-- forge-validate.lua — the maximal safe validation profile for an agent inside
-- a forge: credential channel, push route, workspace build, headless tests,
-- service health and e2e eligibility. Nothing here is destructive. Ported from
-- forge-validate.sh; the rows are the same.
--
-- Usage: tillandsias-plan script run scripts/lua/forge-validate.lua
--
-- Prints one row per check, `PASS|SKIP|FAIL <check> [<reason>]`, then
-- `SUMMARY pass=<n> skip=<n> fail=<n>`, then the verdict:
--   ok:forge-validate:no-failures         0
--   violation:forge-validate:<n>-failed   1
-- A failed check's own output goes to stderr.
--
-- FORGE_VALIDATE_CHECK_DIR is the fixture seam: a directory of stub commands
-- named after the checks.
--
-- LIMIT: the runner never hands a credential-shaped variable to a child, so a
-- channel that exists only as GH_TOKEN or GITHUB_TOKEN is not seen here. A forge
-- pushes through its mirror and has neither.

local SLUG = "[%l%d%-]+"
local count = { PASS = 0, SKIP = 0, FAIL = 0 }
local function row(kind, check, reason)
    count[kind] = count[kind] + 1
    out.line(kind .. " " .. check .. (reason and " " .. reason or ""))
end

-- timeout_ms = 0 is no deadline: a cold workspace build has none to give.
local function run(argv, timeout_ms)
    local r = proc.run{ argv = argv, timeout_ms = timeout_ms or 0 }
    return {
        passed = r.status == "exited" and r.code == 0,
        reason = "exit:" .. tostring(r.code or r.status),
        verdict = (r.stdout or ""):gsub("\n+$", ""),
        stdout = r.stdout or "", stderr = r.stderr or "",
    }
end
local function fail(check, reason, label, r)
    row("FAIL", check, reason)
    for _, stream in ipairs({ "stdout", "stderr" }) do
        if r[stream] ~= "" then log.raw(label .. " " .. stream .. ":\n" .. r[stream]) end
    end
end
-- A check judged by its exit code alone.
local function by_exit(check, label, r)
    if r.passed then row("PASS", check) else fail(check, r.reason, label, r) end
end

local stubs = env.get("FORGE_VALIDATE_CHECK_DIR") or ""
local command
if stubs ~= "" then
    command = {}
    for _, c in ipairs({ "credential", "push", "workspace", "headless", "services", "eligibility" }) do
        command[c] = { stubs .. "/" .. c }
    end
    -- An ABSENT push stub models a detached HEAD, where no push route exists.
    if not proc.run{ argv = { "test", "-x", stubs .. "/push" } }.ok then command.push = nil end
else
    local kit = require("common.fixture")
    local plan, sh = kit.plan_binary(), kit.posix_shell()
    local branch = run{ "git", "symbolic-ref", "--quiet", "--short", "HEAD" }.verdict
    command = {
        credential = { sh, "scripts/check-credential-channel.sh" },
        push = branch ~= "" and { "git", "push", "--dry-run", "origin", "HEAD:refs/heads/" .. branch } or nil,
        workspace = { "cargo", "check", "--workspace" },
        headless = { "cargo", "test", "-p", "tillandsias-headless", "--bin", "tillandsias", "--no-fail-fast" },
        services = { plan, "script", "run", "scripts/lua/check-forge-service-health.lua" },
        eligibility = { plan, "script", "run", "--helper", "scripts/lua/e2e-preflight.lua", "--", "eligibility" },
    }
end

local r = run(command.credential)
if r.passed and r.verdict:find("^ok:" .. SLUG .. "$") then
    row("PASS", "credential-channel", r.verdict)
else
    -- blocked:* (756-2jnj): the forge-to-mirror half works and the upstream half
    -- is not write-authorized. The verdict names the fault, so it is the reason.
    local named = r.verdict == "missing:no-credential-channel" or r.verdict:find("^blocked:")
    fail("credential-channel", named and r.verdict or "invalid-output", "credential", r)
end

-- A push route that does not EXIST is a different fact from one that fails
-- (732-z8ef): a detached HEAD has nothing to push, so no exit code either.
if not command.push then
    row("SKIP", "push-route-dry-run", "skip:no-branch-to-push")
else
    by_exit("push-route-dry-run", "push", run(command.push, 30000))
end
by_exit("workspace-check", "workspace", run(command.workspace))
by_exit("headless-tests", "headless", run(command.headless))

r = run(command.services)
if r.passed and r.verdict:find("^ok:" .. SLUG .. "$") then
    row("PASS", "service-health", r.verdict)
elseif r.passed and r.verdict:find("^skip:" .. SLUG .. "$") then
    row("SKIP", "service-health", r.verdict)
else
    local named = r.verdict:find("^failed:") or r.verdict:find("^down:")
    fail("service-health", named and r.verdict or "invalid-output", "services", r)
end

r = run(command.eligibility)
if r.passed and r.verdict == "eligible" then
    row("PASS", "e2e-eligibility", "eligible")
elseif r.passed and r.verdict:find("^skip:" .. SLUG .. "$") then
    row("SKIP", "e2e-eligibility", r.verdict)
else
    fail("e2e-eligibility", "invalid-output", "eligibility", r)
end

out.line(("SUMMARY pass=%d skip=%d fail=%d"):format(count.PASS, count.SKIP, count.FAIL))
if count.FAIL > 0 then verdict.emit("violation:forge-validate:" .. count.FAIL .. "-failed", 1) end
verdict.emit("ok:forge-validate:no-failures", 0)
