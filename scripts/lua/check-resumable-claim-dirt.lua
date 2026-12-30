#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME HOSTNAME CARGO_TARGET_DIR TILLANDSIAS_PLAN_BIN TILLANDSIAS_WORKSTATION TILLANDSIAS_AGENT_ID TILLANDSIAS_RESUME_NOW_EPOCH TILLANDSIAS_RESUME_TTL_HOURS
-- @trace order:833-fpe7, order:851-cduu, order:859-b2zc, spec:meta-orchestration
--
-- check-resumable-claim-dirt.lua — deterministic detector for the SECOND known
-- dirt class: this host's OWN in-flight claimed work, left uncommitted when a
-- previous cycle was interrupted between implement and commit. Ported from
-- scripts/check-resumable-claim-dirt.sh (deleted with this port).
--
-- WHY (833-fpe7). Meta-orchestration's dirty-start refusal treats every dirty
-- path as immutable sibling/operator work. Applied to the host's own
-- interrupted claimed work that deadlocks: every later cycle refuses, the work
-- never lands, and expire-claims eventually launders the CLAIM away while doing
-- nothing about the DIFF, so the next host reimplements it.
--
-- WHAT A PASS MEANS — AND DOES NOT MEAN. `resumable` says "safe for THIS cycle
-- to review and land, then re-anchor with the guard's re-snapshot". It is NOT
-- auto-commit: whether an edit IMPLEMENTS the packet beside it is the agent's
-- judgment. The detector removes the deadlock, not the review.
--
-- ALL of these must hold for resumable (each a negative control in the fixture):
--   1. every dirty path is TRACKED;
--   2. the folded ledger names >=1 live claim OWNED BY THIS HOST
--      (`tillandsias-plan expire-claims --list-live`: claim-convention host,
--      claim and newest activity inside the TTL);
--   3. every dirty path's mtime is strictly AFTER the OLDEST such claim's ts
--      (equal to the second is before: fail closed).
--
-- Verdict (one line; grammar AND exit codes changed from the .sh by
-- coordinator ruling 2026-12-07 — exit 4 cannot be a verdict code. Readers
-- switch on the TOKEN, never the exit code):
--   ok:resumable-claim-dirt:clean-tree                       exit 0  (.sh: ok:clean-tree, exit 4)
--   ok:resumable-claim-dirt:resumable:<order>[,<order>...]   exit 0  (.sh: resumable:..., exit 0)
--   refused:resumable-claim-dirt:unattributable:<why>        exit 3  (.sh: unattributable:..., exit 3)
--   could-not-run:resumable-claim-dirt:<why>                 exit 2  (.sh: unattributable:..., exit 2)
-- Only `resumable` licenses the review-and-land path; everything else falls
-- through to the dirty-start refusal exactly as before.
--
-- Fixture seams: TILLANDSIAS_PLAN_BIN (explicit plan binary),
-- TILLANDSIAS_WORKSTATION (host name override), TILLANDSIAS_RESUME_NOW_EPOCH
-- (--now-epoch), TILLANDSIAS_RESUME_TTL_HOURS (--ttl-hours).

