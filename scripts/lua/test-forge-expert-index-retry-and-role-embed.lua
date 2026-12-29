#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH
-- @trace order:3093-s3zi, order:2691-th2s, order:2657-2i7f, order:919-vvyv
--
-- test-forge-expert-index-retry-and-role-embed.lua — the forge's Local Experts
-- index (1) is never skipped for the forge's life when the embed endpoint
-- comes up late, and (2) embeds only with the role map's EMBED model, which
-- Lemonade must list.
--   1 LATE      the endpoint answers ~3 s after the step's 1 s re-probe window
--               (the Windows relay forwarder, doris 2026-12-08): the step
--               keeps retrying with backoff and the producer still runs
--   2 ROLE-MAP  local_experts_backend_env takes TILLANDSIAS_EMBED_MODEL from
--               the active profile's roles.EMBED[0] (a scratch map proves the
--               source: windows behind the relay, linux-cuda on gpu-cuda)
--   3 MISMATCH  forge-expert-corpus.sh build with a model Lemonade does not
--               list: refused:expert-corpus:embed-model-not-served, no vectors
--   4 KEYED     two builds with two served models publish two entries whose
--               .model markers differ (the fingerprint carries the model)
--   5 BUSY      the relay refuses four embeddings with its lane cap (429): the
--               build waits and publishes every vector (2757-yndk)
--   6 NEGATIVE  an embedder that only fails (500) still ends the build, typed
--   7 CUT       a reply that stops half way is asked again, and the index has
--               every vector (3093-s3zi: it was published with none, as built)
--   8 COUNT     an embedder that exits 0 and writes no vectors publishes nothing
-- Hermetic: real ensure_forge_spec_index (awk-cut from lib-common.sh), the real
-- lib-embed-endpoint.sh and forge-expert-corpus.sh; curl, the chunker and the
-- Lemonade /models + /embeddings endpoint are stubs.
--
-- Usage: tillandsias-plan script run scripts/lua/test-forge-expert-index-retry-and-role-embed.lua
-- Verdict: ok:forge-expert-index-retry-and-role-embed:8 arms | violation:...:<n>-failed

local NAME = "forge-expert-index-retry-and-role-embed"
local top = proc.run({ argv = { "git", "rev-parse", "--show-toplevel" }, timeout_ms = 30000 })
local ROOT = text.trim(top.stdout or "")
if top.code ~= 0 or ROOT == "" then verdict.could_not_run(NAME, "git rev-parse --show-toplevel did not answer") end
local SH = require("common.fixture").posix_shell()
if not SH then verdict.could_not_run(NAME, "no POSIX shell") end
if proc.run({ argv = { "node", "--version" }, timeout_ms = 10000 }).code ~= 0 then
    verdict.could_not_run(NAME, "node is not installed on this host")
end

