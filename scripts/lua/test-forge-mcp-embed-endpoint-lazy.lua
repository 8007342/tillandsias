#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2681-apqb, spec:expert-serve-grounded-pipeline
--
-- test-forge-mcp-embed-endpoint-lazy.lua — hybrid lane Y1, MCP half. The
-- forge-plan MCP resolves its embedding endpoint per call (resolve_embed_endpoint)
-- and its embed model from the index's .model (resolve_embed_model), instead of
-- reading TILLANDSIAS_EMBED_ENDPOINT once from its own launch environment.
--
-- Each scenario runs ONE real MCP process (images/default/config-overlay/mcp/
-- forge-plan.sh) fed JSON-RPC by a driver script, with:
--   a fake `curl` first on PATH: logs each probe URL, answers 0 for a URL on
--   host alive.invalid and 7 (connection refused) for anything else;
--   a fake plan binary as TILLANDSIAS_PLAN_BIN: answers `ask` by logging the
--   TILLANDSIAS_EMBED_ENDPOINT and TILLANDSIAS_EMBED_MODEL it was handed;
--   a fake index whose .model is `stub-embed-2681`, a name nothing else uses.
--
--   1 premise: the fake plan binary answered both calls (else every arm is vacuous)
--   2 the base refused at launch and answers by call 1: call 1 derives it
--   3 and is handed the index's .model, over the default the launch filled in
--   4 the base refuses again before call 2: call 2 is still handed it (cached)
--   5 a dead base: call 1 probes it and is handed no endpoint
--   6 a call inside the 2 s re-probe window does not re-derive
--   7 a call after the window derives again
--   8 TILLANDSIAS_EMBED_ENDPOINT configured and listing the index model: used,
--     nothing else probed (2749-mune: an endpoint must LIST the model; the stub
--     curl answers a /models body naming stub-embed-2681)
--
-- Mutants watched red on yoga 2026-12-07: the cached-success branch removed
-- fails arm 4; the per-call derivation removed fails arms 2, 4, 5 and 7.
--
-- Verdict: ok:forge-mcp-embed-endpoint-lazy:<n> arms | violation:...:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("forge-mcp-embed-endpoint-lazy")
local ROOT, SH = fixture.repo_root(), fixture.posix_shell()
local MCP = ROOT .. "/images/default/config-overlay/mcp/forge-plan.sh"
if not fixture.which("bash") then T:skip("no-bash") end
if not fixture.which("jq") then T:skip("no-jq", "forge-plan.sh's spec_answer dispatch reads its arguments with jq") end

local W = T:scratch("w")
local A = W.abs
for _, d in ipairs({ "/bin", "/idx", "/idx/h1" }) do fs.mkdir(W.rel .. d) end
fs.write(W.rel .. "/bin/curl", table.concat({
    "#!/bin/sh",
    "for a in \"$@\"; do case \"$a\" in http*) printf '%s\\n' \"$a\" >> '" .. A .. "/curl.log';; esac; done",
    "[ -e '" .. A .. "/alive-down' ] && exit 7",
    -- 2749-mune: an endpoint counts only when its /models LISTS the index model.
    "for a in \"$@\"; do case \"$a\" in http://alive.invalid/*|http://configured.invalid/*) printf '%s\\n' '{\"data\":[{\"id\":\"stub-embed-2681\"}]}'; exit 0;; esac; done",
    "exit 7", "" }, "\n"))
fs.write(W.rel .. "/bin/plan", table.concat({
    "#!/bin/sh",
    "case \"$1\" in",
    "  capabilities) printf '%s\\n' ask spec-retrieve spec-envelope capabilities ;;",
    "  ask) printf 'ask endpoint=%s model=%s idx=%s\\n' \"${TILLANDSIAS_EMBED_ENDPOINT:-<unset>}\" \"${TILLANDSIAS_EMBED_MODEL:-<unset>}\" \"${FORGE_SPEC_INDEX_ROOT:-<unset>}\" >> '" .. A .. "/plan.log'",
    "       printf '%s\\n' '{\"answer\":\"stub\",\"citations\":[],\"freshness\":{\"source_commit\":\"x\",\"indexed_at\":\"x\"},\"confidence\":\"unsupported\"}' ;;",
    "esac", "exit 0", "" }, "\n"))
T:run{ "chmod", "+x", A .. "/bin/curl", A .. "/bin/plan" }
fs.write(W.rel .. "/idx/current", "h1\n")
fs.write(W.rel .. "/idx/h1/.model", "stub-embed-2681\n")

-- One call takes over 2 s on native Windows, so its window is longer.
local WINDOW = fixture.posix_shell() == "bash" and 2 or 10

