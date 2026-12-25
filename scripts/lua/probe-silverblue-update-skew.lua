#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME
-- @trace order:1165-g6wx, spec:ci-release
--
-- probe-silverblue-update-skew.lua — READ-ONLY. Reports whether this Silverblue
-- host is in the akmods/kernel-devel-matched depsolve skew, so a cycle says
-- "skew" instead of a host guessing at "update ready, requires restart".
-- Ported from scripts/probe-silverblue-update-skew.sh: same conditions, same
-- lines and exit codes, except the skew line. The runner does not take a
-- `skew:` verdict word, so that line is now
-- `degraded:silverblue-update-skew:akmods-kernel-devel-matched:<version> — ...`,
-- still with exit 1.
--
-- THE CONDITION, root-caused by lenovinha 2026-09-13 and scope-tested on yoga.
-- `akmods` (which the NVIDIA stack drags in) carries the rich dependency
-- `(kernel-devel-matched if kernel-core)`. kernel-core is present from the
-- OSTree base, so the dependency FIRES; every kernel-devel-matched in the repo
-- is refused because it wants a kernel-core the base already provides and no
-- repo kernel-core can be layered. Depsolve fails, NOTHING is staged, and the
-- non-depsolving `--check` keeps answering "ready", which is why the symptom
-- reads as "ready, requires restart" followed by a failed apply and an empty
-- staging area. Transient by construction: it clears when the updates repo
-- publishes kernel-devel-matched for the kernel the base already shipped.
--
-- WHY A PROBE RATHER THAN A FIX. The remedies (wait, temporarily unlayer the
-- NVIDIA stack, or pin) are the OPERATOR'S decision on their own workstation,
-- not an agent's. This reports; it never resolves.
--
-- NOTHING HERE MUTATES A DEPLOYMENT. The only rpm-ostree calls are `status`
-- and `upgrade --check`; `--check` fetches metadata and stages nothing. The
-- fixture reads this source and fails on any other rpm-ostree verb. If you
-- are extending this file, that constraint is the packet's, not a style
-- preference.
--
-- Usage: tillandsias-plan script run scripts/lua/probe-silverblue-update-skew.lua
--          [-- --status-from F --check-from F --journal-from F]   (test seams)
-- Exit: 0 ok or skip | 1 skew reported | 3 could-not-run
--   A caller must NOT treat 1 as fatal: the skew is a host condition with an
--   operator-owned remedy, and failing a cycle on it would punish the host for
--   a repository's publishing lag.

local args = arg or {}
local STATUS_FROM, CHECK_FROM, JOURNAL_FROM = "", "", ""
-- TEST SEAMS. Production passes none of these; the fixture supplies all three
-- so it can construct the skew without a host that has it.
local i = 1
while i <= #args do
    local a = args[i]
    if a == "--status-from" then STATUS_FROM = args[i + 1] or ""; i = i + 2
    elseif a == "--check-from" then CHECK_FROM = args[i + 1] or ""; i = i + 2
    elseif a == "--journal-from" then JOURNAL_FROM = args[i + 1] or ""; i = i + 2
    else i = i + 1 end
end

-- A seam file outside the checkout cannot go through fs.read, so read it with cat.
local function cat(path)
    local r = proc.run{ argv = { "cat", path }, timeout_ms = 30000 }
    if r.status ~= "exited" or r.code ~= 0 then return "" end
    return r.stdout or ""
end
-- Run a tool if it exists. Returns its stdout, or nil when it could not spawn.
local function tool(argv, timeout_ms)
    local r = proc.run{ argv = argv, timeout_ms = timeout_ms or 60000 }
    if r.status == "exited" then return (r.code == 0) and (r.stdout or "") or "" end
    if r.status == "timed_out" then return "" end
    return nil
end

-- ── Not a Silverblue-shaped host: skip, and say so. A skip is not an ok. ─────
local status
if STATUS_FROM ~= "" then
    status = cat(STATUS_FROM)
else
    status = tool({ "rpm-ostree", "status" })
    if status == nil then
        verdict.emit("skip:silverblue-update-skew:no-rpm-ostree (this host is not rpm-ostree managed; nothing is asserted about update skew)", 0)
    end
end
if status == "" then
    verdict.emit("could-not-run:silverblue-update-skew:no-status (rpm-ostree status returned nothing; this is NOT a no-skew verdict)", 3)
end

-- ── Is akmods layered? THE discriminator. yoga layers rocm and is unaffected;
--    lenovinha layers the NVIDIA stack which drags akmods in. ───────────────
local layered = ""
for line in (status .. "\n"):gmatch("([^\n]*)\n") do
    local v = line:match("LayeredPackages:%s*(.*)$")
    if v then layered = v; break end
end
local padded = " " .. layered .. " "
if not (padded:find(" akmods ", 1, true) or padded:find(" akmod-", 1, true)) then
    verdict.emit("ok:no-skew:no-akmods-layered (layered: " .. (layered ~= "" and layered or "none")
        .. ") — the rich dependency that produces this skew is not present on this host", 0)
end

-- ── Is a kernel bump offered? ───────────────────────────────────────────────
-- --check is read-only: it fetches metadata and stages nothing. Bounded so a
-- slow or unreachable mirror degrades to could-not-run, not a hung preamble.
local check = (CHECK_FROM ~= "") and cat(CHECK_FROM) or (tool({ "rpm-ostree", "upgrade", "--check" }, 120000) or "")
if check == "" then
    verdict.emit("could-not-run:silverblue-update-skew:no-check (rpm-ostree upgrade --check returned nothing; this is NOT a no-skew verdict)", 3)
end
local offered
for line in (check .. "\n"):gmatch("([^\n]*)\n") do
    offered = line:match("[Vv]ersion:%s*([0-9][0-9.]*)")
    if offered then break end
end
if not check:find("AvailableUpdate", 1, true) then
    verdict.emit("ok:no-skew:no-update-offered (akmods is layered, but nothing is on offer to depsolve against)", 0)
end

-- ── Did the last Upgrade transaction fail at depsolve naming the rich dep? ──
--    The journal is where the depsolve failure is recorded; --check never sees
--    it because --check does not depsolve.
local journal = (JOURNAL_FROM ~= "") and cat(JOURNAL_FROM)
    or (tool({ "journalctl", "-u", "rpm-ostreed", "--no-pager", "-n", "400" }) or "")
if journal == "" then
    verdict.emit("could-not-run:silverblue-update-skew:no-journal (the rpm-ostreed journal could not be read; an offered update alone does not establish skew)", 3)
end
if journal:find("kernel-devel-matched", 1, true) and journal:lower():find("depsolve", 1, true) then
    verdict.emit("degraded:silverblue-update-skew:akmods-kernel-devel-matched:" .. (offered or "unknown")
        .. " — akmods is layered, an update is offered, and the rpm-ostreed journal shows a depsolve failure naming kernel-devel-matched. NOTHING IS STAGED and no restart will apply it; the remedies (wait for the repo, temporarily unlayer the NVIDIA stack, or pin) are the OPERATOR'S decision. See cheatsheets/runtime/silverblue-updates.md (1165-g6wx).", 1)
end

verdict.emit("ok:no-skew:akmods-layered-but-no-depsolve-failure (an update is offered and the journal shows no kernel-devel-matched depsolve failure; this host is not in the skew)", 0)
