#!/usr/bin/env -S tillandsias-plan script run
-- @env XDG_CACHE_HOME HOME TILLANDSIAS_HOST_KIND TILLANDSIAS_BUILD_CACHE_DIR TILLANDSIAS_BUILD_CACHE_SWEEP_MARKER TILLANDSIAS_BUILD_CACHE_MAX_GIB TILLANDSIAS_BUILD_CACHE_MAX_AGE_DAYS TILLANDSIAS_BUILD_CACHE_TODAY
-- @trace order:709-in2f, order:905-97xh, order:906-qi89, order:2758-9rdv
-- @trace spec:meta-orchestration
--
-- check-build-cache-sweep.lua — is this durable host's build cache due for a
-- sweep? Ported from scripts/check-build-cache-sweep.sh (2758-9rdv,
-- shell-to-lua): every verdict line, exit code, seam and marker byte is the
-- .sh's, with one exception named below.
--
-- WHY (709-in2f). Durable hosts accumulate a large disposable build cache (63
-- GiB measured on the linux dev host 2026-08-12). methodology.yaml
-- `build_cache_hygiene`: a durable host reclaims it at CYCLE END when
-- genuinely bloated OR stale, and NOT every cycle — a full `cargo clean`
-- forces a full rebuild next cycle, so the sweep must be rare. Until 709-in2f
-- nothing implemented that rule: prose that read like a mechanism.
--
-- EXIT POLARITY: `check` exits 0 when the sweep is NOT due, like
-- check-daily-maintenance.lua; the actionable state is the non-zero one.
-- Branch on the verdict TOKEN (`sweep-due` / `sweep-not-due`).
--
-- GRAMMAR, one line on stdout:
--   ok:build-cache-sweep-not-due:bytes=N:gib=N:marker=DATE|absent|initialised:reason=R   exit 0
--   due:build-cache-sweep:bytes=N:gib=N:marker=DATE|absent|unreadable:reason=R           exit 1
--   ok:build-cache-sweep-stamped:<YYYY-MM-DD>                                            exit 0
--   skip:forge-exempt                                                                    exit 0
--   blocked:<reason>                                                                     exit 2
-- TWO DIFFERENCES. `show` ends with an ok:build-cache-sweep-show verdict line
-- after the dump (the runner needs one). And the .sh printed `blocked:stamp-needs-action` on STDERR
-- (stdout empty) and exited 2; the runner's verdict goes to stdout. Same word,
-- same exit, and the usage line still goes to stderr.
--
-- SIZE is `du -sk` (KiB, POSIX), never `du -sb`: GNU-only, BSD du refuses it,
-- and on macOS the size trigger read 0 for a 15 GiB target/. The litmus
-- asserts a non-zero byte count for a file of known size for that reason.
--
-- DAYS are UTC on both sides (905-97xh) and computed by days-from-civil, never
-- `date -d` (GNU) / `date -j -f` (BSD): BSD date SUCCEEDS on -d with garbage.
-- A marker exactly one day ahead is a legacy LOCAL stamp from a host east of
-- UTC and reads fresh; anything further ahead is a wrong clock and is refused.
--
-- AN ABSENT MARKER IS INITIALISED, NOT SWEPT (906-qi89). no-marker is evidence
-- of neither bloat nor neglect: under the size threshold the clock is started
-- with a stamp that says NO-SWEEP-PERFORMED, so a reader never mistakes it for
-- a sweep; an unwritable marker stays due rather than inventing a pass.
--
-- I/O: target/ may be anywhere and the marker lives under the user's cache
-- dir, outside the checkout, so they are read through du/test/cat and written
-- through mkdir/tee (the shape check-daily-maintenance.lua uses).
--
-- Usage: tillandsias-plan script run scripts/lua/check-build-cache-sweep.lua [-- check]
--        ... -- stamp --host <host> --action 'cargo-clean:<result>,nix-gc:<result>'
--        ... -- show
-- Seams: TILLANDSIAS_BUILD_CACHE_DIR, TILLANDSIAS_BUILD_CACHE_SWEEP_MARKER,
--        TILLANDSIAS_BUILD_CACHE_MAX_GIB (40), TILLANDSIAS_BUILD_CACHE_MAX_AGE_DAYS (14),
--        TILLANDSIAS_BUILD_CACHE_TODAY (force "today", YYYY-MM-DD), TILLANDSIAS_HOST_KIND.

