#!/usr/bin/env bash
# @trace spec:expert-serve-grounded-pipeline, spec:inference-policy-router
#
# forge-expert-corpus.sh — the Local Experts corpus for a project that carries
# no spec-index producer of its own (order 2657-2i7f).
#
# WHY. expert-serve (tillandsias-plan expert-serve, 127.0.0.1:11436) answers
# only from a published spec-index entry. The producer was
# <checkout>/scripts/spec-index-ensure.sh, which exists in the tillandsias repo
# alone, and the binary was the one built from <checkout>/crates/tillandsias-plan.
# So in every other project's forge the lane logged
#   [lifecycle] expert-serve | skipped (no-binary)
#   [spec-index] skipped (no-ensure-script)
# and `tellme` fell back to an ungrounded 0.5B model — while the image already
# shipped /usr/local/bin/tillandsias-plan (with expert-serve) and the forge's
# cheatsheet bundle (/opt/cheatsheets-image).
#
# WHAT. Three subcommands, all fail-soft (always exit 0, one verdict line):
#   root  <project_dir>  build the corpus ROOT and print its path: a directory
#         of symlinks, one per top-level entry of the checkout (minus .git and
#         node_modules), plus `cheatsheets` -> the image bundle when the
#         project has none. Paths therefore stay checkout-relative
#         (openspec/specs/x/spec.md) and the bundle cites as cheatsheets/...;
#         expert-serve validates citations against this root.
#   build <project_dir>  chunk the root with `tillandsias-plan spec-index`,
#         embed every chunk at $TILLANDSIAS_EMBED_ENDPOINT/embeddings with
#         $TILLANDSIAS_EMBED_MODEL, and publish <FORGE_SPEC_INDEX_ROOT>/<fp>/
#         {chunks,vectors}.jsonl + .model/.prefix/.commit/.fingerprint, then
#         <root>/current. Content-addressed: an unchanged corpus is a 0-embed
#         hit. The layout is spec-index-ensure.sh's (801-a2by), so the same
#         readers (expert-serve, spec_answer) serve it.
#   prune  drop old copies and abandoned staging under the index root.
#
# BUILD WINDOW (order 2839-asi9). A fresh forge has no `current` until the
# first build publishes, and readers (experts_retrieve, spec_answer,
# expert-serve) answered `unsupported` for the whole cold build (doris
# 2026-12-12: the agent took the index to be missing and built its own). So
# from taking <root>/.build.lock until `current` is live this writes
# <root>/.build.progress in spec-index-ensure.sh's format
#   "<done> <todo> <chunks> <started-epoch>"
# and the lock carries the owner (pid + host, `uname -n`) with a per-batch
# heartbeat (touch lock/pid), as 2828-f77a defined; a stale lock or staging
# dir is reclaimed by the same rule. The readers then answer the typed
# not-ready:spec-index:building:<done>/<todo> with retry_after_s. The format
# and the owner convention are copied (this script ships in the image, the
# other lives in the checkout); scripts/lua/test-forge-expert-corpus-build-window.lua
# pins the two in agreement. Lines tagged `# 2839-asi9:marker` are the marker
# writes; that fixture strips them for its negative control.
# No jq (scripts/check-jq-callsite-ratchet.sh): node 22 is in the image.
#
# PROJECT CORPUS (order 2934-qdpy). The chunker runs as `spec-index --project`:
# besides specs, cheatsheets and top-level docs it indexes the project's code
# by symbol (lib/foo.dart: class Foo, with its line range), tests, plan rows,
# docs/** and manifests by key path, and the forge's own facts as tier
# "forge" (<root>/tillandsias-forge: the forge-quick-intro skill and the
# forge-slim-facts instructions). Its per-directory coverage lines
# (`coverage:<dir> files= chunks= skipped= <reason>=n`) go to stderr, the
# build log. INCREMENTAL: the previous entry's files.jsonl lets the chunker
# reuse unchanged files' chunks (--prev), and the embed step reuses the
# previous entry's vector for every chunk whose text is unchanged, when the
# model and prefix are the same.
#
# NEVER BLOCKS (order 2937-xdxy). chunks.jsonl holds only the existing tiers
# (specs, cheatsheets, top-level docs, forge); they embed and publish first,
# as before 2934-qdpy, and `current` flips. The project queue (project.jsonl,
# value order: prose, source newest-first by git log, tests, rest) then embeds
# in the BACKGROUND with `tillandsias-plan project-embed` at nice 19 / ionice
# idle: segments become visible one rename at a time, experts_retrieve reports
# `index_coverage` while partial, and it pauses while a chat turn runs
# (Lemonade /health), using the resident embedder only. A restart resumes it.
set -u

