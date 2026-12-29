#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:2995-u4dq, order:2839-asi9, order:2828-f77a, order:2812-hm9s, order:2657-2i7f
--
-- test-forge-expert-corpus-build-window.lua — while forge-expert-corpus.sh
-- builds or publishes a non-tillandsias project's index, the experts answer
-- the typed not-ready, never unsupported.
--
-- MEASURED 2026-12-12 on doris-windows (a fresh demon_attack Local Models
-- forge, trunk b26290df0): forge-expert-corpus.sh built 3724 chunks
-- 19:07-19:16Z; experts_retrieve answered confidence "unsupported" at
-- 19:16:24-31Z with no not-ready and no retry_after_s, and the agent built its
-- own index. The producer took no lock and wrote no .build.progress, and a
-- fresh forge has no `current` until the first publish, so the whole cold
-- build read as "no index".
--
--   1 MID-BATCH    the fake embedder holds batch 2 of 3 and runs the readers:
--                  tillandsias-plan experts-retrieve answers
--                  not-ready:spec-index:building:2/6 with retry_after_s, and
--                  forge-plan.sh's spec_index_not_ready agrees (same token,
--                  same retry_after_s)
--   2 PUBLISH      held at the last step before publish (vectors complete, no
--                  `current` yet): both readers answer not-ready 6/6
--   3 PUBLISHED    after the build exits: retrieved, and no marker or lock left
--   4 NEGATIVE     a copy with the `# 2839-asi9:marker` lines stripped: the same
--                  mid-batch reader answers unsupported (the doris defect)
--   5 STALE LOCK   a lock whose pid is dead on this host is reclaimed and the
--                  build runs; a live owner's lock is respected (already-building)
--   6 AGREEMENT    the progress format and the owner convention (pid + host,
--                  STALE_S default) are the same in spec-index-ensure.sh
--   7 DEAD FORGE   every forge of a project has one hostname. A lock with this
--                  hostname, a pid alive here and an old heartbeat, with no
--                  `current`: neither reader says not-ready, and the build reclaims it
--   8 HEARTBEAT    a batch refreshes the lock AND the staging dir, so age never
--                  counts against a live builder
--   9 EMBED OWNER  the background project embed's lock names the process that
--                  runs it, not the script that has already exited
--
-- Hermetic: the REAL images/default/forge-expert-corpus.sh, the REAL
-- tillandsias-plan reader and the REAL spec_index_not_ready (awk-cut from
-- forge-plan.sh). The chunker and the embedder are fakes; no model is pulled.

local fixture = require "common.fixture"
local T = fixture.new("forge-expert-corpus-build-window")
local SH = fixture.posix_shell()
local ROOT = fixture.repo_root()
local SRC = fs.read(ROOT .. "/images/default/forge-expert-corpus.sh")
local ENSURE = fs.read(ROOT .. "/scripts/spec-index-ensure.sh")
local FPLAN = fs.read(ROOT .. "/images/default/config-overlay/mcp/forge-plan.sh")
if not SRC or not ENSURE or not FPLAN then T:refuse("no-subject", "a subject script is unreadable") end
for _, t in ipairs{ "node", "jq", "git", "curl" } do
    if not fixture.which(t) then T:skip("no-" .. t) end
end
local PLAN = fixture.plan_binary()
if not PLAN or PLAN == "" then T:skip("no-plan-binary") end
local function has(s, n) return (s or ""):find(n, 1, true) ~= nil end

