#!/usr/bin/env -S tillandsias-plan script run
-- @env TILLANDSIAS_OPEN_SPEC_IGNORE TILLANDSIAS_STRICT_IGNORE_SPECS
-- @trace spec:spec-traceability
-- @trace order:2639-ztq3, order:2643-7t5a
--
-- check-openspec-stale-changes.lua — which active OpenSpec changes nobody has
-- touched lately. PORTED from staleness_check in scripts/hooks/pre-commit-openspec.sh
-- (a shell-to-lua item), with the two defects that function had fixed:
--
--   2639-ztq3  It aged a change from its immutable `created:` date, so its own
--              advice ("consider archiving or updating") was half false:
--              updating could never clear it. A change kept open on purpose
--              (the spec target of live rows) warned on every commit forever.
--              Here a change's age is the time since it was last TOUCHED: the
--              newest commit that changed any file under it, or now if this
--              commit stages one. `created:` is the floor only for a change
--              no commit has touched yet.
--   2643-7t5a  It stripped only whitespace from `created:`, so a quoted date
--              ('2026-10-18' or "2026-10-18") reached `date -d`, failed, and
--              `|| continue` skipped the change in silence: seven changes were
--              exempt from the check. Here quotes are stripped, and a date that
--              still does not parse is reported by name, never skipped.
--
-- Usage: tillandsias-plan script run scripts/lua/check-openspec-stale-changes.lua
--          [-- --root DIR] [--days N] [--now EPOCH_SECONDS]
--   --root   the checkout to read (default: the current one); read through git
--            and cat only, so it may lie outside the repo (fixtures).
--   --days   the threshold (default 7, as before).
--   --now    the clock, for fixtures (default: time.now_ms).
--   TILLANDSIAS_OPEN_SPEC_IGNORE / TILLANDSIAS_STRICT_IGNORE_SPECS: change names
--   to skip, separated by spaces, commas or colons (unchanged from the hook).
--
-- Output, stdout: one notice line per stale change and per unreadable date,
-- in the hook's own shape, then the verdict:
--   ok:openspec-stale-changes:<n> notice(s) <m> change(s)        exit 0
--   could-not-run:openspec-stale-changes:<why>                    exit 2
-- Advisory: a notice never fails anything (the hook never blocks a commit).

local function cnr(why) verdict.emit("could-not-run:openspec-stale-changes:" .. why, 2) end

local O = { days = 7 }
local i = 1
while i <= #arg do
    local a = arg[i]
    if (a == "--root" or a == "--days" or a == "--now") and arg[i + 1] then
        O[a:sub(3)] = arg[i + 1]; i = i + 1
    else
        cnr("usage:" .. a)
    end
    i = i + 1
end
local DAYS = tonumber(O.days)
if not DAYS or DAYS < 0 then cnr("bad-days:" .. tostring(O.days)) end
local NOW = O.now and tonumber(O.now) or math.floor(time.now_ms() / 1000)
if not NOW then cnr("bad-now:" .. tostring(O.now)) end

