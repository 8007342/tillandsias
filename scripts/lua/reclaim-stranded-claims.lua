#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME TILLANDSIAS_PLAN_BIN TILLANDSIAS_SCRIPT_RUNNER_BIN
-- @trace spec:ci-release, order:641-e2qa, order:662-s9z5, order:943-unii
--
-- reclaim-stranded-claims.lua — return abandoned claims to `ready`.
-- Ported from scripts/reclaim-stranded-claims.sh (deleted with this port).
--
-- Order 641-e2qa exit criterion 2. check-stranded-in-progress.lua REPORTS the
-- leak; this closes it.
--
-- WHY THIS IS SAFE TO AUTOMATE WHEN CLOSING IS NOT. Returning a packet to
-- `ready` cannot destroy work: the code, commits and events all survive; the
-- worst case is two hosts briefly considering the same packet, which the lease
-- protocol treats as normal. Being wrong about CLOSURE costs the work, so this
-- never closes anything.
--
-- EVIDENCE (662-s9z5): claim age is judged by `tillandsias-plan expire-claims`,
-- the one owner of claim-age semantics. A packet is reclaimed only when its
-- newest activity is older than the TTL (default 24h, the fleet claim TTL). No
-- parseable activity is refused `unknown-age`: absent evidence is not evidence
-- of abandonment. Every candidate NOT reclaimed gets a typed `refused` line,
-- and an apply run that reclaims nothing exits non-zero — the original defect
-- was `candidates=7 reclaimed=0 mode=apply` reading as success for a session.
--
-- DRY RUN BY DEFAULT. `--apply` writes the reclaim fragment (via the binary).
--
-- 943-unii: every flag that takes a value REQUIRES one and says so (the .sh's
-- first parser hung on a bare flag and could silently pick a 4h TTL). TTL is
-- validated HERE, so a bad argument names itself rather than blaming
-- expire-claims.
--
-- Candidate set FIRST: an apply run mutates the ledger, and a snapshot taken
-- after it would count the packets just reclaimed as never-candidates.
--
-- Usage: tillandsias-plan script run scripts/lua/reclaim-stranded-claims.lua -- [--apply] [--ttl-hours N] [--now EPOCH]
--
-- Output (rows and summary unchanged from the .sh; the verdict line is new,
-- coordinator ruling 2026-12-07, exit codes kept):
--   reclaim\t<order>\t<packet_id>\t<last_activity_ts>        (reclaimed, or would be)
--   refused\t<order>\t<packet_id>\t(within-ttl|unknown-age)
--   fragment: <path>                                          (apply, from expire-claims)
--   summary: candidates=<n> reclaimed=<n> refused=<n> mode=<mode>
--   ok:reclaim-stranded-claims:candidates=<n>:reclaimed=<n>:mode=<dry-run|apply>       exit 0
--   violation:reclaim-stranded-claims:apply-reclaimed-nothing:candidates=<n>           exit 1
--   could-not-run:reclaim-stranded-claims:no-plan-binary|expire-claims-failed          exit 1
--   refused:reclaim-stranded-claims:missing-value:<flag>|bad-ttl:<v>|usage             exit 2
-- (The .sh's refused-missing-jq is gone: it never used jq.)

-- 2815-heta: the shared resolver, guarded. A fixture may run this decider
-- against a scratch root with no lib/lua, where require cannot load it.
local function named_plan_bin()
    local ok, fx = pcall(require, "common.fixture")
    if ok then return fx.named_plan_binary() end
    return env.get("TILLANDSIAS_PLAN_BIN") or env.get("TILLANDSIAS_SCRIPT_RUNNER_BIN") -- plan-bin-env-ok: foreign-root fallback when lib/lua is absent
end
local P = "reclaim-stranded-claims"
local USAGE = "usage: reclaim-stranded-claims.lua [--apply] [--ttl-hours N] [--now EPOCH]"

local function refuse(mode, why)
    print("summary: candidates=0 reclaimed=0 refused=0 mode=refused-" .. mode)
    if why then print(why) end
    verdict.emit("refused:" .. P .. ":" .. mode, 2)
end

local TTL, APPLY, NOW = "24", false, nil
local i = 1
while arg[i] do
    local a = arg[i]
    if a == "--apply" then APPLY = true; i = i + 1
    elseif a == "--ttl-hours" or a == "--now" then
        if arg[i + 1] == nil then refuse("missing-value:" .. a, USAGE) end
        if a == "--ttl-hours" then TTL = arg[i + 1] else NOW = arg[i + 1] end
        i = i + 2
    elseif a:sub(1, 12) == "--ttl-hours=" then TTL = a:sub(13); i = i + 1
    else refuse("usage", USAGE) end
end
if not TTL:match("^%d+$") then refuse("bad-ttl:" .. TTL, "--ttl-hours needs a positive integer (hours); got '" .. TTL .. "'") end
if tonumber(TTL) <= 0 then refuse("bad-ttl:" .. TTL, "--ttl-hours needs a POSITIVE integer; 0 would reclaim every live claim") end

local function cnr(reason)
    print("summary: candidates=0 reclaimed=0 refused=0 mode=refused-" .. reason)
    verdict.emit("could-not-run:" .. P .. ":" .. reason, 1)
end

-- The plan binary: the caller's, else this runner's, else the checkout's
-- release build, else PATH. Resolved by EXECUTION (721-nyev): a candidate
-- counts only if it answers.
local function answers(bin)
    local ok, r = pcall(proc.run, { argv = { bin, "capabilities" }, timeout_ms = 30000 })
    return ok and r.status == "exited" and r.code == 0
end
local PLAN
for _, c in ipairs{ named_plan_bin() or "", env.get("TILLANDSIAS_SCRIPT_RUNNER_BIN") or "",
                    "target/release/tillandsias-plan", (function() local ok, fx = pcall(require, "common.fixture"); return ok and fx.plan_binary() or "" end)() } do
    if c ~= "" and answers(c) then PLAN = c; break end
end
if not PLAN then cnr("no-plan-binary") end

if not NOW then NOW = tostring(os.time()) end

-- 1. Candidates: the stranded sweep's rows (order in field 2, packet in field 4).
local st = proc.run{ argv = { PLAN, "script", "run", "scripts/lua/check-stranded-in-progress.lua" }, timeout_ms = 300000 }
local stranded = {}
for _, l in ipairs(text.lines(st.stdout or "")) do
    local f = text.split(l, "\t")
    if f[1] == "stranded" and f[4] and f[4] ~= "" then stranded[#stranded + 1] = { order = f[2], pid = f[4] } end
end

-- 2. The one owner of claim age.
local ex = proc.run{ argv = { PLAN, "expire-claims", "--ttl-hours", TTL, "--now-epoch", NOW, APPLY and "--write" or "--dry-run" },
    timeout_ms = 300000 }
local exo = (ex.stdout or "") .. (ex.stderr or "")
if ex.status ~= "exited" or ex.code ~= 0 then
    for n, l in ipairs(text.lines(exo)) do if n > 3 then break end; print(l) end
    cnr("expire-claims-failed")
end
local rows = {}
for _, l in ipairs(text.lines(exo)) do rows[#rows + 1] = text.split(l, "\t") end

local candidates, reclaimed, refused = 0, 0, 0
for _, c in ipairs(stranded) do
    candidates = candidates + 1
    local hit, unknown
    for _, f in ipairs(rows) do
        if f[3] == c.pid then
            if not hit and (f[1] == "expired-claim" or f[1] == "expire-candidate") then hit = f end
            if f[1] == "unknown-age" then unknown = true end
        end
    end
    if hit then
        print("reclaim\t" .. c.order .. "\t" .. c.pid .. "\t" .. (hit[4] or ""))
        reclaimed = reclaimed + 1
    else
        print("refused\t" .. c.order .. "\t" .. c.pid .. "\t" .. (unknown and "unknown-age" or "within-ttl"))
        refused = refused + 1
    end
end
for _, l in ipairs(text.lines(exo)) do
    if l:sub(1, 10) == "fragment: " then print(l) end
end
local mode = APPLY and "apply" or "dry-run"
print(string.format("summary: candidates=%d reclaimed=%d refused=%d mode=%s", candidates, reclaimed, refused, mode))
if APPLY and candidates > 0 and reclaimed == 0 then
    verdict.emit("violation:" .. P .. ":apply-reclaimed-nothing:candidates=" .. candidates, 1)
end
verdict.emit(string.format("ok:%s:candidates=%d:reclaimed=%d:mode=%s", P, candidates, reclaimed, mode), 0)
