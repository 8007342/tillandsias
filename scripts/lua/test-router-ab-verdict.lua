#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2727-w6xp, spec:inference-policy-router
--
-- test-router-ab-verdict.lua — lane C of openspec change
-- router-adaptive-runtime-and-ab-testing (exit criteria C1, C2). The Lua twin
-- of the seeded bootstrap in crates/tillandsias-metrics/src/ab_verdict.rs,
-- held to the SAME shared fixture (scripts/lua/testdata/router-ab-verdict/
-- bootstrap.json) the Rust test pins, so the CI a verdict reports is
-- reproducible without the tray binary.
--   1 SPLITMIX  SplitMix64 from seed 0 gives the published reference outputs
--   2 TWIN      the 10k-resample percentile CI of the fixture equals the pinned
--               ci_lo/ci_hi (the Rust bootstrap_ci is held to the same numbers)
--   3 SEED      the same seed gives the same bounds; another seed other bounds
--   4 CONST     constant arms give exactly their difference as both bounds
--   5 BRACKET   the pinned CI brackets the observed difference of means and
--               excludes zero (a known effect is detected)
--   6 NOWRITE   the router (images/default/opencode-router.mjs) holds no path
--               into the durable tuning store (C2: session tunings never write
--               durable state; only the tray promotes), and its reader of the
--               read-only tunings mount (tuningDigest, 2727-w6xp C.1) calls no
--               fs writer
--
-- No env toggles are read (pure data and one source file); no node, no
-- cargo, no plan binary beyond the runner itself.
-- Usage: tillandsias-plan script run scripts/lua/test-router-ab-verdict.lua
-- Verdict: ok:router-ab-verdict:<n> arms | violation:router-ab-verdict:<n>-failed

local NAME = "router-ab-verdict"

local passed, failed = 0, {}
local function arm(name, cond, got)
    if cond then passed = passed + 1; out.line("ok:   " .. name)
    else out.line("FAIL: " .. name .. " — got: " .. tostring(got)); failed[#failed + 1] = name end
end

local FIX = "scripts/lua/testdata/router-ab-verdict/bootstrap.json"
local f = json.parse(fs.read(FIX))
if not f or not f.control or not f.treatment then verdict.could_not_run(NAME, FIX .. " unreadable") end

-- SplitMix64 on Lua 5.4 integers (wrapping multiply, logical shift).
local function splitmix(seed)
    local st = seed
    local r = {}
    function r.next()
        st = st + 0x9E3779B97F4A7C15
        local z = st
        z = (z ~ (z >> 30)) * 0xBF58476D1CE4E5B9
        z = (z ~ (z >> 27)) * 0x94D049BB133111EB
        return z ~ (z >> 31)
    end
    function r.below(n) return (r.next() >> 11) % n end
    return r
end

local function mean(xs)
    local s = 0.0
    for i = 1, #xs do s = s + xs[i] end
    return s / #xs
end

local function ci(control, treatment, seed, resamples)
    local rng = splitmix(seed)
    local diffs = {}
    local bc, bt = {}, {}
    for k = 1, resamples do
        for i = 1, #control do bc[i] = control[rng.below(#control) + 1] end
        for i = 1, #treatment do bt[i] = treatment[rng.below(#treatment) + 1] end
        diffs[k] = mean(bt) - mean(bc)
    end
    table.sort(diffs)
    local lo = (resamples * 25) // 1000
    local hi = (resamples * 975 + 999) // 1000 - 1
    return diffs[lo + 1], diffs[hi + 1]
end

local r0 = splitmix(0)
local a, b = r0.next(), r0.next()
arm("1 SPLITMIX seed 0 reference stream",
    a == 0xE220A8397B1DCDAF and b == 0x6E789E6AA1B965F4,
    string.format("%x %x", a, b))

local R = math.tointeger(f.resamples) or 10000
local lo, hi = ci(f.control, f.treatment, math.tointeger(f.seed), R)
arm("2 TWIN fixture CI equals the pinned bounds",
    math.abs(lo - f.ci_lo) < 1e-9 and math.abs(hi - f.ci_hi) < 1e-9,
    string.format("%.17g %.17g want %.17g %.17g", lo, hi, f.ci_lo, f.ci_hi))

local lo2, hi2 = ci(f.control, f.treatment, math.tointeger(f.seed), R)
local lo3, hi3 = ci(f.control, f.treatment, math.tointeger(f.seed) + 1, R)
arm("3 SEED deterministic per seed, different across seeds",
    lo2 == lo and hi2 == hi and (lo3 ~= lo or hi3 ~= hi),
    string.format("%.17g %.17g / %.17g %.17g", lo2, hi2, lo3, hi3))

local c100, t80 = {}, {}
for i = 1, 31 do c100[i] = 100.0 end
for i = 1, 33 do t80[i] = 80.0 end
local clo, chi = ci(c100, t80, 1, 2000)
arm("4 CONST constant arms give their exact difference", clo == -20.0 and chi == -20.0,
    string.format("%.17g %.17g", clo, chi))

local observed = mean(f.treatment) - mean(f.control)
arm("5 BRACKET the CI brackets the observed effect and excludes zero",
    f.ci_lo < observed and observed < f.ci_hi and f.ci_hi < 0,
    string.format("%.17g in [%.17g, %.17g]", observed, f.ci_lo, f.ci_hi))

local ROUTER = "images/default/opencode-router.mjs"
local src = fs.read(ROUTER) or ""
-- 2727-w6xp C.1: the one reader of the read-only tunings mount
-- (TILLANDSIAS_ROUTER_TUNINGS_DIR) is tuningDigest(); it calls no fs writer.
local s0 = src:find("function tuningDigest(", 1, true)
local s1 = s0 and src:find("\n}\n", s0, true)
local reader = (s0 and s1) and src:sub(s0, s1) or ""
local WRITERS = { "writeFile", "appendFile", "mkdir", "rmSync", "unlink", "rename", "openSync", "copyFile", "symlink" }
local wrote
for _, w in ipairs(WRITERS) do if reader:find(w, 1, true) then wrote = w end end
local _, env_uses = src:gsub("TILLANDSIAS_ROUTER_TUNINGS_DIR", "")
arm("6 NOWRITE the router names no durable tuning store path and its tunings reader writes nothing",
    #src > 0 and not src:find("tunings/", 1, true) and not src:find("router/verdicts", 1, true)
        and reader:find("TILLANDSIAS_ROUTER_TUNINGS_DIR", 1, true) ~= nil and not wrote,
    #src == 0 and (ROUTER .. " unreadable") or ("reader=" .. #reader .. " writer=" .. tostring(wrote)
        .. " env_uses=" .. env_uses))

if #failed > 0 then verdict.emit("violation:" .. NAME .. ":" .. #failed .. "-failed", 1) end
verdict.emit("ok:" .. NAME .. ":" .. passed .. " arms", 0)
