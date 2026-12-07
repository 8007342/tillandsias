-- @trace order:2683-4at8, order:1814-x78v, order:2677-iicq, spec:expert-serve-grounded-pipeline
-- @env PATH HOME
--
-- test-tellme-lanes.lua — hybrid lane Y1 (tellme half) and Y5's shim. `tellme
-- howto` answers through the first lane that answers, and names every lane
-- when none does:
--   expert-serve  -> grounded synthesis (a typed non-answer falls through)
--   retrieve      -> `tillandsias-plan experts-retrieve`, cited excerpts, no chat
--   keyword       -> INDEX.md keyword match, UNGROUNDED; with no model it prints
--                    the matched context (no LLM), and /api/tags never exits
--
-- tellme runs through `tillandsias-plan lua-host` (the entry its shebang falls
-- back to on a host with no `lua`), with a fake curl on PATH and a fake plan
-- binary whose `experts-retrieve` is canned and whose `json` is the real one.
--
--   1 the shebang falls back to `tillandsias-plan lua-host`
--   2 expert-serve answers a typed non-answer: tellme falls through to retrieve
--     and prints its cited excerpt
--   3 expert-serve down: retrieve answers
--   4 retrieve below the floor, no inference: the keyword lane prints the
--     matched sheet, labelled UNGROUNDED, rc 0 (a sheet in a CATEGORY folder:
--     the bare INDEX.md name resolves)
--   5 nothing answers: rc 1 and the error names expert-serve, retrieve,
--     keyword and model, each with its reason
--
-- Verdict: ok:tellme-lanes:<n> arms | violation:tellme-lanes:<n>-failed

local fixture = require "common.fixture"
local T = fixture.new("tellme-lanes")
local ROOT, PLAN = fixture.repo_root(), fixture.plan_binary()
if PLAN == "" then T:refuse("no-plan-binary", "cargo build --release -p tillandsias-plan") end
local caps = proc.run{ argv = { PLAN, "capabilities" }, timeout_ms = 10000 }
if not (caps.stdout or ""):find("\nlua%-host\n") then
    T:refuse("plan-binary-lacks-lua-host", "rebuild tillandsias-plan from this checkout")
end
local TELLME = ROOT .. "/images/default/cli/tellme"

local W = T:scratch("w")
local A = W.abs
fs.mkdir(W.rel .. "/bin")
local function exe(rel, body)
    fs.write(W.rel .. "/" .. rel, body)
    T:run{ "chmod", "+x", A .. "/" .. rel }
end

-- curl: FAKE_CURL_MODE=down refuses everything; =refuse answers expert-serve
-- with a typed non-answer. /api/tags is always down (no inference).
exe("bin/curl", [[#!/bin/sh
url=""; for a in "$@"; do case "$a" in http*) url="$a" ;; esac; done
[ "$FAKE_CURL_MODE" = down ] && exit 7
case "$url" in
  */v1/models) echo '{"object":"list","data":[]}' ;;
  */v1/chat/completions) echo '{"choices":[{"message":{"content":"synthesis timed out inside the tier budget (927-2q4w)"}}]}' ;;
  *) exit 7 ;;
esac
]])
-- plan: experts-retrieve is canned by FAKE_RETRIEVE (ok|floor|fail); json is real.
exe("bin/tillandsias-plan", [[#!/bin/sh
if [ "$1" = experts-retrieve ]; then
  case "$FAKE_RETRIEVE" in
    ok) echo '{"confidence":"retrieved","query":"q","results":[{"path":"cheatsheets/build/widget.md","line_start":3,"line_end":9,"score":0.81,"excerpt":"RETRIEVED-EXCERPT-2683"}]}' ;;
    floor) echo '{"confidence":"unsupported","answer":"unsupported: best score 0.40 < refusal floor 0.62","query":"q","results":[]}' ;;
    *) exit 1 ;;
  esac
  exit 0
fi
exec "$REAL_PLAN" "$@"
]])
fs.mkdir(W.rel .. "/sheets")
fs.mkdir(W.rel .. "/sheets/build")
fs.write(W.rel .. "/sheets/INDEX.md", "# Cheatsheets Index\n\n## build\n\n- widget.md        — building and testing the widget frobnicator\n")
fs.write(W.rel .. "/sheets/build/widget.md", "---\nlast_verified: 2099-01-01\n---\n# Widget\nKEYWORD-SHEET-BODY-2683\n")

local BASE_PATH = env.get("PATH") or "/usr/bin:/bin"
local function tellme(curl_mode, retrieve, question)
    local p = proc.run{ argv = { PLAN, "lua-host", TELLME, "howto", question }, cwd = ROOT, timeout_ms = 60000,
        env = { PATH = A .. "/bin:" .. BASE_PATH, HOME = env.get("HOME") or A, REAL_PLAN = PLAN,
            FAKE_CURL_MODE = curl_mode, FAKE_RETRIEVE = retrieve,
            TELLME_PLAN_BIN = A .. "/bin/tillandsias-plan", TELLME_EXPERT_URL = "http://127.0.0.1:9",
            TILLANDSIAS_INFERENCE_URL = "http://127.0.0.1:9", TILLANDSIAS_CHEATSHEETS = A .. "/sheets" } }
    return p.code, p.stdout or "", p.stderr or ""
end

local first = fs.read("images/default/cli/tellme"):match("^[^\n]*")
T:arm("1 the shebang falls back to tillandsias-plan lua-host", first:find("exec tillandsias-plan lua-host", 1, true) ~= nil, first)

local c, o, e = tellme("refuse", "ok", "how do I build the widget")
T:arm("2 a typed non-answer from expert-serve falls through to retrieve",
    c == 0 and o:find("RETRIEVED-EXCERPT-2683", 1, true) ~= nil and o:find("[retrieve:", 1, true) ~= nil
        and not o:find("synthesis timed out", 1, true), tostring(c) .. " " .. o:sub(1, 200) .. e:sub(1, 200))

c, o, e = tellme("down", "ok", "how do I build the widget")
T:arm("3 expert-serve down: retrieve answers with its citation",
    c == 0 and o:find("cheatsheets/build/widget.md:3-9", 1, true) ~= nil, tostring(c) .. " " .. o:sub(1, 200) .. e:sub(1, 200))

c, o, e = tellme("down", "floor", "how do I build the widget")
T:arm("4 retrieve below the floor, no inference: the keyword lane prints the sheet, UNGROUNDED, rc 0",
    c == 0 and o:find("UNGROUNDED", 1, true) ~= nil and o:find("KEYWORD-SHEET-BODY-2683", 1, true) ~= nil,
    tostring(c) .. " " .. o:sub(1, 300) .. e:sub(1, 300))

c, o, e = tellme("down", "floor", "zzqx vvplm")
local named = true
for _, lane in ipairs({ "expert-serve:", "retrieve: unsupported: best score", "keyword:", "model:" }) do
    if not e:find("  - " .. lane, 1, true) then named = false end
end
T:arm("5 nothing answers: rc 1 and the error names every lane with its reason", c == 1 and named, tostring(c) .. " " .. e:sub(1, 400))

T:finish{}