local function getenv(k) local v = env.get(k); if v == nil or v == "" then return nil end; return v end
local function run(argv, stdin_s)
    local spec = { argv = argv, timeout_ms = 120000 }
    if stdin_s then spec.stdin = stdin_s end
    return proc.run(spec)
end

-- Ephemeral forges discard target/ with the container: a sweep there buys nothing.
if getenv("TILLANDSIAS_HOST_KIND") == "forge" then verdict.emit("skip:forge-exempt", 0) end

local ROOT = text.trim(run({ "git", "rev-parse", "--show-toplevel" }).stdout or "")
local TARGET_DIR = getenv("TILLANDSIAS_BUILD_CACHE_DIR") or (ROOT .. "/target")
local CACHE_DIR = (getenv("XDG_CACHE_HOME") or ((getenv("HOME") or "") .. "/.cache")) .. "/tillandsias"
local MARKER = getenv("TILLANDSIAS_BUILD_CACHE_SWEEP_MARKER") or (CACHE_DIR .. "/.last-build-cache-sweep")
-- Methodology's thresholds, restated once; if they disagree, methodology wins.
-- A non-numeric override fails closed to the default rather than to 0.
local MAX_GIB = tonumber(getenv("TILLANDSIAS_BUILD_CACHE_MAX_GIB") or "") or 40
local MAX_AGE_DAYS = tonumber(getenv("TILLANDSIAS_BUILD_CACHE_MAX_AGE_DAYS") or "") or 14

local function utc_now()
    local c = time.iso_utc() -- 20261207t144808z
    local y, mo, d, h, mi, s = c:match("^(%d%d%d%d)(%d%d)(%d%d)[tT](%d%d)(%d%d)(%d%d)[zZ]$")
    if not y then return nil, "unknown" end
    return y .. "-" .. mo .. "-" .. d, string.format("%s-%s-%sT%s:%s:%sZ", y, mo, d, h, mi, s)
end
local today_utc, now_iso = utc_now()
local TODAY = getenv("TILLANDSIAS_BUILD_CACHE_TODAY") or today_utc

-- Days from civil (Howard Hinnant), integer arithmetic only.
local function date_to_days(s)
    local y, m, d = (s or ""):match("^(%d%d%d%d)%-(%d%d)%-(%d%d)$")
    if not y then return nil end
    y, m, d = tonumber(y), tonumber(m), tonumber(d)
    if m <= 2 then y = y - 1 end
    local era = (y >= 0 and y or y - 399) // 400
    local yoe = y - era * 400
    local doy = (153 * (m + (m > 2 and -3 or 9)) + 2) // 5 + d - 1
    local doe = yoe * 365 + yoe // 4 - yoe // 100 + doy
    return era * 146097 + doe - 719468
end

local function marker_exists() return run({ "test", "-f", MARKER }).code == 0 end
local function read_marker()
    if not marker_exists() then return nil end
    local r = run({ "cat", "--", MARKER })
    return r.code == 0 and (r.stdout or "") or ""
end
-- `date=YYYY-MM-DD` as any space-separated field (the .sh split on spaces too).
local function marker_date(body)
    for f in (body or ""):gmatch("%S+") do
        local d = f:match("^date=(%d%d%d%d%-%d%d%-%d%d)$")
        if d then return d end
    end
    return nil
end
local function write_marker(host, action)
    local dir = MARKER:match("^(.*)/[^/]*$")
    if dir and dir ~= "" then run({ "mkdir", "-p", "--", dir }) end
    local line = string.format("date=%s utc=%s host=%s action=%s\n", TODAY or "unknown", now_iso or "unknown", host, action)
    return run({ "tee", "--", MARKER }, line).code == 0
end

