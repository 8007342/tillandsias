#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH HOME XDG_CACHE_HOME TILLANDSIAS_EMBED_ENDPOINT TILLANDSIAS_EMBED_MODEL TILLANDSIAS_SPEC_INDEX_DIR FORGE_SPEC_INDEX_DIR FORGE_SPEC_INDEX_ROOT
-- @trace order:2677-iicq, order:927-2q4w, spec:expert-serve-grounded-pipeline
--
-- test-experts-retrieve-warm-subsecond.lua — hybrid lane Y2, LIVE half. A cloud
-- agent asks expert-serve's `retrieve` model for scored excerpts; with a warm
-- index on a CPU-only host every answer comes back in under a second, because
-- retrieve never makes a chat call. Measured on yoga 2026-12-07 before this
-- mode: a grounded `code` answer took 3.04 s for a new question, ~3 s of it a
-- synthesis attempt that cannot fit the 927-2q4w budget.
--
-- The HERMETIC half (shape, zero chat calls, typed unsupported: with scores,
-- excerpt budget) is the crate's unit tests; this half needs a real index and a
-- real embedding endpoint, and SKIPS by name when either is absent.
--
--   1 premise: the CLI answers this host with a `retrieved` envelope
--   2 a fresh expert-serve answers GET /v1/models and lists `retrieve`
--   3 three warm `retrieve` questions each answer in under 1000 ms
--   4 each warm answer is a retrieve envelope (confidence + scored results)
--
-- Verdict: ok:experts-retrieve-warm-subsecond:<n> arms | violation:...:<n>-failed
--        | skip:...:<reason> | refused:...:no-plan-binary

local fixture = require "common.fixture"
local T = fixture.new("experts-retrieve-warm-subsecond")
local ROOT, PLAN, SH = fixture.repo_root(), fixture.plan_binary(), fixture.posix_shell()
if PLAN == "" then T:refuse("no-plan-binary", "cargo build --release -p tillandsias-plan") end
local EMBED = env.get("TILLANDSIAS_EMBED_ENDPOINT")
if EMBED == nil or EMBED == "" then T:skip("no-embed-endpoint", "TILLANDSIAS_EMBED_ENDPOINT is unset on this host") end
if not fixture.which("curl") then T:skip("no-curl") end

local E = { PATH = env.get("PATH"), HOME = env.get("HOME"), TILLANDSIAS_EMBED_ENDPOINT = EMBED }
for _, k in ipairs({ "XDG_CACHE_HOME", "TILLANDSIAS_EMBED_MODEL", "TILLANDSIAS_SPEC_INDEX_DIR", "FORGE_SPEC_INDEX_DIR", "FORGE_SPEC_INDEX_ROOT" }) do
    local v = env.get(k)
    if v then E[k] = v end
end
local function has(s, n) return (s or ""):find(n, 1, true) ~= nil end

-- 1 premise: an index and an endpoint that answer. Anything else is a skip,
-- named, never a pass.
local pre = T:run{ PLAN, "experts-retrieve", "--root", ROOT, "--", "where does expert-serve bind its listener", cwd = ROOT, env = E, timeout_ms = 120000 }
if not has(pre.stdout, '"confidence":"retrieved"') then
    T:skip("no-live-index", "experts-retrieve did not retrieve here: " .. (pre.stdout or ""):sub(1, 200))
end
T:arm("1 premise: experts-retrieve answers this host with a retrieved envelope", true)

-- 2 a fresh server on a private port; stdin held open by a bounded sleep so it
-- outlives the spawn and ends on its own if this fixture dies.
local PORT = "11496"
local W = T:scratch("serve")
fs.write(W.rel .. "/serve.sh", "sleep 90 | exec '" .. PLAN .. "' expert-serve --port " .. PORT .. " --root '" .. ROOT .. "'\n")
local h = proc.spawn{ argv = { SH, W.abs .. "/serve.sh" }, cwd = ROOT, env = E, timeout_ms = 120000 }
local URL = "http://127.0.0.1:" .. PORT
local up, models = false, ""
for _ = 1, 40 do
    local r = T:run{ "curl", "-fsS", "--max-time", "1", URL .. "/v1/models", env = E }
    if r.code == 0 then up, models = true, r.stdout or ""; break end
    T:run{ "sleep", "0.25" }
end
T:arm("2 a fresh expert-serve answers /v1/models and lists retrieve", up and has(models, '"id":"retrieve"'), models:sub(1, 200))

local function ask(q)
    local body = '{"model":"retrieve","messages":[{"role":"user","content":"' .. q .. '"}]}'
    local t0 = time.now_ms()
    local r = T:run{ "curl", "-fsS", "--max-time", "60", "-X", "POST", "-H", "Content-Type: application/json",
        "-d", body, URL .. "/v1/chat/completions", env = E }
    return time.now_ms() - t0, r.stdout or ""
end
ask("warm the index and the embedder")  -- cold: index load + model warm-up, not measured

-- 3 and 4: distinct questions, so the answer cache cannot serve them.
for i, q in ipairs({
    "how does the selector drop packets held on a sibling branch",
    "what is the refusal floor for the nomic embedder",
    "where does the checkout lock record its holder pid",
}) do
    local ms, out = ask(q)
    T:arm("3." .. i .. " warm retrieve answers in under 1000 ms (" .. ms .. " ms)", ms < 1000, ms .. " ms")
    T:arm("4." .. i .. " and it is a retrieve envelope with scored results",
        has(out, "tillandsias_retrieve") and has(out, '"score"') and has(out, "confidence"), out:sub(1, 200))
end
h:kill()
T:finish{}