FEC_IMAGE_CHEATSHEETS="${TILLANDSIAS_CHEATSHEETS_IMAGE:-/opt/cheatsheets-image}"
# 2934-qdpy: the forge tier's sources (space-separated; missing ones skipped).
FEC_FORGE_FACTS="${TILLANDSIAS_FORGE_FACTS:-/opt/skills/forge-quick-intro/SKILL.md /home/forge/.config/opencode/instructions/forge-slim-facts.md /home/forge/.config/opencode/instructions/forge-quick-intro.md}"

# Owner convention of scripts/spec-index-ensure.sh (_si_owner_stale/_si_claim,
# 2828-f77a): stale = on THIS host with a dead pid, or with a heartbeat older
# than TILLANDSIAS_SPEC_INDEX_STALE_S (default 900 s) whatever the host, because
# every forge of a project has the same uname -n (2995-u4dq).
FEC_HOST="$(uname -n 2>/dev/null || echo unknown)"
FEC_LOCK=""
FEC_WORK=""
FEC_ROOT_DIR=""
fec_mtime() { stat -c %Y "$1" 2>/dev/null || stat -f %m "$1" 2>/dev/null || echo 0; }
fec_owner_stale() {
    local d="$1" pid host ref age
    pid="$(tr -d '[:space:]' < "$d/pid" 2>/dev/null)" || pid=""
    host="$(tr -d '[:space:]' < "$d/host" 2>/dev/null)" || host=""
    if [ -n "$pid" ] && [ "$host" = "$FEC_HOST" ]; then
        kill -0 "$pid" 2>/dev/null || return 0
    fi
    ref="$d/pid"; [ -e "$ref" ] || ref="$d"
    age=$(( $(date +%s) - $(fec_mtime "$ref") ))
    [ "$age" -gt "${TILLANDSIAS_SPEC_INDEX_STALE_S:-900}" ]
}
fec_claim() { printf '%s\n' "$$" > "$1/pid"; printf '%s\n' "$FEC_HOST" > "$1/host"; }
# TWO COPIES, NOT ONE PER COMMIT (order 3121-wbzz). Every corpus change
# publishes a new <root>/<fp>/, and nothing deleted the old ones: 27 copies,
# about 40 GB, in one project on macuahuitl (2026-12-31). fec_prune keeps the
# copy `current` names and the one it replaced (<root>/.previous; without that
# file, the newest other), and drops the rest. Kept besides those:
#   - a copy whose project embed is alive (the heartbeat of its .embed.lock)
# Owners are judged here by heartbeat age alone, never by pid: every forge of a
# project has one hostname, so a live builder in another forge looks like a dead
# pid from this one, and here the price of that mistake is a deleted copy.
#   - a copy replaced less than TILLANDSIAS_SPEC_INDEX_PRUNE_GRACE_S ago. A
#     reader names the copy once, then reads its files in one pass of seconds;
#     300 s is far past that and still short enough for a busy commit day.
# With no complete copy behind `current`, nothing is deleted.
# Builders in other forges share this root, so a copy leaves by ONE rename, and
# is put back if `current` came to name it meanwhile (fec_build, on its side,
# looks again after pointing `current` at an existing copy).
fec_beat_old() {
    local ref="$1/pid"
    [ -e "$ref" ] || ref="$1"
    [ $(($(date +%s) - $(fec_mtime "$ref"))) -gt "${TILLANDSIAS_SPEC_INDEX_STALE_S:-900}" ]
}
fec_complete() { [ -s "$1/vectors.jsonl" ] && [ -s "$1/chunks.jsonl" ]; }
fec_current() { tr -d '[:space:]' < "$1/current" 2>/dev/null; }
fec_prune() {
    local root="$1" cur prev="" d name ref m best=0 now grace aside n=0
    [ -d "$root" ] && [ -w "$root" ] || return 0
    # Staging a killed run left, and a rename below that was cut short.
    for d in "$root"/.build.*; do
        case "${d##*/}" in .build.lock | .build.progress | .build.progress.tmp) continue ;; esac
        [ -d "$d" ] && fec_beat_old "$d" && rm -rf "$d"
    done
    cur="$(fec_current "$root")" || cur=""
    [ -n "$cur" ] && fec_complete "$root/$cur" || return 0
    [ -r "$root/.previous" ] && prev="$(tr -d '[:space:]' < "$root/.previous")"
    if [ -z "$prev" ] || [ "$prev" = "$cur" ] || ! fec_complete "$root/$prev"; then
        prev=""
        for d in "$root"/*; do
            name="${d##*/}"
            fec_is_copy "$d" && [ "$name" != "$cur" ] && fec_complete "$d" || continue
            m="$(fec_mtime "$d/chunks.jsonl")"
            [ "$m" -gt "$best" ] && { best="$m"; prev="$name"; }
        done
    fi
    grace="${TILLANDSIAS_SPEC_INDEX_PRUNE_GRACE_S:-300}"
    case "$grace" in '' | *[!0-9]*) grace=300 ;; esac
    now="$(date +%s)"
    for d in "$root"/*; do
        name="${d##*/}"
        fec_is_copy "$d" || continue
        [ "$name" = "$cur" ] || [ "$name" = "$prev" ] && continue
        [ -d "$d/.embed.lock" ] && ! fec_beat_old "$d/.embed.lock" && continue
        ref="$d/.superseded"; [ -e "$ref" ] || ref="$d/chunks.jsonl"; [ -e "$ref" ] || ref="$d"
        [ $((now - $(fec_mtime "$ref"))) -ge "$grace" ] || continue
        aside="$root/.build.prune.$$.$name"
        fec_claim "$d" 2>/dev/null # the owner, should this run die here
        mv "$d" "$aside" 2>/dev/null || continue
        if [ "$(fec_current "$root")" = "$name" ] && [ ! -e "$d" ]; then
            rm -f "$aside/pid" "$aside/host"
            mv "$aside" "$d" && continue
        fi
        rm -rf "$aside" && n=$((n + 1))
    done
    [ "$n" -eq 0 ] || echo "expert-corpus: removed $n old index copies under $root (3121-wbzz)" >&2
    return 0
}
# A published copy: a real directory named by its fingerprint (16 hex here, 64
# from spec-index-ensure.sh). Anything else under the root is not ours to drop.
fec_is_copy() {
    [ -d "$1" ] && [ ! -L "$1" ] || return 1
    local name="${1##*/}"
    case "$name" in *[!0-9a-f]*) return 1 ;; esac
    [ "${#name}" -eq 16 ] || [ "${#name}" -eq 64 ]
}
# Point `current` at a copy, remembering the one it replaces.
fec_point_current() {
    local root="$1" fp="$2" was
    was="$(fec_current "$root")" || was=""
    if [ -n "$was" ] && [ "$was" != "$fp" ] && [ -d "$root/$was" ]; then
        printf '%s\n' "$was" > "$root/.previous.$$" && mv -f "$root/.previous.$$" "$root/.previous"
        : > "$root/$was/.superseded"
    fi
    printf '%s\n' "$fp" > "$root/.current.$$" && mv -f "$root/.current.$$" "$root/current"
    rm -f "$root/$fp/.superseded"
}
# 3121-wbzz: a build writes a whole new copy beside the served one, on a drive
# every forge on the host shares. Room is twice the served copy, and never less
# than TILLANDSIAS_SPEC_INDEX_MIN_FREE_MB (10 GiB: several forges can be
# building 1.5 GB copies at once). An unreadable df does not refuse. The reason
# is printed once, until a build finds room again.
fec_low_space() {
    local root="$1" free need cur used
    free="$(df -Pk "$root" 2>/dev/null | awk 'NR == 2 { print $4 }')"
    case "$free" in '' | *[!0-9]*) return 1 ;; esac
    need="${TILLANDSIAS_SPEC_INDEX_MIN_FREE_MB:-10240}"
    case "$need" in '' | *[!0-9]*) need=10240 ;; esac
    need=$((need * 1024))
    cur="$(fec_current "$root")" || cur=""
    if [ -n "$cur" ] && [ -d "$root/$cur" ]; then
        used="$(du -sk "$root/$cur" 2>/dev/null | awk '{ print $1 }')"
        case "$used" in '' | *[!0-9]*) used=0 ;; esac
        [ $((used * 2)) -le "$need" ] || need=$((used * 2))
    fi
    if [ "$free" -ge "$need" ]; then rm -f "$root/.low-space"; return 1; fi
    if [ ! -e "$root/.low-space" ]; then
        : > "$root/.low-space"
        echo "expert-corpus: free space is low at $root ($((free / 1024)) MiB, a build needs $((need / 1024)) MiB): no new index is built, the current one stays in use (3121-wbzz)" >&2
    fi
    return 0
}

