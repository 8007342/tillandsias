#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME TILLANDSIAS_FLEET_ACTIVITY_ROOT
-- @trace spec:ci-release, order:1223-wzc4, order:2814-nxrf
--
-- fleet-activity.lua — which HOSTS landed on a branch in a window, and what kind
-- of work each landed. Order 1223-wzc4; ported from scripts/fleet-activity.sh
-- (2814-nxrf), which is retired.
--
-- RUN THIS. DO NOT RETYPE THE QUERY. That instruction is the whole point of the
-- file: the same read typed from memory on 2026-09-05 dropped both of its fixes,
-- and two figures filed into a packet came from the wrong entry.
--
-- Usage: tillandsias-plan script run scripts/lua/fleet-activity.lua -- [--since <git-date>] [--ref <ref>]
--
-- ── THE THREE CORRECTIONS THIS CARRIES, each paid for ────────────────────────
--
-- 1. COUNT BY EMAIL, NOT BY NAME. Commit author NAME does not identify the host.
--    MEASURED 2026-09-16 over seven days: eleven distinct (name, email) pairs,
--    `Tlatoani` mapping to FOUR emails and `Tlatoāni` to two. A `%an` count
--    MERGED macuahuitl with an unattributed bucket into one row of 159 and LOST
--    macneo entirely, so a working host read as silent.
--
-- 2. PRINT THE HOST PART, NEVER THE LOCAL PART. The domain is the ONLY part that
--    names the host; printing the local part rendered macuahuitl and yoga both as
--    `tlatoani`.
--
-- 3. AN ADDRESS THAT NAMES NO HOST IS A BUCKET, NOT A HOST (1012-hu7d). A shared
--    provider's address carried 59 commits in one 24h window and is at least
--    macbookair, which has no host-identified git address at all.
--
-- PLAN-ONLY versus CODE is reported per host because the two have different costs
-- of entry to a shared branch: code pays a full gate before its first push,
-- plan-only pays none, and a bare count cannot be read against that.
--
-- ── WHAT THIS DOES NOT ANSWER ────────────────────────────────────────────────
--
-- IDLENESS. A host absent from the window landed nothing in the window; that is
-- all. Idleness is established by ASKING (1005-class), and every run says so.
--
-- ── VERDICTS (stdout, last line; the table and every why go to stderr) ───────
--   ok:fleet-activity:<commits>c:<hosts>h:<bucketed>b:window=<w>
--   skip:fleet-activity:no-commits:window=<w>
--   refused:fleet-activity:unknown-argument:<arg>     exit 2, nothing was examined
--   refused:fleet-activity:missing-value:<flag>       exit 2, nothing was examined
--   refused:fleet-activity:bad-ref:<ref>              exit 2, nothing was examined
-- The .sh printed skipped: and fail: and exited 0 on all three refusals; the
-- runner's grammar has no such prefixes (2814-nxrf).
--
-- TILLANDSIAS_FLEET_ACTIVITY_ROOT: a repo to report on instead of this one, for
-- the fixture's scratch repo only (1931-66u5). Without it the fixture's
-- "--since 10.years" arm scanned THIS repo's whole history and flaked a land run.

local cp = require "common.proc"

local function why(s) log.raw("  " .. s) end

local ROOT = env.get("TILLANDSIAS_FLEET_ACTIVITY_ROOT") or ""
if ROOT == "" then
    local r = cp.run{ argv = { "git", "rev-parse", "--show-toplevel" }, timeout_ms = 30000 }
    ROOT = text.trim(r.stdout or "")
    if r.outcome ~= "ran" or ROOT == "" then
        verdict.emit("could-not-run:fleet-activity:no-repo-root", 3, "  why: git rev-parse --show-toplevel: " .. tostring(r.why))
    end
end

local WINDOW, REF = "3.hours", "origin/linux-next"
-- A domain identifies a HOST when it is not a shared public provider. Enumerate
-- the shared providers (a short, checkable list) and treat everything else as
-- host-identifying, so a NEW per-host convention works without editing this file.
-- crates/tillandsias-plan/src/branch_discipline.rs pins this line (1446-664f).
local SHARED_PROVIDERS = "gmail.com hotmail.com outlook.com yahoo.com icloud.com protonmail.com proton.me users.noreply.github.com"
local shared = {}
for p in SHARED_PROVIDERS:gmatch("%S+") do shared[p] = true end

-- Unknown arguments EXAMINE NOTHING and say so; flags REQUIRE their value
-- (1218-25z3: a catch-all that shifts silently answers about the default).
local a, i = arg or {}, 1
while i <= #a do
    local x = a[i]
    if x == "--since" or x == "--ref" then
        if i + 1 > #a then
            why(x .. " needs a value; nothing was examined")
            verdict.emit("refused:fleet-activity:missing-value:" .. x, 2)
        end
        if x == "--since" then WINDOW = a[i + 1] else REF = a[i + 1] end
        i = i + 2
    elseif x == "-h" or x == "--help" then
        log.raw("fleet-activity.lua [--since <git-date>] [--ref <ref>]: which HOSTS landed on a branch in a window")
        verdict.emit("ok:fleet-activity:help", 0)
    else
        why("nothing was examined. usage: fleet-activity.lua [--since <git-date>] [--ref <ref>]")
        verdict.emit("refused:fleet-activity:unknown-argument:" .. x, 2)
    end
