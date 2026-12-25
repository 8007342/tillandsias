#!/usr/bin/env -S tillandsias-plan script run
-- @env XDG_CACHE_HOME HOME TILLANDSIAS_DAILY_MAINTENANCE_MARKER TILLANDSIAS_DAILY_MAINTENANCE_TODAY TILLANDSIAS_HOST_KIND
-- @trace order:801-qasc, order:719-546b-3, order:895-j8ag, order:2674-49rr
-- @trace spec:methodology-accountability
--
-- check-daily-maintenance.lua — make the Start-Of-Day gate FALSIFIABLE. Ported
-- from scripts/check-daily-maintenance.sh (2674-49rr): every verdict line, exit
-- code, seam and marker byte is unchanged. The .sh's `fixture` arms now live in
-- scripts/lua/test-daily-maintenance-day-boundary.lua beside its day-boundary
-- arms (litmus:daily-maintenance-day-boundary).
--
-- THE DEFECT THIS CLOSES (801-qasc). The meta-orchestration skill said, from
-- 2026-08-13, that the Start Of Day gate is "idempotent and cheap when already
-- done today — gate it on a `.last-daily-maintenance` marker". Nothing wrote
-- that marker and nothing read it, on every host, for four days: a cycle
-- inherited "already stamped today" from its brief, skipped the body and could
-- not confirm the premise. "Did today's gate run?" had no answer at all — not
-- "no", which is actionable. A gate whose execution cannot be observed is
-- indistinguishable from one that never runs.
--
-- WHAT IS AND IS NOT PROVEN: this answers "was the gate STAMPED today, and
-- with what". It cannot prove the stamped steps did what they claim. What it
-- removes is the unfalsifiable state: the absence of a stamp is a verdict
-- (due:no-marker), and --steps is MANDATORY, because an evidence-free stamp
-- would restore the unfalsifiability one level up.
--
-- THE DAY BOUNDARY IS UTC (895-j8ag). The .sh once read the LOCAL date against
-- a marker that also records utc=; on three UTC-7 hosts the gate read current
-- after the UTC day had rolled. Every other timestamp the fleet coordinates on
-- is UTC, so "did today's maintenance run" has a fleet-wide answer only on a
-- UTC boundary. Here "today" comes from time.iso_utc(), which no TZ moves. The
-- marker still records both date= and utc=, which is what made that defect
-- findable.
--
-- GRAMMAR (exactly one line on stdout)
--   ok:daily-maintenance-current:<YYYY-MM-DD>    today's gate ran (exit 0)
--   ok:daily-maintenance-stamped:<YYYY-MM-DD>    `stamp` recorded it (exit 0)
--   skip:forge-exempt                            ephemeral forge (exit 0)
--   due:no-marker                                never stamped here (exit 1)
--   due:stale:<YYYY-MM-DD>                       last stamp predates today (exit 1)
--   due:unreadable-marker                        marker present but unparseable, or unwritable (exit 1)
--   refused:stamp-needs-steps:usage:...          `stamp` without --steps (exit 2)
-- The exit code is load-bearing: the caller is the skill's own gate, so
--   if tillandsias-plan script run scripts/lua/check-daily-maintenance.lua >/dev/null; then skip-body; fi
-- must be a correct implementation of the rule.
--
-- Usage: tillandsias-plan script run scripts/lua/check-daily-maintenance.lua [-- check]
--        ... -- stamp --steps <csv-of-what-actually-ran> [--host <host>]
--        ... -- show
-- Seams: TILLANDSIAS_DAILY_MAINTENANCE_MARKER (marker path),
--        TILLANDSIAS_DAILY_MAINTENANCE_TODAY (force "today", YYYY-MM-DD),
--        TILLANDSIAS_HOST_KIND (`forge` exempts the whole gate).
--
-- I/O: the marker lives under the user's cache dir, outside the checkout, and
-- fs.* is confined to the repository; so it is read and written through
-- cat/tee/mkdir children (proc.run with stdin=), the shape
-- check-windows-only-sources-verified.lua uses for the same reason.

local function getenv(k) local v = env.get(k); if v == nil or v == "" then return nil end; return v end

-- Tools: plain names on unix; Git for Windows' own usr/bin on a native host.
local GIT_USR
do
    local ep = text.trim(proc.run({ argv = { "git", "--exec-path" }, timeout_ms = 10000 }).stdout or "")
    if ep:find("^%a:/.*/libexec/git%-core$") then GIT_USR = (ep:gsub("/[^/]+/libexec/git%-core$", "/usr/bin/")) end