local P = "resumable-claim-dirt"
-- The POSIX shell by a name a native Windows spawn resolves (Git's own bash,
-- not WSL's; 2246-fkea). common.fixture's posix_shell(), inlined because a
-- fixture runs this detector from a scratch copy with no lib/ beside it.
local function posix_shell()
    local ep = text.trim(proc.run({ argv = { "git", "--exec-path" }, timeout_ms = 10000 }).stdout or "")
    if ep:find("^%a:/.*/libexec/git%-core$") then return (ep:gsub("/[^/]+/libexec/git%-core$", "/bin/bash.exe")) end
    return "bash"
end
local SH = posix_shell()

local function refuse(why) verdict.emit("refused:" .. P .. ":unattributable:" .. why, 3) end
local function cnr(why) verdict.emit("could-not-run:" .. P .. ":" .. why, 2) end

local top = proc.run{ argv = { "git", "rev-parse", "--show-toplevel" }, timeout_ms = 30000 }
if top.status ~= "exited" or top.code ~= 0 then cnr("not-a-git-repo") end
local ROOT = text.trim(top.stdout or "")
local function run(argv, extra)
    local spec = { argv = argv, cwd = ROOT, timeout_ms = 120000 }
    for k, v in pairs(extra or {}) do spec[k] = v end
    return proc.run(spec)
end
local function ok(r) return r.status == "exited" and r.code == 0 end

-- ── collect dirty paths (tracked edits vs untracked) ─────────────────────────
local st = run{ "git", "status", "--porcelain=v1", "-z", "--untracked-files=all" }
if not ok(st) then cnr("worktree-unreadable") end
local tracked, untracked = {}, {}
local fields = {}
for f in (st.stdout or ""):gmatch("([^%z]*)%z") do fields[#fields + 1] = f end
local i = 1
while i <= #fields do
    local e = fields[i]
    if #e > 3 then
        local xy, path = e:sub(1, 2), e:sub(4)
        if xy == "??" then untracked[#untracked + 1] = path else tracked[#tracked + 1] = path end
        -- A rename or copy carries its ORIGINAL path as the next field.
        if xy:find("[RC]") then i = i + 1 end
    end
    i = i + 1
end
if #tracked == 0 and #untracked == 0 then verdict.emit("ok:" .. P .. ":clean-tree", 0) end

-- ── condition 1: untracked dirt is never claim dirt ──────────────────────────
if #untracked > 0 then refuse("untracked-paths:" .. table.concat(untracked, ",")) end

-- ── condition 2: a live claim owned by this host ─────────────────────────────
-- 851-cduu: ensure, not resolve — a binary built before sibling work was pulled
-- answered plan-query-failed for 11 hours. Freshness is verified at the point
-- of use, through the one shared probe.
local pb = run({ SH, "-s" }, { stdin = '. scripts/plan-binary-probe.sh\np="$(ensure_fresh_plan_binary)" || exit $?\nprintf "%s" "$p"\n' })
if pb.code == 2 then cnr("stale-plan-binary") end
local PLAN = text.trim(pb.stdout or "")
if pb.code ~= 0 or PLAN == "" then cnr("no-runnable-plan-binary") end

-- 859-b2zc: host identity from the SHARED helper, never an inline chain (no
-- Fedora image here ships `hostname`, and an empty host silently re-wedged).
local hi = run({ SH, "-s" }, { stdin = '. scripts/agent-identity.sh\ntillandsias_lower "$(tillandsias_agent_workstation)"\n' })
local host = text.trim(hi.stdout or "")
if host == "" then cnr("host-unresolvable") end

local args = { PLAN, "expire-claims", "--dry-run", "--list-live" }
local now, ttl = env.get("TILLANDSIAS_RESUME_NOW_EPOCH") or "", env.get("TILLANDSIAS_RESUME_TTL_HOURS") or ""
if now ~= "" then args[#args + 1] = "--now-epoch"; args[#args + 1] = now end
if ttl ~= "" then args[#args + 1] = "--ttl-hours"; args[#args + 1] = ttl end
local cl = run(args)
if not ok(cl) then cnr("plan-query-failed") end

local own, oldest = {}, nil
for _, l in ipairs(text.lines(cl.stdout or "")) do
    local f = text.split(l, "\t")
    if f[1] == "live-claim" and (f[4] or ""):lower() == host then
        own[#own + 1] = f[2]
        if not oldest or f[5] < oldest then oldest = f[5] end
    end
end
if #own == 0 then refuse("no-live-claim-by-this-host") end

-- ── condition 3: every dirty path postdates the oldest own claim ─────────────
-- An anchor file stamped with the claim's UTC time, compared with test -nt: no
-- GNU/BSD stat or date dialects.
if not (oldest or ""):match("^%d%d%d%d%-%d%d%-%d%dT%d%d:%d%d:%d%dZ$") then
    cnr("claim-ts-unparseable:" .. tostring(oldest))
end
local stamp = oldest:sub(1, 4) .. oldest:sub(6, 7) .. oldest:sub(9, 10) .. oldest:sub(12, 13) .. oldest:sub(15, 16) .. "." .. oldest:sub(18, 19)
local mk = run{ "mktemp", "-t", "resumable-claim-anchor.XXXXXX" }
local anchor = text.trim(mk.stdout or "")
if not ok(mk) or anchor == "" then cnr("anchor-unwritable") end
if not ok(run({ "touch", "-t", stamp, anchor }, { env = { TZ = "UTC" } })) then
    run{ "rm", "-f", anchor }
    cnr("anchor-unstampable:" .. stamp)
end
local stale = {}
for _, p in ipairs(tracked) do
    -- A path deleted in the worktree has no mtime to attribute; refuse.
    if not ok(run{ "test", "-e", p }) or not ok(run{ "test", p, "-nt", anchor }) then stale[#stale + 1] = p end
end
run{ "rm", "-f", anchor }
if #stale > 0 then refuse("paths-predate-claim:" .. table.concat(stale, ",")) end

verdict.emit("ok:" .. P .. ":resumable:" .. table.concat(own, ","), 0)
