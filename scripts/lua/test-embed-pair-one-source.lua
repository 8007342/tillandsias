#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2749-mune, spec:expert-serve-grounded-pipeline
-- @env TILLANDSIAS_LIFECYCLE_LOG
--
-- test-embed-pair-one-source.lua — ONE source names the embedding endpoint AND
-- model for every consumer (lib-embed-endpoint.sh resolve_embed_pair).
--
-- MEASURED live on macuahuitl, forge v56.12.9.1 (Local Models/OpenCode): the
-- startup capability line said embed_endpoint=unset while expert-serve was
-- correctly wired to inference:13305/api/v1 with Qwen3-Embedding-4B-GGUF (the
-- index's .model); resolve_embed_endpoint derived the ollama inference:11434, a
-- different backend; and the forge-plan MCP carried nomic-embed-text, which
-- Lemonade answered "Model not found ... 404 POST /api/v1/embeddings".
--
-- No network and no IP literals: a stub `curl` first on PATH answers
-- GET http://<name>/.../models with the body in models/<name> (exit 0) and
-- refuses (exit 7) any name without one. Names end in .invalid.
--
--   1 capability line, Lemonade wired + index model listed there: reachable,
--     embed_model is the index's model (was: unset)
--   2 capability line, nothing answers: unreachable with a remedy, never unset
--   3 MCP, index present, an INHERITED ollama endpoint that does not list the
--     index model: the plan binary is handed the Lemonade endpoint that does
--   4 MCP, no index, inherited Lemonade endpoint + nomic-embed-text: the model
--     handed over is one the endpoint lists, never nomic (negative control:
--     the stub lists nomic nowhere on Lemonade)
--   5 MCP, no index, ollama only: endpoint and model from the same backend
--   6 MCP, nothing serves the index model: no endpoint is paired with it
--   13 (below, after 6) experts_retrieve with the same inherited ollama pair as 3:
--     the binary is handed the Lemonade pair (it got Lemonade's model name with
--     ollama's endpoint, a 404, because an endpoint was already set)
--   14 experts_retrieve, nothing serves the index model: a typed refusal, and
--     the binary is never run
--   7 (2764-kezp) a VM guest's typed reason, nothing answering: each of
--     relay-off / lemonade-not-running / lemonade-not-installed gives
--     unreachable:embed-pair:host-lemonade-<reason> and its own host remedy,
--     never the ollama remedy (three arms)
--   8 negative control: the reason unset (a Linux host) leaves the verdict
--     and the ollama remedy byte-identical to before
--   9 (2764-kezp) a Lemonade that lists no "embeddings"-labelled model:
--     model-not-served with host-lemonade-embedder-not-pulled and a pull remedy
--  10 negative control: a Lemonade listing a DIFFERENT embedder keeps the
--     plain model-not-served verdict and remedy
--
-- Verdict: ok:embed-pair-one-source:<n> arms | violation:embed-pair-one-source:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("embed-pair-one-source")
local ROOT, SH = fixture.repo_root(), fixture.posix_shell()
local CAPLIB = ROOT .. "/images/default/lib-expert-capability.sh"
local MCP = ROOT .. "/images/default/config-overlay/mcp/forge-plan.sh"
if not fixture.which("bash") then T:skip("no-bash") end

local W = T:scratch("w")
local A = W.abs
for _, d in ipairs({ "/bin", "/models", "/idx", "/idx/h1", "/noidx" }) do fs.mkdir(W.rel .. d) end
fs.write(W.rel .. "/bin/curl", table.concat({
    "#!/bin/sh",
    "url=''",
    "for a in \"$@\"; do case \"$a\" in http*) url=\"$a\";; esac; done",
    "printf '%s\\n' \"$url\" >> '" .. A .. "/curl.log'",
    "host=${url#http://}; host=${host%%/*}; host=${host%%:*}",
    "case \"$url\" in */models) [ -r '" .. A .. "/models/'\"$host\" ] && { cat '" .. A .. "/models/'\"$host\"; exit 0; } ;; esac",
    "exit 7", "" }, "\n"))
fs.write(W.rel .. "/bin/plan", table.concat({
    "#!/bin/sh",
    "case \"$1\" in",
    "  capabilities) printf '%s\\n' ask spec-retrieve spec-envelope capabilities experts-retrieve ;;",
    "  ask) printf 'ask endpoint=%s model=%s\\n' \"${TILLANDSIAS_EMBED_ENDPOINT:-<unset>}\" \"${TILLANDSIAS_EMBED_MODEL:-<unset>}\" >> '" .. A .. "/plan.log'",
    "       printf '%s\\n' '{\"answer\":\"stub\",\"citations\":[],\"freshness\":{\"source_commit\":\"x\",\"indexed_at\":\"x\"},\"confidence\":\"unsupported\"}' ;;",
    -- experts_retrieve's arguments are read with the plan binary's own json verb.
    "  json) exec '" .. (fixture.plan_binary():gsub("\\", "/")) .. "' \"$@\" ;;",
    "  experts-retrieve) printf 'retrieve endpoint=%s model=%s\\n' \"${TILLANDSIAS_EMBED_ENDPOINT:-<unset>}\" \"${TILLANDSIAS_EMBED_MODEL:-<unset>}\" >> '" .. A .. "/plan.log'",
    "       printf '%s\\n' '{\"answer\":\"stub\",\"citations\":[],\"confidence\":\"grounded\"}' ;;",
    "esac", "exit 0", "" }, "\n"))
T:run{ "chmod", "+x", A .. "/bin/curl", A .. "/bin/plan" }
fs.write(W.rel .. "/idx/current", "h1\n")
fs.write(W.rel .. "/idx/h1/.model", "Qwen3-Embedding-4B-GGUF\n")

local LEMONADE = "http://lemonade.invalid/api/v1"
local OLLAMA_V1 = "http://ollama.invalid/v1"
local function models(host, ids)
    local path = W.rel .. "/models/" .. host
    if not ids then T:run{ "rm", "-f", A .. "/models/" .. host }; return end
    local parts = {}
    for _, id in ipairs(ids) do parts[#parts + 1] = '{"id":"' .. id .. '","object":"model"}' end
    fs.write(path, '{"object":"list","data":[' .. table.concat(parts, ",") .. "]}\n")
end

-- Env common to every scenario: no inherited embed/lemonade/ollama state, the
-- ollama-shaped default pinned to a name, the index resolved without podman.
local BASE = {
    "unset TILLANDSIAS_EMBED_ENDPOINT TILLANDSIAS_EMBED_MODEL TILLANDSIAS_EMBED_ENDPOINT_VERDICT OLLAMA_HOST",
    "unset TILLANDSIAS_LEMONADE_TRANSPORT TILLANDSIAS_LEMONADE_URL TILLANDSIAS_LEMONADE_UNAVAILABLE TILLANDSIAS_EMBED_ON_DISK TILLANDSIAS_HOST_OS TILLANDSIAS_PLAN_BIN",
    "unset OPENCODE_ROUTER_HOST_PROFILE TILLANDSIAS_INFERENCE_TIER FORGE_SPEC_INDEX_DIR",
    "export PATH=\"$(cd '" .. A .. "/bin' && pwd):$PATH\"",
    "export TILLANDSIAS_HOST_KIND=forge TILLANDSIAS_INFERENCE_ENDPOINT=http://ollama.invalid",
    "export TILLANDSIAS_SPEC_INDEX_NO_PODMAN=1 TILLANDSIAS_ROLE_MAP_FILE='" .. A .. "/no-role-map.json'",
    "export TILLANDSIAS_LIFECYCLE_LOG='" .. A .. "/lifecycle.log'",
}

local function capability(tag, extra)
    T:run{ "rm", "-f", A .. "/curl.log" }
    local lines = { "#!/usr/bin/env bash" }
    for _, l in ipairs(BASE) do lines[#lines + 1] = l end
    for _, l in ipairs(extra) do lines[#lines + 1] = l end
    lines[#lines + 1] = ". '" .. CAPLIB .. "'"
    lines[#lines + 1] = "tillandsias_expert_capability '' '' 2>/dev/null"
    lines[#lines + 1] = "printf '%s\\n' \"$TILLANDSIAS_EXPERT_CAPABILITY_LINE\""
    fs.write(W.rel .. "/cap-" .. tag .. ".sh", table.concat(lines, "\n") .. "\n")
    local r = T:run{ SH, A .. "/cap-" .. tag .. ".sh", cwd = ROOT, timeout_ms = 60000 }
    return " " .. (r.stdout or ""):gsub("\n", " ") .. " "
end

-- 1 Lemonade wired (the inference image's lemond) and serving the index model;
-- the ollama-shaped default answers too, with only nomic.
models("lemonade.invalid", { "Qwen3-Embedding-4B-GGUF" })
models("ollama.invalid", { "nomic-embed-text:latest" })
local line = capability("reachable", {
    "export TILLANDSIAS_LEMONADE_URL=" .. LEMONADE,
    "export FORGE_SPEC_INDEX_ROOT='" .. A .. "/idx'",
})
T:arm("1 capability line: reachable, and the index's model",
    line:find(" embed_endpoint=reachable ", 1, true) ~= nil
        and line:find(" embed_model=Qwen3-Embedding-4B-GGUF ", 1, true) ~= nil, line)

-- 2 nothing answers at all.
models("lemonade.invalid", nil)
models("ollama.invalid", nil)
line = capability("down", {
    "export TILLANDSIAS_LEMONADE_URL=" .. LEMONADE,
    "export FORGE_SPEC_INDEX_ROOT='" .. A .. "/noidx'",
})
T:arm("2 capability line: a down endpoint is unreachable with a remedy, never unset",
    line:find(" embed_endpoint=unreachable ", 1, true) ~= nil
        and line:find(" embed_remedy=", 1, true) ~= nil
        and line:find("embed_endpoint=unset", 1, true) == nil, line)

-- The MCP half: one real forge-plan.sh process fed one spec_answer call.
local function mcp(tag, extra, tool)
    if not fixture.which("jq") then return nil end
    for _, f in ipairs({ "curl.log", "plan.log", "mcp.out", "cache-" .. tag }) do T:run{ "rm", "-f", A .. "/" .. f } end
    local lines = { "#!/bin/sh" }
    for _, l in ipairs(BASE) do lines[#lines + 1] = l end
    lines[#lines + 1] = "export TILLANDSIAS_PLAN_BIN='" .. A .. "/bin/plan'"
    lines[#lines + 1] = "export FP_EMBED_CACHE='" .. A .. "/cache-" .. tag .. "'"
    for _, l in ipairs(extra) do lines[#lines + 1] = l end
    lines[#lines + 1] = "{"
    lines[#lines + 1] = "  printf '%s\\n' '{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2024-11-05\",\"capabilities\":{},\"clientInfo\":{\"name\":\"t\",\"version\":\"0\"}}}'"
    lines[#lines + 1] = "  sleep 1"
    lines[#lines + 1] = "  printf '%s\\n' '{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"" .. (tool or "spec_answer") .. "\",\"arguments\":{\"question\":\"which model\"}}}'"
    lines[#lines + 1] = "  sleep 1"
    lines[#lines + 1] = "} | bash '" .. MCP .. "' >'" .. A .. "/mcp.out' 2>/dev/null"
    fs.write(W.rel .. "/mcp-" .. tag .. ".sh", table.concat(lines, "\n") .. "\n")
    T:run{ SH, A .. "/mcp-" .. tag .. ".sh", cwd = ROOT, timeout_ms = 120000 }
    if not fs.exists(W.rel .. "/plan.log") then return "" end
    return fs.read(W.rel .. "/plan.log")
end

if not fixture.which("jq") then
    out.line("note: MCP arms 3-6 need jq: forge-plan.sh's spec_answer dispatch reads its arguments with it")
else
    -- 3 inherited ollama endpoint (what the cold launch derived) + an index built on Lemonade.
    models("lemonade.invalid", { "Qwen3-Embedding-4B-GGUF" })
    models("ollama.invalid", { "nomic-embed-text:latest" })
    local log = mcp("index", {
        "export TILLANDSIAS_EMBED_ENDPOINT=" .. OLLAMA_V1,
        "export TILLANDSIAS_EMBED_MODEL=nomic-embed-text",
        "export TILLANDSIAS_LEMONADE_URL=" .. LEMONADE,
        "export FORGE_SPEC_INDEX_ROOT='" .. A .. "/idx'",
    })
    T:arm("3 MCP: the index model goes to the endpoint that lists it",
        log:find("ask endpoint=" .. LEMONADE .. " model=Qwen3-Embedding-4B-GGUF", 1, true) ~= nil, log)

    -- 4 no index; inherited Lemonade endpoint and the ollama default name.
    models("lemonade.invalid", { "Qwen3-Embedding-0.6B-GGUF" })
    log = mcp("nomic", {
        "export TILLANDSIAS_EMBED_ENDPOINT=" .. LEMONADE,
        "export TILLANDSIAS_EMBED_MODEL=nomic-embed-text",
        "export TILLANDSIAS_LEMONADE_URL=" .. LEMONADE,
        "export FORGE_SPEC_INDEX_ROOT='" .. A .. "/noidx'",
    })
    T:arm("4 MCP: never nomic-embed-text to Lemonade; a model the endpoint lists",
        log:find("nomic", 1, true) == nil
            and log:find("ask endpoint=" .. LEMONADE .. " model=Qwen3-Embedding-0.6B-GGUF", 1, true) ~= nil, log)

    -- 5 no index, no Lemonade: ollama endpoint with the ollama name.
    models("lemonade.invalid", nil)
    models("ollama.invalid", { "nomic-embed-text:latest" })
    log = mcp("ollama", { "export FORGE_SPEC_INDEX_ROOT='" .. A .. "/noidx'" })
    T:arm("5 MCP, no index: endpoint and model from the same backend",
        log:find("ask endpoint=" .. OLLAMA_V1 .. " model=nomic-embed-text", 1, true) ~= nil, log)

    -- 6 the index model is served nowhere.
    log = mcp("unserved", {
        "export TILLANDSIAS_EMBED_ENDPOINT=" .. OLLAMA_V1,
        "export FORGE_SPEC_INDEX_ROOT='" .. A .. "/idx'",
    })
    T:arm("6 MCP: no endpoint is paired with a model it does not serve",
        log:find("endpoint=" .. OLLAMA_V1 .. " model=Qwen3-Embedding-4B-GGUF", 1, true) == nil, log)

    -- 13, 14: experts_retrieve in a forge whose launch already exported an endpoint.
    models("lemonade.invalid", { "Qwen3-Embedding-4B-GGUF" })
    local INHERITED = {
        "export TILLANDSIAS_EMBED_ENDPOINT=" .. OLLAMA_V1,
        "export TILLANDSIAS_EMBED_MODEL=Qwen3-Embedding-4B-GGUF",
        "export TILLANDSIAS_LEMONADE_URL=" .. LEMONADE,
        "export FORGE_SPEC_INDEX_ROOT='" .. A .. "/idx'",
    }
    log = mcp("retrieve", INHERITED, "experts_retrieve")
    T:arm("13 experts_retrieve: an inherited endpoint is paired with the index model like spec_answer's",
        log == "retrieve endpoint=" .. LEMONADE .. " model=Qwen3-Embedding-4B-GGUF\n", log)
    models("lemonade.invalid", nil)
    log = mcp("retrieve-unserved", INHERITED, "experts_retrieve")
    local said = fs.read(W.rel .. "/mcp.out") or ""
    T:arm("14 experts_retrieve: nothing serves the index model, so it refuses by name and runs nothing",
        log == "" and said:find("no embedding pair for the index model Qwen3-Embedding-4B-GGUF", 1, true) ~= nil,
        log .. said)
end

-- 7, 8: resolve_embed_pair directly, nothing answering anywhere.
local LIB = ROOT .. "/images/default/lib-embed-endpoint.sh"
local function pair(tag, extra)
    local lines = { "#!/usr/bin/env bash" }
    for _, l in ipairs(BASE) do lines[#lines + 1] = l end
    for _, l in ipairs(extra) do lines[#lines + 1] = l end
    lines[#lines + 1] = ": "
    lines[#lines + 1] = ". '" .. LIB .. "'"
    lines[#lines + 1] = "resolve_embed_pair '' >/dev/null 2>&1"
    lines[#lines + 1] = "printf 'verdict=%s remedy=%s\\n' \"$TILLANDSIAS_EMBED_ENDPOINT_VERDICT\" \"$TILLANDSIAS_EMBED_REMEDY\""
    fs.write(W.rel .. "/pair-" .. tag .. ".sh", table.concat(lines, "\n") .. "\n")
    local r = T:run{ SH, A .. "/pair-" .. tag .. ".sh", cwd = ROOT, timeout_ms = 60000 }
    return text.trim(r.stdout or "")
end
models("lemonade.invalid", nil)
models("ollama.invalid", nil)
local OLLAMA_REMEDY = "start-the-inference-service-or-set-TILLANDSIAS_EMBED_ENDPOINT"
for _, c in ipairs{
    { "relay-off", "TILLANDSIAS_LEMONADE_RELAY=1" },
    { "lemonade-not-running", "start-lemonade-server-on-the-host" },
    { "lemonade-not-installed", "install-lemonade-server-on-the-host" },
} do
    local out = pair(c[1], { "export TILLANDSIAS_LEMONADE_UNAVAILABLE=" .. c[1] })
    T:arm("7 " .. c[1] .. ": a typed host reason and its own remedy, not the ollama one",
        out:find("verdict=unreachable:embed-pair:host-lemonade-" .. c[1] .. ":", 1, true) ~= nil
            and out:find(c[2], 1, true) ~= nil
            and out:find(OLLAMA_REMEDY, 1, true) == nil, out)
end
local out = pair("linux", { "unset TILLANDSIAS_LEMONADE_UNAVAILABLE" })
T:arm("8 negative control: no reason set, the verdict and remedy are unchanged",
    out == "verdict=unreachable:embed-pair:" .. OLLAMA_V1 .. "=unreachable remedy=" .. OLLAMA_REMEDY, out)
-- 9, 10: Lemonade answers, but its /models lacks the wanted model.
local function lemon(host, entries)
    local parts = {}
    for _, e in ipairs(entries) do
        parts[#parts + 1] = '{"id":"' .. e[1] .. '","labels":["' .. e[2] .. '"]}'
    end
    fs.write(W.rel .. "/models/" .. host, '{"object":"list","data":[' .. table.concat(parts, ",") .. "]}\n")
end
lemon("lemonade.invalid", { { "Bonsai-8B-gguf", "chat" }, { "Whisper-Tiny", "audio" } })
models("ollama.invalid", nil)
local LEM = { "export TILLANDSIAS_LEMONADE_URL=" .. LEMONADE, "export FORGE_SPEC_INDEX_ROOT='" .. A .. "/noidx'" }
local np = pair("no-embedder", LEM)
T:arm("9 a Lemonade with no embedder pulled says so, with a pull remedy",
    np:find("verdict=model-not-served:embed-pair:host-lemonade-embedder-not-pulled:", 1, true) ~= nil
        and np:find("remedy=pull-an-embedding-model-into-host-lemonade", 1, true) ~= nil, np)
lemon("lemonade.invalid", { { "Bonsai-8B-gguf", "chat" }, { "nomic-embed-text-v1-GGUF", "embeddings" } })
local other = pair("other-embedder", LEM)
T:arm("10 negative control: a different embedder keeps the plain model-not-served",
    other:find("verdict=model-not-served:embed-pair:", 1, true) ~= nil
        and other:find("embedder-not-pulled", 1, true) == nil
        and other:find("remedy=load-the-index-model-on-the-inference-service-or-rebuild-the-spec-index", 1, true) ~= nil, other)
-- 11, 12 (2809-hhbn): the host found the embedder already on disk; Lemonade lists none.
lemon("lemonade.invalid", { { "Bonsai-8B-gguf", "chat" } })
local P = "/Users/u/.cache/huggingface/hub/models--Qwen--Qwen3-Embedding-0.6B-GGUF/snapshots/s/Qwen3-Embedding-0.6B-Q8_0.gguf"
local LEMD = { LEM[1], LEM[2], "export TILLANDSIAS_EMBED_ON_DISK=hf-cache:Qwen3-Embedding-0.6B-GGUF:" .. P }
local od = pair("on-disk", LEMD)
T:arm("11 an embedder the host has on disk gets its own verdict naming the file, never a pull remedy",
    od:find("verdict=model-not-served:embed-pair:host-embedder-on-disk-not-registered:hf-cache:Qwen3-Embedding-0.6B-GGUF:", 1, true) ~= nil
        and od:find(P, 1, true) ~= nil and od:find("downloaded=false", 1, true) ~= nil
        and od:find("embedder-not-pulled", 1, true) == nil and od:find("lemonade-server-pull", 1, true) == nil, od)
local bad = pair("on-disk-bad", { LEM[1], LEM[2], "export TILLANDSIAS_EMBED_ON_DISK='elsewhere:x:relative/path'" })
T:arm("12 negative control: a malformed on-disk value is ignored and not-pulled stands",
    bad:find("host-lemonade-embedder-not-pulled", 1, true) ~= nil and bad:find("on-disk-not-registered", 1, true) == nil, bad)
T:finish{}