local passed, failed = 0, {}
local function arm(name, cond, got)
    if cond then passed = passed + 1; out.line("ok:   " .. name)
    else out.line("FAIL: " .. name .. " — got: " .. tostring(got):gsub("\n", " | ")); failed[#failed + 1] = name end
end

local REL = "target/plan-scratch/expert-index-" .. tostring(time.now_ms())
local W = ROOT .. "/" .. REL
fs.mkdir(REL .. "/bin")
fs.mkdir(REL .. "/project/docs")
fs.mkdir(REL .. "/planbin")
fs.write(REL .. "/project/docs/a.md", "# A\nalpha\n")

-- 1 LATE -------------------------------------------------------------------
local ex = proc.run({ argv = { "awk", "/^ensure_forge_spec_index\\(\\) \\{/,/^\\}/", ROOT .. "/images/default/lib-common.sh" }, timeout_ms = 30000 })
fs.write(REL .. "/impl.sh", ex.stdout or "")
fs.write(REL .. "/bin/curl", [=[#!/usr/bin/env bash
if [ "$(date +%s)" -lt "${CURL_OK_AT:-0}" ]; then exit 7; fi
case "$*" in *"-o /dev/null"*) exit 0 ;; esac
echo '{"data":[{"id":"Probe-Embed"}]}'
]=])
fs.write(REL .. "/project/scripts-ensure.sh", "#!/usr/bin/env bash\necho \"ok:ensure-stub ep=${TILLANDSIAS_EMBED_ENDPOINT:-UNSET}\"\n")
fs.write(REL .. "/late.sh", table.concat({
    "#!/usr/bin/env bash",
    'cd "$1"; W="$PWD"; PATH="$W/bin:$PATH"',
    'chmod 0755 bin/curl project/scripts-ensure.sh',
    'mkdir -p project/scripts && cp project/scripts-ensure.sh project/scripts/spec-index-ensure.sh',
    'source "$2/images/default/lib-embed-endpoint.sh"',
    'source impl.sh',
    'export TILLANDSIAS_HOST_KIND=forge TILLANDSIAS_INFERENCE_ENDPOINT=http://inference-stub:11434 TILLANDSIAS_EMBED_ENDPOINT= OLLAMA_HOST=',
    'export TILLANDSIAS_EMBED_MODEL=Probe-Embed FORGE_EMBED_REPROBE_WAIT=1 FORGE_EMBED_REPROBE_INTERVAL=1 FORGE_SPEC_INDEX_MODEL_WAIT=0',
    'export FORGE_EMBED_RETRY_INITIAL=1 FORGE_EMBED_RETRY_CAP=2 FORGE_EMBED_RETRY_MAX=8',
    'export CURL_OK_AT=$(( $(date +%s) + 4 ))',
    'cd project && ensure_forge_spec_index',
}, "\n") .. "\n")
local r1 = proc.run({ argv = { SH, W .. "/late.sh", W, ROOT }, timeout_ms = 120000 })
local o1 = (r1.stdout or "") .. (r1.stderr or "")
arm("1 LATE an endpoint that answers after the re-probe window still gets the index built",
    o1:find("ok:ensure-stub ep=http", 1, true) ~= nil and not o1:find("skipped (no-embed-endpoint)", 1, true), o1)

-- 2 ROLE-MAP ---------------------------------------------------------------
fs.write(REL .. "/roles.json", '{"profiles":{"windows":{"roles":{"EMBED":["Probe-Embed-W"]}},'
    .. '"linux-cuda":{"roles":{"EMBED":["Probe-Embed-C"]}},"linux":{"roles":{"EMBED":["Probe-Embed-L"]}}}}\n')
fs.write(REL .. "/role.sh", table.concat({
    "#!/usr/bin/env bash",
    'source "$2/images/default/lib-embed-endpoint.sh" >/dev/null 2>&1',
    'export TILLANDSIAS_ROLE_MAP_FILE="$1/roles.json" TILLANDSIAS_EMBED_MODEL= TILLANDSIAS_HOST_OS= OPENCODE_ROUTER_HOST_PROFILE=',
    'export TILLANDSIAS_LEMONADE_URL=http://localhost:13305/api/v1',
    -- 2862-m7m2: the Linux (non-relay) case probes the enclave Lemonade; a
    -- serving one is stood in by a curl that answers.
    'mkdir -p "$1/upbin" && printf "#!/usr/bin/env bash\\nexit 0\\n" > "$1/upbin/curl" && chmod +x "$1/upbin/curl"',
    '( export TILLANDSIAS_LEMONADE_TRANSPORT=relay TILLANDSIAS_INFERENCE_TIER=; local_experts_backend_env >/dev/null; echo "W=${TILLANDSIAS_EMBED_MODEL:-}" )',
    '( export PATH="$1/upbin:$PATH" TILLANDSIAS_LEMONADE_TRANSPORT= TILLANDSIAS_INFERENCE_TIER=gpu-cuda; local_experts_backend_env >/dev/null; echo "C=${TILLANDSIAS_EMBED_MODEL:-}" )',
    '( export TILLANDSIAS_ROLE_MAP_FILE="$2/images/default/local-models-roles.json" TILLANDSIAS_LEMONADE_TRANSPORT=relay; local_experts_backend_env >/dev/null; echo "R=${TILLANDSIAS_EMBED_MODEL:-}" )',
}, "\n") .. "\n")
local o2 = (proc.run({ argv = { SH, W .. "/role.sh", W, ROOT }, timeout_ms = 60000 }).stdout or "")
local real = json.parse(fs.read("images/default/local-models-roles.json")).profiles.windows.roles.EMBED[1]
arm("2 ROLE-MAP the embed model is the profile's roles.EMBED[0] (windows via relay, linux-cuda on gpu-cuda)",
    o2:find("W=Probe-Embed-W", 1, true) ~= nil and o2:find("C=Probe-Embed-C", 1, true) ~= nil
        and o2:find("R=" .. real, 1, true) ~= nil, o2)

