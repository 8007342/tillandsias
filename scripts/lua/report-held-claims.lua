#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME CARGO_TARGET_DIR TILLANDSIAS_PLAN_BIN TILLANDSIAS_AGENT_ID TILLANDSIAS_WORKSTATION HOSTNAME
-- @trace order:1115-srfr, spec:ci-release
--
-- report-held-claims.lua — what is THIS host still holding, right now?
-- Ported from scripts/report-held-claims.sh (same verdicts; the detail lines
-- now come BEFORE the verdict, which the runner requires to be last).
--
-- Claims are cycle-scoped: a host claims one session's slice, not the packet.
-- So a claim still held by this host at its own finalization is unreleased BY
-- DEFINITION; the host either finishes it or releases it. This is not
-- check-stranded-in-progress.lua: that is a FLEET sweep with an 8h aging and
-- no host filter, which would surface the same claim hours later on someone
-- else's screen (1071-adhj, 1063-nraf). This question needs no aging.
--
-- ZERO HELD CLAIMS PRINTS AN AFFIRMATIVE LINE, never silence. ADVISORY: exit 0
-- in every reachable state, including when it cannot run (1115-srfr
-- criterion 3: a refusal is a fleet decision).
--
-- Output: for each held claim, `  <order>  <packet>` and its release command,
-- then one verdict line:
--   ok:cycle-claims-released:0 held by <host>
--   advisory:cycle-claims-held:<n> by <host> — ...   (the .sh said warn:, which the runner does not take)
--   skip:cycle-claims:no-plan-binary — ...
--   skip:cycle-claims:no-host-identity — ...
--
-- Usage: tillandsias-plan script run scripts/lua/report-held-claims.lua [-- <host>]

local SH
do
    local r = proc.run{ argv = { "git", "--exec-path" }, timeout_ms = 10000 }
    local ep = text.trim(r.stdout or "")
    if ep:find("^%a:/.*/libexec/git%-core$") then SH = (ep:gsub("/[^/]+/libexec/git%-core$", "/bin/bash.exe")) end
    SH = SH or "bash"
end

-- 721-nyev: resolve the binary through the SHARED probe; running it is evidence.
local pr = proc.run{ argv = { SH, "-s" }, timeout_ms = 60000,
    stdin = '. scripts/plan-binary-probe.sh\np="$(resolve_plan_binary 2>/dev/null)" || exit 1\nprintf "%s" "$p"\n' }
local PLAN = text.trim(pr.stdout or "")
if pr.code ~= 0 or PLAN == "" then
    verdict.emit("skip:cycle-claims:no-plan-binary — cannot ask what this host holds", 0)
end

local HOST = (arg and arg[1]) or ""
if HOST == "" then
    local r = proc.run{ argv = { SH, "scripts/agent-identity.sh", "node-name" }, timeout_ms = 30000 }
    if r.code == 0 then HOST = text.trim(r.stdout or "") end
end
if HOST == "" then
    verdict.emit("skip:cycle-claims:no-host-identity — cannot scope the question to this host", 0)
end

-- `expire-claims --list-live` is READ-ONLY and already derives the live set;
-- column 4 is the holding host. No aging: any held claim is the answer.
local r = proc.run{ argv = { PLAN, "expire-claims", "--list-live" }, timeout_ms = 120000 }
local held = {}
for _, l in ipairs(text.lines(r.stdout or "")) do
    local f = {}
    for c in (l .. "\t"):gmatch("([^\t]*)\t") do f[#f + 1] = c end
    if f[1] == "live-claim" and f[4] == HOST and (f[2] or "") ~= "" then held[#held + 1] = f end
end

if #held == 0 then verdict.emit("ok:cycle-claims-released:0 held by " .. HOST, 0) end
for _, f in ipairs(held) do
    print("  " .. f[2] .. "  " .. (f[3] or ""))
    print("    tillandsias-plan set-field " .. f[2] .. ' status ready --reason "released on cycle exit: <what remains>"')
end
verdict.emit("advisory:cycle-claims-held:" .. #held .. " by " .. HOST
    .. " — a cycle-scoped claim held at finalization is unreleased; finish it or release it (commands above)", 0)
