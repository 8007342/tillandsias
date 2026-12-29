#!/usr/bin/env bash
# lib-embed-endpoint.sh — THE derivation of TILLANDSIAS_EMBED_ENDPOINT.
# @trace order:967-xq5e
# @trace order:919-vvyv (the forge fallback this consolidates)
# @trace order:712-r5x8 (the probe-do-not-assume invariant)
#
# WHY THIS FILE EXISTS, and the measurement that earned it.
#
# scripts/spec-index-ensure.sh did no derivation at all. It read
# `TILLANDSIAS_EMBED_ENDPOINT` and refused when absent:
#
#     EMBED_EP="${TILLANDSIAS_EMBED_ENDPOINT:-}"
#     [ -n "$EMBED_EP" ] || { echo "skip:spec-index:no-embed-endpoint"; exit 0; }
#
# Every site that derived and exported that variable lived in the FORGE lane
# (lib-common.sh, config-overlay/mcp/lib-dev-env.sh). Nothing on the bare-metal
# host lane derived it. A git hook inherits the environment of whatever ran
# `git commit`, so on a host the variable arrived only by luck.
#
# MEASURED 2026-09-02, two hosts, same script, opposite outcomes:
#   macuahuitl  32 consecutive `skip:spec-index:no-embed-endpoint`, zero
#               non-skip entries ever. Index 128 commits stale. A healthy
#               endpoint on localhost:11434 the whole time.
#   yoga        three successful builds — because ONE line in a git-ignored
#               `.claude/settings.local.json` exported the variable into the
#               agent session that ran the commits.
#
# So the host lane had NEVER refreshed an index anywhere; one machine carried a
# private workaround. Supplying the variable by hand on the failing host took
# its index from 128 commits stale to exactly HEAD in 41 seconds and converted
# a groundtruth citation the harness classed as FABRICATED into a pass.
#
# THE SKIP WAS NOT SILENT AND THAT IS THE LESSON. It was logged, loudly, 32
# times. `skip:spec-index:no-embed-endpoint` reads as CONFIGURATION rather than
# BREAKAGE: it names a missing variable and names nothing that would supply it —
# no candidate, no remedy, empty stderr — so nobody had reason to open the log.
# A correct, honest, well-logged refusal can still be unreadable as a problem.
# That is why `resolve_embed_endpoint` reports what it TRIED (below) instead of
# only what it lacked.
#
# WHY ONE FILE RATHER THAN A HOST-SIDE COPY. A second derivation is the drift:
# the same week produced a container name hardcoded in Rust while the shell that
# creates it used another (967-6ax6), and this file's own consolidation folds
# two forge blocks that had already diverged. `images/default/` is the one
# directory present BOTH inside the image and in a host checkout, and
# lib-common.sh is sourced at launch possibly before the project clone — so a
# helper under scripts/ could not serve the image lane. This location is what
# lets both lanes reach ONE implementation.

