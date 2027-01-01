#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2999-w5cj, spec:inference-policy-router
-- @env PATH
--
-- test-model-backend-table.lua — a model request goes to the backend that has
-- the model (openspec/changes/transparent-model-backends). Two stub servers, a
-- Lemonade and an OpenVINO one, log every request they get; the real router
-- and the real resolve_embed_pair run against them.
--   1 ROUTE     an embedding for an OpenVINO model reaches that server as sent,
--               its answer comes back, and Lemonade is asked nothing at all
--   2 LEMONADE  an embedding for a Lemonade model still goes to Lemonade
--   3 SPANS     the two decision spans name their backends and hold no input
--   4 DOWN      with the OpenVINO server down its model is refused by name and
--               never sent to Lemonade, whose own model still answers
--   5 OTHER     with Lemonade down the OpenVINO model still answers
--   6 SAME      without the second backend Lemonade gets the same request
--   7 CONTROL   and nothing but Lemonade is asked for an OpenVINO model id
--   8 HIDDEN    the router's model list is the same with and without it
--   9 PAIR      resolve_embed_pair: an index of an OpenVINO model pairs with it
--  10 PAIR      an index of a Lemonade model pairs with Lemonade
--  11 PAIR      an OpenVINO id in TILLANDSIAS_EMBED_MODEL never reaches Lemonade
--  12 CONTROL   without the second backend the OpenVINO index has no pair
--
-- Verdict: ok:model-backend-table:<n> arms | violation:model-backend-table:<n>-failed

local fixture = require "common.fixture"
local NAME = "model-backend-table"
local T = fixture.new(NAME)
local ROOT = fixture.repo_root()
local node = proc.run({ argv = { "node", "--version" }, timeout_ms = 15000 })
if node.code ~= 0 then verdict.could_not_run(NAME, "node not on PATH (the router arms are live)") end