# Runs on every exit, AFTER fec_build has published `current`: the marker
# goes only once the index it announces is live.
fec_cleanup() {
    [ -n "$FEC_WORK" ] && rm -rf "$FEC_WORK"
    [ -n "$FEC_LOCK" ] && rm -rf "$FEC_LOCK" "$FEC_ROOT_DIR/.build.progress"
    return 0
}
trap fec_cleanup EXIT
trap 'exit 143' TERM HUP INT

fec_index_root() {
    printf '%s\n' "${FORGE_SPEC_INDEX_ROOT:-${TILLANDSIAS_PROJECT_CACHE:-$HOME/.cache/tillandsias-project}/spec-index}"
}

fec_plan_bin() {
    local b
    for b in "${FORGE_EXPERTS_BIN_DIR:-$HOME/.local/bin}/tillandsias-plan" /usr/local/bin/tillandsias-plan; do
        [ -x "$b" ] && { printf '%s\n' "$b"; return 0; }
    done
    return 1
}

fec_root() {
    local project="$1" stage name f base
    stage="${TILLANDSIAS_EXPERT_CORPUS_ROOT:-${TILLANDSIAS_PROJECT_CACHE:-$HOME/.cache/tillandsias-project}/expert-corpus/root}"
    [ -d "$project" ] || { echo "skip:expert-corpus:no-checkout:$project"; return 1; }
    mkdir -p "$stage" 2>/dev/null || { echo "skip:expert-corpus:unwritable:$stage"; return 1; }
    # Rebuilt every time: links are cheap and the checkout's entries move.
    find "$stage" -mindepth 1 -maxdepth 1 -type l -delete 2>/dev/null
    for name in "$project"/* "$project"/.[!.]*; do
        [ -e "$name" ] || continue
        case "${name##*/}" in .git | node_modules) continue ;; esac
        ln -sfn "$name" "$stage/${name##*/}"
    done
    if [ ! -e "$stage/cheatsheets" ] && [ -r "$FEC_IMAGE_CHEATSHEETS/INDEX.md" ]; then
        ln -sfn "$FEC_IMAGE_CHEATSHEETS" "$stage/cheatsheets"
    fi
    # 2934-qdpy: the forge tier, unless the checkout has an entry of that name.
    if [ ! -L "$stage/tillandsias-forge" ] && mkdir -p "$stage/tillandsias-forge" 2>/dev/null; then
        find "$stage/tillandsias-forge" -mindepth 1 -maxdepth 1 -type l -delete 2>/dev/null
        for f in $FEC_FORGE_FACTS; do
            [ -r "$f" ] || continue
            base="${f##*/}"
            [ "$base" = SKILL.md ] && base="forge-quick-intro-skill.md"
            ln -sfn "$f" "$stage/tillandsias-forge/$base"
        done
    fi
    printf '%s\n' "$stage"
}

