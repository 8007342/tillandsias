#!/usr/bin/env -S tillandsias-plan script run
-- @trace order:3121-wbzz, order:2934-qdpy, order:2657-2i7f
--
-- test-forge-expert-corpus-prune.lua — forge-expert-corpus.sh keeps two copies
-- of a project's index, not one per commit.
--
-- MEASURED 2026-12-31 on macuahuitl: 27 copies, about 40 GB, in one project's
-- spec-index; free space on the drive all forges share fell from 64 to 35 GB
-- in two hours. The script published <root>/<fp>/ and never deleted one.
--
--   1 PUBLISH      a commit publishes a new copy: that one and the one before
--                  it stay, five older ones go
--   2 START        `prune` alone (no endpoint, no commit) does the same, takes
--                  a killed build's staging with it and leaves a live one.
--                  Here and in 3 the live owner's pid does not exist HERE: it
--                  is in another forge, and every forge has one hostname
--   3 EMBED LOCK   an old copy whose project embed is alive stays; the same
--                  copy goes once that lock is stale
--   4 GRACE        a copy replaced a moment ago stays (a reader may be in it)
--   5 NO CURRENT   `current` missing, or naming no complete copy: nothing goes
--   6 NAMES        only fingerprint-named directories are ever candidates
--   7 READ-ONLY    a root that cannot be written is left alone, exit 0
--   8 LOW SPACE    no build starts, `current` still names the served copy, the
--                  reason is printed once; with room again the build runs
--   9 RE-PUBLISH   returning to an older corpus serves that copy again, and
--                  the copy it replaces is the one kept beside it
--  10 RACE         `current` moves to a copy as it is dropped: it is put back
--  11 WIRED        a forge start prunes before it waits for an endpoint
--
-- Hermetic: the REAL script with a fake chunker, embedder and df.

local fixture = require "common.fixture"
local T = fixture.new("forge-expert-corpus-prune")
local SH = fixture.posix_shell()
local SRC = fs.read(fixture.repo_root() .. "/images/default/forge-expert-corpus.sh")
if not SRC then T:refuse("no-subject", "forge-expert-corpus.sh is unreadable") end
for _, t in ipairs{ "node", "git", "curl", "sha256sum" } do
    if not fixture.which(t) then T:skip("no-" .. t) end