end

if not cp.run{ argv = { "git", "-C", ROOT, "rev-parse", "--verify", "-q", REF }, timeout_ms = 30000 }.ok then
    why("'" .. REF .. "' does not resolve; NOTHING was counted. An empty result here would")
    why("mean 'could not look', not 'nobody landed'.")
    verdict.emit("refused:fleet-activity:bad-ref:" .. REF, 2)
end

-- One git log: a NUL-led header per commit, then the paths it touches. --cc lists
-- a merge's paths the way `git show --name-only` did in the .sh.
local lr = cp.run{ argv = { "git", "-C", ROOT, "log", "--cc", "--name-only", "--since=" .. WINDOW,
    "--format=%x00%H|%ae|%(trailers:key=Tillandsias-Host,valueonly,separator=%x2C)", REF }, timeout_ms = 300000 }
if lr.outcome ~= "ran" then
    verdict.emit("could-not-run:fleet-activity:git-log", 3, "  why: " .. tostring(lr.why))
end

local rows = {}          -- { cls = "host"|"bucket", key = ..., kind = "plan"|"code" }
local total = 0
local function close(c)
    if not c then return end
    total = total + 1
    -- PLAN-ONLY when every path it touches is under plan/: the push lanes' boundary.
    local kind = (c.nonplan == 0) and "plan" or "code"
    -- 1453-7rzd: a forge commit's author email is a GitHub noreply address, so the
    -- host rides in a Tillandsias-Host trailer; it wins when present.
    local th = (c.trailer:match("^([^,]*)") or ""):gsub("%s", ""):lower()
    if th ~= "" then rows[#rows + 1] = { cls = "host", key = th, kind = kind }; return end
    local domain = c.email:match("^[^@]*@(.*)$") or c.email
    if shared[domain] or domain == c.email then
        rows[#rows + 1] = { cls = "bucket", key = c.email, kind = kind }
    else
        -- the domain's FIRST LABEL is the host under every convention in use:
        -- <host>.ayahuitlcalpan.com and <Host>.local alike
        rows[#rows + 1] = { cls = "host", key = domain:match("^([^.]*)"), kind = kind }
    end
end
local cur
for _, l in ipairs(text.lines(lr.stdout or "")) do
    if l:sub(1, 1) == "\0" then
        close(cur)
        local sha, email, trailer = l:sub(2):match("^([^|]*)|([^|]*)|?(.*)$")
        cur = (sha and sha ~= "") and { email = email or "", trailer = trailer or "", nonplan = 0 } or nil
    elseif cur and l ~= "" and not l:find("^plan/") then
        cur.nonplan = cur.nonplan + 1
    end
end
close(cur)

if total == 0 then
    why("no commits on " .. REF .. " in the last " .. WINDOW .. ". That is a fact about the WINDOW,")
    why("not about any host: nobody is shown idle by this, and idleness is")
    why("established by asking (1005-class).")
    verdict.emit("skip:fleet-activity:no-commits:window=" .. WINDOW, 0)
end

local function tally(cls)
    local t, keys = {}, {}
    for _, r in ipairs(rows) do
        if r.cls == cls then
            if not t[r.key] then t[r.key] = { all = 0, plan = 0, code = 0 }; keys[#keys + 1] = r.key end
            t[r.key].all = t[r.key].all + 1
            t[r.key][r.kind] = t[r.key][r.kind] + 1
        end
    end
    table.sort(keys)
    return t, keys
end
log.raw(("fleet-activity: ref=%s window=%s commits=%d"):format(REF, WINDOW, total))
log.raw(("  %-14s %5s %5s %5s"):format("HOST", "all", "plan", "code"))
local ht, hosts = tally("host")
for _, h in ipairs(hosts) do
    log.raw(("  %-14s %5d %5d %5d"):format(h, ht[h].all, ht[h].plan, ht[h].code))
end
local bt, buckets = tally("bucket")
for _, b in ipairs(buckets) do
    local localpart = b:match("^(.*)@[^@]*$") or b
    log.raw(("  %-14s %5d %5d %5d   UNATTRIBUTED BUCKET — not a host (1012-hu7d)"):format(localpart .. "@…", bt[b].all, bt[b].plan, bt[b].code))
end
why("A host absent above landed nothing in this window. That is ALL it means —")
why("mid-analysis, gating, blocked and asleep are indistinguishable from here.")
why("IDLENESS IS ESTABLISHED BY ASKING (1005-class); this cannot answer it.")
verdict.emit(("ok:fleet-activity:%dc:%dh:%db:window=%s"):format(total, #hosts, #buckets, WINDOW), 0)
