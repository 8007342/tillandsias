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
# WHAT. Two subcommands, both fail-soft (always exit 0, one verdict line):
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
# No jq (scripts/check-jq-callsite-ratchet.sh): node 22 is in the image.
set -u

FEC_IMAGE_CHEATSHEETS="${TILLANDSIAS_CHEATSHEETS_IMAGE:-/opt/cheatsheets-image}"

fec_plan_bin() {
    local b
    for b in "${FORGE_EXPERTS_BIN_DIR:-$HOME/.local/bin}/tillandsias-plan" /usr/local/bin/tillandsias-plan; do
        [ -x "$b" ] && { printf '%s\n' "$b"; return 0; }
    done
    return 1
}

fec_root() {
    local project="$1" stage name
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
    printf '%s\n' "$stage"
}

# argv: endpoint model prefix maxchars batch chunks.jsonl vectors.jsonl
# node:http, not fetch: undici's fetch died on this endpoint with
# "AssertionError: assert(!this.paused)" after ~1,600 chunks (measured
# 2026-12-06, node 22.23.1), so each batch is one plain non-keep-alive POST.
FEC_EMBED_JS='
const fs=require("fs"),http=require("http");const [ep,model,prefix,maxc,batch,cin,vout]=process.argv.slice(1);
const lines=fs.readFileSync(cin,"utf8").split("\n").filter(l=>l.trim());
const texts=lines.map(l=>{let t="";try{t=JSON.parse(l).text||""}catch(e){}t=t.slice(0,+maxc);return prefix+(t.length?t:" ")});
function post(body){return new Promise((ok,no)=>{const u=new URL(ep+"/embeddings");
const r=http.request({hostname:u.hostname,port:u.port||80,path:u.pathname,method:"POST",agent:false,timeout:300000,
headers:{"content-type":"application/json","content-length":Buffer.byteLength(body)}},res=>{let d="";res.setEncoding("utf8");
res.on("data",c=>d+=c);res.on("end",()=>res.statusCode<400?ok(d):no(new Error("HTTP "+res.statusCode+" "+d.slice(0,200))))});
r.on("timeout",()=>r.destroy(new Error("timeout")));r.on("error",no);r.end(body)})}
(async()=>{const out=fs.openSync(vout,"w");const B=+batch;
for(let i=0;i<texts.length;i+=B){let tries=0;for(;;){try{
const j=JSON.parse(await post(JSON.stringify({model,input:texts.slice(i,i+B)})));const d=(j.data||[]).sort((a,b)=>a.index-b.index);
if(d.length!==Math.min(B,texts.length-i))throw new Error("got "+d.length+" vectors");
for(const v of d)fs.writeSync(out,JSON.stringify(v.embedding)+"\n");break;
}catch(e){if(++tries>=3){console.error("embed failed at chunk "+i+": "+e.message);process.exit(3)}await new Promise(s=>setTimeout(s,3000*tries))}}}
fs.closeSync(out);console.log(texts.length)})();'

fec_build() {
    local project="$1" stage plan ep model prefix root work fp entry n commit
    stage="$(fec_root "$project")" || { echo "skip:expert-corpus:no-root"; return 0; }
    plan="$(fec_plan_bin)" || { echo "skip:expert-corpus:no-plan-binary"; return 0; }
    ep="${TILLANDSIAS_EMBED_ENDPOINT:-}"; ep="${ep%/}"
    model="${TILLANDSIAS_EMBED_MODEL:-}"
    prefix="${TILLANDSIAS_EMBED_DOC_PREFIX:-}"
    root="${FORGE_SPEC_INDEX_ROOT:-${TILLANDSIAS_PROJECT_CACHE:-$HOME/.cache/tillandsias-project}/spec-index}"
    [ -n "$ep" ] && [ -n "$model" ] || { echo "skip:expert-corpus:no-embed-endpoint-or-model"; return 0; }
    command -v node >/dev/null 2>&1 || { echo "skip:expert-corpus:no-node"; return 0; }
    mkdir -p "$root" 2>/dev/null && [ -w "$root" ] || { echo "skip:expert-corpus:index-root-unwritable:$root"; return 0; }
    work="$(mktemp -d "$root/.build.XXXXXX")" || { echo "skip:expert-corpus:no-staging"; return 0; }
    if ! "$plan" spec-index --root "$stage" --out "$work" >/dev/null 2>"$work/chunk.err"; then
        echo "blocked:expert-corpus:chunker-failed:$(head -c 200 "$work/chunk.err")"; rm -rf "$work"; return 0
    fi
    n="$(grep -c . "$work/chunks.jsonl" 2>/dev/null || echo 0)"
    [ "$n" -gt 0 ] || { echo "skip:expert-corpus:empty-corpus:$stage"; rm -rf "$work"; return 0; }
    fp="$({ cat "$work/chunks.jsonl"; printf '\n%s\n%s\n' "$model" "$prefix"; } | sha256sum | cut -c1-16)"
    entry="$root/$fp"
    if [ -s "$entry/vectors.jsonl" ] && [ -s "$entry/chunks.jsonl" ]; then
        printf '%s\n' "$fp" > "$root/.current.$$" && mv -f "$root/.current.$$" "$root/current"
        rm -rf "$work"; echo "ok:expert-corpus:fresh:$n:$entry"; return 0
    fi
    # ORDER 2691-th2s: embed only with a model Lemonade serves. The index keys
    # on the model (fp above, .model below), so a wrong model would publish a
    # corpus no query path can use; refuse it, typed, and embed nothing.
    local served
    if ! served="$(curl -fsS -m 10 "$ep/models" 2>/dev/null)"; then
        echo "blocked:expert-corpus:models-unreachable:$ep"; rm -rf "$work"; return 0
    fi
    if ! printf '%s' "$served" | node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{let j;try{j=JSON.parse(s)}catch(e){process.exit(1)}
process.exit((j.data||[]).some(x=>x&&x.id===process.argv[1])?0:1)})' "$model" 2>/dev/null; then
        echo "refused:expert-corpus:embed-model-not-served:$model"; rm -rf "$work"; return 0
    fi
    if ! node -e "$FEC_EMBED_JS" "$ep" "$model" "$prefix" "${TILLANDSIAS_SPEC_INDEX_MAX_CHARS:-6000}" \
        "${TILLANDSIAS_SPEC_INDEX_BATCH:-16}" "$work/chunks.jsonl" "$work/vectors.jsonl" >/dev/null 2>"$work/embed.err"; then
        echo "blocked:expert-corpus:embed-failed:$(tail -c 300 "$work/embed.err" | tr '\n' ' ')"; rm -rf "$work"; return 0
    fi
    printf '%s\n' "$model" > "$work/.model"
    printf '%s\n' "$prefix" > "$work/.prefix"
    printf '%s\n' "$fp" > "$work/.fingerprint"
    commit="$(git -C "$project" rev-parse HEAD 2>/dev/null)" && printf '%s\n' "$commit" > "$work/.commit"
    rm -f "$work/chunk.err" "$work/embed.err"
    rm -rf "$entry"; mv "$work" "$entry"
    printf '%s\n' "$fp" > "$root/.current.$$" && mv -f "$root/.current.$$" "$root/current"
    echo "ok:expert-corpus:built:$n:$entry"
}

case "${1:-}" in
    root) fec_root "${2:-$PWD}" || true ;;
    build) fec_build "${2:-$PWD}" ;;
    *) echo "usage: forge-expert-corpus.sh root|build <project_dir>" >&2 ;;
esac
exit 0