# Derive and export TILLANDSIAS_EMBED_ENDPOINT if it is not already set.
#
# Contract:
#   - An explicit TILLANDSIAS_EMBED_ENDPOINT is NEVER probed and NEVER
#     overridden. The caller has spoken.
#   - Otherwise a candidate is derived, PROBED, and exported only if it answers.
#   - PROBE, DO NOT ASSUME (712-r5x8): a host or forge with no inference service
#     must wire nothing and keep spec_answer's typed refusal. An endpoint
#     exported on faith replaces an honest `no embedding endpoint` with a
#     misleading `the endpoint did not answer`.
#   - Returns 0 when the variable is set on exit, 1 when nothing answered.
#     The verdict is assigned to TILLANDSIAS_EMBED_ENDPOINT_VERDICT *and*
#     printed, so a refusal says what to fix rather than only what is missing.
#
#     CALL IT DIRECTLY, NEVER IN A COMMAND SUBSTITUTION.
#     `v="$(resolve_embed_endpoint)"` runs the function in a SUBSHELL, so its
#     `export` dies with that subshell and the caller sees the variable still
#     unset while the verdict reads `derived` — a verdict that contradicts the
#     state it describes. That exact mistake was made writing this fix and was
#     caught by scripts/test-embed-endpoint-derivation.sh on its first run. The
#     verdict GLOBAL exists precisely so no caller ever needs the substitution.
# ORDER 2862-m7m2: the forge lane, known even before an entrypoint exports
# TILLANDSIAS_HOST_KIND: the forge image's home is /home/forge and the launcher
# hands every forge FORGE_SPEC_INDEX_ROOT. A host checkout has neither.
_embed_lane_is_forge() {
    [ "${TILLANDSIAS_HOST_KIND:-}" = forge ] && return 0
    [ -n "${TILLANDSIAS_HOST_KIND:-}" ] && return 1
    [ "${HOME:-}" = /home/forge ] && [ -n "${FORGE_SPEC_INDEX_ROOT:-}" ]
}
resolve_embed_endpoint() {
    if [ -n "${TILLANDSIAS_EMBED_ENDPOINT:-}" ]; then
        TILLANDSIAS_EMBED_ENDPOINT_VERDICT="ok:embed-endpoint:explicit:$TILLANDSIAS_EMBED_ENDPOINT"

        printf 'ok:embed-endpoint:explicit:%s\n' "$TILLANDSIAS_EMBED_ENDPOINT"
        return 0
    fi

    local _ree_candidate
    # ORDER 2862-m7m2 (operator correction 2026-12-14): on Linux the launcher
    # hands a forge the inference container's Lemonade,
    # TILLANDSIAS_LEMONADE_URL=http://inference:13305/api/v1, with no relay
    # transport. This source-time derivation ignored it and settled on the
    # ollama candidate, so the entrypoint shell, and every MCP server it
    # spawns, embedded with nomic-embed-text on ollama even while the enclave
    # Lemonade served (macuahuitl). Probe it FIRST; a Lemonade that does not
    # answer falls through to ollama with the reason kept in
    # TILLANDSIAS_EMBED_LEMONADE_SKIPPED, never silently.
    unset TILLANDSIAS_EMBED_LEMONADE_SKIPPED
    if [ -n "${TILLANDSIAS_LEMONADE_URL:-}" ] && [ "${TILLANDSIAS_LEMONADE_TRANSPORT:-}" != "relay" ] \
        && command -v curl >/dev/null 2>&1; then
        if curl -fsS -m 3 -o /dev/null "${TILLANDSIAS_LEMONADE_URL%/}/models" 2>/dev/null; then
            export TILLANDSIAS_EMBED_ENDPOINT="${TILLANDSIAS_LEMONADE_URL%/}"
            TILLANDSIAS_EMBED_ENDPOINT_VERDICT="ok:embed-endpoint:derived:$TILLANDSIAS_EMBED_ENDPOINT"
            printf '%s\n' "$TILLANDSIAS_EMBED_ENDPOINT_VERDICT"
            return 0
        fi
        export TILLANDSIAS_EMBED_LEMONADE_SKIPPED="enclave-lemonade-not-serving:${TILLANDSIAS_LEMONADE_URL%/}"
    fi
    if [ "${TILLANDSIAS_LEMONADE_TRANSPORT:-}" = "relay" ] && [ -n "${TILLANDSIAS_LEMONADE_URL:-}" ]; then
        # ORDER 2576-embr: the launcher handed this forge the Lemonade relay
        # (2562-lxwr, only while a Windows tray armed it). lib-common.sh runs
        # this at source time, BEFORE the entrypoint exports
        # TILLANDSIAS_HOST_KIND=forge, so the fallback below picked the host
        # loopback 11434 (doris v56.12.3.1). The relay URL already ends in
        # /api/v1; it is probed like any candidate. No relay env: unchanged.
        _ree_candidate="${TILLANDSIAS_LEMONADE_URL%/}"
    elif [ -n "${OLLAMA_HOST:-}" ]; then
        # One operator's way of spelling the endpoint, not the fleet's.
        _ree_candidate="${OLLAMA_HOST%/}"
    else
        # TILLANDSIAS_INFERENCE_ENDPOINT is the ROOT url by convention
        # (lib-experts-probe.sh: "root url, no /v1"). The default differs by
        # lane: `inference` is the enclave service name and resolves only
        # inside it, so a host falls back to the loopback the dev inference
        # container publishes (dev-inference-ensure.sh), BY NAME.
        # ORDER 2862-m7m2: never a numeric loopback literal (macuahuitl's
        # forge reported a derived numeric-loopback :11434 endpoint, because this ran
        # at source time before the entrypoint exported HOST_KIND=forge; the
        # entrypoints now export it before sourcing lib-common.sh).
        if _embed_lane_is_forge; then
            _ree_candidate="${TILLANDSIAS_INFERENCE_ENDPOINT:-http://inference:11434}"
        else
            _ree_candidate="${TILLANDSIAS_INFERENCE_ENDPOINT:-http://localhost:11434}"
        fi
        _ree_candidate="${_ree_candidate%/}"
    fi

    # Add the /v1 base the embeddings path needs — unless it is already spelled
    # that way, in which case appending again would 404 on /v1/v1/embeddings.
    case "$_ree_candidate" in
        */v1) : ;;
        *) _ree_candidate="$_ree_candidate/v1" ;;
    esac

    if ! command -v curl >/dev/null 2>&1; then
        TILLANDSIAS_EMBED_ENDPOINT_VERDICT="skip:embed-endpoint:no-curl:$_ree_candidate"
        printf '%s\n' "$TILLANDSIAS_EMBED_ENDPOINT_VERDICT"
        return 1
    fi
    # Same cheap bounded OpenAI-shape liveness probe the capability line uses
    # (712-r5x8): GET <base>/models, 3s ceiling. Refused connections and DNS
    # misses return immediately, so a lane without inference pays nothing.
    if curl -fsS -m 3 -o /dev/null "$_ree_candidate/models" 2>/dev/null; then
        export TILLANDSIAS_EMBED_ENDPOINT="$_ree_candidate"
        TILLANDSIAS_EMBED_ENDPOINT_VERDICT="ok:embed-endpoint:derived:$_ree_candidate"
        printf '%s\n' "$TILLANDSIAS_EMBED_ENDPOINT_VERDICT"
        return 0
    fi

    TILLANDSIAS_EMBED_ENDPOINT_VERDICT="unreachable:embed-endpoint:$_ree_candidate"
    printf '%s\n' "$TILLANDSIAS_EMBED_ENDPOINT_VERDICT"
    return 1
}