end
local function has(s, n) return (s or ""):find(n, 1, true) ~= nil end
local W = T:scratch()
for _, d in ipairs{ "planbin", "bin", "home", "project" } do fs.mkdir(W.rel .. "/" .. d) end
fs.write(W.rel .. "/fec.sh", SRC)
fs.write(W.rel .. "/project/a.md", "# A\n")
fs.write(W.rel .. "/planbin/tillandsias-plan", [=[#!/usr/bin/env bash
if [ "$1" = spec-index ]; then
  out=""; while [ $# -gt 0 ]; do [ "$1" = --out ] && out="$2"; shift; done
  printf '{"id":0,"path":"a.md","text":"%s"}\n' "$CORPUS" > "$out/chunks.jsonl"
fi
exit 0
]=])
fs.write(W.rel .. "/bin/df", [=[#!/usr/bin/env bash
echo "Filesystem 1024-blocks Used Available Capacity Mounted on"
echo "/dev/x 999999999 1 ${FAKE_FREE_KB:-500000000} 1% /"
]=])
-- With RACE set, `current` moves to that copy right after it is renamed aside.
fs.write(W.rel .. "/bin/mv", [=[#!/usr/bin/env bash
/usr/bin/mv "$@"; rc=$?
case "$*" in */.build.prune.*."${RACE:-none}") echo "$RACE" > "$FORGE_SPEC_INDEX_ROOT/current" ;; esac
exit $rc
]=])
fs.write(W.rel .. "/embed.js", [=[
const http=require("http");http.createServer((q,s)=>{let b="";q.on("data",d=>b+=d).on("end",()=>{
if(q.url.endsWith("/models"))return s.end(JSON.stringify({data:[{id:"fake-embed"}]}));
s.end(JSON.stringify({data:JSON.parse(b).input.map((t,i)=>({index:i,embedding:[1,0]}))}))})}).listen(+process.env.PORT,"localhost");]=])
-- lib.sh: seed <fp> <age-s> makes a complete copy of that age.
fs.write(W.rel .. "/lib.sh", [=[
W="$(cd "$1" && pwd)"; R="$W/$2"; PATH="$W/bin:$PATH"; export FORGE_SPEC_INDEX_ROOT="$R"; mkdir -p "$R"
ago() { touch -d "@$(( $(date +%s) - $1 ))" "${@:2}"; }
seed() { mkdir -p "$R/$1"; echo '{}' > "$R/$1/chunks.jsonl"; echo '[1,0]' > "$R/$1/vectors.jsonl"
  echo "$1" > "$R/$1/.fingerprint"; ago "$2" "$R/$1"/* "$R/$1/.fingerprint" "$R/$1"; }
six() { for i in 1 2 3 4 5 6; do seed "00000000000000a$i" $(( 90000 - i * 9000 )); done; echo 00000000000000a6 > "$R/current"; }
fec() { bash "$W/fec.sh" "$@"; echo "rc=$?"; }
names() { echo "$1:$(cd "$R" && ls -A | grep -v '^\.\|^current$' | tr '\n' ' ')"; }
serve() { PORT="$1" node "$W/embed.js" & srv=$!; trap 'kill $srv 2>/dev/null' EXIT
  for i in $(seq 1 50); do curl -fsS -m 1 "http://localhost:$1/v1/models" >/dev/null 2>&1 && break; sleep 0.1; done; }
fp() { { printf '{"id":0,"path":"a.md","text":"%s"}\n' "$1"; printf '\n%s\n%s\n' fake-embed ""; } | sha256sum | cut -c1-16; }
]=])
T:must{ "chmod", "+x", W.abs .. "/planbin/tillandsias-plan", W.abs .. "/bin/df", W.abs .. "/bin/mv" }

local port, runs = 40000 + (time.now_ms() % 8000), 0
local function run(body)
    runs = runs + 1
    fs.write(W.rel .. "/arm" .. runs .. ".sh", '. "$1/lib.sh"\n' .. body .. "\n")
    local r = T:run{ SH, W.abs .. "/arm" .. runs .. ".sh", W.abs, "index" .. runs, timeout_ms = 60000,
        env_unset = { "TILLANDSIAS_*", "FORGE_SPEC_INDEX_*", "FORGE_EXPERTS_*" },
        env = { HOME = W.abs .. "/home", FORGE_EXPERTS_BIN_DIR = W.abs .. "/planbin", PORT = tostring(port + runs),
            TILLANDSIAS_EXPERT_CORPUS_ROOT = W.abs .. "/corpus" .. runs, TILLANDSIAS_CHEATSHEETS_IMAGE = W.abs .. "/none",
            TILLANDSIAS_FORGE_FACTS = W.abs .. "/none", TILLANDSIAS_EMBED_MODEL = "fake-embed",
            TILLANDSIAS_EMBED_ENDPOINT = "http://localhost:" .. (port + runs) .. "/v1" } }
    return (r.stdout or "") .. (r.stderr or "")
end
-- names() of the fixed ids, by their last digit; anything else counts as new.
local function kept(out, tag)
    local line = ("\n" .. out):match("\n" .. tag .. ":([^\n]*)") or "?"
    return (line:gsub("00000000000000a", ""):gsub("%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x%x", "new"):gsub("%s+$", ""))
end

local o = run[[six; serve "$PORT"; CORPUS=one fec build "$W/project"; names k; echo "cur=$([ "$(cat "$R/current")" = "$(fp one)" ] && echo new)"]]
local k = kept(o, "k")
T:arm("1 PUBLISH the new copy and the one before it stay, older ones go",
    has(o, "ok:expert-corpus:built:1") and has(o, "cur=new") and (k == "6 new" or k == "new 6"), o)

o = run[[six; mkdir "$R/.build.dead01" "$R/.build.live01"; for d in dead01 live01; do uname -n > "$R/.build.$d/host"; done
echo $$ > "$R/.build.dead01/pid"; ago 7200 "$R/.build.dead01/pid"; echo 999999999 > "$R/.build.live01/pid"
unset TILLANDSIAS_EMBED_ENDPOINT; fec prune; names k; ls -A "$R" | grep '^.build' ]]
T:arm("2 START prune alone keeps current and the one before it, and clears dead staging only",
    kept(o, "k") == "5 6" and has(o, "rc=0") and has(o, ".build.live01") and not has(o, ".build.dead01"), o)

o = run[[six; mkdir "$R/00000000000000a2/.embed.lock"; uname -n > "$R/00000000000000a2/.embed.lock/host"; echo 999999999 > "$R/00000000000000a2/.embed.lock/pid"
fec prune; names live; ago 7200 "$R/00000000000000a2/.embed.lock/pid"; fec prune; names stale]]
T:arm("3 EMBED LOCK a live project embed keeps its copy, a stale lock does not",
    kept(o, "live") == "2 5 6" and kept(o, "stale") == "5 6", o)

o = run[[six; touch "$R/00000000000000a3/.superseded"; fec prune; names young; ago 7200 "$R/00000000000000a3/.superseded"; fec prune; names old]]
T:arm("4 GRACE a copy replaced a moment ago stays until the grace is over",
    kept(o, "young") == "3 5 6" and kept(o, "old") == "5 6", o)

o = run[[six; rm "$R/current"; fec prune; names none; echo 00000000000000ff > "$R/current"; fec prune; names dangling
echo 00000000000000a6 > "$R/current"; : > "$R/00000000000000a6/vectors.jsonl"; fec prune; names empty]]
T:arm("5 NO CURRENT without a complete served copy nothing is deleted", kept(o, "none") == "1 2 3 4 5 6"
    and kept(o, "dangling") == "1 2 3 4 5 6" and kept(o, "empty") == "1 2 3 4 5 6" and has(o, "rc=0"), o)

o = run[[six; mkdir "$R/notes" "$R/.chunk-store"; ago 90000 "$R/notes" "$R/.chunk-store"; mkdir "$W/outside"; ln -s "$W/outside" "$R/00000000000000b1"
fec prune; ls -A "$R" | tr '\n' ' '; [ -d "$W/outside" ] && echo outside-kept]]
T:arm("6 NAMES other directories and links are never candidates", has(o, "notes") and has(o, ".chunk-store")
    and has(o, "00000000000000b1") and has(o, "outside-kept") and not has(o, "00000000000000a1"), o)

o = run[[six; chmod a-w "$R"; if [ -w "$R" ]; then echo root-user; fi; fec prune; names k; chmod u+w "$R"]]
T:arm("7 READ-ONLY an unwritable root is left alone",
    has(o, "root-user") or (kept(o, "k") == "1 2 3 4 5 6" and has(o, "rc=0")), o)

o = run[[six; serve "$PORT"; export FAKE_FREE_KB=2000000; export CORPUS=two; fec build "$W/project"; fec build "$W/project"; echo "cur=$(cat "$R/current")"
names low; export FAKE_FREE_KB=500000000; fec build "$W/project"; echo "then=$([ "$(cat "$R/current")" = "$(fp two)" ] && echo new)"]]
local _, said = o:gsub("free space is low", "")
local _, skips = o:gsub("skip:expert%-corpus:low%-space", "")
T:arm("8 LOW SPACE no build, the served copy stays, the reason is printed once, and room again builds",
    skips == 2 and said == 1 and has(o, "cur=00000000000000a6") and kept(o, "low") == "5 6" and has(o, "then=new"), o .. "\nsaid=" .. said)

o = run[[serve "$PORT"; export TILLANDSIAS_SPEC_INDEX_PRUNE_GRACE_S=0
for c in one two one three; do CORPUS=$c fec build "$W/project"; sleep 1.1; done
echo "cur=$([ "$(cat "$R/current")" = "$(fp three)" ] && echo three)"; [ -d "$R/$(fp one)" ] && echo has-one; [ -d "$R/$(fp two)" ] && echo has-two]]
T:arm("9 RE-PUBLISH the copy served before is the one kept, not the newest built",
    has(o, "ok:expert-corpus:fresh:1") and has(o, "cur=three") and has(o, "has-one") and not has(o, "has-two"), o)

o = run[[six; export RACE=00000000000000a2; fec prune; names k; echo "cur=$(cat "$R/current")"; ls -A "$R/00000000000000a2" | tr '\n' ' ']]
T:arm("10 RACE a copy `current` comes to name while it is being dropped is put back whole",
    has(kept(o, "k"), "2") and has(o, "cur=00000000000000a2") and has(o, "chunks.jsonl vectors.jsonl") and not has(o, "pid"), o)

local LIB = fs.read(fixture.repo_root() .. "/images/default/lib-common.sh") or ""
local fn = LIB:match("\n(ensure_forge_spec_index%(%) {\n.-\n}\n)")
if not fn then T:refuse("setup-failed", "ensure_forge_spec_index not found in lib-common.sh") end
fs.write(W.rel .. "/ensure.sh", fn)
o = run[[six; . "$W/ensure.sh"; resolve_embed_endpoint() { return 1; }; unset TILLANDSIAS_EMBED_ENDPOINT
export FORGE_EMBED_REPROBE_WAIT=0 FORGE_EMBED_RETRY_MAX=0 FORGE_EXPERT_CORPUS_SH="$W/fec.sh"; cd "$W/project"; ensure_forge_spec_index; names k]]
T:arm("11 WIRED a forge start with no embed endpoint still drops old copies",
    has(o, "skipped (no-embed-endpoint)") and kept(o, "k") == "5 6", o)
T:finish()