local args = {}
for _, a in ipairs(arg or {}) do args[#args + 1] = a end
local sub = args[1]
if sub == nil or sub == "" then sub = "check" end

if sub == "stamp" then
    if run({ "mkdir", "-p", "--", CACHE_DIR }).code ~= 0 then verdict.emit("blocked:cache-dir-unwritable", 2) end
    local host, action = "", ""
    local i = 2
    while i <= #args do
        if args[i] == "--host" then host = args[i + 1] or ""; i = i + 2
        elseif args[i] == "--action" then action = args[i + 1] or ""; i = i + 2
        else i = i + 1 end
    end
    -- An action is REQUIRED: a stamp recording "something happened" without
    -- recording WHAT restores the unfalsifiability one level up.
    if action == "" then
        log.raw("  usage: check-build-cache-sweep.lua -- stamp --host <host> --action 'cargo-clean:<result>,nix-gc:<result>'\n")
        verdict.emit("blocked:stamp-needs-action", 2)
    end
    if not write_marker(host ~= "" and host or "unknown", action) then verdict.emit("blocked:marker-unwritable", 2) end
    verdict.emit("ok:build-cache-sweep-stamped:" .. (TODAY or "unknown"), 0)
elseif sub == "show" then
    local body = read_marker()
    -- A human affordance outside the pinned grammar; nothing calls it. The .sh
    -- exited 0 after the dump; the runner needs a verdict, so one follows it.
    out.line(body and (body:gsub("\n$", "")) or ("absent:" .. MARKER))
    verdict.emit("ok:build-cache-sweep-show", 0)
elseif sub ~= "check" then
    verdict.emit("blocked:unknown-subcommand:" .. sub, 2)
end

-- Size. A missing target/ is 0 bytes, not an error: a fresh checkout has not built.
local bytes = 0
if run({ "test", "-d", TARGET_DIR }).code == 0 then
    local kib = tonumber(((run({ "du", "-sk", TARGET_DIR }).stdout or ""):match("^(%d+)")) or "") or 0
    bytes = kib * 1024
end
local gib = bytes // 1073741824

local body = read_marker()
local mdate = marker_date(body)
local marker_field, age_days
if mdate then
    local mdays, tdays = date_to_days(mdate), date_to_days(TODAY)
    if mdays and tdays then
        age_days = tdays - mdays
        if age_days == -1 then age_days = 0 end -- a legacy LOCAL stamp east of UTC (905-97xh)
    else
        age_days = -1
    end
    marker_field = mdate
else
    -- Distinguish the two absences: present-but-unparseable is CORRUPT, not missing.
    marker_field = body ~= nil and "unreadable" or "absent"
    age_days = -1
end

local fields = "bytes=" .. bytes .. ":gib=" .. gib .. ":marker="
if gib >= MAX_GIB then
    verdict.emit("due:build-cache-sweep:" .. fields .. marker_field .. ":reason=over-size", 1)
end
if marker_field == "unreadable" then
    verdict.emit("due:build-cache-sweep:" .. fields .. "unreadable:reason=unreadable-marker", 1)
end
if marker_field == "absent" then
    -- 906-qi89: initialise under the threshold, and say no sweep ran.
    local host = text.trim(run({ "hostname", "-s" }).stdout or "")
    if host == "" then host = "unknown" end
    if write_marker(host, "initialised:NO-SWEEP-PERFORMED(" .. gib .. "GiB<" .. MAX_GIB .. "GiB);reason:trigger-was-marker-absent-not-size") then
        verdict.emit("ok:build-cache-sweep-not-due:" .. fields .. "initialised:reason=no-marker-initialised-under-threshold", 0)
    end
    -- Could not write: stay due rather than inventing a pass.
    verdict.emit("due:build-cache-sweep:" .. fields .. "absent:reason=no-marker-uninitialisable", 1)
end
if age_days < 0 then
    verdict.emit("due:build-cache-sweep:" .. fields .. marker_field .. ":reason=unreadable-marker", 1)
end
if age_days >= MAX_AGE_DAYS then
    verdict.emit("due:build-cache-sweep:" .. fields .. marker_field .. ":reason=stale-" .. age_days .. "d", 1)
end
verdict.emit("ok:build-cache-sweep-not-due:" .. fields .. marker_field .. ":reason=under-threshold-" .. age_days .. "d", 0)