# local_experts_backend_env — ORDER 2552-lexl, spec:inference-policy-router
# FORGE-ROUTER-2 (req 4b8d0f6e). Chooses the backend the Local Experts tab
# (expert-serve) embeds and synthesises with:
#   Windows / macOS host (TILLANDSIAS_HOST_OS)  -> host Lemonade, through the
#       same relay URL the local-model lanes use (TILLANDSIAS_LEMONADE_URL,
#       default http://localhost:13305/api/v1); the ollama warm step is skipped.
#   anything else (Linux)                       -> ollama, exactly as before:
#       nothing is exported or rewritten — unless TILLANDSIAS_LEMONADE_URL
#       is set (the Linux inference image's lemond, 2555-xx2m), which takes
#       the Lemonade path above.
# An operator's explicit endpoint or model always wins. The model names are
# the benchmark-selected defaults recorded in
# cheatsheets/runtime/lemonade-role-model-benchmark.md (order 2553-lxbn).
# ORDER 2557-qemb: the lemonade embedding default is Qwen3-Embedding-0.6B-GGUF
# (R@5 .90 vs nomic .85 on two hosts, ~13-18 docs/s); Qwen3-Embedding-4B-GGUF
# is the quality override (TILLANDSIAS_EMBED_MODEL). Vectors are 1024-d, not
# 768: spec-index-ensure.sh reuses a generation only when its .model marker
# matches, and queries use the index's own .model, so a nomic index is never
# queried with a Qwen embedder. Queries get the Qwen instruction prefix
# (spec_index::query_prefix_for); documents get none. A Lemonade load of the
# embedding model needs llamacpp_args "--parallel 1 -b 2048 -ub 2048" (see the
# sheet): nothing here loads it explicitly.
# Exports TILLANDSIAS_LOCAL_EXPERTS_BACKEND=lemonade|ollama. Probes only the
# Linux enclave Lemonade URL (one bounded GET /models, 2862-m7m2); never
# downloads a model, always returns 0.
LOCAL_EXPERTS_LEMONADE_EMBED_MODEL_DEFAULT="Qwen3-Embedding-0.6B-GGUF"
# ORDER 2691-th2s: the embed model is DATA, the active profile's roles.EMBED[0]
# in local-models-roles.json (the router's and CAP's source), never a value
# hard-coded here. The profile rule is opencode_router_start's
# (lib-local-models.sh): an explicit OPENCODE_ROUTER_HOST_PROFILE, else windows
# behind the relay, linux-cuda on the gpu-cuda tier, else linux. The map is
# found beside this lib (images/default/ in the tree, /usr/local/lib/tillandsias/
# in the image) unless TILLANDSIAS_ROLE_MAP_FILE names one.
_LEE_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd)"
local_models_host_profile() {
    if [ -n "${OPENCODE_ROUTER_HOST_PROFILE:-}" ]; then printf '%s
' "$OPENCODE_ROUTER_HOST_PROFILE"
    elif [ "${TILLANDSIAS_LEMONADE_TRANSPORT:-}" = relay ]; then printf 'windows
'
    elif [ "${TILLANDSIAS_INFERENCE_TIER:-}" = gpu-cuda ]; then printf 'linux-cuda
'
    else printf 'linux
'; fi
}
# Prints the profile's EMBED[0]; returns 1 (nothing printed) when the map, the
# profile or node is missing, so a caller says so instead of guessing a model.
role_map_embed_model() {
    local f profile
    profile="$(local_models_host_profile)"
    for f in "${TILLANDSIAS_ROLE_MAP_FILE:-}" "${_LEE_DIR:-.}/local-models-roles.json" /usr/local/lib/tillandsias/local-models-roles.json; do
        [ -n "$f" ] && [ -r "$f" ] && break
        f=""
    done
    [ -n "$f" ] && command -v node >/dev/null 2>&1 || return 1
    node -e 'let j;try{j=JSON.parse(require("fs").readFileSync(process.argv[1],"utf8"))}catch(e){process.exit(1)}
const m=(((j.profiles||{})[process.argv[2]]||{}).roles||{}).EMBED;if(!Array.isArray(m)||!m[0])process.exit(1);console.log(m[0])' "$f" "$profile" 2>/dev/null
}
LOCAL_EXPERTS_LEMONADE_CHAT_MODEL_DEFAULT="Qwen3-4B-Instruct-2507-GGUF"
local_experts_backend_env() {
    local _leb_url
    case "${TILLANDSIAS_HOST_OS:-}" in
        [Ww]indows* | [Mm]ac[Oo][Ss]* | [Dd]arwin*) ;;
        *)
            # 2557-qemb: a Linux forge whose launcher announced a Lemonade URL
            # (the inference image's lemond, order 2555-xx2m) takes the
            # Lemonade path; without one it stays on ollama, unchanged.
            [ -n "${TILLANDSIAS_LEMONADE_URL:-}" ] && { _leb_linux_lemonade=1; } || _leb_linux_lemonade=0
            # ORDER 2862-m7m2 (operator correction 2026-12-14): on Linux the
            # ONLY Lemonade is the inference container's, inference:13305 on
            # the enclave. The launcher hands its URL unprobed, and that lane
            # can be down (2555-xx2m: lemond could not fetch llama-server
            # through the proxy). Probe it once, as resolve_embed_endpoint
            # probes its candidate, so a dead lane falls back to ollama with a
            # named reason instead of embedding against nothing. The relay
            # (Windows/macOS) is not probed here: the tray owns it.
            _leb_unavail=""
            if [ "$_leb_linux_lemonade" = 1 ] && [ "${TILLANDSIAS_LEMONADE_TRANSPORT:-}" != relay ]; then
                if ! command -v curl >/dev/null 2>&1; then
                    _leb_linux_lemonade=0; _leb_unavail="enclave-lemonade-unprobed-no-curl"
                elif ! curl -fsS -m 3 -o /dev/null "${TILLANDSIAS_LEMONADE_URL%/}/models" 2>/dev/null; then
                    _leb_linux_lemonade=0; _leb_unavail="enclave-lemonade-not-serving"
                fi
            fi
            ;;
    esac
    case "${TILLANDSIAS_HOST_OS:-}:${_leb_linux_lemonade:-0}" in
        [Ww]indows* | [Mm]ac[Oo][Ss]* | [Dd]arwin* | *:1) unset _leb_linux_lemonade ;;
        *)
            unset _leb_linux_lemonade
            export TILLANDSIAS_LOCAL_EXPERTS_BACKEND=ollama
            # ORDER 2862-m7m2: never a silent fallback. Name WHY there is no
            # Lemonade: the launcher's typed reason (2764-kezp), else the
            # Linux host is not in host mode (no TILLANDSIAS_LEMONADE_URL).
            export TILLANDSIAS_LOCAL_EXPERTS_BACKEND_REASON="${_leb_unavail:-${TILLANDSIAS_LEMONADE_UNAVAILABLE:-no-lemonade-url}}"
            case "$TILLANDSIAS_LOCAL_EXPERTS_BACKEND_REASON" in
                no-lemonade-url) _leb_remedy="the-launcher-gave-no-TILLANDSIAS_LEMONADE_URL:check-TILLANDSIAS_NO_LOCAL_INFERENCE-and-lemonade=host-in-tillandsias-status-check" ;;
                enclave-lemonade-not-serving) _leb_remedy="inference-container-lemond-down:podman-logs-tillandsias-inference-grep-lemonade" ;;
                *) _leb_remedy="see-tillandsias-status-check" ;;
            esac
            unset _leb_unavail
            printf 'ok:local-experts-backend:ollama:reason=%s:remedy=%s\n' \
                "$TILLANDSIAS_LOCAL_EXPERTS_BACKEND_REASON" "$_leb_remedy"
            unset _leb_remedy
            return 0
            ;;
    esac
    _leb_url="${TILLANDSIAS_LEMONADE_URL:-http://localhost:13305/api/v1}"
    _leb_url="${_leb_url%/}"
    export TILLANDSIAS_LOCAL_EXPERTS_BACKEND=lemonade
    unset TILLANDSIAS_LOCAL_EXPERTS_BACKEND_REASON
    case "${TILLANDSIAS_EMBED_ENDPOINT_VERDICT:-}" in
        ok:embed-endpoint:explicit:*) : ;;
        *) export TILLANDSIAS_EMBED_ENDPOINT="$_leb_url" ;;
    esac
    [ -n "${TILLANDSIAS_SPEC_EXPERT_ENDPOINT:-}" ] || export TILLANDSIAS_SPEC_EXPERT_ENDPOINT="$_leb_url"
    case "${TILLANDSIAS_EMBED_MODEL:-}" in
        # lib-common's ollama default is not a Lemonade model name.
        # linux-cuda (a dGPU on the gpu-cuda tier): the role map's EMBED model,
        # Qwen3-Embedding-4B-GGUF, the benchmark's quality override, which a
        # 24 GB card affords (images/default/local-models-roles.json).
        "" | nomic-embed-text)
            # 2691-th2s: the role map's EMBED for this host's profile.
            local _leb_embed
            if _leb_embed="$(role_map_embed_model)" && [ -n "$_leb_embed" ]; then
                export TILLANDSIAS_EMBED_MODEL="$_leb_embed"
            else
                unset TILLANDSIAS_EMBED_MODEL
                printf 'note:local-experts-backend:no-role-map-embed:%s (no embed model; the index is not built)