end
local function tool(n) return GIT_USR and (GIT_USR .. n .. ".exe") or n end
local function run(argv, stdin_s)
    local spec = { argv = argv, timeout_ms = 30000 }
    if stdin_s then spec.stdin = stdin_s end
    return proc.run(spec)
end

local function utc_now()
    local c = time.iso_utc()   -- 20261207t144808z
    local y, mo, d, h, mi, s = c:match("^(%d%d%d%d)(%d%d)(%d%d)[tT](%d%d)(%d%d)(%d%d)[zZ]$")
    if not y then return nil end
    return y .. "-" .. mo .. "-" .. d, string.format("%s-%s-%sT%s:%s:%sZ", y, mo, d, h, mi, s)
end

local MARKER = getenv("TILLANDSIAS_DAILY_MAINTENANCE_MARKER")
if not MARKER then
    local base = getenv("XDG_CACHE_HOME") or ((getenv("HOME") or "") .. "/.cache")
    MARKER = base .. "/tillandsias/.last-daily-maintenance"
end
local today_utc, now_iso = utc_now()
local TODAY = getenv("TILLANDSIAS_DAILY_MAINTENANCE_TODAY") or today_utc or "unknown"

-- Ephemeral forges discard their substrate on teardown: nothing is due.
if getenv("TILLANDSIAS_HOST_KIND") == "forge" then verdict.emit("skip:forge-exempt", 0) end

local function read_marker()
    if run({ tool("test"), "-f", MARKER }).code ~= 0 then return nil end
    local r = run({ tool("cat"), "--", MARKER })
    return r.code == 0 and (r.stdout or "") or ""
end

-- `date=YYYY-MM-DD` as any space-separated field, anchored (803-bqte: a GNU-only
-- `\b` once made the marker write-only on macOS). Tolerant of extra fields.
local function marker_date(body)
    for f in body:gmatch("%S+") do
        local d = f:match("^date=(%d%d%d%d%-%d%d%-%d%d)$")
        if d then return d end
    end
    return nil
end

local args = {}
for _, a in ipairs(arg or {}) do args[#args + 1] = a end
local sub = args[1]
if sub == nil or sub == "" then sub = "check" end

if sub == "stamp" then
    local steps, host = "", ""
    local i = 2
    while i <= #args do
        if args[i] == "--steps" then steps = args[i + 1] or ""; i = i + 2
        elseif args[i] == "--host" then host = args[i + 1] or ""; i = i + 2
        else i = i + 1 end
    end
    if steps == "" then
        -- An evidence-free stamp is refused, and the refusal prints the argv that works (801-ajcd).
        verdict.emit("refused:stamp-needs-steps:usage: check-daily-maintenance.lua -- stamp --steps <csv-of-what-actually-ran> [--host <host>]; a stamp with no named steps records that something happened without recording what", 2)
    end
    if host == "" then
        host = text.trim(run({ "uname", "-n" }).stdout or "")
        if host == "" then host = "unknown" end
    end
    local dir = MARKER:match("^(.*)/[^/]*$")
    if dir and dir ~= "" then run({ tool("mkdir"), "-p", "--", dir }) end
    local line = string.format("date=%s utc=%s host=%s steps=%s\n", TODAY, now_iso or "unknown", host, steps)
    -- An unwritable cache dir is a real failure: silently "succeeding" would
    -- leave the next cycle reading due: forever with no reason.
    if run({ tool("tee"), "--", MARKER }, line).code ~= 0 then verdict.emit("due:unreadable-marker", 1) end
    verdict.emit("ok:daily-maintenance-stamped:" .. TODAY, 0)
elseif sub == "check" then
    local body = read_marker()
    if body == nil then verdict.emit("due:no-marker", 1) end
    local last = marker_date(body)
    -- Present but unparseable is NOT ok: a corrupt marker read as current is the
    -- false green this check exists to make impossible.
    if not last then verdict.emit("due:unreadable-marker", 1) end
    if last == TODAY then verdict.emit("ok:daily-maintenance-current:" .. TODAY, 0) end
    verdict.emit("due:stale:" .. last, 1)
elseif sub == "show" then
    -- A human affordance, outside the pinned grammar.
    local body = read_marker()
    print(body and (body:gsub("\n$", "")) or ("(no marker at " .. MARKER .. ")"))
    verdict.emit("ok:daily-maintenance-show", 0)
else
    log.raw("usage: check-daily-maintenance.lua -- [check|stamp --steps <csv> [--host <h>]|show]")
    verdict.emit("refused:daily-maintenance:usage", 2)
end