local function git(args)
    local argv = { "git", "-C", O.root or "." }
    for _, a in ipairs(args) do argv[#argv + 1] = a end
    local r = proc.run({ argv = argv, timeout_ms = 60000 })
    if r.status ~= "exited" or r.code ~= 0 then
        cnr("git-failed:" .. table.concat(args, " ") .. ":" .. text.trim(r.stderr or r.why or ""):sub(1, 160))
    end
    return r.stdout or ""
end
if not O.root then O.root = text.trim(git({ "rev-parse", "--show-toplevel" })) end

local PREFIX = "openspec/changes/"
-- The change a path belongs to, or nil (the archive and loose files are not changes).
local function change_of(path)
    local name = path:match("^openspec/changes/([^/]+)/")
    if not name or name == "archive" then return nil end
    return name
end

-- The ignore list, as the hook spelled it.
local IGNORE = {}
local raw = env.get("TILLANDSIAS_OPEN_SPEC_IGNORE") or ""
if raw == "" then raw = env.get("TILLANDSIAS_STRICT_IGNORE_SPECS") or "" end
for item in raw:gmatch("[^%s,:]+") do IGNORE[item] = true end

-- Every change: a directory under openspec/changes/ holding .openspec.yaml,
-- tracked or not yet (the hook globbed the filesystem; untracked ignored files stay out).
local CHANGES, ORDER = {}, {}
for line in git({ "ls-files", "--cached", "--others", "--exclude-standard", "--", PREFIX }):gmatch("[^\n]+") do
    local name = line:match("^openspec/changes/([^/]+)/%.openspec%.yaml$")
    if name and name ~= "archive" and not IGNORE[name] and not CHANGES[name] then
        CHANGES[name] = {}
        ORDER[#ORDER + 1] = name
    end
end
table.sort(ORDER)

-- Last touched: the newest commit that changed a file under the change.
-- One log walk for all changes, newest first; the first time a change appears is its newest commit.
for block in git({ "log", "--format=%x01%ct", "--name-only", "--", PREFIX }):gmatch("\1([^\1]*)") do
    local ct, files = block:match("^(%d+)\n(.*)$")
    if ct then
        for f in files:gmatch("[^\n]+") do
            local c = change_of(f)
            if c and CHANGES[c] and not CHANGES[c].touched then CHANGES[c].touched = tonumber(ct) end
        end
    end
end
-- A change this commit stages a file in is being touched now.
for f in git({ "diff", "--cached", "--name-only", "--", PREFIX }):gmatch("[^\n]+") do
    local c = change_of(f)
    if c and CHANGES[c] then CHANGES[c].touched = NOW end
end

-- YYYY-MM-DD (optionally followed by a time, which is ignored) to UTC epoch seconds.
-- Days-from-civil (H. Hinnant), so no clock tool and no locale is involved.
local function epoch_of(s)
    local y, m, d = s:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)")
    y, m, d = tonumber(y), tonumber(m), tonumber(d)
    if not y or m < 1 or m > 12 or d < 1 or d > 31 then return nil end
    y = (m <= 2) and (y - 1) or y
    local era = (y >= 0 and y or y - 399) // 400
    local yoe = y - era * 400
    local mp = (m + 9) % 12
    local doy = (153 * mp + 2) // 5 + d - 1
    local doe = yoe * 365 + yoe // 4 - yoe // 100 + doy
    return (era * 146097 + doe - 719468) * 86400
end

local function created_of(name)
    local r = proc.run({ argv = { "cat", O.root .. "/" .. PREFIX .. name .. "/.openspec.yaml" }, timeout_ms = 10000 })
    if r.status ~= "exited" or r.code ~= 0 then return nil, "unreadable" end
    for line in (r.stdout or ""):gmatch("[^\n]*") do
        local v = line:match("^created:%s*(.-)%s*$")
        if v then
            local q = v:sub(1, 1)
            if (q == "'" or q == '"') and v:sub(-1) == q and #v >= 2 then v = v:sub(2, -2) end
            local e = epoch_of(v)
            if not e then return nil, "unparseable created: " .. v end
            return e
        end
    end
    return nil, "no created: line"
end

local notices = 0
for _, name in ipairs(ORDER) do
    local c = CHANGES[name]
    local created, why = created_of(name)
    if not created and not c.touched then
        out.line("  ⚠ OpenSpec: change '" .. name .. "' has no readable date (" .. why .. ") and no commit touches it — fix its .openspec.yaml")
        notices = notices + 1
    else
        if not created then
            out.line("  ⚠ OpenSpec: change '" .. name .. "' .openspec.yaml: " .. why .. " — fix the date")
            notices = notices + 1
        end
        local since = c.touched or created
        local age = (NOW - since) // 86400
        if age >= DAYS then
            out.line("  ⚠ OpenSpec: change '" .. name .. "' untouched for " .. age
                .. " days — archive it if done, or commit an update to its tasks.md if it is still live")
            notices = notices + 1
        end
    end
end

verdict.emit("ok:openspec-stale-changes:" .. notices .. " notice(s) " .. #ORDER .. " change(s)", 0)
