#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:371, order:606-vaua, order:640-iujb, order:720-bmm9, order:730-j26z, order:768-9eut, order:1038-d7vw, order:2899-pgj3, order:2900-88fw
-- @env FRESHNESS_SEED FRESHNESS_THRESHOLD_DAYS FRESHNESS_FIXTURE_DIR
--
-- freshness-inventory.lua — FRESHNESS rung 2: which auditable components carry a
-- `# freshness:` record, how old each is, and which one to audit next. Staleness
-- is advice: a report that was produced exits 0 whatever it says.
-- (Port of scripts/freshness-inventory.sh, 2899-pgj3.)
--
-- Report grammar (pinned by litmus:freshness-inventory-shape):
--   freshness-inventory: <total> components, <stamped> stamped, <unstamped> unstamped
--   freshness-coverage: <n.n>% (<stamped>/<total> delta=<+n|-n|unknown>)
--   freshness-target: scope=<scope> excluded=<n> denominator_delta=<+n|-n|unknown> source=methodology.yaml
--   freshness-stamp: <path> <verdict> <date> <auditor>
--   freshness-unstamped: <path>
--   freshness-stale: <path> <age_days> <verdict> <date>
--   freshness-clock-skew: <path> <date> (future-dated; clamped fresh)
--   freshness-malformed: <path> <date> (<why>)
--   freshness-next: <path> source=<unstamped|stale> seed=<seed>
--   ok:freshness-inventory:<stamped>/<total>
-- or, instead of a report, one of:
--   blocked:freshness-inventory:empty-inventory   no component was found (exit 1)
--   could-not-run:freshness-inventory:<why>       git gave no file list (exit 3)
--
-- WHAT COUNTS. The target is the operator-ruled DEFINED SUBSET (640-iujb), owned by
-- methodology.yaml component_freshness.coverage_target; this script reads its scope
-- and never restates it. Two things in the named trees are not components and are
-- counted as `excluded`: generated copies (EXCLUDED below), and files git does not
-- track (730-j26z), since nobody reviews those and no commit changes them.
--
-- freshness-next draws from the UNSTAMPED set first. Only a stamped file can be
-- stale, so a queue fed from staleness re-offers the files it already audited: 8 of
-- them, at 0% coverage, for nine days (2026-08-09). The seed rotates by UTC date and
-- is printed, and the paths are sorted, so one seed names one target on every host.
--
-- denominator_delta is apart from delta because widening the subset lowers the
-- percentage without losing a stamp, and that is not decay (720-bmm9).
--
-- FRESHNESS_FIXTURE_DIR (tests only): inventory exactly the *.sh files of that
-- directory, with no git, no exclusion and no cache.
--
-- Usage: tillandsias-plan script run scripts/lua/freshness-inventory.lua

local FIXTURE = env.get("FRESHNESS_FIXTURE_DIR") or ""
local CACHE = "target/freshness-inventory.last"
-- The trees of the subset, and the extensions that make a file in one a component.
local TREES = {
    { "scripts", { "sh", "c", "lua" } },
    { "lib/lua", { "lua" } },
    { "images/default", { "yaml", "yml", "md" } },
    { "cheatsheets", { "yaml", "yml", "md" } },
    { "openspec/litmus-tests", { "yaml", "yml", "md" } },
    { "openspec/specs", { "yaml", "yml", "md" } },
    { "methodology", { "yaml", "yml", "md" } },
    { "crates", { "rs" } },
}
-- scripts/stage-image-cheatsheets.sh regenerates this as a copy of cheatsheets/.
local EXCLUDED = { "images/default/cheatsheets/" }

