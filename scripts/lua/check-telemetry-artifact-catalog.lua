-- @trace spec:methodology-accountability
-- @env TILLANDSIAS_TELEMETRY_CATALOG_ROOT
-- @read-env TILLANDSIAS_TELEMETRY_CATALOG_ROOT
--
-- check-telemetry-artifact-catalog.lua — every file the system writes about
-- its own work has a declared lifecycle (openspec change build-telemetry-otel).
--
-- WHY. .cache/metrics/command-policy-audit.jsonl reached 8.3 GiB on one host
-- because nothing said how long it lives or what bounds it; three more logs
-- were over 60 MiB the same day. The catalog, methodology/telemetry-artifacts.yaml,
-- declares for each such file what it is, who writes and reads it, its
-- lifespan, retention, rotation, size cap, sensitivity, location and what
-- removes it. This guard holds the tree to it in three ways:
--
--   1 EVERY ENTRY IS COMPLETE: each required field is present and non-empty,
--     the closed fields (lifespan, location, sensitivity, status, readers) use
--     the catalog's vocabulary, and `status: gap` carries a `gap`.
--   2 EVERY WRITER IS CATALOGUED: a variable that names where telemetry is
--     written — TILLANDSIAS_*_LOG, _LOGDIR, _LOG_DIR, _TRACE_DIR, _FALLBACK_DIR —
--     found in build.sh, scripts/, crates/, images/ or lib/ is the `env` of an
--     entry, or is in `uncatalogued_baseline`.
--   3 THE BASELINE ONLY SHRINKS: a baseline name the tree no longer carries,
--     or one that has an entry, is refused.
--
-- The tree is TILLANDSIAS_TELEMETRY_CATALOG_ROOT when set (the fixture's
-- scratch trees), else the repository root.
--
-- VERDICTS
--   ok:telemetry-catalog:artifacts=<n> writers=<n> baseline=<n> gaps=<n>     exit 0
--   violation:telemetry-catalog:<n> finding(s)                              exit 1
--     each finding on its own line first:
--       uncatalogued-writer:<NAME>      incomplete:<artifact>:<field>
--       vocabulary:<artifact>:<field>=<value>     gap-without-reason:<artifact>
--       baseline-stale:<NAME>           baseline-catalogued:<NAME>
--       not-writer-stale:<NAME>         not-writer-without-reason:<NAME>
--   could-not-run:telemetry-catalog:<reason>                                exit 3
local root = env.get("TILLANDSIAS_TELEMETRY_CATALOG_ROOT")
if root == nil or root == "" then
    local top = proc.run({ argv = { "git", "rev-parse", "--show-toplevel" }, timeout_ms = 30000 })
    root = text.trim(top.stdout or "")
end
if root == "" then verdict.could_not_run("telemetry-catalog", "no-tree-root") end
local CATALOG = root .. "/methodology/telemetry-artifacts.yaml"
if not fs.exists(CATALOG) then verdict.could_not_run("telemetry-catalog", "no-catalog:" .. CATALOG) end
local okp, doc = pcall(yaml.parse, fs.read(CATALOG))
local cat = okp and type(doc) == "table" and doc.telemetry_artifacts or nil
if type(cat) ~= "table" or type(cat.artifacts) ~= "table" then
    verdict.could_not_run("telemetry-catalog", "catalog-unreadable — methodology/telemetry-artifacts.yaml has no telemetry_artifacts.artifacts mapping")
end

local REQUIRED = { "what", "path", "env", "writers", "readers", "lifespan", "location", "retention", "rotation",
    "size_cap", "sensitivity", "removed_by", "status" }
local VOCAB = {
    lifespan = { ["per-step"] = 1, ["per-gate"] = 1, ["per-land"] = 1, ["per-forge"] = 1, ["per-host-rolling"] = 1, ["durable-ledger"] = 1 },
    location = { ["checkout-cache"] = 1, ["checkout-target"] = 1, ["xdg-state"] = 1, ["forge-tmpfs"] = 1, tmpdir = 1, ledger = 1 },
    sensitivity = { none = 1, ["pii-possible"] = 1, ["credential-possible"] = 1 },
    status = { enforced = 1, gap = 1 },
}
local READERS = { agent = 1, coordinator = 1, report = 1, operator = 1, gate = 1 }
local SUFFIXES = { "_LOG", "_LOGDIR", "_LOG_DIR", "_TRACE_DIR", "_FALLBACK_DIR" }

