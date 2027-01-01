#!/usr/bin/env -S tillandsias-plan script run
-- @env PATH
-- @trace order:2778-zczq, order:2773-wubi, spec:inference-policy-router
--
-- test-forge-start-router.lua — the one Local Router starts in EVERY forge
-- lane, and an Experts call reaches it as lane=expert (openspec change
-- local-experts-router-pipeline, FORGE-ROUTER-7, task 2.1). Fixture-scored:
-- stub Lemonade and stub expert-serve on loopback, no model, no GPU.
--
-- Arms:
--   1 EVERY-LANE  every lane entrypoint (images/default/entrypoint-forge-*.sh,
--                 entrypoint-terminal.sh) reaches the router: it calls
--                 clone_project_from_mirror, whose body in lib-common.sh calls
--                 start_forge_router_fail_soft, or it execs a lane that does;
--                 the OpenCode lane also starts it itself, unconditionally,
--                 after the Local Models lane chose Lemonade. Population >= 7.
--   2 LIVE-START  per lane, start_forge_router_fail_soft (the text in
--                 lib-common.sh) run from a script named like that lane's
--                 entrypoint starts the router, with no configuration beyond a
--                 port: GET /health answers on localhost, and the lifecycle line
--                 says started. The Local Models lane defers it (named).
--   3 NO-WAIT     with Lemonade's /health refusing twice, an untagged (main)
--                 turn waits the busy back-off and is served; the same turn with
--                 X-Tillandsias-Lane: expert is answered busy at once, sends no
--                 completion (no load that could evict), and its router.decision
--                 span says lane=expert while the main one says lane=chat
--   4 FIELD       a body field "lane":"expert" is the Experts lane too, is
--                 stripped before Lemonade sees the body, and GET /v1/residency
--                 lists the served model under experts
--   5 PASSTHROUGH a tillandsias-experts/* turn reaches expert-serve carrying
--                 X-Tillandsias-Lane: expert, and its span says lane=expert
--   6 CALLERS     the Experts callers tag their calls: tillandsias-plan's
--                 pipeline::http_post_json writes EXPERT_LANE_HEADER, and every
--                 curl in forge-plan.sh's spec_answer sends FP_EXPERT_LANE_HEADER
--   7 NEG-LANE    negative control: a lib-common.sh copy whose
--                 clone_project_from_mirror lacks the router start fails arm 1
--                 for every lane but OpenCode's, and the live start from that
--                 copy (no start function) leaves the port unanswered
--   8 SERVE-VIA   (slice 3) expert-serve's own model calls go through the
--                 router: expert-serve is started with RouterPolicy::Auto,
--                 run_grounded and run_retrieve resolve cfg.routed(), and every
--                 call carries the lane and hop headers; live, an embedding and
--                 a chat sent exactly as http_post_json sends them reach
--                 Lemonade through the router with lane=expert spans
--   9 REFUSE      an Experts embedding whose model would load into a full
--                 pool is refused at once, 503 would_evict_main, nothing sent
--  10 NO-LOOP     an expert-serve call (hop header) naming a
--                 tillandsias-experts/* model is refused 508 and never reaches
--                 expert-serve
--  11 NEG-SERVE   negative control: a router copy without the embeddings
--                 route answers that embedding 404 and sends nothing, and a
--                 pipeline.rs text without the routed() calls fails arm 8's
--                 static half
--  12 NO-LOAD     (2778-dy4p, FORGE-ROUTER-8) the in-forge router keeps no load
--                 path: POST /v1/load, /v1/pull, /api/v1/load, /api/v1/pull,
--                 /api/v1/unload and /api/pull are each refused 403
--                 host_owns_load (refused:local-router:host-owns-load:<path>)
--                 and nothing reaches Lemonade; negative control: a router copy
--                 without the refusal answers them untyped (404)
--
-- Usage: tillandsias-plan script run scripts/lua/test-forge-start-router.lua
-- Verdict: ok:forge-start-router:<n> arms | violation:forge-start-router:<n>-failed
--        | could-not-run:forge-start-router:<why>

local NAME = "forge-start-router"
local top = proc.run({ argv = { "git", "rev-parse", "--show-toplevel" }, timeout_ms = 30000 })
local ROOT = text.trim(top.stdout or "")
if top.code ~= 0 or ROOT == "" then verdict.could_not_run(NAME, "git rev-parse --show-toplevel did not answer") end
local fixture = require("common.fixture")
-- Bodies run as files (common.shell); strict off: the drivers background
-- stubs and poll with loops whose failures are the measurement, not errors.
local sh = require("common.shell")

local passed, failed = 0, {}
local function arm(name, cond, got)
    if cond then passed = passed + 1; out.line("ok:   " .. name)
    else out.line("FAIL: " .. name .. " — got: " .. tostring(got)); failed[#failed + 1] = name end
end
local function has(s, n) return (s or ""):find(n, 1, true) ~= nil end

local IMG = "images/default"
local function read(rel) local ok, s = pcall(fs.read, rel); return ok and s or "" end
local LIBC = read(IMG .. "/lib-common.sh")
if LIBC == "" then verdict.could_not_run(NAME, IMG .. "/lib-common.sh unreadable") end
local node = proc.run({ argv = { "node", "--version" }, timeout_ms = 15000 })
if node.code ~= 0 then verdict.could_not_run(NAME, "node not on PATH (arms 2-5 are live)") end
local curl = fixture.which and fixture.which("curl") or "curl"

-- Uncommented lines only.
local function code_lines(src)
    local t = {}
    for line in (src .. "\n"):gmatch("([^\n]*)\n") do
        if not line:match("^%s*#") then t[#t + 1] = line end
    end
    return table.concat(t, "\n")
end
-- The body of a top-level shell function, or "".
local function fn_body(src, name)
    local s = src:find("\n" .. name .. "%(%) {\n")
    if not s then return "" end
    local e = src:find("\n}\n", s + 1, true)
    return e and src:sub(s + 1, e + 2) or ""
end

-- The lanes: every entrypoint-forge-*.sh and the terminal lane.
local LANES = {}
for _, n in ipairs(fs.list(IMG) or {}) do
    if n:match("^entrypoint%-forge%-.+%.sh$") or n == "entrypoint-terminal.sh" then LANES[#LANES + 1] = n end
end
table.sort(LANES)

-- 1 / 7: does a lane reach the router, given this lib-common text?
local function reaches(lane, libc)
    local src = code_lines(read(IMG .. "/" .. lane))
    local clone_starts = has(code_lines(fn_body(libc, "clone_project_from_mirror")), "start_forge_router_fail_soft")
        and fn_body(libc, "start_forge_router_fail_soft") ~= ""
    if src:find("\nclone_project_from_mirror%s*\n") or src:find("^clone_project_from_mirror%s*\n") then
        if clone_starts then return true, "clone_project_from_mirror" end
    end
    -- The OpenCode lane starts it itself, at top level (not inside an if).
    if src:find("\nopencode_router_start%s*\n") then return true, "opencode_router_start" end
    -- A lane that execs another lane's entrypoint reaches what that one does.
    local target = src:match("exec%s+/usr/local/bin/(entrypoint%-[%w%-]+%.sh)")
    if target and target ~= lane then
        local ok, how = (function() return reaches(target, libc) end)()
        if ok then return true, "exec " .. target .. " -> " .. how end
    end
    return false, "no router start reached"
end

local miss, how_all = {}, {}
for _, lane in ipairs(LANES) do
    local ok, how = reaches(lane, LIBC)
    how_all[#how_all + 1] = lane .. "=" .. how
    if not ok then miss[#miss + 1] = lane end
end
local oc = code_lines(read(IMG .. "/entrypoint-forge-opencode.sh"))
arm("1 EVERY-LANE every lane entrypoint reaches the router (population >= 7)",
    #LANES >= 7 and #miss == 0 and oc:find("\nopencode_router_start%s*\n") ~= nil,
    "lanes=" .. #LANES .. " missing=" .. table.concat(miss, ",") .. " | " .. table.concat(how_all, " "))

-- Scratch.
local REL = "target/plan-scratch/forge-start-router-" .. tostring(time.now_ms())
local ABS = ROOT .. "/" .. REL
fs.mkdir(REL)
local function rd(n) local ok, s = pcall(fs.read, REL .. "/" .. n); return ok and s or "" end

-- 2 / 7 live: one script per lane, NAMED like the lane's entrypoint, that
-- defines the start function from the given lib-common text and runs it.
local function write_starter(dir, lane, libc)
    fs.mkdir(REL .. "/" .. dir)
    fs.write(REL .. "/" .. dir .. "/" .. lane, table.concat({
        'export PATH="/usr/bin:/bin:$PATH"',
        'trace_lifecycle() { printf "%s %s\\n" "$1" "$2" >> "$LIFECYCLE_LOG"; }',
        '. "$LIB_LOCAL_MODELS"',
        fn_body(libc, "start_forge_router_fail_soft"),
        'declare -F start_forge_router_fail_soft >/dev/null || { echo "router not-started (no start function)" >> "$LIFECYCLE_LOG"; exit 0; }',
        'start_forge_router_fail_soft',
        'exit 0',
    }, "\n") .. "\n")
end
local neg_libc = LIBC:gsub("\n    start_forge_router_fail_soft || true\n", "\n", 1)
neg_libc = neg_libc:gsub("\nstart_forge_router_fail_soft%(%) {\n", "\nstart_forge_router_fail_soft_REMOVED() {\n", 1)
for _, lane in ipairs(LANES) do
    write_starter("lanes", lane, LIBC)
    write_starter("neg", lane, neg_libc)
end

local base = 20000 + (time.now_ms() % 14000)
local drv = {
    'export PATH="/usr/bin:/bin:$PATH"',
    'd="$1"; lib="$2"; curl="$3"; shift 3',
    'one() { kind="$1"; lane="$2"; port="$3"; extra="$4"; log="$d/$kind.$lane.log"; : > "$log"',
    '  env $extra LIFECYCLE_LOG="$log" LIB_LOCAL_MODELS="$lib" TMPDIR="$d" OPENCODE_ROUTER_PORT="$port" \\',
    '    TILLANDSIAS_LEMONADE_URL="http://localhost:9/api/v1" OPENCODE_ROUTER_CLOUD_FILE="$d/none.txt" \\',
    '    bash "$d/$kind/$lane" >/dev/null 2>&1',
    '  up=no; for i in $(seq 1 50); do "$curl" -fsS -m 1 "http://localhost:$port/health" >/dev/null 2>&1 && { up=yes; break; }; sleep 0.1; done',
    '  echo "health $up" >> "$log"',
    '  pid=$(sed -n "s/.*pid \\([0-9][0-9]*\\)).*/\\1/p" "$log" | head -n 1)',
    '  [ -n "$pid" ] && { kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null; }',
    '  return 0; }',
}
local p = base
local function port() p = p + 1; return p end
for _, lane in ipairs(LANES) do
    local extra = lane == "entrypoint-forge-local-models.sh" and "TILLANDSIAS_OPENCODE_LANE=local-models" or "X_NONE=1"
    drv[#drv + 1] = string.format("one lanes %s %d %s", lane, port(), extra)
    drv[#drv + 1] = string.format("one neg %s %d X_NONE=1", lane, port())
end
drv[#drv + 1] = "exit 0"
local r1 = sh.run("forge-start-router-lanes", table.concat(drv, "\n") .. "\n",
    { args = { ABS, ROOT .. "/" .. IMG .. "/lib-local-models.sh", curl }, timeout_ms = 240000, strict = false })

local live_bad, neg_bad = {}, {}
for _, lane in ipairs(LANES) do
    local log = rd("lanes." .. lane .. ".log")
    if lane == "entrypoint-forge-local-models.sh" then
        if not (has(log, "router deferred") and has(log, "health no")) then live_bad[#live_bad + 1] = lane .. "[" .. log .. "]" end
    elseif not (has(log, "router note:opencode-router:started") and has(log, "health yes")) then
        live_bad[#live_bad + 1] = lane .. "[" .. log .. "]"
    end
    local nlog = rd("neg." .. lane .. ".log")
    if not has(nlog, "health no") then neg_bad[#neg_bad + 1] = lane .. "[" .. nlog .. "]" end
end
arm("2 LIVE-START each lane's start brings the router up on localhost with no configuration; Local Models defers to its own start",
    #LANES >= 7 and #live_bad == 0, table.concat(live_bad, " ") .. " | rc=" .. tostring(r1.code) .. " " .. (r1.stderr or ""))

-- 3-5: one router, a stub Lemonade and a stub expert-serve.
local WANTED = "Wanted-Coder-GGUF"
fs.write(REL .. "/lemonade.mjs", table.concat({
    'import http from "node:http";',
    'import { appendFileSync } from "node:fs";',
    'const [port, log, mode] = process.argv.slice(2);',
    'const bad = Number(mode); let reads = 0;',
    'const json = (res, code, v) => { res.writeHead(code, { "content-type": "application/json" }); res.end(JSON.stringify(v)); };',
    'http.createServer((req, res) => {',
    '  let raw = ""; req.on("data", c => raw += c); req.on("end", () => {',
    '    if (req.url.endsWith("/health") && mode === "embedfull") return json(res, 200, { status: "ok", max_models: { llm: 1, embedding: 1 },',
    '      all_models_loaded: [{ model_name: "' .. WANTED .. '", type: "llm", status: "ready" }, { model_name: "Embed-A-GGUF", type: "embedding", status: "ready" }] });',
    '    if (req.url.endsWith("/embeddings")) { appendFileSync(log, JSON.stringify({ url: req.url, body: raw }) + "\\n"); return json(res, 200, { data: [{ embedding: [0.5, 0.5] }] }); }',
    '    if (req.url.endsWith("/health")) {',
    '      reads++;',
    '      if (reads <= bad) return json(res, 429, { error: { message: "refused:lemonade-relay:lane-concurrency-cap" } });',
    '      return json(res, 200, { status: "ok", max_models: { llm: 1 },',
    '        all_models_loaded: [{ model_name: "' .. WANTED .. '", type: "llm", status: "ready" }] });',
    '    }',
    '    if (req.url.endsWith("/models")) return json(res, 200, { data: [{ id: "' .. WANTED .. '", downloaded: true,',
    '      labels: ["chat", "tool-calling"], recipe: "llamacpp", size: 2, context_length: 65536 }] });',
    '    appendFileSync(log, JSON.stringify({ url: req.url, lane_header: req.headers["x-tillandsias-lane"] || null, body: raw }) + "\\n");',
    '    if (kind() === "experts") return json(res, 200, { id: "x", choices: [{ message: { role: "assistant", content: "EXPERTS-STUB" } }] });',
    '    let b = {}; try { b = JSON.parse(raw); } catch {}',
    '    json(res, 200, { model: b.model, choices: [{ message: { role: "assistant", content: "SERVED-BY-STUB" } }] });',
    '  });',
    '}).listen(Number(port), "127.0.0.1");',
    'function kind() { return mode === "experts" ? "experts" : "lemonade"; }',
}, "\n") .. "\n")
fs.write(REL .. "/roles.json", json.encode({ profiles = {
    windows = { roles = { ROUTER = { WANTED }, CODE = { WANTED }, THINK = { WANTED } } } } }))
fs.write(REL .. "/main.req", json.encode({ model = "code", messages = { { role = "user", content = "fix it" } } }))
fs.write(REL .. "/field.req", json.encode({ model = "code", lane = "expert", messages = { { role = "user", content = "fix it" } } }))
fs.write(REL .. "/experts.req", json.encode({ model = "tillandsias-experts/spec", messages = { { role = "user", content = "where is FORGE-ROUTER-7?" } } }))

local drv2 = {
    'export PATH="/usr/bin:/bin:$PATH"',
    'd="$1"; router="$2"; curl="$3"; base="$4"',
    -- case: name, lemonade health mode, request, extra curl header
    'one() { n="$1"; mode="$2"; req="$3"; hdr="$4"; lp=$((base + $5)); rp=$((base + $5 + 1)); ep=$((base + $5 + 2)); : >"$d/$n.log"; : >"$d/$n.experts.log"; : >"$d/$n.spans"',
    '  node "$d/lemonade.mjs" "$lp" "$d/$n.log" "$mode" 2>/dev/null & l=$!',
    '  node "$d/lemonade.mjs" "$ep" "$d/$n.experts.log" experts 2>/dev/null & e=$!',
    '  env OPENCODE_ROUTER_PORT="$rp" TILLANDSIAS_LEMONADE_URL="http://127.0.0.1:$lp/api/v1" OPENCODE_ROUTER_HOST_PROFILE=windows \\',
    '    TILLANDSIAS_EXPERT_SERVE_PORT="$ep" OPENCODE_ROUTER_DECISION_FILE="$d/$n.spans" OPENCODE_ROUTER_HARNESS=claude \\',
    '    OPENCODE_ROUTER_BACKOFF_UNIT_MS=300 OPENCODE_ROUTER_ROLES_FILE="$d/roles.json" OPENCODE_ROUTER_CLOUD_FILE="$d/none.txt" node "$router" 2>>"$d/router.err" & r=$!',
    '  for i in $(seq 1 60); do "$curl" -fsS -m 1 "http://localhost:$rp/health" >/dev/null 2>&1 && break; sleep 0.1; done',
    '  if [ -n "$hdr" ]; then "$curl" -sS -m 30 -o "$d/$n.body" -w "%{time_total}" -H "content-type: application/json" -H "$hdr" --data-binary "@$d/$req.req" "http://localhost:$rp/v1/chat/completions" > "$d/$n.time"',
    '  else "$curl" -sS -m 30 -o "$d/$n.body" -w "%{time_total}" -H "content-type: application/json" --data-binary "@$d/$req.req" "http://localhost:$rp/v1/chat/completions" > "$d/$n.time"; fi',
    '  sleep 0.3; "$curl" -sS -m 5 -o "$d/$n.residency" "http://localhost:$rp/v1/residency"',
    '  kill "$r" "$l" "$e" 2>/dev/null; wait "$r" "$l" "$e" 2>/dev/null; }',
    'one main 2 main "" 0',
    'one expert 2 main "X-Tillandsias-Lane: expert" 3',
    'one field 0 field "" 6',
    'one experts 0 experts "" 9',
    'exit 0',
}
local r2 = sh.run("forge-start-router-lanes-calls", table.concat(drv2, "\n") .. "\n",
    { args = { ABS, ROOT .. "/" .. IMG .. "/opencode-router.mjs", curl, tostring(port() + 10) }, timeout_ms = 180000, strict = false })
local function sent(n) local _, c = rd(n .. ".log"):gsub("[^\n]+", ""); return c end
local function spans(n)
    local t = {}
    for line in rd(n .. ".spans"):gmatch("[^\n]+") do
        local ok, e = pcall(json.parse, line); if ok and type(e) == "table" then t[#t + 1] = e end
    end
    return t
end
local function secs(n) return tonumber(text.trim(rd(n .. ".time"))) or 999 end
local function got(n)
    local sp = spans(n)
    return n .. ": sent=" .. sent(n) .. " t=" .. secs(n) .. " body=" .. rd(n .. ".body"):sub(1, 160)
        .. " span=" .. (sp[1] and (tostring(sp[1].lane) .. "/" .. tostring(sp[1].outcome)) or "none")
        .. " | rc=" .. tostring(r2.code) .. " " .. rd("router.err"):sub(1, 200)
end
local ms, es = spans("main"), spans("expert")
arm("3 NO-WAIT main waits the back-off and is served (lane=chat); the same turn tagged lane=expert is busy at once, sends nothing, lane=expert",
    sent("main") == 1 and has(rd("main.body"), "SERVED-BY-STUB") and secs("main") >= 0.4
        and ms[1] ~= nil and ms[1].lane == "chat" and ms[1].outcome == "ok"
        and sent("expert") == 0 and has(rd("expert.body"), "busy") and secs("expert") < 0.3
        and es[1] ~= nil and es[1].lane == "expert" and es[1].outcome == "busy",
    got("main") .. " || " .. got("expert"))

local fl = rd("field.log")
local fs1 = spans("field")
local okr, res = pcall(json.parse, rd("field.residency"))
arm("4 FIELD a body lane:expert is the Experts lane, stripped before Lemonade, and /v1/residency lists the model under experts",
    sent("field") == 1 and not has(fl, '\\"lane\\"') and fs1[1] ~= nil and fs1[1].lane == "expert" and fs1[1].outcome == "ok"
        and okr and type(res) == "table" and type(res.experts) == "table" and res.experts[1] == WANTED,
    got("field") .. " log=" .. fl:sub(1, 200) .. " residency=" .. rd("field.residency"))

local el = rd("experts.experts.log")
local xs = spans("experts")
arm("5 PASSTHROUGH a tillandsias-experts/* turn reaches expert-serve tagged lane=expert; its span says lane=expert",
    has(el, '"lane_header":"expert"') and sent("experts") == 0 and xs[1] ~= nil and xs[1].lane == "expert" and xs[1].outcome == "ok",
    "expert-serve saw=" .. el:sub(1, 200) .. " " .. got("experts"))

-- 6 callers.
local pipe = read("crates/tillandsias-plan/src/pipeline.rs")
local post = fn_body(pipe:gsub("\npub fn http_post_json", "\nhttp_post_json() {\n", 1), "http_post_json")
local fp = read(IMG .. "/config-overlay/mcp/forge-plan.sh")
local untagged = {}
for line in code_lines(fp):gmatch("[^\n]+") do
    if line:find("curl ", 1, true) and (line:find("/embeddings", 1, true) or line:find("/chat/completions", 1, true))
        and not has(line, "FP_EXPERT_LANE_HEADER") then untagged[#untagged + 1] = text.trim(line) end
end
arm("6 CALLERS tillandsias-plan's Experts HTTP calls and forge-plan.sh's spec_answer curls carry X-Tillandsias-Lane: expert",
    has(pipe, 'pub const EXPERT_LANE_HEADER: &str = "X-Tillandsias-Lane: expert";') and has(pipe, "{EXPERT_LANE_HEADER}\\r\\n")
        and has(fp, 'FP_EXPERT_LANE_HEADER="X-Tillandsias-Lane: expert"') and #untagged == 0,
    "untagged=" .. table.concat(untagged, " ; ") .. " post_fn=" .. tostring(post ~= ""))

-- 7 negative control.
local neg_miss = {}
for _, lane in ipairs(LANES) do
    if not reaches(lane, neg_libc) then neg_miss[#neg_miss + 1] = lane end
end
local expect_static = 0
for _, lane in ipairs(LANES) do
    if lane ~= "entrypoint-forge-opencode.sh" and lane ~= "entrypoint-forge-local-models.sh" then expect_static = expect_static + 1 end
end
arm("7 NEG-LANE a lib-common.sh without the router start fails every lane but OpenCode's, and its live start leaves the port unanswered",
    neg_libc ~= LIBC and #neg_miss == expect_static and #neg_bad == 0,
    "neg_miss=" .. table.concat(neg_miss, ",") .. " expected=" .. expect_static .. " live_answered=" .. table.concat(neg_bad, " "))

-- 8-11: expert-serve's own model calls through the router (slice 3).
local negsrc = read(IMG .. "/opencode-router.mjs"):gsub('req.url === "/v1/embeddings"', 'req.url === "/v1/embeddings-REMOVED"', 1)
fs.write(REL .. "/router-neg.mjs", negsrc)
fs.write(REL .. "/embA.req", json.encode({ model = "Embed-A-GGUF", input = "search_query: which port?" }))
fs.write(REL .. "/embB.req", json.encode({ model = "Embed-B-GGUF", input = "search_query: which port?" }))
fs.write(REL .. "/chatW.req", json.encode({ model = WANTED, messages = { { role = "user", content = "explain" } } }))
local drv3 = {
    'export PATH="/usr/bin:/bin:$PATH"',
    'd="$1"; router="$2"; curl="$3"; base="$4"',
    -- name, router script, route, request; headers exactly as pipeline::http_post_json writes them
    'two() { n="$1"; rs="$2"; route="$3"; req="$4"; lp=$((base + $5)); rp=$((base + $5 + 1)); ep=$((base + $5 + 2)); : >"$d/$n.log"; : >"$d/$n.experts.log"; : >"$d/$n.spans"',
    '  node "$d/lemonade.mjs" "$lp" "$d/$n.log" embedfull 2>/dev/null & l=$!',
    '  node "$d/lemonade.mjs" "$ep" "$d/$n.experts.log" experts 2>/dev/null & e=$!',
    '  env OPENCODE_ROUTER_PORT="$rp" TILLANDSIAS_LEMONADE_URL="http://127.0.0.1:$lp/api/v1" OPENCODE_ROUTER_HOST_PROFILE=windows \\',
    '    TILLANDSIAS_EXPERT_SERVE_PORT="$ep" OPENCODE_ROUTER_DECISION_FILE="$d/$n.spans" OPENCODE_ROUTER_HARNESS=claude \\',
    '    OPENCODE_ROUTER_BACKOFF_UNIT_MS=300 OPENCODE_ROUTER_ROLES_FILE="$d/roles.json" OPENCODE_ROUTER_CLOUD_FILE="$d/none.txt" node "$rs" 2>>"$d/router.err" & r=$!',
    '  for i in $(seq 1 60); do "$curl" -fsS -m 1 "http://localhost:$rp/health" >/dev/null 2>&1 && break; sleep 0.1; done',
    '  "$curl" -sS -m 30 -o "$d/$n.body" -w "%{http_code} %{time_total}" -H "content-type: application/json" -H "X-Tillandsias-Lane: expert" -H "X-Tillandsias-Hop: expert-serve" --data-binary "@$d/$req.req" "http://localhost:$rp/v1/$route" > "$d/$n.time"',
    '  sleep 0.3; kill "$r" "$l" "$e" 2>/dev/null; wait "$r" "$l" "$e" 2>/dev/null; }',
    'two embed "$router" embeddings embA 0',
    'two chat "$router" chat/completions chatW 3',
    'two refuse "$router" embeddings embB 6',
    'two loop "$router" chat/completions experts 9',
    'two negembed "$d/router-neg.mjs" embeddings embA 12',
    'exit 0',
}
local r3 = sh.run("forge-start-router-serve-calls", table.concat(drv3, "\n") .. "\n",
    { args = { ABS, ROOT .. "/" .. IMG .. "/opencode-router.mjs", curl, tostring(port() + 40) }, timeout_ms = 180000, strict = false })
local function code_of(n) return tonumber((text.trim(rd(n .. ".time")):match("^(%d+)"))) or 0 end
local function got3(n)
    local sp = spans(n)
    return n .. ": code=" .. code_of(n) .. " sent=" .. sent(n) .. " body=" .. rd(n .. ".body"):sub(1, 160)
        .. " span=" .. (sp[1] and (tostring(sp[1].lane) .. "/" .. tostring(sp[1].outcome)) or "none")
        .. " | rc=" .. tostring(r3.code)
end
local main_rs = read("crates/tillandsias-plan/src/main.rs")
local function serve_static(src)
    local _, routed = src:gsub("cfg%.routed%(%)", "")
    return has(src, 'pub const EXPERT_HOP_HEADER: &str = "X-Tillandsias-Hop: expert-serve";')
        and has(src, "{EXPERT_HOP_HEADER}\\r\\n") and routed >= 2
        and has(main_rs, "router: tillandsias_plan::pipeline::RouterPolicy::Auto")
end
local es1, cs1 = spans("embed"), spans("chat")
arm("8 SERVE-VIA expert-serve resolves the router and tags its calls; an embedding and a chat sent as it sends them reach Lemonade through the router on lane=expert",
    serve_static(pipe)
        and code_of("embed") == 200 and has(rd("embed.log"), "/embeddings") and has(rd("embed.body"), "embedding")
        and es1[1] ~= nil and es1[1].lane == "expert" and es1[1].outcome == "ok"
        and code_of("chat") == 200 and has(rd("chat.body"), "SERVED-BY-STUB")
        and cs1[1] ~= nil and cs1[1].lane == "expert" and cs1[1].outcome == "ok",
    "static=" .. tostring(serve_static(pipe)) .. " " .. got3("embed") .. " || " .. got3("chat"))
arm("9 REFUSE an Experts embedding that would load into a full pool is refused 503 would_evict_main at once, nothing sent",
    code_of("refuse") == 503 and has(rd("refuse.body"), '"type":"would_evict_main"') and sent("refuse") == 0,
    got3("refuse"))
arm("10 NO-LOOP an expert-serve call naming tillandsias-experts/* is refused 508 and never reaches expert-serve",
    code_of("loop") == 508 and rd("loop.experts.log") == "" and sent("loop") == 0,
    got3("loop") .. " expert-serve saw=" .. rd("loop.experts.log"):sub(1, 120))
local neg_pipe = pipe:gsub("cfg%.routed%(%)", "cfg.clone_unrouted()")
arm("11 NEG-SERVE a router without the embeddings route answers 404 and sends nothing; a pipeline without routed() fails arm 8's static half",
    code_of("negembed") == 404 and sent("negembed") == 0 and not serve_static(neg_pipe) and serve_static(pipe),
    got3("negembed"))

-- 12: no load path in the forge (2778-dy4p).
local LOAD_PATHS = { "/v1/load", "/v1/pull", "/api/v1/load", "/api/v1/pull", "/api/v1/unload", "/api/pull" }
local noload_src = read(IMG .. "/opencode-router.mjs")
local negload = noload_src:gsub("if %(HOST_OWNED%.test%(", "if (false && HOST_OWNED.test(", 1)
fs.write(REL .. "/router-noload-neg.mjs", negload)
fs.write(REL .. "/pull.req", json.encode({ model = WANTED, model_name = WANTED, name = WANTED }))
local drv4 = {
    'export PATH="/usr/bin:/bin:$PATH"',
    'd="$1"; router="$2"; curl="$3"; base="$4"; shift 4',
    'four() { n="$1"; rs="$2"; lp=$((base + $3)); rp=$((base + $3 + 1)); : >"$d/$n.log"; : >"$d/$n.spans"; : >"$d/$n.codes"',
    '  node "$d/lemonade.mjs" "$lp" "$d/$n.log" 0 2>/dev/null & l=$!',
    '  env OPENCODE_ROUTER_PORT="$rp" TILLANDSIAS_LEMONADE_URL="http://127.0.0.1:$lp/api/v1" OPENCODE_ROUTER_HOST_PROFILE=windows \\',
    '    OPENCODE_ROUTER_DECISION_FILE="$d/$n.spans" OPENCODE_ROUTER_HARNESS=claude OPENCODE_ROUTER_ROLES_FILE="$d/roles.json" \\',
    '    OPENCODE_ROUTER_CLOUD_FILE="$d/none.txt" node "$rs" 2>>"$d/router.err" & r=$!',
    '  for i in $(seq 1 60); do "$curl" -fsS -m 1 "http://localhost:$rp/health" >/dev/null 2>&1 && break; sleep 0.1; done',
    '  for p in $PATHS; do "$curl" -sS -m 10 -o "$d/$n.one" -w "%{http_code}" -H "content-type: application/json" --data-binary "@$d/pull.req" "http://localhost:$rp$p" >> "$d/$n.codes"; printf " %s " "$p" >> "$d/$n.codes"; cat "$d/$n.one" >> "$d/$n.codes"; printf "\\n" >> "$d/$n.codes"; done',
    '  sleep 0.2; kill "$r" "$l" 2>/dev/null; wait "$r" "$l" 2>/dev/null; }',
    'PATHS="$*"',
    'four noload "$router" 0',
    'four negload "$d/router-noload-neg.mjs" 3',
    'exit 0',
}
local args4 = { ABS, ROOT .. "/" .. IMG .. "/opencode-router.mjs", curl, tostring(port() + 70) }
for _, p in ipairs(LOAD_PATHS) do args4[#args4 + 1] = p end
sh.run("forge-start-router-no-load", table.concat(drv4, "\n") .. "\n", { args = args4, timeout_ms = 120000, strict = false })
local function refused_all(n)
    local lines, bad = 0, {}
    for line in rd(n .. ".codes"):gmatch("[^\n]+") do
        lines = lines + 1
        local code, path = line:match("^(%d+) (%S+)")
        if code ~= "403" or not has(line, '"type":"host_owns_load"')
            or not has(line, "refused:local-router:host-owns-load:" .. tostring(path)) then bad[#bad + 1] = line:sub(1, 120) end
    end
    return lines == #LOAD_PATHS and #bad == 0, table.concat(bad, " ; ")
end
local ok_noload, why_noload = refused_all("noload")
local neg_typed = has(rd("negload.codes"), "host_owns_load")
local _, neg404 = rd("negload.codes"):gsub("\n404 ", "")
neg404 = neg404 + (rd("negload.codes"):sub(1, 4) == "404 " and 1 or 0)
arm("12 NO-LOAD the in-forge router refuses load/pull/unload typed (host_owns_load) and sends nothing to Lemonade; a copy without the refusal answers 404 untyped",
    ok_noload and rd("noload.log") == "" and negload ~= noload_src and not neg_typed and neg404 == #LOAD_PATHS,
    "noload: " .. why_noload .. " sent=" .. rd("noload.log"):sub(1, 120) .. " | neg typed=" .. tostring(neg_typed) .. " neg404=" .. neg404
        .. " codes=" .. rd("noload.codes"):sub(1, 200))

proc.run({ argv = { "rm", "-rf", ABS } })
if #failed > 0 then verdict.emit("violation:" .. NAME .. ":" .. #failed .. "-failed", 1) end
verdict.emit("ok:" .. NAME .. ":" .. passed .. " arms", 0)