# argv: endpoint model prefix maxchars batch chunks.jsonl vectors.jsonl
#       [progress-file started-epoch heartbeat-file]
# After each batch it rewrites the progress file ("<done> <todo> <chunks>
# <started>") and touches the heartbeat (2839-asi9) and the staging dir's own
# pid file beside vectors.jsonl (2995-u4dq); an empty path skips it.
# node:http, not fetch: undici's fetch died on this endpoint with
# "AssertionError: assert(!this.paused)" after ~1,600 chunks (measured
# 2026-12-06, node 22.23.1), so each batch is one plain non-keep-alive POST.
# 2757-yndk: a busy host (the relay lane cap, or its 503 busy) ran nothing, so
# patient() waits it out with growing pauses: 3 s to 60 s, 600 s in all, below
# the 900 s after which the lock counts as abandoned.
FEC_EMBED_JS='
const fs=require("fs"),http=require("http");const [ep,model,prefix,maxc,batch,cin,vout,prog,started,beat,prev]=process.argv.slice(1);
const rd=f=>fs.readFileSync(f,"utf8").split("\n").filter(l=>l.trim());const lines=rd(cin);
const texts=lines.map(l=>{let t="";try{t=JSON.parse(l).text||""}catch(e){}t=t.slice(0,+maxc);return prefix+(t.length?t:" ")});
const old=new Map();if(prev){try{const pc=rd(prev+"/chunks.jsonl"),pv=rd(prev+"/vectors.jsonl");if(pc.length===pv.length)pc.forEach((l,i)=>{let t="";try{t=JSON.parse(l).text||""}catch(e){}t=t.slice(0,+maxc);old.set(prefix+(t.length?t:" "),pv[i])})}catch(e){}}
const vec=texts.map(t=>old.get(t));const N=[];vec.forEach((v,i)=>{if(v===undefined)N.push(i)});const R=texts.length-N.length;
function post(body){return new Promise((ok,no)=>{const u=new URL(ep+"/embeddings");
const r=http.request({hostname:u.hostname,port:u.port||80,path:u.pathname,method:"POST",agent:false,timeout:300000,
headers:{"content-type":"application/json","content-length":Buffer.byteLength(body)}},res=>{let d="";res.setEncoding("utf8");
res.on("error",no);res.on("aborted",()=>no(new Error("the reply was cut short")));res.on("data",c=>d+=c);res.on("end",()=>res.statusCode<400?ok(d):no(new Error("HTTP "+res.statusCode+" "+d.slice(0,200))))});
r.on("timeout",()=>r.destroy(new Error("timeout")));r.on("error",no);r.end(body)})}
const step=+process.env.TILLANDSIAS_EMBED_RETRY_STEP_MS||3000;let spent=0;
async function patient(body){for(let pause=step;;pause*=2){try{const d=await post(body);spent=0;return d}catch(e){
if(!/HTTP (429 .*lane-concurrency-cap|503 .*"error":"busy")/.test(e.message)||spent>=200*step)throw e;
const p=Math.min(pause,20*step,200*step-spent);await new Promise(s=>setTimeout(s,p));spent+=p}}}
(async()=>{const B=+batch;
for(let i=0;i<N.length;i+=B){let tries=0;for(;;){try{const ix=N.slice(i,i+B);
const j=JSON.parse(await patient(JSON.stringify({model,input:ix.map(n=>texts[n])})));const d=(j.data||[]).sort((a,b)=>a.index-b.index);
if(d.length!==ix.length)throw new Error("got "+d.length+" vectors");
d.forEach((v,k)=>{vec[ix[k]]=JSON.stringify(v.embedding)});
const done=R+Math.min(i+B,N.length);if(prog){try{fs.writeFileSync(prog+".tmp",done+" "+texts.length+" "+texts.length+" "+started+"\n");fs.renameSync(prog+".tmp",prog)}catch(e){}}
for(const f of[beat,vout.replace(/[^\/]*$/,"pid")])if(f){try{const t=new Date();fs.utimesSync(f,t,t)}catch(e){}}break;
}catch(e){if(++tries>=3){console.error("embed failed at chunk "+i+": "+e.message);process.exit(3)}await new Promise(s=>setTimeout(s,3000*tries))}}}
const out=fs.openSync(vout,"w");for(const v of vec)fs.writeSync(out,v+"\n");
fs.closeSync(out);console.log("embedded="+N.length+" reused="+R)})();'