local function starts(s, prefix) return s:sub(1, #prefix) == prefix end

local function is_component(path)
    if path:find("/target/", 1, true) then return false end
    local ext = path:match("%.(%w+)$")
    for _, t in ipairs(TREES) do
        if starts(path, t[1] .. "/") then
            for _, e in ipairs(t[2]) do if e == ext then return true end end
        end
    end
    return false
end

-- git_list: the paths `git ls-files <flags>` names in the subset's trees.
local function git_list(...)
    local argv = { "git", "ls-files", "-z", ... }
    argv[#argv + 1] = "--"
    for _, t in ipairs(TREES) do argv[#argv + 1] = t[1] end
    local r = proc.run({ argv = argv, timeout_ms = 60000 })
    if r.status ~= "exited" or r.code ~= 0 then
        log.raw("freshness-inventory: git ls-files: " .. text.trim(r.stderr or r.status or ""))
        verdict.emit("could-not-run:freshness-inventory:git-ls-files-failed", 3)
    end
    return r.stdout or ""
end

-- ── the components ──────────────────────────────────────────────────────────
local files, excluded = {}, 0
if FIXTURE ~= "" then
    for _, p in ipairs(fs.list(FIXTURE)) do
        local name = p:match("([^/]+%.sh)$")
        if name then files[#files + 1] = { rel = name, path = FIXTURE .. "/" .. name } end
    end
else
    -- `-s` gives the mode: a symlink (120000) is its target's copy, not a component.
    for mode, path in git_list("-s"):gmatch("(%d+) %x+ %d\t(%Z+)") do
        if mode ~= "120000" and is_component(path) and fs.exists(path) then
            local generated = false
            for _, p in ipairs(EXCLUDED) do generated = generated or starts(path, p) end
            if generated then excluded = excluded + 1
            else files[#files + 1] = { rel = path, path = path } end
        end
    end
    for path in git_list("--others"):gmatch("%Z+") do
        if is_component(path) then excluded = excluded + 1 end
    end
end
table.sort(files, function(a, b) return a.rel < b.rel end)

-- An empty inventory is a broken run, not a clean one (1038-d7vw): 0/0 in 0.4 s was
-- read as a fast clean walk by three measurements in one evening.
if #files == 0 then
    log.raw("freshness-inventory: no candidate components found; run it from inside the repository")
    verdict.emit("blocked:freshness-inventory:empty-inventory", 1)
end

-- ── stamps ──────────────────────────────────────────────────────────────────
local VERDICTS = { refreshed = true, updated = true, obsoleted = true }
-- The leaders a record may follow: none, `#`, `//`, `*`, an HTML comment
-- (768-9eut), or a Lua `--` (2900-88fw).
local LEADERS = { "", "#", "//", "%*+", "<!%-%-%s*#?", "%-%-+" }

local function parse_stamp(line)
    for _, l in ipairs(LEADERS) do
        local auditor, date, rest = line:match("^%s*" .. l .. "%s*freshness:%s+auditor=(%S+)%s+date=([0-9T:Z-]+)%s+verdict=(.*)$")
        if auditor then
            local word = rest:match("^(%l+)%s+scope=") or rest:match("^(%l-)scope=")
            if word and VERDICTS[word] then return { auditor = auditor, date = date, verdict = word } end
        end
    end
    return nil
end

-- The first record in the file wins.
local function first_stamp(body)
    local at = 1
    while true do
        local hit = body:find("freshness:", at, true)
        if not hit then return nil end
        local from = hit
        while from > 1 and body:byte(from - 1) ~= 10 do from = from - 1 end
        local to = body:find("\n", hit, true) or (#body + 1)
        local s = parse_stamp(body:sub(from, to - 1))
        if s then return s end
        at = to
    end
end

-- day_number: whole days since a fixed epoch, or nil for a date that does not exist.
local function day_number(iso)
    local y, m, d = iso:match("^(%d%d%d%d)%-(%d%d)%-(%d%d)$")
    y, m, d = tonumber(y), tonumber(m), tonumber(d)
    if not y or m < 1 or m > 12 or d < 1 then return nil end
    local leap = (y % 4 == 0 and y % 100 ~= 0) or y % 400 == 0
    local len = ({ 31, leap and 29 or 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 })[m]
    if d > len then return nil end
    if m <= 2 then y = y - 1; m = m + 12 end
    return 365 * y + y // 4 - y // 100 + y // 400 + (153 * (m - 3) + 2) // 5 + d
end

-- ── methodology.yaml owns the threshold (606-vaua) and the scope (640-iujb) ──
local methodology = fs.exists("methodology.yaml") and fs.read("methodology.yaml") or ""
-- block: the lines under a four-space key, up to the next key at that depth.
local function block(key)
    local got, inside = {}, false
    for line in (methodology .. "\n"):gmatch("([^\n]*)\n") do
        if line:find("^    " .. key .. ":") then inside = true
        elseif inside and line:find("^ ? ? ? ?[%w_]+:") then break
        elseif inside then got[#got + 1] = line end
    end
    return "\n" .. table.concat(got, "\n") .. "\n"
end
local threshold = tonumber(env.get("FRESHNESS_THRESHOLD_DAYS") or "")
    or tonumber(block("canonical_threshold"):match("\n%s+age_days:%s*(%d+)")) or 30
local scope = FIXTURE == "" and block("coverage_target"):match("\n%s+scope:%s*(%S+)") or "unknown"

-- ── classify ────────────────────────────────────────────────────────────────
local today = os.date("!%Y-%m-%d")
local stamps, unstamped = {}, {}
for _, f in ipairs(files) do
    local s = first_stamp(fs.read(f.path))
    if not s then
        unstamped[#unstamped + 1] = f.rel
    else
        s.rel = f.rel
        stamps[#stamps + 1] = s
        -- Whole UTC days. Stale means strictly older than the threshold.
        local day = s.date:sub(1, 10)
        local n = day_number(day)
        if not day:find("^%d%d%d%d%-%d%d%-%d%d$") then
            out.line(("freshness-malformed: %s %s (not ISO-8601)"):format(s.rel, s.date))
        elseif not n then
            out.line(("freshness-malformed: %s %s (date did not convert)"):format(s.rel, day))
        else
            local age = day_number(today) - n
            if age < 0 then
                out.line(("freshness-clock-skew: %s %s (future-dated; clamped fresh)"):format(s.rel, day))
            elseif age > threshold then
                out.line(("freshness-stale: %s %d %s %s"):format(s.rel, age, s.verdict, s.date))
            end
        end
    end
end

-- ── the change since this checkout's last run ───────────────────────────────
local total, stamped = #files, #stamps
local delta, den_delta = "unknown", "unknown"
if FIXTURE == "" then
    local last = fs.exists(CACHE) and fs.read(CACHE) or ""
    local last_stamped, last_total = last:match("^(%d+) %S+ (%d+)")
    last_stamped = last_stamped or last:match("^(%d+) ")
    if last_stamped then delta = ("%+d"):format(stamped - tonumber(last_stamped)) end
    if last_total then den_delta = ("%+d"):format(total - tonumber(last_total)) end
    -- The cache only feeds the two deltas, so failing to keep it costs the next
    -- run an `unknown` and never this report.
    local kept, why = pcall(function()
        fs.mkdir("target")
        fs.write(CACHE, ("%d %s %d\n"):format(stamped, today, total))
    end)
    if not kept then log.raw("freshness-inventory: cache not written: " .. tostring(why)) end
end

out.line(("freshness-inventory: %d components, %d stamped, %d unstamped"):format(total, stamped, #unstamped))
out.line(("freshness-coverage: %.1f%% (%d/%d delta=%s)"):format(stamped * 100 / total, stamped, total, delta))
out.line(("freshness-target: scope=%s excluded=%d denominator_delta=%s source=methodology.yaml"):format(scope, excluded, den_delta))
for _, s in ipairs(stamps) do
    out.line(("freshness-stamp: %s %s %s %s"):format(s.rel, s.verdict, s.date, s.auditor))
end
for _, rel in ipairs(unstamped) do out.line("freshness-unstamped: " .. rel) end

-- ── the next audit target ───────────────────────────────────────────────────
local seed = env.get("FRESHNESS_SEED") or ""
if seed == "" then seed = os.date("!%Y%m%d") end
local next_rel, source
if #unstamped > 0 then
    local r = proc.run({ argv = { "cksum" }, stdin = seed, timeout_ms = 10000 })
    local sum = r.code == 0 and tonumber((r.stdout or ""):match("^(%d+)"))
    if not sum then verdict.emit("could-not-run:freshness-inventory:no-cksum", 3) end
    next_rel, source = unstamped[sum % #unstamped + 1], "unstamped"
else
    table.sort(stamps, function(a, b)
        if a.date ~= b.date then return a.date < b.date end
        return a.rel < b.rel
    end)
    next_rel, source = stamps[1].rel, "stale"
end
out.line(("freshness-next: %s source=%s seed=%s"):format(next_rel, source, seed))
verdict.ok("freshness-inventory", stamped .. "/" .. total)
