-- @env PATH
-- @trace order:2690-ac8s, order:2690-3msj, order:1750-a4re
--
-- test-windows-guest-plan-stamp.lua — the Windows tray build refuses to embed
-- a staged guest headless that was built without the forge's plan binary
-- (memo's contract 2690-3msj: refused:forge-image:no-plan-binary; opt-out
-- TILLANDSIAS_FORGE_PLAN_OPTIONAL=1 -> skip:forge-image:no-plan-binary).
-- Runs the REAL Test-GuestPlanStamp (scripts/lib-guest-plan-stamp.ps1) under
-- PowerShell against fixture files:
--   1 STAMPED    a guest with a well-formed <guest>.policy-bin.sha256 stamp -> ok
--   2 UNSTAMPED  no stamp -> refused:forge-image:no-plan-binary (a throw)
--   3 BAD-STAMP  a stamp that is not a sha256 -> refused (a throw)
--   4 OPTIONAL   no stamp, TILLANDSIAS_FORGE_PLAN_OPTIONAL=1 -> skip:, no throw
--   5 WIRED      build-windows-tray.ps1 dot-sources the lib and calls it, and
--                build-guest-binaries.sh's cargo lane stages the plan binary
--                and writes the stamp
--
-- Usage: tillandsias-plan script run scripts/lua/test-windows-guest-plan-stamp.lua
-- Verdict: ok:windows-guest-plan-stamp:5 arms | violation:...:<n>-failed

local NAME = "windows-guest-plan-stamp"
local top = proc.run({ argv = { "git", "rev-parse", "--show-toplevel" }, timeout_ms = 30000 })
local ROOT = text.trim(top.stdout or "")
if top.code ~= 0 or ROOT == "" then verdict.could_not_run(NAME, "git rev-parse --show-toplevel did not answer") end
-- `pwsh -File` only: the runtime's policy denies `-Command` strings, and
-- Windows PowerShell 5.1 refuses scripts under the default execution policy.
local PS = "pwsh"
local probe = proc.run({ argv = { PS, "-NoProfile", "-NonInteractive", "-Version" }, timeout_ms = 30000 })
if probe.code ~= 0 then verdict.could_not_run(NAME, "no PowerShell 7 (pwsh) on this host") end

local passed, failed = 0, {}
local function arm(name, cond, got)
    if cond then passed = passed + 1; out.line("ok:   " .. name)
    else out.line("FAIL: " .. name .. " — got: " .. tostring(got)); failed[#failed + 1] = name end
end
local function rd(p) local ok, s = pcall(fs.read, p); return ok and s or "" end

local REL = "target/plan-scratch/guest-plan-stamp-" .. tostring(time.now_ms())
local ABS = ROOT .. "/" .. REL
fs.mkdir(REL)
fs.write(REL .. "/guest", "ELF-fixture\n")

fs.write(REL .. "/run.ps1", table.concat({
    "param([string]$Root, [string]$Guest)",
    ". (Join-Path $Root 'scripts/lib-guest-plan-stamp.ps1')",
    "try { $r = Test-GuestPlanStamp -StagedGuest $Guest; Write-Output \"RESULT:$r\" }",
    "catch { Write-Output \"THROW:$($_.Exception.Message)\" }",
}, "\n") .. "\n")
local function check(optional)
    local r = proc.run({ argv = { PS, "-NoProfile", "-NonInteractive", "-File", ABS .. "/run.ps1", ROOT, ABS .. "/guest" },
        env = { TILLANDSIAS_FORGE_PLAN_OPTIONAL = optional and "1" or "" }, timeout_ms = 60000 })
    return (r.stdout or "") .. (r.stderr or "") .. " status=" .. tostring(r.status)
end

fs.write(REL .. "/guest.policy-bin.sha256", string.rep("ab", 32) .. "\n")
local o1 = check(false)
arm("1 STAMPED a well-formed stamp embeds", o1:find("RESULT:ok", 1, true) ~= nil, o1)

proc.run({ argv = { "rm", "-f", ABS .. "/guest.policy-bin.sha256" } })
local o2 = check(false)
arm("2 UNSTAMPED no stamp is refused:forge-image:no-plan-binary",
    o2:find("THROW:refused:forge-image:no-plan-binary", 1, true) ~= nil, o2)

fs.write(REL .. "/guest.policy-bin.sha256", "not-a-hash\n")
local o3 = check(false)
arm("3 BAD-STAMP a malformed stamp is refused", o3:find("THROW:refused:forge-image:no-plan-binary", 1, true) ~= nil, o3)

proc.run({ argv = { "rm", "-f", ABS .. "/guest.policy-bin.sha256" } })
local o4 = check(true)
arm("4 OPTIONAL the opt-out downgrades to skip:, no throw",
    o4:find("RESULT:skip:forge-image:no-plan-binary", 1, true) ~= nil and not o4:find("THROW:", 1, true), o4)

local ps1 = rd("scripts/build-windows-tray.ps1")
local sh = rd("scripts/build-guest-binaries.sh")
arm("5 WIRED the tray build checks the stamp; the cargo lane stages the plan binary and stamps",
    ps1:find("lib-guest-plan-stamp.ps1", 1, true) ~= nil and ps1:find("Test-GuestPlanStamp", 1, true) ~= nil
        and sh:find("build-forge-plan-bin.sh", 1, true) ~= nil and sh:find("policy-bin.sha256", 1, true) ~= nil,
    "not wired")

proc.run({ argv = { "rm", "-rf", ABS } })
if #failed > 0 then verdict.emit("violation:" .. NAME .. ":" .. #failed .. "-failed", 1) end
verdict.emit("ok:" .. NAME .. ":" .. passed .. " arms", 0)