local W = T:scratch()
for _, d in ipairs{ "planbin", "bin", "home", "co", "project/docs" } do fs.mkdir(W.rel .. "/" .. d) end
fs.write(W.rel .. "/fec.sh", SRC)
-- NEGATIVE: the marker writes stripped (each is one tagged line).
local stripped, nstrip = SRC:gsub("[^\n]*# 2839%-asi9:marker\n", "")
fs.write(W.rel .. "/fec-nomarker.sh", stripped)
local cut = FPLAN:match("\n(spec_index_not_ready%(%) {\n.-\n}\n)")
if not cut or nstrip < 3 then T:refuse("setup-failed", "reader cut or marker lines not found (" .. nstrip .. ")") end
fs.write(W.rel .. "/shell-reader.sh", cut .. 'spec_index_not_ready "$FORGE_SPEC_INDEX_ROOT" "q" || echo none\n')
fs.write(W.rel .. "/project/docs/a.md", "# A\nalpha\n")
fs.write(W.rel .. "/chunks.jsonl", table.concat({
    '{"id":0,"path":"docs/a.md","line_start":1,"line_end":1,"kind":"section","key":"k0","content_hash":"h1","text":"alpha build window"}',
    '{"id":1,"path":"docs/a.md","line_start":2,"line_end":2,"kind":"section","key":"k1","content_hash":"h2","text":"bravo build window"}',
    '{"id":2,"path":"docs/a.md","line_start":3,"line_end":3,"kind":"section","key":"k2","content_hash":"h3","text":"charlie build window"}',
    '{"id":3,"path":"docs/a.md","line_start":4,"line_end":4,"kind":"section","key":"k3","content_hash":"h4","text":"delta build window"}',
    '{"id":4,"path":"docs/a.md","line_start":5,"line_end":5,"kind":"section","key":"k4","content_hash":"h5","text":"echo build window"}',
    '{"id":5,"path":"docs/a.md","line_start":6,"line_end":6,"kind":"section","key":"k5","content_hash":"h6","text":"foxtrot build window"}' }, "\n") .. "\n")