fec_build() {
    local project="$1" stage plan ep model prefix root work fp entry n commit
    stage="$(fec_root "$project")" || { echo "skip:expert-corpus:no-root"; return 0; }
    plan="$(fec_plan_bin)" || { echo "skip:expert-corpus:no-plan-binary"; return 0; }
    ep="${TILLANDSIAS_EMBED_ENDPOINT:-}"; ep="${ep%/}"
    model="${TILLANDSIAS_EMBED_MODEL:-}"
    prefix="${TILLANDSIAS_EMBED_DOC_PREFIX:-}"
    root="$(fec_index_root)"
    # First, so old copies go at every forge start, whatever stops the build.
    fec_prune "$root"
    [ -n "$ep" ] && [ -n "$model" ] || { echo "skip:expert-corpus:no-embed-endpoint-or-model"; return 0; }
    command -v node >/dev/null 2>&1 || { echo "skip:expert-corpus:no-node"; return 0; }
    mkdir -p "$root" 2>/dev/null && [ -w "$root" ] || { echo "skip:expert-corpus:index-root-unwritable:$root"; return 0; }
    FEC_ROOT_DIR="$root"
    if fec_low_space "$root"; then echo "skip:expert-corpus:low-space:$root"; return 0; fi
    work="$(mktemp -d "$root/.build.XXXXXX")" || { echo "skip:expert-corpus:no-staging"; return 0; }
    FEC_WORK="$work"
    fec_claim "$work"
    # 2934-qdpy: the previous published entry, for file-hash and vector reuse.
    local prev_entry="" prev_fp
    prev_fp=""
    [ -r "$root/current" ] && prev_fp="$(tr -d '[:space:]' < "$root/current")"
    [ -n "$prev_fp" ] && [ -s "$root/$prev_fp/chunks.jsonl" ] && prev_entry="$root/$prev_fp"
    if ! "$plan" spec-index --project ${prev_entry:+--prev "$prev_entry"} --repo "$project" --root "$stage" --out "$work" >/dev/null 2>"$work/chunk.err"; then
        echo "blocked:expert-corpus:chunker-failed:$(head -c 200 "$work/chunk.err")"; return 0
    fi
    grep '^coverage:' "$work/chunk.err" >&2 || true
    n="$(grep -c . "$work/chunks.jsonl" 2>/dev/null || echo 0)"
    [ "$n" -gt 0 ] || { echo "skip:expert-corpus:empty-corpus:$stage"; return 0; }
    # 2937-xdxy: the project queue is part of the entry's identity.
    fp="$({ cat "$work/chunks.jsonl" "$work/project.jsonl" 2>/dev/null; printf '\n%s\n%s\n' "$model" "$prefix"; } | sha256sum | cut -c1-16)"
    entry="$root/$fp"
    # The second look is 3121-wbzz's: another forge may have dropped it since.
    if fec_complete "$entry" && fec_point_current "$root" "$fp" && fec_complete "$entry"; then
        fec_prune "$root"
        echo "ok:expert-corpus:fresh:$n:$entry"
        fec_project_embed_bg "$plan" "$entry" "$prev_entry" "$ep" "$model" "$prefix"
        return 0
    fi
    # ONE BUILDER PER ROOT, the same lock spec-index-ensure.sh takes: two
    # builders on one root are two builders on one embed endpoint.
    FEC_LOCK="$root/.build.lock"
    if ! mkdir "$FEC_LOCK" 2>/dev/null; then
        if fec_owner_stale "$FEC_LOCK"; then
            echo "expert-corpus: reclaimed stale build lock (pid $(cat "$FEC_LOCK/pid" 2>/dev/null) on $(cat "$FEC_LOCK/host" 2>/dev/null || echo unknown-host)) (2839-asi9)" >&2
            rm -rf "$FEC_LOCK" "$root/.build.progress"
            mkdir "$FEC_LOCK" 2>/dev/null || { FEC_LOCK=""; echo "skip:expert-corpus:locked"; return 0; }
        else
            FEC_LOCK=""; echo "skip:expert-corpus:already-building"; return 0
        fi
    fi
    fec_claim "$FEC_LOCK"
    local started prog="" beat=""
    started="$(date +%s)"
    prog="$root/.build.progress" # 2839-asi9:marker
    beat="$FEC_LOCK/pid" # 2839-asi9:marker
    # Progress from the moment the lock is held (2828-f77a's rule), so a reader
    # in the models probe or the first batch answers not-ready too.
    printf '0 %s %s %s\n' "$n" "$n" "$started" > "$root/.build.progress" 2>/dev/null || true # 2839-asi9:marker
    # ORDER 2691-th2s: embed only with a model Lemonade serves. The index keys
    # on the model (fp above, .model below), so a wrong model would publish a
    # corpus no query path can use; refuse it, typed, and embed nothing.
    local served
    if ! served="$(curl -fsS -m 10 "$ep/models" 2>/dev/null)"; then
        echo "blocked:expert-corpus:models-unreachable:$ep"; return 0
    fi
    if ! printf '%s' "$served" | node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{let j;try{j=JSON.parse(s)}catch(e){process.exit(1)}
process.exit((j.data||[]).some(x=>x&&x.id===process.argv[1])?0:1)})' "$model" 2>/dev/null; then
        echo "refused:expert-corpus:embed-model-not-served:$model"; return 0
    fi
    # Vectors are reused only from an entry embedded with this model + prefix.
    local reuse=""
    if [ -n "$prev_entry" ] && [ -s "$prev_entry/vectors.jsonl" ] \
        && [ "$(cat "$prev_entry/.model" 2>/dev/null)" = "$model" ] \
        && [ "$(cat "$prev_entry/.prefix" 2>/dev/null)" = "$prefix" ]; then
        reuse="$prev_entry"
    fi
    if ! node -e "$FEC_EMBED_JS" "$ep" "$model" "$prefix" "${TILLANDSIAS_SPEC_INDEX_MAX_CHARS:-6000}" \
        "${TILLANDSIAS_SPEC_INDEX_BATCH:-16}" "$work/chunks.jsonl" "$work/vectors.jsonl" \
        "$prog" "$started" "$beat" "$reuse" >"$work/embed.out" 2>"$work/embed.err"; then
        echo "blocked:expert-corpus:embed-failed:$(tail -c 300 "$work/embed.err" | tr '\n' ' ')"; return 0
    fi
    # A reply cut short once ended the embedder with exit 0 and no vectors, and
    # an index no reader can use was published as built. Count before publishing.
    local nv
    nv="$(grep -c . "$work/vectors.jsonl" 2>/dev/null)" || nv="${nv:-0}"
    if [ "$nv" -ne "$n" ]; then
        echo "blocked:expert-corpus:vectors-incomplete:$nv/$n"; return 0
    fi
    printf '%s\n' "$model" > "$work/.model"
    printf '%s\n' "$prefix" > "$work/.prefix"
    printf '%s\n' "$fp" > "$work/.fingerprint"
    commit="$(git -C "$project" rev-parse HEAD 2>/dev/null)" && printf '%s\n' "$commit" > "$work/.commit"
    echo "expert-corpus: $(cat "$work/embed.out" 2>/dev/null) (2934-qdpy)" >&2
    rm -f "$work/chunk.err" "$work/embed.err" "$work/embed.out" "$work/pid" "$work/host"
    # PUBLISH (2839-asi9). The entry is complete before it gets its name, and
    # `current` flips by one rename. A same-fingerprint leftover (incomplete,
    # or the fresh check above would have served it) is moved aside first, so
    # no path ever names a half-written entry. The marker stays until the
    # EXIT trap, i.e. until `current` names the new entry.
    local old=""
    if [ -e "$entry" ]; then old="$root/.build.old.$$"; mv "$entry" "$old" 2>/dev/null || { rm -rf "$entry"; old=""; }; fi
    mv "$work" "$entry" || { echo "blocked:expert-corpus:publish-failed:$entry"; return 0; }
    FEC_WORK=""
    fec_point_current "$root" "$fp"
    [ -n "$old" ] && rm -rf "$old"
    echo "ok:expert-corpus:built:$n:$entry"
    # 2937-xdxy: the existing tiers are live; drop the build-window marker
    # and the lock now, so readers serve them while the project embeds.
    rm -rf "$FEC_LOCK" "$root/.build.progress"; FEC_LOCK=""
    fec_prune "$root"
    fec_project_embed_bg "$plan" "$entry" "$prev_entry" "$ep" "$model" "$prefix"
}