' "$(local_models_host_profile)"
            fi
            ;;
    esac
    [ -n "${TILLANDSIAS_INFERENCE_MODEL:-}" ] || export TILLANDSIAS_INFERENCE_MODEL="$LOCAL_EXPERTS_LEMONADE_CHAT_MODEL_DEFAULT"
    printf 'ok:local-experts-backend:lemonade:%s\n' "$_leb_url"
    return 0
}

# lemonade_embed_prepare — ORDER 2557-qemb. Once per forge start, after
# local_experts_backend_env and before the spec index embeds:
#   1 FALLBACK  if the embed model is the Lemonade default and GET <base>/models
#               does not list it downloaded:true, use the first downloaded
#               embeddings-labelled model: Qwen3-Embedding-4B-GGUF, then
#               nomic-embed-text-v1-GGUF, then any other. Never downloads. An
#               operator-chosen model is never replaced. The index fingerprint
#               keys on the model, so a fallback index stays separate.
#   2 CHECK     ORDER 2799-px3k (FORGE-ROUTER-8: the host owns load and pull).
#               The forge never loads. The Linux host preloads the embed model
#               by default with llamacpp_args "--parallel 1 -b 2048 -ub 2048"
#               (lemonade_role_preload.rs; Lemonade's default n_ubatch 512
#               returns HTTP 500 on long chunks, see
#               cheatsheets/runtime/lemonade-role-model-benchmark.md). This
#               only reads GET <base>/health: listed -> ok:host-preloaded;
#               not yet -> note:lemonade-embed-prepare:host-preload-pending.
# Fail-soft: every miss prints a note:/skip: line and returns 0.
# RULING (b), 2026-12-02 (coordinator; the operator may override): on Windows
# the relay is the transport and the TRAY pre-loads the embed model host-side
# with the pinned args (lemonade_models::tray_preload_embed). So the forge
# POSTs no /load there. The relay's /models lists approved ids only (no
# downloaded/labels): the forge keeps the default if listed, else 4B, else
# nomic v1. If none is listed (the tray's preload failed and withheld them, or
# none is downloaded) it prints a note and UNSETS TILLANDSIAS_EMBED_ENDPOINT,
# so experts degrade exactly as with no endpoint, never reaching a 500.
# The args the host preload uses (kept for readers; the forge sends none).
LEMONADE_EMBED_LLAMACPP_ARGS="--parallel 1 -b 2048 -ub 2048"
# No jq (scripts/check-jq-callsite-ratchet.sh): the /models answer is read with
# node, which the forge image carries (node 22), on stdin; argv[1] = the model.
# Prints the model to use, or nothing when no downloaded embeddings model exists.
_LEMONADE_EMBED_PICK_JS='let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{let j;try{j=JSON.parse(s)}catch(e){process.exit(2)}
const m=process.argv[1],d=(j.data||[]).filter(x=>x&&x.downloaded===true);
if(d.some(x=>x.id===m)){console.log(m);return}
const e=d.filter(x=>Array.isArray(x.labels)&&x.labels.includes("embeddings"));
const p=e.find(x=>x.id==="Qwen3-Embedding-4B-GGUF")||e.find(x=>x.id==="nomic-embed-text-v1-GGUF")||e[0];
if(p)console.log(p.id)})'
# Relay variant: ids only; argv[1] = the model, argv[2] = 1 when it is the
# default (fallbacks allowed; an operator model is never replaced).
_LEMONADE_EMBED_RELAY_PICK_JS='let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{let j;try{j=JSON.parse(s)}catch(e){process.exit(2)}
const ids=new Set((j.data||[]).map(x=>x&&x.id));
const c=process.argv[2]==="1"?[process.argv[1],"Qwen3-Embedding-4B-GGUF","nomic-embed-text-v1-GGUF"]:[process.argv[1]];
const p=c.find(m=>ids.has(m));
if(p)console.log(p)})'
lemonade_embed_prepare() {
    [ "${TILLANDSIAS_LOCAL_EXPERTS_BACKEND:-}" = lemonade ] || { printf 'skip:lemonade-embed-prepare:backend-not-lemonade\n'; return 0; }
    local _lep_base="${TILLANDSIAS_EMBED_ENDPOINT%/}" _lep_model="${TILLANDSIAS_EMBED_MODEL:-}" _lep_list _lep_pick _lep_rc
    [ -n "$_lep_base" ] && [ -n "$_lep_model" ] || { printf 'skip:lemonade-embed-prepare:no-endpoint-or-model\n'; return 0; }
    command -v curl >/dev/null 2>&1 || { printf 'skip:lemonade-embed-prepare:no-curl\n'; return 0; }
    # 2562-lxwr: the headless launcher never sets TILLANDSIAS_HOST_OS; a forge
    # behind the Windows relay learns it from TILLANDSIAS_LEMONADE_TRANSPORT,
    # which the launcher sets only while the relay is armed (never on Linux).
    case "${TILLANDSIAS_HOST_OS:-}:${TILLANDSIAS_LEMONADE_TRANSPORT:-}" in
        [Ww]indows* | *:relay)
            if ! command -v node >/dev/null 2>&1; then
                printf 'note:lemonade-embed-prepare:relay:no-node:unchecked:%s\n' "$_lep_model"
                return 0
            fi
            if ! _lep_list="$(curl -fsS -m 5 "$_lep_base/models" 2>/dev/null)"; then
                printf 'note:lemonade-embed-prepare:relay:models-unreachable:%s\n' "$_lep_base"
                return 0
            fi
            _lep_pick="$(printf '%s' "$_lep_list" | node -e "$_LEMONADE_EMBED_RELAY_PICK_JS" "$_lep_model" "$([ "$_lep_model" = "$LOCAL_EXPERTS_LEMONADE_EMBED_MODEL_DEFAULT" ] && echo 1 || echo 0)" 2>/dev/null)"
            if [ -z "$_lep_pick" ]; then
                unset TILLANDSIAS_EMBED_ENDPOINT
                printf 'note:lemonade-embed-prepare:embed-model-unavailable:%s (the relay lists no embedding model: the host preload failed or none is downloaded; experts run without retrieval)\n' "$_lep_model"
                return 0
            fi
            if [ "$_lep_pick" != "$_lep_model" ]; then
                export TILLANDSIAS_EMBED_MODEL="$_lep_pick"
                printf 'note:lemonade-embed-prepare:relay:default-missing:%s:fallback:%s\n' "$_lep_model" "$_lep_pick"
            fi
            printf 'ok:lemonade-embed-prepare:relay:host-preloaded:%s\n' "$_lep_pick"
            return 0
            ;;
    esac
    if [ "$_lep_model" = "$LOCAL_EXPERTS_LEMONADE_EMBED_MODEL_DEFAULT" ]; then
        if ! command -v node >/dev/null 2>&1; then
            printf 'note:lemonade-embed-prepare:no-node:default-unchecked:%s\n' "$_lep_model"
        elif _lep_list="$(curl -fsS -m 5 "$_lep_base/models" 2>/dev/null)"; then
            _lep_pick="$(printf '%s' "$_lep_list" | node -e "$_LEMONADE_EMBED_PICK_JS" "$_lep_model" 2>/dev/null)"; _lep_rc=$?
            if [ "$_lep_rc" -ne 0 ]; then
                printf 'note:lemonade-embed-prepare:models-unparsed:%s\n' "$_lep_base"
            elif [ -z "$_lep_pick" ]; then
                printf 'note:lemonade-embed-prepare:default-missing:%s:no-downloaded-embedding-model\n' "$_lep_model"
                return 0
            elif [ "$_lep_pick" != "$_lep_model" ]; then
                export TILLANDSIAS_EMBED_MODEL="$_lep_pick"
                printf 'note:lemonade-embed-prepare:default-missing:%s:fallback:%s\n' "$_lep_model" "$_lep_pick"
                _lep_model="$_lep_pick"
            fi
        else
            printf 'note:lemonade-embed-prepare:models-unreachable:%s\n' "$_lep_base"
        fi
    fi
    # 2799-px3k: the host loads; the forge only checks. /health lists every
    # resident model as "model_name":"<id>" (compact or spaced).
    local _lep_health
    _lep_health="$(curl -fsS -m 5 "$_lep_base/health" 2>/dev/null)" || _lep_health=""
    case "$_lep_health" in
        *"\"model_name\":\"$_lep_model\""* | *"\"model_name\": \"$_lep_model\""*)
            printf 'ok:lemonade-embed-prepare:host-preloaded:%s\n' "$_lep_model"
            ;;
        *)
            printf 'note:lemonade-embed-prepare:host-preload-pending:%s (the host has not loaded it yet; the host preloads it with the batch args, the forge never loads)\n' "$_lep_model"
            ;;
    esac
    return 0
}