-- One MCP process; `calls` is a list of { sleep_before_s, question, shell_before }.
-- Before each request the driver appends `--- call <n>` to the curl log, so an
-- arm judges only the probes that call made (the server also probes at launch).
local function scenario(tag, calls, extra)
    for _, f in ipairs({ "curl.log", "plan.log", "cache-" .. tag, "alive-down" }) do T:run{ "rm", "-f", A .. "/" .. f } end
    local lines = {
        "#!/bin/sh",
        "unset TILLANDSIAS_EMBED_ENDPOINT TILLANDSIAS_EMBED_MODEL TILLANDSIAS_HOST_KIND OLLAMA_HOST TILLANDSIAS_LEMONADE_TRANSPORT TILLANDSIAS_LEMONADE_URL",
        "export PATH=\"$(cd '" .. A .. "/bin' && pwd):$PATH\"",
        "export TILLANDSIAS_PLAN_BIN='" .. A .. "/bin/plan'",
        "export FORGE_SPEC_INDEX_ROOT='" .. A .. "/idx' TILLANDSIAS_SPEC_INDEX_NO_PODMAN=1",
        "export TILLANDSIAS_INFERENCE_ENDPOINT='http://alive.invalid'",
        "export FP_EMBED_REPROBE_SECS=" .. WINDOW .. " FP_EMBED_CACHE='" .. A .. "/cache-" .. tag .. "'",
        extra or "",
        -- Wait for the answer itself: how long the server takes differs by host.
        "answered() { i=0; while ! grep -q \"\\\"id\\\":$1[,}]\" '" .. A .. "/out-" .. tag .. "' 2>/dev/null && [ $i -lt 300 ]; do sleep 0.1; i=$((i + 1)); done; }",
        ": > '" .. A .. "/out-" .. tag .. "'",
        "{",
        "  printf '%s\\n' '{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2024-11-05\",\"capabilities\":{},\"clientInfo\":{\"name\":\"t\",\"version\":\"0\"}}}'",
        "  answered 1",
    }
    for i, c in ipairs(calls) do
        if c[1] > 0 then lines[#lines + 1] = "  sleep " .. c[1] end
        if c[3] then lines[#lines + 1] = "  " .. c[3] end
        lines[#lines + 1] = "  printf -- '--- call " .. i .. "\\n' >> '" .. A .. "/curl.log'"
        lines[#lines + 1] = "  printf '%s\\n' '{\"jsonrpc\":\"2.0\",\"id\":" .. (i + 1)
            .. ",\"method\":\"tools/call\",\"params\":{\"name\":\"spec_answer\",\"arguments\":{\"question\":\"" .. c[2] .. "\"}}}'"
        lines[#lines + 1] = "  answered " .. (i + 1)
    end
    lines[#lines + 1] = "} | bash '" .. MCP .. "' >> '" .. A .. "/out-" .. tag .. "' 2>/dev/null"
    lines[#lines + 1] = ""
    fs.write(W.rel .. "/drive-" .. tag .. ".sh", table.concat(lines, "\n"))
    T:run{ SH, A .. "/drive-" .. tag .. ".sh", cwd = ROOT, timeout_ms = 120000 }
    local function lines_of(f)
        if not fs.exists(W.rel .. "/" .. f) then return {} end
        return text.lines(fs.read(W.rel .. "/" .. f))
    end
    -- probes[i] = the probe URLs logged after `--- call i` and before the next marker
    local probes, cur = {}, nil
    for _, l in ipairs(lines_of("curl.log")) do
        local n = l:match("^%-%-%- call (%d+)$")
        if n then cur = tonumber(n); probes[cur] = {} elseif cur then table.insert(probes[cur], l) end
    end
    for i = 1, #calls do probes[i] = probes[i] or {} end
    return probes, lines_of("plan.log")
end
local function count(t, needle)
    local n = 0
    for _, l in ipairs(t or {}) do if l:find(needle, 1, true) then n = n + 1 end end
    return n
end
local function show(t) return table.concat(t or {}, " | ") end

-- The base REFUSES while the server launches (so the launch-time derivation in
-- lib-dev-env.sh finds nothing), comes up before call 1, and refuses again
-- before call 2: a call that re-derived instead of using the cache would then
-- be handed nothing. Started up, the launch derivation would export it and no
-- arm here would reach the lazy path (a mutant removing it survived that way).
local probes, asks = scenario("up", { { 0, "first", "rm -f '" .. A .. "/alive-down'" }, { 0, "second", "touch '" .. A .. "/alive-down'" } },
    "touch '" .. A .. "/alive-down'")
T:arm("1 premise: the fake plan binary answered both calls", #asks == 2, show(asks))
T:arm("2 unset at launch: the call derives the base and is handed it",
    count(probes[1], "alive.invalid/v1/models") >= 1 and (asks[1] or ""):find("endpoint=http://alive.invalid/v1", 1, true) ~= nil,
    show(probes[1]) .. " / " .. (asks[1] or ""))
T:arm("3 and the index's .model, over the default the launch filled in",
    (asks[1] or ""):find("model=stub-embed-2681", 1, true) ~= nil, asks[1] or "")
T:arm("4 a success is cached: with the base now refusing, call 2 is still handed it",
    (asks[2] or ""):find("endpoint=http://alive.invalid/v1", 1, true) ~= nil, asks[2] or "")

-- Dead base.
probes, asks = scenario("down", { { 0, "first" }, { 0, "inside the window" }, { WINDOW, "after the window" } },
    "export TILLANDSIAS_INFERENCE_ENDPOINT='http://dead.invalid'")
T:arm("5 dead: call 1 probes it and is handed no endpoint",
    count(probes[1], "dead.invalid/v1/models") >= 1 and (asks[1] or ""):find("endpoint=<unset>", 1, true) ~= nil,
    show(probes[1]) .. " / " .. (asks[1] or ""))
T:arm("6 a call inside the window does not re-derive",
    count(probes[2], "dead.invalid/v1/models") == 0, show(probes[2]))
T:arm("7 a call after the window derives again",
    count(probes[3], "dead.invalid/v1/models") >= 1, show(probes[3]))

-- Configured.
probes, asks = scenario("set", { { 0, "configured" } }, "export TILLANDSIAS_EMBED_ENDPOINT=http://configured.invalid/v1")
T:arm("8 configured: TILLANDSIAS_EMBED_ENDPOINT that lists the model wins and nothing else is probed",
    count(probes[1], "alive.invalid") == 0 and (asks[1] or ""):find("endpoint=http://configured.invalid/v1", 1, true) ~= nil,
    show(probes[1]) .. " / " .. (asks[1] or ""))
T:finish{}