# Detached, so the verdict (stdout, captured by ensure_forge_spec_index)
# returns as soon as the existing tiers are live; its own log is
# <entry>/project-embed.log.
fec_project_embed_bg() {
    [ -s "$2/project.jsonl" ] || return 0
    ( trap - EXIT; fec_project_embed "$@" ) </dev/null >>"$2/project-embed.log" 2>&1 &
    echo "ok:expert-corpus:project-embed:background:$2/project-embed.log"
}

# fec_project_embed <plan> <entry> <prev> <ep> <model> <prefix> — 2937-xdxy.
# The project queue, in the background of an already-served index: one runner
# per entry (mkdir lock, owner rule above), lowest CPU and IO priority, and a
# pause while a chat turn runs on Lemonade (its /health; on Linux the
# inference container, inference:13305). Resumable; fail-soft.
fec_project_embed() {
    local plan="$1" entry="$2" prev="$3" ep="$4" model="$5" prefix="$6" lock health rc
    [ -s "$entry/project.jsonl" ] || return 0
    lock="$entry/.embed.lock"
    if ! mkdir "$lock" 2>/dev/null; then
        fec_owner_stale "$lock" || { echo "skip:expert-corpus:project-embed-running"; return 0; }
        rm -rf "$lock"; mkdir "$lock" 2>/dev/null || return 0
    fi
    fec_claim "$lock"
    # This runs in a background subshell: $$ is the script, which has exited.
    printf '%s\n' "${BASHPID:-$$}" > "$lock/pid"
    health="${TILLANDSIAS_PROJECT_EMBED_HEALTH:-${TILLANDSIAS_LEMONADE_URL:-$ep}}"
    local lower=""
    command -v nice >/dev/null 2>&1 && lower="nice -n 19"
    command -v ionice >/dev/null 2>&1 && lower="$lower ionice -c 3"
    # shellcheck disable=SC2086 # $lower is a word list on purpose.
    $lower "$plan" project-embed --entry "$entry" --endpoint "$ep" --model "$model" --prefix "$prefix" \
        ${prev:+--prev "$prev"} --health "${health%/}" \
        --batch "${TILLANDSIAS_PROJECT_EMBED_BATCH:-4}" --max-chars "${TILLANDSIAS_SPEC_INDEX_MAX_CHARS:-6000}"
    rc=$?
    rm -rf "$lock"
    [ "$rc" -eq 0 ] || echo "note:expert-corpus:project-embed-stopped:rc=$rc (the next forge start resumes it)"
    return 0
}

case "${1:-}" in
    root) fec_root "${2:-$PWD}" || true ;;
    build) fec_build "${2:-$PWD}" ;;
    prune) fec_prune "$(fec_index_root)" ;;
    *) echo "usage: forge-expert-corpus.sh root|build <project_dir> | prune" >&2 ;;
esac
exit 0