# ── resolve_embed_pair — ORDER 2749-mune ─────────────────────────────────────
# THE one source of the embedding ENDPOINT *and* MODEL for every consumer: the
# entrypoint's capability line (lib-expert-capability.sh), the forge-plan MCP's
# spec_answer and the expert lane before expert-serve starts.
#
# MEASURED live on macuahuitl, forge v56.12.9.1 (Local Models): expert-serve was
# wired to inference:13305/api/v1 with Qwen3-Embedding-4B-GGUF (the index's
# .model) while the capability line printed embed_endpoint=unset (it only READ
# an env value the cold source-time probe never set), resolve_embed_endpoint
# derived the ollama inference:11434 (another backend), and the MCP carried
# nomic-embed-text, which Lemonade answered "Model not found ... 404". Three
# consumers, three answers. An endpoint chosen without its model is half a
# decision; this function makes the whole one.
#
# Rules:
#   - The model is the index's .model whenever an index exists (a query
#     embedded by another model lives in another vector space).
#   - The endpoint is the FIRST reachable candidate whose GET <base>/models
#     LISTS that model: the inherited TILLANDSIAS_EMBED_ENDPOINT, then the
#     Lemonade URL the launcher announced, then the ollama-shaped default
#     (resolve_embed_endpoint's rule). An endpoint that does not list the model
#     is skipped, so an ollama name never reaches Lemonade or the reverse.
#   - No index: the model comes from the SAME backend as the endpoint
#     (Lemonade: an operator's non-ollama TILLANDSIAS_EMBED_MODEL, else the role
#     map's EMBED, else the benchmark default; ollama: an operator's non-GGUF
#     name, else nomic-embed-text), and must be listed there too.
#   - Exports TILLANDSIAS_EMBED_ENDPOINT + TILLANDSIAS_EMBED_MODEL only on
#     success (rc 0). On failure nothing is exported and the verdict says why:
#       unreachable:embed-pair:<cand>=unreachable,...
#       model-not-served:embed-pair:<model>:<cand>=lists-other-models,...
#     TILLANDSIAS_EMBED_REMEDY names the fix.
#   - CALL IT DIRECTLY, never in $(...): its exports must reach the caller.
#   - No jq (check-jq-callsite-ratchet.sh): the /models body is matched for the
#     exact `"id":"<model>"` token, compact or spaced; ollama's `:latest` tag
#     counts as the bare name.
_embed_models_lists() {
    local body="$1" m="$2" t
    for t in "$m" "$m:latest"; do
        case "$body" in
            *"\"id\":\"$t\""* | *"\"id\": \"$t\""*) return 0 ;;
        esac
    done
    return 1
}
_embed_backend_kind() {
    # 2999-w5cj: the second backend is known by its URL, not by its path.
    if [ -n "${TILLANDSIAS_OPENVINO_URL:-}" ] && [ "${1%/}" = "${TILLANDSIAS_OPENVINO_URL%/}" ]; then
        printf 'openvino\n'
        return 0
    fi
    case "$1" in
        */api/v1) printf 'lemonade\n' ;;
        *) printf 'ollama\n' ;;
    esac
}
# Prints the index's .model (entry dir, or root with a `current` pointer).
embed_index_model() {
    local dir="${1:-}" cur m=""
    [ -n "$dir" ] || return 1
    if [ -r "$dir/.model" ]; then
        IFS= read -r m < "$dir/.model" || true
    elif [ -r "$dir/current" ]; then
        IFS= read -r cur < "$dir/current" || true
        case "$cur" in
            /*) [ -r "$cur/.model" ] && { IFS= read -r m < "$cur/.model" || true; } ;;
            ?*) [ -r "$dir/$cur/.model" ] && { IFS= read -r m < "$dir/$cur/.model" || true; } ;;
        esac
    fi
    [ -n "$m" ] || return 1
    printf '%s\n' "$m"
}
_embed_default_model() {
    local kind="$1" m="${TILLANDSIAS_EMBED_MODEL:-}"
    # An OpenVINO id (*-ov) belongs to that backend only. It has no default: it
    # serves an index built with its model, or a model named here.
    if [ "$kind" = openvino ]; then
        case "$m" in *-ov) printf '%s\n' "$m" ;; esac
        return 0
    fi
    case "$m" in *-ov) m="" ;; esac
    if [ "$kind" = lemonade ]; then
        case "$m" in
            "" | nomic-embed-text | *:*) m="" ;;
        esac
        [ -n "$m" ] || m="$(role_map_embed_model 2>/dev/null)" || m=""
        printf '%s\n' "${m:-$LOCAL_EXPERTS_LEMONADE_EMBED_MODEL_DEFAULT}"
    else
        case "$m" in
            *-GGUF | *-gguf) m="" ;;
        esac
        printf '%s\n' "${m:-nomic-embed-text}"
    fi
}
# ── embed_model_for_backend / embed_model_guard — ORDER 2844-7aax ───────────
# The embed model is a property of the BACKEND, not a global default: a
# Lemonade endpoint (*/api/v1, or a launcher-announced TILLANDSIAS_LEMONADE_URL
# when no endpoint is set yet) takes a Lemonade id (an operator's non-ollama
# TILLANDSIAS_EMBED_MODEL, else the role map's EMBED, else the benchmark
# default); an ollama endpoint keeps nomic-embed-text. The model id keys the
# chunk store (2810-m76n: sha256(model, prefix, dims, max_chars)), so a
# different id is a different store and a full rebuild, never a mixed one:
# vectors from Lemonade are never filed under the ollama name.
#   embed_backend_for [endpoint]  -> lemonade|ollama
#   embed_model_for_backend [endpoint] -> the model id for that backend
#   embed_model_guard <endpoint> <model> -> rc 1 and the typed token
#     refused:embed-model:ollama-name-on-lemonade:<model>
#     when an ollama name (nomic-embed-text, or any name:tag) meets Lemonade.
embed_backend_for() {
    local ep="${1-${TILLANDSIAS_EMBED_ENDPOINT:-}}"
    ep="${ep%/}"
    if [ -z "$ep" ]; then
        if [ -n "${TILLANDSIAS_LEMONADE_URL:-}" ] || [ "${TILLANDSIAS_LEMONADE_TRANSPORT:-}" = relay ]; then
            printf 'lemonade\n'
        else
            printf 'ollama\n'
        fi
        return 0
    fi
    _embed_backend_kind "$ep"
}
embed_model_for_backend() {
    _embed_default_model "$(embed_backend_for "$@")"
}
embed_model_guard() {
    local ep="${1:-}" m="${2:-}"
    if [ "$(embed_backend_for "$ep")" = lemonade ]; then
        case "$m" in
            nomic-embed-text | *:*)
                printf 'refused:embed-model:ollama-name-on-lemonade:%s\n' "$m"
                return 1
                ;;
        esac
    fi
    printf 'ok:embed-model:%s:%s\n' "$(embed_backend_for "$ep")" "$m"
}
resolve_embed_pair() {
    local want="" c kind body model tried="" served_elsewhere=0 seen=" " ollama no_embedder=0
    want="$(embed_index_model "${1:-}")" || want=""
    if [ -n "${OLLAMA_HOST:-}" ]; then
        ollama="${OLLAMA_HOST%/}"
    elif _embed_lane_is_forge; then
        ollama="${TILLANDSIAS_INFERENCE_ENDPOINT:-http://inference:11434}"
    else
        ollama="${TILLANDSIAS_INFERENCE_ENDPOINT:-http://localhost:11434}"
    fi
    ollama="${ollama%/}"
    case "$ollama" in */v1) : ;; *) ollama="$ollama/v1" ;; esac
    if ! command -v curl >/dev/null 2>&1; then
        TILLANDSIAS_EMBED_ENDPOINT_VERDICT="skip:embed-pair:no-curl"
        TILLANDSIAS_EMBED_REMEDY="install-curl-in-this-image"
        printf '%s\n' "$TILLANDSIAS_EMBED_ENDPOINT_VERDICT"
        return 1
    fi
    for c in "${TILLANDSIAS_EMBED_ENDPOINT:-}" "${TILLANDSIAS_LEMONADE_URL:-}" "${TILLANDSIAS_OPENVINO_URL:-}" "$ollama"; do
        c="${c%/}"
        [ -n "$c" ] || continue
        case "$seen" in *" $c "*) continue ;; esac
        seen="$seen$c "
        kind="$(_embed_backend_kind "$c")"
        model="${want:-$(_embed_default_model "$kind")}"
        if [ "$kind" = openvino ]; then
            # It documents GET models/<id>, not a list: ask for the one model.
            [ -n "$model" ] || continue
            if ! curl -fsS -m 3 -o /dev/null "$c/models/$model" 2>/dev/null; then
                tried="${tried:+$tried,}$c=does-not-serve-$model"
                continue
            fi
            body="\"id\":\"$model\""
        elif ! body="$(curl -fsS -m 3 "$c/models" 2>/dev/null)"; then
            tried="${tried:+$tried,}$c=unreachable"
            continue
        fi
        if _embed_models_lists "$body" "$model"; then
            export TILLANDSIAS_EMBED_ENDPOINT="$c" TILLANDSIAS_EMBED_MODEL="$model"
            TILLANDSIAS_EMBED_ENDPOINT_VERDICT="ok:embed-pair:$kind:$c:$model"
            TILLANDSIAS_EMBED_REMEDY="none"
            printf '%s\n' "$TILLANDSIAS_EMBED_ENDPOINT_VERDICT"
            return 0
        fi
        served_elsewhere=1
        # ORDER 2764-kezp: a Lemonade that lists NO embedding model at all (no
        # entry labelled "embeddings") has not pulled one; that is a different
        # fix from serving the wrong one, so it gets its own typed reason.
        if [ "$kind" = lemonade ]; then
            case "$body" in
                *'"embeddings"'*) : ;;
                *) no_embedder=1 ;;
            esac
        fi
        tried="${tried:+$tried,}$c=does-not-list-$model"
    done
    if [ "$served_elsewhere" = 1 ]; then
        TILLANDSIAS_EMBED_ENDPOINT_VERDICT="model-not-served:embed-pair:${want:-backend-default}:$tried"
        TILLANDSIAS_EMBED_REMEDY="load-the-index-model-on-the-inference-service-or-rebuild-the-spec-index"
        if [ "$no_embedder" = 1 ]; then
            # Same verdict head (callers match model-not-served), named reason.
            TILLANDSIAS_EMBED_ENDPOINT_VERDICT="model-not-served:embed-pair:host-lemonade-embedder-not-pulled:${want:-backend-default}:$tried"
            TILLANDSIAS_EMBED_REMEDY="pull-an-embedding-model-into-host-lemonade-e.g.-lemonade-server-pull-${want:-Qwen3-Embedding-0.6B-GGUF}"
            # ORDER 2809-hhbn: the HOST found a pinned, licence-admitted embedder
            # already on disk (experts_inventory scan_on_disk), but the host
            # Lemonade does not serve it: on macOS lemond runs as root and reads
            # root's HF cache, so its catalog shows the same checkpoint with
            # downloaded=false. Name the file; never pull. Value shape
            # <source>:<model>:<abs-path>, validated, else ignored.
            _eod="${TILLANDSIAS_EMBED_ON_DISK:-}"
            _eod_src="${_eod%%:*}"; _eod_rest="${_eod#*:}"
            _eod_model="${_eod_rest%%:*}"; _eod_path="${_eod_rest#*:}"
            case "$_eod_src" in hf-cache|ollama-store) _eod_ok=1 ;; *) _eod_ok=0 ;; esac
            case "$_eod_model" in ''|*[!A-Za-z0-9._-]*) _eod_ok=0 ;; esac
            case "$_eod_path" in /*) : ;; *) _eod_ok=0 ;; esac
            case "$_eod_path" in *[[:space:]\'\"\$\`]*) _eod_ok=0 ;; esac
            if [ "$_eod_ok" = 1 ]; then
                TILLANDSIAS_EMBED_ENDPOINT_VERDICT="model-not-served:embed-pair:host-embedder-on-disk-not-registered:$_eod_src:$_eod_model:$tried"
                TILLANDSIAS_EMBED_REMEDY="the-host-already-has-$_eod_model-at-$_eod_path-but-host-lemonade-does-not-serve-it-(lemond-catalog-has-it-but-downloaded=false:-lemond-reads-root's-cache)-operator-options:-serve-it-from-the-user's-ollama-(2809-hhbn-d)-or-point-lemond's-HF-cache-at-the-user's-(needs-sudo)-or-a-router-owned-server-(2814-pxdi)"
            fi
            unset _eod _eod_src _eod_rest _eod_model _eod_path _eod_ok
        fi
    elif [ -n "${TILLANDSIAS_LEMONADE_UNAVAILABLE:-}" ]; then
        # ORDER 2764-kezp: a VM guest's launcher said WHY there is no Lemonade
        # (on macOS the guest has no inference service of its own, so the
        # ollama remedy below would name a service that does not exist there).
        # Same verdict head and remedy shape; unset on a Linux host.
        TILLANDSIAS_EMBED_ENDPOINT_VERDICT="unreachable:embed-pair:host-lemonade-$TILLANDSIAS_LEMONADE_UNAVAILABLE:$tried"
        case "$TILLANDSIAS_LEMONADE_UNAVAILABLE" in
            relay-off) TILLANDSIAS_EMBED_REMEDY="turn-on-the-host-lemonade-relay-TILLANDSIAS_LEMONADE_RELAY=1-in-the-tray-environment" ;;
            lemonade-not-running) TILLANDSIAS_EMBED_REMEDY="start-lemonade-server-on-the-host" ;;
            lemonade-not-installed) TILLANDSIAS_EMBED_REMEDY="install-lemonade-server-on-the-host" ;;
            *) TILLANDSIAS_EMBED_REMEDY="read-the-tray-log-for-the-lemonade-relay-state" ;;
        esac
    else
        TILLANDSIAS_EMBED_ENDPOINT_VERDICT="unreachable:embed-pair:$tried"
        TILLANDSIAS_EMBED_REMEDY="start-the-inference-service-or-set-TILLANDSIAS_EMBED_ENDPOINT"
    fi
    printf '%s\n' "$TILLANDSIAS_EMBED_ENDPOINT_VERDICT"
    return 1
}