-- `spec-index` is the chunker fake; every other subcommand is the real binary.
fs.write(W.rel .. "/planbin/tillandsias-plan", [=[#!/usr/bin/env bash
if [ "$1" = spec-index ]; then
  out=""; while [ $# -gt 0 ]; do [ "$1" = --out ] && out="$2"; shift; done
  cp "$CHUNKS" "$out/chunks.jsonl"; [ "${PROJECT_QUEUE:-}" = 1 ] && echo '{}' > "$out/project.jsonl"; exit 0
fi
if [ "$1" = project-embed ]; then echo "$(cat "$3/.embed.lock/pid") $PPID" > "$OUT/owner.tmp"; mv "$OUT/owner.tmp" "$OUT/owner"; exit 0; fi
exec "$REAL_PLAN" "$@"
]=])
-- readers.sh <tag>: both real readers, answers recorded under out/<tag>.*
-- FEC_IN_READER: the Rust reader itself runs `git rev-parse HEAD` (freshness
-- age), so without it the post-publish "after" read re-fires the publish hook
-- and overwrites publish.* with an answer taken after `current` flipped.
fs.write(W.rel .. "/readers.sh", [=[#!/usr/bin/env bash
export FEC_IN_READER=1
"$REAL_PLAN" experts-retrieve -- "what is the build window" > "$OUT/$1.rust" 2>/dev/null
bash "$W/shell-reader.sh" > "$OUT/$1.shell" 2>/dev/null
exit 0
]=])
-- A fake git: `rev-parse HEAD` is the last step before publish; HOLD_PUBLISH
-- runs the readers there. Everything else is the real git.
fs.write(W.rel .. "/bin/git", [=[#!/usr/bin/env bash
case "$*" in *"rev-parse HEAD"*)
  [ "${HOLD_PUBLISH:-}" = 1 ] && [ -z "${FEC_IN_READER:-}" ] && bash "$W/readers.sh" publish
  echo 0123456789abcdef0123456789abcdef01234567; exit 0 ;;
esac
exec "$REAL_GIT" "$@"
]=])
-- The fake embedder. Batch 1 takes ~1.2 s (so a rate is measured); batch 2,
-- with HOLD_BATCH=1, runs the readers before it answers. Every vector is the
-- same unit vector, so a query matches with cosine 1.
fs.write(W.rel .. "/embed.js", [=[
const http=require("http"),cp=require("child_process"),fs=require("fs");let n=0;
const R=process.env.FORGE_SPEC_INDEX_ROOT;
const pids=()=>fs.readdirSync(R).filter(d=>/^\.build\.(lock|[A-Za-z0-9]{6})$/.test(d)&&fs.existsSync(R+"/"+d+"/pid"));
const old=()=>{const t=Date.now()/1000-7200;for(const d of pids())fs.utimesSync(R+"/"+d+"/pid",t,t)};
const ages=()=>fs.writeFileSync(process.env.OUT+"/ages",pids().map(d=>(d===".build.lock"?"lock":"staging")+(Date.now()-fs.statSync(R+"/"+d+"/pid").mtimeMs<600000?"=fresh":"=old")).sort().join(" "));
http.createServer((q,s)=>{let b="";q.on("data",d=>b+=d).on("end",()=>{s.setHeader("content-type","application/json");
if(q.url.endsWith("/models"))return s.end(JSON.stringify({data:[{id:"fake-embed"}]}));
const j=JSON.parse(b||"{}");const ins=Array.isArray(j.input)?j.input:[j.input];
const reply=()=>s.end(JSON.stringify({data:ins.map((t,i)=>({index:i,embedding:[1,0,0]}))}));
if(!Array.isArray(j.input)||ins.length!==2)return reply();
n++;if(n===1){old();return setTimeout(reply,1200)}
if(n===2)ages();
if(n===2&&process.env.HOLD_BATCH==="1")cp.execFileSync("bash",[process.env.W+"/readers.sh","batch"]);
reply()})}).listen(+process.env.PORT,"localhost",()=>console.log("listening"));]=])
-- go.sh <script> <port>: start the embedder, seed a lock (SEED_LOCK=dead|live),
-- run the producer, run the post-publish reader, stop the embedder.
fs.write(W.rel .. "/go.sh", [=[#!/usr/bin/env bash
W="$(cd "$1" && pwd)"; S="$2"; P="$3"; export W
export REAL_GIT="$(command -v git)"; PATH="$W/bin:$PATH"
mkdir -p "$OUT" "$FORGE_SPEC_INDEX_ROOT"
PORT="$P" node "$W/embed.js" > "$OUT/embed.log" 2>&1 & srv=$!
for i in $(seq 1 50); do curl -fsS -m 1 "http://localhost:$P/v1/models" >/dev/null 2>&1 && break; sleep 0.1; done
case "${SEED_LOCK:-}" in
  dead) d="$(sh -c 'echo $$')"; mkdir -p "$FORGE_SPEC_INDEX_ROOT/.build.lock"
        echo "$d" > "$FORGE_SPEC_INDEX_ROOT/.build.lock/pid"; uname -n > "$FORGE_SPEC_INDEX_ROOT/.build.lock/host" ;;
  live) mkdir -p "$FORGE_SPEC_INDEX_ROOT/.build.lock"
        echo "$$" > "$FORGE_SPEC_INDEX_ROOT/.build.lock/pid"; uname -n > "$FORGE_SPEC_INDEX_ROOT/.build.lock/host" ;;
  dead-forge) L="$FORGE_SPEC_INDEX_ROOT/.build.lock"; mkdir -p "$L"; echo "$$" > "$L/pid"; uname -n > "$L/host"
        echo "2 6 6" > "$FORGE_SPEC_INDEX_ROOT/.build.progress"
        touch -d "@$(( $(date +%s) - 7200 ))" "$L/pid" "$FORGE_SPEC_INDEX_ROOT/.build.progress"
        bash "$W/readers.sh" seeded ;;
esac
bash "$S" build "$W/project"
[ "${PROJECT_QUEUE:-}" = 1 ] && for i in $(seq 1 100); do [ -e "$OUT/owner" ] && break; sleep 0.1; done
bash "$W/readers.sh" after
ls -a "$FORGE_SPEC_INDEX_ROOT" | tr '\n' ' ' > "$OUT/after.ls"
kill $srv 2>/dev/null; wait 2>/dev/null; exit 0
]=])
T:must{ "chmod", "+x", W.abs .. "/planbin/tillandsias-plan", W.abs .. "/bin/git", W.abs .. "/readers.sh", W.abs .. "/go.sh" }

