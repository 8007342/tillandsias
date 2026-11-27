-- @trace spec:methodology-accountability
--
-- test-telemetry-artifact-catalog.lua — the catalog guard refuses a writer
-- with no declared lifecycle (openspec change build-telemetry-otel). The real
-- check-telemetry-artifact-catalog.lua over scratch trees.
--
--   1 CONTROL a tree whose one writer has a complete entry is ok
--   2 a NEW writer with no entry is refused, by name
--   3 an entry missing a required field (retention) is refused, naming entry and field
--   4 a lifespan outside the vocabulary is refused
--   5 status gap with no gap text is refused
--   6 a baseline name the tree no longer carries is refused (the baseline only shrinks)
--   7 CONTROL the same new writer, once it has an entry, is ok
--   8 the repository's own catalog passes
--
-- Usage: tillandsias-plan script run scripts/lua/test-telemetry-artifact-catalog.lua
-- Verdict: ok:telemetry-artifact-catalog:<n> arms | violation:telemetry-artifact-catalog:<n>-failed
local fixture = require "common.fixture"
local T = fixture.new("telemetry-artifact-catalog")
local ROOT = fixture.repo_root()
local PLAN = fixture.plan_binary()
if PLAN == "" then T:skip("no-validator") end

-- Spelled in two halves so this file is not itself a writer the guard finds.
local A, B, GONE = "TILLANDSIAS_" .. "PLANTED_LOG", "TILLANDSIAS_" .. "SECOND_LOGDIR", "TILLANDSIAS_" .. "GONE_LOG"

local function entry(name, envname, over)
    local f = { what = "a planted log", path = "x/" .. name .. ".jsonl", env = envname, writers = "build.sh",
        readers = "report operator", lifespan = "per-gate", location = "checkout-target", retention = "newest 20",
        rotation = "none", size_cap = "1 MiB", sensitivity = "none", removed_by = "the writer prunes", status = "enforced" }
    for k, v in pairs(over or {}) do f[k] = v end
    local keys, l = {}, { "    " .. name .. ":" }
    for k in pairs(f) do keys[#keys + 1] = k end
    table.sort(keys)
    for _, k in ipairs(keys) do
        if f[k] ~= false then l[#l + 1] = "      " .. k .. ': "' .. f[k] .. '"' end
    end
    return table.concat(l, "\n")
end
local function tree(tag, entries, baseline, second_writer)
    local d = T:git_repo(tag)
    fs.mkdir(d.rel .. "/methodology"); fs.mkdir(d.rel .. "/scripts")
    fs.write(d.rel .. "/build.sh", 'echo x >> "${' .. A .. ':-/dev/null}"\n')
    if second_writer then fs.write(d.rel .. "/scripts/second.sh", 'mkdir -p "$' .. B .. '"\n') end
    fs.write(d.rel .. "/methodology/telemetry-artifacts.yaml",
        "telemetry_artifacts:\n  artifacts:\n" .. table.concat(entries, "\n") .. "\n  uncatalogued_baseline: \"" .. (baseline or "") .. "\"\n")
    local r = T:run{ PLAN, "script", "run", ROOT .. "/scripts/lua/check-telemetry-artifact-catalog.lua", cwd = ROOT,
        env = { TILLANDSIAS_TELEMETRY_CATALOG_ROOT = d.abs }, timeout_ms = 120000 }
    local o = (r.stdout or "") .. (r.stderr or "")
    return { rc = r.code, has = function(s) return text.contains(o, s) end, why = "rc=" .. tostring(r.code) .. "\n" .. o }
end

local x = tree("ok", { entry("planted", A) })
T:arm("1 CONTROL one writer with a complete entry is ok", x.rc == 0 and x.has("ok:telemetry-catalog:artifacts=1 writers=1 baseline=0 gaps=0"), x.why)
x = tree("new", { entry("planted", A) }, nil, true)
T:arm("2 a new writer with no entry is refused by name", x.rc == 1 and x.has("uncatalogued-writer:" .. B) and x.has("violation:telemetry-catalog:1 finding(s)") and not x.has("ok:telemetry-catalog"), x.why)
x = tree("field", { entry("planted", A, { retention = false }) })
T:arm("3 an entry missing retention is refused, naming entry and field", x.rc == 1 and x.has("incomplete:planted:retention"), x.why)
x = tree("vocab", { entry("planted", A, { lifespan = "forever" }) })
T:arm("4 a lifespan outside the vocabulary is refused", x.rc == 1 and x.has("vocabulary:planted:lifespan=forever"), x.why)
x = tree("gap", { entry("planted", A, { status = "gap" }) })
T:arm("5 status gap with no gap text is refused", x.rc == 1 and x.has("gap-without-reason:planted"), x.why)
x = tree("stale", { entry("planted", A) }, GONE)
T:arm("6 a baseline name the tree no longer carries is refused", x.rc == 1 and x.has("baseline-stale:" .. GONE), x.why)
x = tree("both", { entry("planted", A), entry("second", B, { lifespan = "per-land", sensitivity = "pii-possible" }) }, nil, true)
T:arm("7 CONTROL the new writer with an entry is ok", x.rc == 0 and x.has("ok:telemetry-catalog:artifacts=2 writers=2"), x.why)
local r = T:run{ PLAN, "script", "run", ROOT .. "/scripts/lua/check-telemetry-artifact-catalog.lua", cwd = ROOT,
    env_unset = { "TILLANDSIAS_TELEMETRY_CATALOG_ROOT" }, timeout_ms = 120000 }
T:arm("8 the repository's own catalog passes", r.code == 0 and text.contains(r.stdout or "", "ok:telemetry-catalog:artifacts="), "rc=" .. tostring(r.code) .. "\n" .. tostring(r.stdout) .. tostring(r.stderr))
T:finish()
