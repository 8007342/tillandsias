#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2889-t2mk, spec:forge-environment-discoverability
--
-- test-no-index-refusal-names-remedy.lua — macuahuitl's 2026-12-16 Local
-- Experts trial got `unsupported: no usable index` on a dev host and had to
-- find scripts/dev-host-experts.sh --enable by hand. The refusal now names
-- the remedy for the kind of host asking.
--
--   1 HOST   experts-retrieve with no index reachable names
--            "scripts/dev-host-experts.sh --enable && scripts/spec-index-ensure.sh"
--   2 FORGE  the same with TILLANDSIAS_HOST_KIND=forge names a forge relaunch
--   3 PARITY forge-plan.sh's spec_answer refusal carries both remedies
--            byte-identical to the binary's
--
-- "No index reachable": HOME and XDG_CACHE_HOME in a scratch dir, the podman
-- rung off (TILLANDSIAS_SPEC_INDEX_NO_PODMAN=1), the explicit dirs unset, and
-- the repo-relative rung pinned to a scratch checkout (TILLANDSIAS_SPEC_INDEX_CHECKOUT;
-- the scratch root sits inside this repo, whose .cache would otherwise answer).
--
-- Verdict: ok:no-index-refusal-names-remedy:<n> arms | violation:...

local fixture = require "common.fixture"
local T = fixture.new("no-index-refusal-names-remedy")
local ROOT = fixture.repo_root()
local PB = fixture.plan_binary()
if PB == "" then T:skip("no-plan-binary") end

local d = T:scratch("nohome")
local function ask(kind)
    local r = T:run{ PB, "experts-retrieve", "--root", d.abs, "--", "where is anything", cwd = d.abs, timeout_ms = 60000,
        env_unset = { "TILLANDSIAS_SPEC_INDEX_DIR", "FORGE_SPEC_INDEX_DIR", "FORGE_SPEC_INDEX_ROOT", "TILLANDSIAS_EMBED_ENDPOINT", "TILLANDSIAS_PLAN_INDEX" },
        env = { HOME = d.abs, XDG_CACHE_HOME = d.abs .. "/cache", TILLANDSIAS_SPEC_INDEX_NO_PODMAN = "1",
            TILLANDSIAS_SPEC_INDEX_CHECKOUT = d.abs, TILLANDSIAS_HOST_KIND = kind } }
    local ok, v = pcall(json.parse, r.stdout or "")
    return ok and type(v) == "table" and v.answer or (r.stdout or "")
end
local function remedy(a) return a:match("— (remedy: .*)$") or "" end

-- 1
local host = ask("")
T:arm("1 HOST names dev-host-experts.sh --enable && spec-index-ensure.sh",
    host:find("^unsupported: no rung") ~= nil
        and host:find("scripts/dev-host-experts.sh --enable && scripts/spec-index-ensure.sh", 1, true) ~= nil,
    "answer=" .. host)

-- 2
local forge = ask("forge")
T:arm("2 FORGE names a forge relaunch", forge:find("remedy: relaunch the forge", 1, true) ~= nil, "answer=" .. forge)

-- 3
local sh = fs.read("images/default/config-overlay/mcp/forge-plan.sh")
local rh, rf = remedy(host), remedy(forge)
T:arm("3 PARITY forge-plan.sh carries both remedies verbatim",
    rh ~= "" and rf ~= "" and sh:find('"' .. rh .. '"', 1, true) ~= nil and sh:find('"' .. rf .. '"', 1, true) ~= nil,
    "host_remedy=" .. rh .. " forge_remedy=" .. rf)

T:finish()