local base_port = 31000 + (time.now_ms() % 8000)
local runs = 0
local function build(o)
    runs = runs + 1
    local tag = "r" .. runs
    local env = {
        CHUNKS = W.abs .. "/chunks.jsonl", REAL_PLAN = PLAN, OUT = W.abs .. "/out-" .. tag,
        HOLD_BATCH = o.batch and "1" or "", HOLD_PUBLISH = o.publish and "1" or "", SEED_LOCK = o.lock or "",
        PROJECT_QUEUE = o.project and "1" or "",
        FORGE_SPEC_INDEX_ROOT = W.abs .. "/index-" .. tag, FORGE_EXPERTS_BIN_DIR = W.abs .. "/planbin",
        TILLANDSIAS_EXPERT_CORPUS_ROOT = W.abs .. "/corpus-" .. tag, TILLANDSIAS_CHEATSHEETS_IMAGE = W.abs .. "/none",
        HOME = W.abs .. "/home", XDG_CACHE_HOME = W.abs .. "/home/.cache",
        TILLANDSIAS_SPEC_INDEX_CHECKOUT = W.abs .. "/co", TILLANDSIAS_SPEC_INDEX_NO_PODMAN = "1",
        TILLANDSIAS_SPEC_INDEX_BATCH = "2",
        TILLANDSIAS_EMBED_ENDPOINT = "http://localhost:" .. (base_port + runs) .. "/v1",
        TILLANDSIAS_EMBED_MODEL = "fake-embed", TILLANDSIAS_EMBED_DOC_PREFIX = "" }
    local r = T:run{ SH, W.abs .. "/go.sh", W.abs, W.abs .. "/" .. (o.script or "fec.sh"), tostring(base_port + runs),
        timeout_ms = 120000, env_unset = { "TILLANDSIAS_*", "FORGE_SPEC_INDEX_*", "FORGE_EXPERTS_*" }, env = env }
    local res = { out = "", tag = tag }
    if r.status ~= "exited" then res.out = "run did not exit: " .. tostring(r.status); return res end
    res.out = (r.stdout or "") .. (r.stderr or "")
    local o_rel = W.rel .. "/out-" .. tag .. "/"
    for _, k in ipairs{ "batch.rust", "batch.shell", "publish.rust", "publish.shell", "after.rust", "after.ls",
        "seeded.rust", "seeded.shell", "ages", "owner" } do
        res[k] = fs.exists(o_rel .. k) and (fs.read(o_rel .. k) or "") or ""
    end
    return res
