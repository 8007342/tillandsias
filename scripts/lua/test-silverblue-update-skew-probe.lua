#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME
-- @trace order:1165-g6wx, order:2470-jqnv, spec:ci-release
-- inputs: scripts/lua/probe-silverblue-update-skew.lua
--
-- test-silverblue-update-skew-probe.lua — fixture for scripts/lua/probe-silverblue-update-skew.lua
-- (ported from the .sh; the skew line is now degraded:silverblue-update-skew:...).
-- Ported from scripts/test-silverblue-update-skew-probe.sh (2470-jqnv paid this carried
-- shell-to-lua item); the six arms are the same.
--
-- REGIME: hermetic and offline. Every arm feeds the probe stub text through --status-from /
-- --check-from / --journal-from, so it runs no rpm-ostree, opens no network, reads no journal,
-- and asserts nothing about this host.
--
-- WHY STUBS ARE THE ONLY HONEST CONSTRUCTION HERE: the condition is TRANSIENT BY DEFINITION. It
-- clears the moment the updates repo publishes kernel-devel-matched for the base's kernel, so no
-- host can be relied on to be in it, and the host that WAS (lenovinha) is the one that cannot run
-- this. The stub journal text is lenovinha's, read-only, 2026-09-13; no absolute moment is
-- encoded in an assertion (1130-i6xj).
--
--   1 SKEW      akmods layered, an update offered, a depsolve failure in the journal: rc 1,
--               degraded:silverblue-update-skew:
--   2 CONTROL A no akmods layered (yoga's real shape): rc 0, ok:no-skew:no-akmods-layered
--   3 CONTROL B akmods layered but nothing offered: rc 0, ok:no-skew:no-update-offered
--   4 CONTROL C layered and offered, a quiet journal: rc 0, no-depsolve-failure (pending is not
--               blocked)
--   5 UNREADABLE an unreadable journal: rc 3, could-not-run, never no-skew (965-sxec)
--   6 SOURCE    the probe contains no deployment-mutating rpm-ostree call, read as source text:
--               the only safe way to test "never mutates" is to prove the call cannot be written
--
-- Usage: tillandsias-plan script run scripts/lua/test-silverblue-update-skew-probe.lua
-- Verdict: ok:silverblue-update-skew-probe:<n> arms | violation:...

local fixture = require "common.fixture"
local T = fixture.new("silverblue-update-skew-probe")
local PLAN = fixture.plan_binary()
local ROOT = fixture.repo_root()
local PROBE_REL = "scripts/lua/probe-silverblue-update-skew.lua"
local W = T:scratch()

local STUBS = {
    ["status-akmods"] = "State: idle\nDeployments:\n● fedora:fedora/44/x86_64/silverblue\n"
        .. "                  Version: 44.20260912.0 (2026-09-12T00:32:41Z)\n"
        .. "          LayeredPackages: akmod-nvidia akmods xorg-x11-drv-nvidia\n",
    ["status-rocm"] = "State: idle\nDeployments:\n● fedora:fedora/44/x86_64/silverblue\n"
        .. "                  Version: 44.20260913.0 (2026-09-13T00:50:48Z)\n"
        .. "          LayeredPackages: google-chrome-stable rocm\n",
    ["check-offered"] = "AvailableUpdate:\n        Version: 44.20260913.0 (2026-09-13T00:50:48Z)\n"
        .. "         Commit: 7fb21146b65c08b3dd69699e450358548507084fde652c4adb3f7cb32576aefc\n"
        .. "           Diff: 44 upgraded\n",
    ["check-none"] = "No updates available.\n",
    -- lenovinha's depsolve failure, quoted
    ["journal-depsolve"] = "rpm-ostree[900]: Txn Upgrade on /org/projectatomic/rpmostree1/fedora_silverblue failed: Could not depsolve transaction; 4 problems detected\n"
        .. "rpm-ostree[900]:  Problem 1: package akmod-nvidia-3:580.95.05-1.fc44.x86_64 requires akmods, but none of the providers can be installed\n"
        .. "rpm-ostree[900]:   - package akmods-0.6.2-14.fc44.noarch requires (kernel-devel-matched if kernel-core), but none of the providers can be installed\n",
    ["journal-quiet"] = "rpm-ostree[900]: In idle state; will auto-exit in 64 seconds\n",
}
for name, body in pairs(STUBS) do fs.write(W.rel .. "/" .. name, body) end

local function probe(status, check, journal)
    local r = proc.run({ argv = { PLAN, "script", "run", PROBE_REL, "--",
            "--status-from", W.abs .. "/" .. status, "--check-from", W.abs .. "/" .. check,
            "--journal-from", W.abs .. "/" .. journal },
        cwd = ROOT, env = { PATH = env.get("PATH") or "/usr/bin:/bin", HOME = W.abs }, timeout_ms = 60000 })
    -- A probe that never ran is no verdict: read output only from a run that exited.
    if r.status ~= "exited" then return -1, "status=" .. tostring(r.status) .. " " .. tostring(r.why or "") end
    return r.code, (r.stdout or "") .. (r.stderr or "")
end

local rc, o = probe("status-akmods", "check-offered", "journal-depsolve")
T:arm("1 SKEW the three conditions together report skew, with the offered version named",
    rc == 1 and text.contains(o, "degraded:silverblue-update-skew:akmods-kernel-devel-matched:"), "rc=" .. rc .. " " .. o:sub(1, 300))
rc, o = probe("status-rocm", "check-offered", "journal-depsolve")
T:arm("2 CONTROL A no akmods layered reports no-skew even with a depsolve failure in the journal",
    rc == 0 and text.contains(o, "ok:no-skew:no-akmods-layered"), "rc=" .. rc .. " " .. o:sub(1, 300))
rc, o = probe("status-akmods", "check-none", "journal-depsolve")
T:arm("3 CONTROL B no update offered reports no-skew",
    rc == 0 and text.contains(o, "ok:no-skew:no-update-offered"), "rc=" .. rc .. " " .. o:sub(1, 300))
rc, o = probe("status-akmods", "check-offered", "journal-quiet")
T:arm("4 CONTROL C a quiet journal reports no-skew: pending is not the same as blocked",
    rc == 0 and text.contains(o, "no-depsolve-failure"), "rc=" .. rc .. " " .. o:sub(1, 300))
rc, o = probe("status-akmods", "check-offered", "nonexistent")
T:arm("5 UNREADABLE an unreadable journal is could-not-run, not a clean verdict",
    rc == 3 and text.contains(o, "could-not-run"), "rc=" .. rc .. " " .. o:sub(1, 300))

-- 6. SOURCE, line by line. A mutating call is an `rpm-ostree` word followed by one of these verbs,
-- written either as shell (`rpm-ostree upgrade`) or as a Lua argv (`"rpm-ostree", "upgrade"`);
-- a line that also says `--check` (read-only) and comment lines (`#` or `--`) are exempt.
local src = fs.read(PROBE_REL) or ""
local VERBS = { "upgrade", "deploy", "rebase", "pin", "cleanup", "install", "uninstall", "override", "apply%-live" }
local bad = {}
local n = 0
for line in (src .. "\n"):gmatch("([^\n]*)\n") do
    n = n + 1
    if not line:match("^%s*#") and not line:match("^%s*%-%-") and not line:find("--check", 1, true) then
        for _, v in ipairs(VERBS) do
            if line:match("rpm%-ostree[\"']?%s*,?%s*[\"']?" .. v) then bad[#bad + 1] = n .. ":" .. line; break end
        end
    end
end
T:arm("6 PREMISE the probe source was read", src ~= "" and text.contains(src, "rpm-ostree"))
T:arm("6 SOURCE the probe contains no deployment-mutating rpm-ostree call", #bad == 0, table.concat(bad, " | "))
T:finish()