local W = T:scratch("w")
local OV, LM = "Qwen3-Embedding-0.6B-int8-ov", "Qwen3-Embedding-0.6B-GGUF"
fs.write(W.rel .. "/stub.mjs", [[
import http from "node:http";
import { appendFileSync } from "node:fs";
const [kind, port, log, own] = process.argv.slice(2);
const json = (res, code, o) => { res.writeHead(code, { "content-type": "application/json" }); res.end(JSON.stringify(o)); };
http.createServer((req, res) => {
  let raw = "";
  req.on("data", c => raw += c);
  req.on("end", () => {
    appendFileSync(log, `${req.method} ${req.url} ${raw}\n`);
    if (req.url === "/up") return json(res, 200, {});
    if (kind === "openvino") {
      if (req.url === `/v1/models/${own}`) return json(res, 200, { id: own, object: "model" });
      if (req.url === "/v1/embeddings" && JSON.parse(raw).model === own) return json(res, 200, { from: "stub-b" });
      return json(res, 404, { error: "no such model" });
    }
    if (req.url === "/api/v1/health") return json(res, 200, { status: "ok", max_models: { embedding: 1 }, all_models_loaded: [{ model_name: own, type: "embedding", status: "ready" }] });
    if (req.url === "/api/v1/models") return json(res, 200, { data: [{ id: own, downloaded: true, labels: ["embeddings"] }] });
    if (req.url === "/api/v1/embeddings") return json(res, JSON.parse(raw).model === own ? 200 : 404, { from: "stub-a" });
    json(res, 404, {});
  });
}).listen(Number(port), "localhost");
]])
fs.write(W.rel .. "/drive.sh", [[
export PATH="/usr/bin:/bin:$PATH"
d="$1"; root="$2"; b="$3"; ov="$4"; lm="$5"
pa=$b; pb=$((b+1)); pr=$((b+2)); dead=$((b+3))
A="http://localhost:$pa/api/v1"; B="http://localhost:$pb/v1"; DEAD="http://localhost:$dead"
unset TILLANDSIAS_EMBED_ENDPOINT TILLANDSIAS_EMBED_MODEL TILLANDSIAS_LEMONADE_TRANSPORT TILLANDSIAS_INFERENCE_ENDPOINT TILLANDSIAS_OPENVINO_URL
export OLLAMA_HOST="$DEAD" no_proxy=localhost NO_PROXY=localhost
cd "$d" || exit 1
: > a.log; : > b.log
node stub.mjs lemonade $pa a.log "$lm" & s1=$!
node stub.mjs openvino $pb b.log "$ov" & s2=$!
up() { for i in $(seq 1 100); do curl -fsS -m 1 -o /dev/null "$1" 2>/dev/null && return; sleep 0.1; done; echo "not up: $1" >&2; }
up "http://localhost:$pa/up"; up "http://localhost:$pb/up"
router() { # <run> <lemonade url> <openvino url>
    : > a.log; : > b.log
    OPENCODE_ROUTER_PORT=$pr TILLANDSIAS_LEMONADE_URL="$2" TILLANDSIAS_OPENVINO_URL="$3" OPENCODE_ROUTER_BACKOFF_UNIT_MS=1 \
        OPENCODE_ROUTER_DECISION_FILE="$d/$1.spans" node "$root/images/default/opencode-router.mjs" 2> "$1.err" & r=$!
    up "http://localhost:$pr/health"
}
stop() { cp a.log "$1.a"; cp b.log "$1.b"; kill $r 2>/dev/null; wait $r 2>/dev/null; }
embed() { curl -sS -m 40 -w ' code=%{http_code}' -H 'content-type: application/json' -d "{\"model\":\"$2\",\"input\":\"SECRET-INPUT\"}" "http://localhost:$pr/v1/embeddings" > "$1.out"; }
router both "$A" "$B"
embed both-ov "$ov"; cp a.log both-ov.a
embed both-lm "$lm"; curl -sS -m 5 "http://localhost:$pr/v1/models" > both.models; stop both
router bdown "$A" "$DEAD/v1"; embed bdown-ov "$ov"; embed bdown-lm "$lm"; stop bdown
router adown "$DEAD/api/v1" "$B"; embed adown-ov "$ov"; stop adown
router one "$A" ""; embed one-lm "$lm"; embed one-ov "$ov"; curl -sS -m 5 "http://localhost:$pr/v1/models" > one.models; stop one
mkdir -p iov ilm; echo "$ov" > iov/.model; echo "$lm" > ilm/.model
. "$root/images/default/lib-embed-endpoint.sh"
export TILLANDSIAS_LEMONADE_URL="$A"
( export TILLANDSIAS_OPENVINO_URL="$B"; resolve_embed_pair "$d/iov" ) > p9.out
( export TILLANDSIAS_OPENVINO_URL="$B"; resolve_embed_pair "$d/ilm" ) > p10.out
( export TILLANDSIAS_OPENVINO_URL="$B" TILLANDSIAS_EMBED_MODEL="$ov"; resolve_embed_pair ) > p11.out
( resolve_embed_pair "$d/iov" ) > p12.out
kill $s1 $s2 2>/dev/null; wait 2>/dev/null; exit 0
]])
local base = 20000 + (time.now_ms() % 15000)
local r = T:run{ fixture.posix_shell(), W.abs .. "/drive.sh", W.abs, ROOT, tostring(base), OV, LM, timeout_ms = 180000 }
local function rd(n) local ok, s = pcall(fs.read, W.rel .. "/" .. n); return ok and s or "" end
local function has(s, t) return s:find(t, 1, true) ~= nil end
local function posts(s) local n = {}; for l in s:gmatch("[^\n]+") do if l:match("^POST") then n[#n + 1] = l end end; return table.concat(n, "\n") end
local function body(m) return '{"model":"' .. m .. '","input":"SECRET-INPUT"}' end

T:arm("1 ROUTE the OpenVINO model's embedding goes there, and Lemonade is asked nothing",
    has(rd("both-ov.out"), '"stub-b"} code=200') and has(posts(rd("both.b")), "/v1/embeddings " .. body(OV)) and rd("both-ov.a") == "",
    rd("both-ov.out") .. " a=" .. rd("both-ov.a") .. rd("both.err") .. (r.stderr or ""))
T:arm("2 LEMONADE a Lemonade model still goes to Lemonade",
    has(rd("both-lm.out"), '"stub-a"} code=200') and not has(posts(rd("both.b")), LM), rd("both-lm.out"))
local sp = {}
for l in rd("both.spans"):gmatch("[^\n]+") do local ok, e = pcall(json.parse, l); if ok then sp[e.model or ""] = e.provider end end
T:arm("3 SPANS the decision spans name their backends and hold no input",
    sp[OV] == "openvino" and sp[LM] == "lemonade" and not has(rd("both.spans"), "SECRET-INPUT"), rd("both.spans"))
T:arm("4 DOWN the model is refused by name, never sent to Lemonade, and Lemonade's own still answers",
    has(rd("bdown-ov.out"), "model-not-served:" .. OV) and has(rd("bdown-ov.out"), "code=502")
        and not has(posts(rd("bdown.a")), OV) and has(rd("bdown-lm.out"), "code=200"), rd("bdown-ov.out") .. rd("bdown-lm.out"))
T:arm("5 OTHER with Lemonade down the OpenVINO model still answers", has(rd("adown-ov.out"), '"stub-b"} code=200'), rd("adown-ov.out"))
T:arm("6 SAME without the second backend Lemonade gets the same request",
    has(rd("one-lm.out"), '"stub-a"} code=200') and has(posts(rd("one.a")), "/api/v1/embeddings " .. body(LM))
        and has(posts(rd("both.a")), "/api/v1/embeddings " .. body(LM)) and rd("one.b") == "", rd("one.a"))
T:arm("7 CONTROL without it only Lemonade is asked for an OpenVINO id, and it has no room",
    has(rd("one-ov.out"), "code=503") and rd("one.b") == "", rd("one-ov.out") .. rd("one.b"))
T:arm("8 HIDDEN the model list is the same with and without it", rd("one.models") ~= "" and rd("one.models") == rd("both.models"), rd("both.models"))
local function pair(n) return text.trim(rd(n)) end
local function url(p, path) return "http://localhost:" .. tostring(base + p) .. path end
T:arm("9 PAIR an index of an OpenVINO model pairs with it", pair("p9.out") == "ok:embed-pair:openvino:" .. url(1, "/v1") .. ":" .. OV, pair("p9.out"))
T:arm("10 PAIR an index of a Lemonade model pairs with Lemonade", pair("p10.out") == "ok:embed-pair:lemonade:" .. url(0, "/api/v1") .. ":" .. LM, pair("p10.out"))
T:arm("11 PAIR an OpenVINO id in TILLANDSIAS_EMBED_MODEL never reaches Lemonade",
    has(pair("p11.out"), "ok:embed-pair:") and not has(pair("p11.out"), "lemonade:" .. url(0, "/api/v1") .. ":" .. OV), pair("p11.out"))
T:arm("12 CONTROL without the second backend the OpenVINO index has no pair", has(pair("p12.out"), "model-not-served:embed-pair:"), pair("p12.out"))
T:finish{}