end
local function retry_of(s) return tonumber((s or ""):match('"retry_after_s":%s*(%d+)')) end
local function show(r, ...)
    local parts = { r.out }
    for _, k in ipairs{ ... } do parts[#parts + 1] = k .. ": " .. tostring(r[k]) end
    return table.concat(parts, "\n")
end

local a = build{ batch = true }
T:arm("1 MID-BATCH both readers answer not-ready:spec-index:building:2/6 with the same retry_after_s",
    has(a["batch.rust"], "not-ready:spec-index:building:2/6") and retry_of(a["batch.rust"]) ~= nil
        and has(a["batch.shell"], "not-ready:spec-index:building:2/6")
        and retry_of(a["batch.shell"]) == retry_of(a["batch.rust"]) and has(a.out, "ok:expert-corpus:built:6"),
    show(a, "batch.rust", "batch.shell"))
local b = build{ publish = true }
T:arm("2 PUBLISH held before `current` flips, both readers answer not-ready 6/6",
    has(b["publish.rust"], "not-ready:spec-index:building:6/6") and has(b["publish.shell"], "not-ready:spec-index:building:6/6")
        and has(b.out, "ok:expert-corpus:built:6"), show(b, "publish.rust", "publish.shell"))
T:arm("3 PUBLISHED after the build the reader answers retrieved and no marker or lock is left",
    has(a["after.rust"], '"confidence":"retrieved"') and has(b["after.rust"], '"confidence":"retrieved"')
        and not has(a["after.ls"], ".build.") and not has(b["after.ls"], ".build."), show(b, "after.rust", "after.ls"))
local c = build{ batch = true, script = "fec-nomarker.sh" }
T:arm("4 NEGATIVE without the marker writes the mid-batch reader answers unsupported",
    has(c["batch.rust"], '"confidence":"unsupported"') and not has(c["batch.rust"], "not-ready")
        and has(c["batch.shell"], "none"), show(c, "batch.rust", "batch.shell"))
local d = build{ lock = "dead" }
local e = build{ lock = "live" }
T:arm("5 STALE LOCK a dead owner's lock is reclaimed; a live owner's is respected",
    has(d.out, "reclaimed stale build lock") and has(d.out, "ok:expert-corpus:built:6")
        and has(e.out, "skip:expert-corpus:already-building") and not has(e.out, "reclaimed"), d.out .. "\n" .. e.out)
-- 6 AGREEMENT: the two producers write one format and one owner convention.
local agree = has(ENSURE, [[printf '%s %s %s %s\n' "$_embed_done" "$n_todo" "$n_chunks" "$_embed_started" > "$INDEX_ROOT/.build.progress"]])
    and has(SRC, [[fs.writeFileSync(prog+".tmp",done+" "+texts.length+" "+texts.length+" "+started+"\n")]])
    and has(ENSURE, [[printf '0 %s %s %s\n' "$n_chunks" "$n_chunks" "$(date +%s)" > "$INDEX_ROOT/.build.progress"]])
    and has(SRC, [[printf '0 %s %s %s\n' "$n" "$n" "$started" > "$root/.build.progress"]])
    and has(ENSURE, [[_si_claim() { printf '%s\n' "$$" > "$1/pid"; printf '%s\n' "$_SI_HOST" > "$1/host"; }]])
    and has(SRC, [[fec_claim() { printf '%s\n' "$$" > "$1/pid"; printf '%s\n' "$FEC_HOST" > "$1/host"; }]])
    and has(ENSURE, [[LOCK_DIR="$INDEX_ROOT/.build.lock"]]) and has(SRC, [[FEC_LOCK="$root/.build.lock"]])
    and has(ENSURE, "${TILLANDSIAS_SPEC_INDEX_STALE_S:-900}") and has(SRC, "${TILLANDSIAS_SPEC_INDEX_STALE_S:-900}")
    and has(ENSURE, "touch \"$LOCK_DIR/pid\"") and has(SRC, "fs.utimesSync(f,t,t)")
T:arm("6 AGREEMENT progress format, lock name, owner pid+host and STALE_S match spec-index-ensure.sh", agree,
    "a pinned line drifted in spec-index-ensure.sh or forge-expert-corpus.sh")
local f = build{ lock = "dead-forge" }
T:arm("7 DEAD FORGE an old lock with this hostname and a live pid blocks neither reader nor the next build",
    f["seeded.rust"] ~= "" and not has(f["seeded.rust"], "not-ready") and has(f["seeded.shell"], "none")
        and has(f.out, "reclaimed stale build lock") and has(f.out, "ok:expert-corpus:built:6"),
    show(f, "seeded.rust", "seeded.shell"))
f = build{ project = true }
T:arm("8 HEARTBEAT a batch refreshes the lock and the staging dir", f.ages == "lock=fresh staging=fresh", show(f, "ages"))
local holder, runner = (f.owner or ""):match("^(%d+) (%d+)")
T:arm("9 EMBED OWNER the project embed's lock names the process that runs it", holder ~= nil and holder == runner, show(f, "owner"))
T:finish()