local findings = {}
local function finding(s) findings[#findings + 1] = s end
local function words(s)
    local t = {}
    for w in tostring(s or ""):gmatch("%S+") do t[#t + 1] = w end
    return t
end

local names = {}
for k in pairs(cat.artifacts) do names[#names + 1] = tostring(k) end
table.sort(names)
local catalogued, gaps = {}, 0
for _, name in ipairs(names) do
    local a = cat.artifacts[name]
    if type(a) ~= "table" then
        finding("incomplete:" .. name .. ":entry")
    else
        for _, f in ipairs(REQUIRED) do
            if a[f] == nil or text.trim(tostring(a[f])) == "" then finding("incomplete:" .. name .. ":" .. f) end
        end
        for f, allowed in pairs(VOCAB) do
            if a[f] ~= nil and not allowed[tostring(a[f])] then finding("vocabulary:" .. name .. ":" .. f .. "=" .. tostring(a[f])) end
        end
        for _, r in ipairs(words(a.readers)) do
            if not READERS[r] then finding("vocabulary:" .. name .. ":readers=" .. r) end
        end
        if a.status == "gap" then
            gaps = gaps + 1
            if a.gap == nil or text.trim(tostring(a.gap)) == "" then finding("gap-without-reason:" .. name) end
        end
        for _, e in ipairs(words(a.env)) do
            if e ~= "none" then catalogued[e] = name end
        end
    end
end

-- The writers the tree carries. git grep, so the answer is the same on every
-- host's grep; --untracked so a writer added but not yet committed is seen.
local g = proc.run({ argv = { "git", "grep", "--untracked", "-ohE",
    "TILLANDSIAS_[A-Z0-9_]+",
    "--", "build.sh", "scripts", "crates", "images", "lib" }, cwd = root, timeout_ms = 120000 })
if g.status ~= "exited" or (g.code ~= 0 and g.code ~= 1) then
    verdict.could_not_run("telemetry-catalog", "git-grep-did-not-answer:" .. tostring(g.status) .. ":" .. tostring(g.code) .. " " .. tostring(g.stderr))
end
local found, writers = {}, {}
for _, l in ipairs(text.lines(g.stdout or "")) do
    local n = text.trim(l)
    -- The suffix is judged here, on the WHOLE name: BSD regcomp has no \b, and
    -- without one a pattern would read NAME_LOGGER as NAME_LOG.
    local writer = false
    for _, suf in ipairs(SUFFIXES) do
        if #n > #suf and n:sub(-#suf) == suf then writer = true end
    end
    if writer and not found[n] then found[n] = true; writers[#writers + 1] = n end
end
table.sort(writers)
-- A guard must assert its population: over the real tree, finding no writer
-- at all means the scan is blind, not that the tree is clean.
if #writers == 0 and fs.exists(root .. "/build.sh") then
    verdict.could_not_run("telemetry-catalog", "scan-found-no-writer — build.sh alone carries several; the scan is not reading the tree")
end

local baseline = {}
for _, n in ipairs(words(cat.uncatalogued_baseline)) do baseline[n] = true end
local not_writers = type(cat.not_writers) == "table" and cat.not_writers or {}
for _, n in ipairs(writers) do
    if not catalogued[n] and not baseline[n] and not not_writers[n] then finding("uncatalogued-writer:" .. n) end
end
for n, why in pairs(not_writers) do
    if not found[n] then finding("not-writer-stale:" .. tostring(n))
    elseif text.trim(tostring(why)) == "" then finding("not-writer-without-reason:" .. tostring(n)) end
end
local nbase = 0
local bnames = {}
for n in pairs(baseline) do bnames[#bnames + 1] = n end
table.sort(bnames)
for _, n in ipairs(bnames) do
    nbase = nbase + 1
    if catalogued[n] then finding("baseline-catalogued:" .. n)
    elseif not found[n] then finding("baseline-stale:" .. n) end
end

if #findings > 0 then
    for _, f in ipairs(findings) do out.line(f) end
    log.error("  why: methodology/telemetry-artifacts.yaml must declare the lifecycle of every file the system writes about its own work")
    log.error("  remedy: for uncatalogued-writer:<NAME>, add an entry under telemetry_artifacts.artifacts whose env is <NAME>, with every required field ("
        .. table.concat(REQUIRED, ", ") .. "); for baseline-stale or baseline-catalogued, delete the name from uncatalogued_baseline")
    verdict.emit("violation:telemetry-catalog:" .. #findings .. " finding(s)", 1)
end
verdict.emit("ok:telemetry-catalog:artifacts=" .. #names .. " writers=" .. #writers .. " baseline=" .. nbase .. " gaps=" .. gaps, 0)