-- 3/4: a fake chunker and a fake Lemonade (node) ------------------------------
fs.write(REL .. "/planbin/tillandsias-plan", [=[#!/usr/bin/env bash
# spec-index --root R --out O : one chunk per file under R
out=""; while [ $# -gt 0 ]; do [ "$1" = --out ] && out="$2"; shift; done
mkdir -p "$out"; echo '{"path":"docs/a.md","text":"alpha","content_hash":"h1"}' > "$out/chunks.jsonl"
]=])
fs.write(REL .. "/lemonade.js", [=[
const http=require("http");const list=(process.env.LIST||"").split(",").filter(Boolean);let busy=+(process.env.BUSY||0);
http.createServer((q,s)=>{let b="";q.on("data",d=>b+=d).on("end",()=>{s.setHeader("content-type","application/json");
if(q.url.endsWith("/models"))return s.end(JSON.stringify({data:list.map(id=>({id}))}));
if(process.env.DEAD){s.statusCode=500;return s.end("{}")}
if(busy-->0){s.statusCode=429;s.setHeader("content-type","text/plain");return s.end("refused:lemonade-relay:lane-concurrency-cap")}
const j=JSON.parse(b||"{}");
if(process.env.CUT&&!global.cut){global.cut=1;s.setHeader("content-length",400);s.write("{\"data\":[");return setTimeout(()=>s.destroy(),50)}
s.end(JSON.stringify({data:(j.input||[]).map((t,i)=>({index:i,embedding:[t.length,j.model.length]}))}))})})
.listen(+process.env.PORT,"127.0.0.1");]=])
local port = 30000 + (time.now_ms() % 9000)
fs.write(REL .. "/build.sh", table.concat({
    "#!/usr/bin/env bash",
    'cd "$1"; W="$PWD"; chmod 0755 planbin/tillandsias-plan',
    'LIST="$4" PORT="$3" BUSY="${6:-0}" DEAD="${7:-}" CUT="${8:-}" node lemonade.js & srv=$!',
    'for i in $(seq 1 50); do curl -fsS -m 1 "http://127.0.0.1:$3/api/v1/models" >/dev/null 2>&1 && break; sleep 0.1; done',
    'export FORGE_EXPERTS_BIN_DIR="$W/planbin" TILLANDSIAS_CHEATSHEETS_IMAGE="$W/none" FORGE_SPEC_INDEX_ROOT="$W/index"',
    'export TILLANDSIAS_EXPERT_CORPUS_ROOT="$W/corpus" TILLANDSIAS_EMBED_ENDPOINT="http://127.0.0.1:$3/api/v1" TILLANDSIAS_EMBED_DOC_PREFIX=',
    'export TILLANDSIAS_EMBED_RETRY_STEP_MS=20',
    -- 8 COUNT: a node that answers every probe but embeds nothing, exit 0.
    'if [ -n "${9:-}" ]; then real="$(command -v node)"; export PATH="$W/nobin:$PATH"; mkdir -p nobin',
    '  printf \'#!/usr/bin/env bash\\ncase "$*" in *vectors.jsonl*) exit 0 ;; esac\\nexec "%s" "$@"\\n\' "$real" > nobin/node; chmod +x nobin/node; fi',
    'for m in $5; do TILLANDSIAS_EMBED_MODEL="$m" bash "$2/images/default/forge-expert-corpus.sh" build "$W/project"; done',
    'kill $srv 2>/dev/null; wait 2>/dev/null; exit 0',
}, "\n") .. "\n")
local function build(list, models, n, busy, dead, cut, empty)
    local r = proc.run({ argv = { SH, W .. "/build.sh", W, ROOT, tostring(port + n), list, models, tostring(busy or 0), dead or "", cut or "", empty or "" }, timeout_ms = 120000 })
    return (r.stdout or "") .. (r.stderr or "")
end
local o3 = build("Other-Embed", "Probe-Embed", 1)
local vec3 = proc.run({ argv = { "find", W .. "/index", "-name", "vectors.jsonl" }, timeout_ms = 10000 }).stdout or ""
arm("3 MISMATCH a model Lemonade does not list is refused, typed, and nothing is embedded",
    o3:find("refused:expert-corpus:embed-model-not-served:Probe-Embed", 1, true) ~= nil and text.trim(vec3) == "", o3 .. " vectors=" .. vec3)

proc.run({ argv = { "rm", "-rf", W .. "/index" } })
local o4 = build("Embed-One,Embed-Two", "Embed-One Embed-Two", 2)
local marks = proc.run({ argv = { "find", W .. "/index", "-name", ".model" }, timeout_ms = 10000 }).stdout or ""
local models = {}
for p in marks:gmatch("[^\n]+") do models[#models + 1] = text.trim(fs.read((p:gsub("^" .. ROOT:gsub("%p", "%%%0") .. "/", ""))) or "") end
table.sort(models)
arm("4 KEYED two embed models publish two entries, each marked with its own model",
    #models == 2 and models[1] == "Embed-One" and models[2] == "Embed-Two", o4 .. " models=" .. table.concat(models, ","))

proc.run({ argv = { "rm", "-rf", W .. "/index" } })
local o5 = build("Probe-Embed", "Probe-Embed", 3, 4)
arm("5 BUSY four lane-cap refusals are waited out and the index is published",
    o5:find("ok:expert-corpus:built:1:", 1, true) ~= nil, o5)

proc.run({ argv = { "rm", "-rf", W .. "/index" } })
local o6 = build("Probe-Embed", "Probe-Embed", 4, 0, "1")
arm("6 NEGATIVE an embedder that only fails still ends the build, typed",
    o6:find("blocked:expert-corpus:embed-failed:", 1, true) ~= nil and o6:find("ok:expert-corpus:built", 1, true) == nil, o6)

proc.run({ argv = { "rm", "-rf", W .. "/index" } })
local o7 = build("Probe-Embed", "Probe-Embed", 5, 0, "", "1")
local vec7 = proc.run({ argv = { "find", W .. "/index", "-name", "vectors.jsonl", "-size", "+0" }, timeout_ms = 10000 }).stdout or ""
arm("7 CUT a reply cut short is asked again and the index keeps its vectors",
    o7:find("ok:expert-corpus:built:1:", 1, true) ~= nil and text.trim(vec7) ~= "", o7 .. " vectors=" .. vec7)

proc.run({ argv = { "rm", "-rf", W .. "/index" } })
local o8 = build("Probe-Embed", "Probe-Embed", 6, 0, "", "", "1")
arm("8 COUNT an embedder that writes no vectors publishes nothing, typed",
    o8:find("blocked:expert-corpus:vectors-incomplete:0/1", 1, true) ~= nil and o8:find("ok:expert-corpus:built", 1, true) == nil, o8)

proc.run({ argv = { "rm", "-rf", W } })
if #failed > 0 then verdict.emit("violation:" .. NAME .. ":" .. #failed .. "-failed", 1) end
verdict.emit("ok:" .. NAME .. ":" .. passed .. " arms", 0)
