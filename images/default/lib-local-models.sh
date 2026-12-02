#!/usr/bin/env bash
# lib-local-models.sh — model config for the local-model lanes (Pi, Oh My Pi).
#
# @trace order:2454-lhar, order:2455-lomp, order:2473-ocla, order:2480-pilr, spec:default-image
#
# Both lanes talk ONLY to the Lemonade Server the host runs. The endpoint is
# TILLANDSIAS_LEMONADE_URL (default http://localhost:13305/api/v1): inside each forge
# the per-forge relay forwarder (order 2456-lrly) listens there; not this
# file. Nothing here names a cloud model API host.
#
# Pure functions over files, so scripts/lua/test-forge-pi-omp-harness.lua runs
# THIS code against a stub /models answer (no network):
#   lemonade_pi_config   <models.json answer> <agent dir>  → models.json + settings.json
#   lemonade_omp_config  <agent dir>                       → models.yml + config.yml
#   lemonade_fetch_models <out file> [timeout s]           → GET $base/models
#   lemonade_opencode_config <config.json> [answer]        → + local-build/local-plan
#   lemonade_classify <curl rc> <http code> <body file>    → the one note: line
#   local_models_prepare <pi|omp> <agent dir>              → probe, write, fail soft
#   local_models_run_harness <name> <cmd...>              → run it; on a crash restore the tty, one line
#
# Every lane defaults to `local-router` (order 2480-pilr): a generated entry on
# the best local model (lua/local-models-pi.lua says how it is chosen). When
# Lemonade is unreachable, local-router falls back to the forge's CPU ollama
# (TILLANDSIAS_LOCAL_FALLBACK_URL, default http://inference:11434/v1), and the
# lane says why in ONE note: line. It never exits non-zero for that.
# No jq: the Pi generator is lua/local-models-pi.lua on tillandsias-plan.

LEMONADE_DEFAULT_URL="http://localhost:13305/api/v1"
LOCAL_FALLBACK_DEFAULT_URL="http://inference:11434/v1"

# Every built-in cloud provider omp v19.2.1 documents (docs/models.md and
# docs/environment-variables.md), plus its implicit local discoveries, which
# would probe ports other than Lemonade's. The lane keeps exactly one
# provider: lemonade.
OMP_DISABLED_PROVIDERS="abliteration aiand aimlapi alibaba-coding-plan alibaba-token-plan amazon-bedrock anthropic antigravity apple-foundation-models azure-openai-responses baseten bifrost cerebras charm-hyper chutes cline-pass cloudflare-ai-gateway cloudflare-workers-ai commandcode coralbricks coreweave cursor deepinfra deepseek devin fireworks firepass github-copilot gitlab-duo gitlab-duo-agent gmi-cloud google google-antigravity google-gemini-cli google-vertex groq helmcode huggingface inception kilo kimi kimi-code kiro litellm llama.cpp lm-studio meta minimax minimax-code minimax-code-cn mistral modal modular moonshot nanogpt novita nvidia ollama ollama-cloud openai openai-codex opencode-go opencode-zen openrouter otari perplexity qianfan qwen-portal sakana sambanova scaleway siliconflow siliconflow-cn singularityapi-dev singularityapi-tech snowflake stepfun synthetic together umans venice vercel-ai-gateway vllm wafer-serverless xai xai-oauth xiaomi xiaomi-token-plan-ams xiaomi-token-plan-cn xiaomi-token-plan-sgp yolo-auto zai zenmux zhipu-coding-plan"

# The Lemonade base URL, refused unless it is a plain http(s) URL: it is
# written into YAML and JSON, and a quote or newline would let it add keys.
lemonade_base_url() {
    _local_models_safe_url "${TILLANDSIAS_LEMONADE_URL:-$LEMONADE_DEFAULT_URL}"
}

local_fallback_url() {
    _local_models_safe_url "${TILLANDSIAS_LOCAL_FALLBACK_URL:-$LOCAL_FALLBACK_DEFAULT_URL}"
}

_local_models_safe_url() {
    local url="$1"
    url="${url%/}"
    case "$url" in
        http://* | https://*) ;;
        *) echo "refused:lemonade-url:not-http:$url" >&2; return 1 ;;
    esac
    if printf '%s' "$url" | grep -q '[^A-Za-z0-9._:/@%-]'; then
        echo "refused:lemonade-url:unsafe-characters" >&2
        return 1
    fi
    printf '%s\n' "$url"
}

# The host part of the base URL, for no_proxy: the forge's curl and node must
# reach Lemonade directly, never through the egress proxy.
lemonade_host() {
    local rest
    rest="$(lemonade_base_url)" || return 1
    rest="${rest#*://}"
    rest="${rest%%/*}"
    rest="${rest##*@}"
    printf '%s\n' "${rest%%:*}"
}

lemonade_export_no_proxy() {
    local host
    host="$(lemonade_host)" || return 1
    case ",${NO_PROXY:-}," in *",$host,"*) ;; *) export NO_PROXY="${NO_PROXY:+$NO_PROXY,}$host" ;; esac
    case ",${no_proxy:-}," in *",$host,"*) ;; *) export no_proxy="${no_proxy:+$no_proxy,}$host" ;; esac
}

lemonade_fetch_models() {
    local base
    base="$(lemonade_base_url)" || return 1
    curl -fsS --max-time "${2:-15}" "$base/models" -o "$1"
}

# The model catalog (images/models/lemonade-catalog.tsv in a checkout, staged
# beside the libs in the image). Absent: the generator ranks by heuristic.
_local_models_catalog() {
    local c
    for c in "${BASH_SOURCE[0]%/*}/../models/lemonade-catalog.tsv" /usr/local/lib/tillandsias/lemonade-catalog.tsv; do
        if [ -r "$c" ]; then printf '%s\n' "$c"; return 0; fi
    done
    printf '\n'
}

_local_models_lua() {
    local c
    for c in "${BASH_SOURCE[0]%/*}/lua/local-models-pi.lua" /usr/local/lib/tillandsias/lua/local-models-pi.lua; do
        if [ -r "$c" ]; then printf '%s\n' "$c"; return 0; fi
    done
    return 1
}

# Why the forge cannot reach Lemonade, as ONE note: line. The three tokens are
# grepped by litmus:forge-local-router-failsoft; keep them exact.
#   relay-off            nothing listens on the relay's loopback port (curl 7),
#                        or the forwarder waited for a tray that never dialed
#   lemonade-not-running the relay answered for a Lemonade that is down
#   lemonade-unavailable anything else, with the detail
lemonade_classify() {
    local rc="$1" code="$2" body="" line=""
    [ -n "${3:-}" ] && [ -r "$3" ] && IFS= read -r line < "$3"
    body="$line"
    case "$body" in
        *refused:lemonade-relay:queue-timeout*) rc=7 ;;
    esac
    if [ "$rc" = 7 ]; then
        echo "note:local-models:relay-off (the host relay is off: set TILLANDSIAS_LEMONADE_RELAY=1 on the host, restart the tray, then relaunch this lane)"
        return 0
    fi
    case "$body" in
        *refused:lemonade-relay:upstream-unreachable* | *refused:lemonade-relay:upstream-connect-timeout* | *refused:lemonade-relay:catalog-unavailable*)
            code=502 ;;
    esac
    case "$code" in
        502 | 503 | 504)
            echo "note:local-models:lemonade-not-running (the relay is on but Lemonade Server is not running on the host: start it, then relaunch this lane)" ;;
        *)
            echo "note:local-models:lemonade-unavailable (curl exit $rc, HTTP $code${body:+, $body}; Lemonade did not answer /models)" ;;
    esac
}

# GET $base/models into <out>. 0 on HTTP 200; otherwise the note: line on
# stdout and 1.
lemonade_probe() {
    local out="$1" base code rc
    base="$(lemonade_base_url)" || { echo "note:local-models:lemonade-unavailable (TILLANDSIAS_LEMONADE_URL refused)"; return 1; }
    code="$(curl -sS --connect-timeout 3 --max-time "${2:-15}" -o "$out" -w '%{http_code}' "$base/models" 2>/dev/null)"
    rc=$?
    [ "$rc" = 0 ] && [ "$code" = 200 ] && return 0
    lemonade_classify "$rc" "${code:-000}" "$out"
    return 1
}

# OpenCode lane (order 2473-ocla): when Lemonade answers /models (3 s) with a
# usable model, add provider "lemonade" and the Tab agents local-build and
# local-plan to <config.json>. Otherwise leave the file untouched and print one
# note: line, so no dead Tab entry appears. Never fails the launch (returns 0).
# [answer] is a test seam: a /models answer file used instead of fetching.
lemonade_opencode_config() {
    local cfg="$1" answer="${2:-}" fetched="" base lua="" c plan first
    [ -f "$cfg" ] || { echo "note:opencode-local:no-config:$cfg"; return 0; }
    base="$(lemonade_base_url 2>/dev/null)" || { echo "note:opencode-local:lemonade-url-refused"; return 0; }
    for c in "${BASH_SOURCE[0]%/*}/lua/local-models-pi.lua" /usr/local/lib/tillandsias/lua/local-models-pi.lua; do
        if [ -r "$c" ]; then lua="$c"; break; fi
    done
    plan="${TILLANDSIAS_PLAN_BIN:-tillandsias-plan}"
    if [ -z "$lua" ] || ! command -v "$plan" >/dev/null 2>&1; then
        echo "note:opencode-local:helper-missing"
        return 0
    fi
    if [ -z "$answer" ]; then
        fetched="$(mktemp "${TMPDIR:-/tmp}/lemonade-models.XXXXXX")" || return 0
        if ! lemonade_fetch_models "$fetched" 3 2>/dev/null; then
            rm -f "$fetched"
            echo "note:opencode-local:lemonade-unavailable ($base/models did not answer; no local agents added)"
            return 0
        fi
        answer="$fetched"
    fi
    LEMONADE_MODELS_ANSWER="$answer" OPENCODE_CONFIG_FILE="$cfg" LEMONADE_CATALOG_FILE="$(_local_models_catalog)" \
        "$plan" script run --helper "$lua" -- opencode "$base" > "$cfg.tmp" 2>/dev/null || true
    [ -n "$fetched" ] && rm -f "$fetched"
    IFS= read -r first < "$cfg.tmp" || first=""
    case "$first" in
        "{"*) mv -f "$cfg.tmp" "$cfg"; echo "note:opencode-local:agents-added (local-build, local-plan)" ;;
        refused:pi-config:no-local-chat-model*) rm -f "$cfg.tmp"; echo "note:opencode-local:no-local-chat-model (Lemonade lists no downloaded chat or tool-calling model)" ;;
        *) rm -f "$cfg.tmp"; echo "note:opencode-local:not-added (${first:-helper gave no output})" ;;
    esac
    return 0
}

# In-forge OpenCode router (order 2550-lrtr, FORGE-ROUTER-1): start
# opencode-router.mjs under node on localhost:${OPENCODE_ROUTER_PORT:-13306},
# upstream $(lemonade_base_url). Backs the always-present "Router
# LemonadeLocal" mode; the router itself says why when Lemonade is down.
# Fail soft: no node, no script, or a port already served each print one
# note: line and return 0. Never downloads a model.
opencode_router_start() {
    local port="${OPENCODE_ROUTER_PORT:-13306}" script="" c base node
    for c in "${BASH_SOURCE[0]%/*}/opencode-router.mjs" /usr/local/lib/tillandsias/opencode-router.mjs; do
        if [ -r "$c" ]; then script="$c"; break; fi
    done
    [ -n "$script" ] || { echo "note:opencode-router:script-missing"; return 0; }
    node="$(command -v node 2>/dev/null)" || { echo "note:opencode-router:node-missing (the Router LemonadeLocal mode will not answer)"; return 0; }
    base="$(lemonade_base_url 2>/dev/null)" || { echo "note:opencode-router:lemonade-url-refused"; return 0; }
    if (exec 3<>"/dev/tcp/localhost/${port}") 2>/dev/null; then
        echo "note:opencode-router:already-listening (localhost:$port)"
        return 0
    fi
    # OpenCode must reach the router directly, never through the egress proxy.
    case ",${NO_PROXY:-}," in *",localhost,"*) ;; *) export NO_PROXY="${NO_PROXY:+$NO_PROXY,}localhost" ;; esac
    case ",${no_proxy:-}," in *",localhost,"*) ;; *) export no_proxy="${no_proxy:+$no_proxy,}localhost" ;; esac
    OPENCODE_ROUTER_PORT="$port" TILLANDSIAS_LEMONADE_URL="$base" \
        nohup "$node" "$script" </dev/null >>"${TMPDIR:-/tmp}/opencode-router.log" 2>&1 &
    echo "note:opencode-router:started (localhost:$port -> $base, pid $!)"
    return 0
}

# Router Cloud + LemonadeLocal (order 2551-rclc, FORGE-ROUTER-1/3): add the
# cloud subagents to OpenCode's config. Big Pickle is in the overlay; with an
# OpenCode OpenAI login the latest Luna, Terra, Sol and Astra (and -fast) are
# added. Login PRESENCE comes from `opencode auth list` (provider names only);
# no credential is read here. The allowed list goes to the router's
# OPENCODE_ROUTER_CLOUD_FILE. Fail soft: one note: line, return 0.
opencode_cloud_agents_config() {
    local oc="$1" cfg="$2" lua="" c plan dir first
    local list="${OPENCODE_ROUTER_CLOUD_FILE:-${TMPDIR:-/tmp}/opencode-router-cloud.txt}"
    [ -f "$cfg" ] || { echo "note:cloud-agents:no-config:$cfg"; return 0; }
    for c in "${BASH_SOURCE[0]%/*}/lua/opencode-cloud-agents.lua" /usr/local/lib/tillandsias/lua/opencode-cloud-agents.lua; do
        if [ -r "$c" ]; then lua="$c"; break; fi
    done
    plan="${TILLANDSIAS_PLAN_BIN:-tillandsias-plan}"
    if [ -z "$lua" ] || ! command -v "$plan" >/dev/null 2>&1; then echo "note:cloud-agents:helper-missing"; return 0; fi
    dir="$(mktemp -d "${TMPDIR:-/tmp}/cloud-agents.XXXXXX")" || return 0
    timeout 20 "$oc" auth list </dev/null >"$dir/auth" 2>/dev/null || true
    timeout 20 "$oc" models openai </dev/null >"$dir/models" 2>/dev/null || true
    OPENCODE_CONFIG_FILE="$cfg" OPENCODE_AUTH_LIST_FILE="$dir/auth" OPENCODE_MODELS_FILE="$dir/models" \
        OPENCODE_CLOUD_LIST_OUT="$list" "$plan" script run --helper "$lua" > "$cfg.tmp" 2>/dev/null || true
    rm -rf "$dir"
    IFS= read -r first < "$cfg.tmp" || first=""
    case "$first" in
        "{"*) mv -f "$cfg.tmp" "$cfg"; echo "note:cloud-agents:added ($(tr '\n' ' ' < "$list" 2>/dev/null))" ;;
        *) rm -f "$cfg.tmp"; echo "note:cloud-agents:not-added (${first:-helper gave no output})" ;;
    esac
    return 0
}

# Pi has no model discovery, so its models.json is generated from the answer.
# The selection and the JSON are lua/local-models-pi.lua on `tillandsias-plan
# script run --helper` (openspec forge-lua-helpers): new forge code carries no
# jq. The module sits beside this file (images/default/lua/ in a checkout,
# /usr/local/lib/tillandsias/lua/ in the image).
lemonade_pi_config() {
    local answer="$1" dir="$2" source="${4:-lemonade}" base lua="" c plan
    if [ -n "${3:-}" ]; then base="$(_local_models_safe_url "$3")" || return 1
    else base="$(lemonade_base_url)" || return 1; fi
    mkdir -p "$dir" || return 1
    for c in "${BASH_SOURCE[0]%/*}/lua/local-models-pi.lua" /usr/local/lib/tillandsias/lua/local-models-pi.lua; do
        if [ -r "$c" ]; then lua="$c"; break; fi
    done
    plan="${TILLANDSIAS_PLAN_BIN:-tillandsias-plan}"
    if [ -z "$lua" ] || ! command -v "$plan" >/dev/null 2>&1; then
        echo "refused:pi-config:helper-missing (lua/local-models-pi.lua or $plan is absent from this image)" >&2
        return 1
    fi
    LOCAL_MODELS_SOURCE="$source" _lemonade_pi_emit models "$dir/models.json" "$answer" "$dir/settings.json" "$lua" "$plan" "$base" || return 1
    LOCAL_MODELS_SOURCE="$source" _lemonade_pi_emit settings "$dir/settings.json" "$answer" "$dir/settings.json" "$lua" "$plan" || return 1
}

# One helper call → one file. A helper may not call verdict.*, so a refusal is
# the helper's only stdout line, starting `refused:`; it goes to stderr here and
# nothing is written.
_lemonade_pi_emit() {
    local mode="$1" dest="$2" answer="$3" settings="$4" lua="$5" plan="$6" first
    shift 6
    LEMONADE_MODELS_ANSWER="$answer" PI_SETTINGS_FILE="$settings" LEMONADE_CATALOG_FILE="$(_local_models_catalog)" \
        LOCAL_MODELS_SOURCE="${LOCAL_MODELS_SOURCE:-lemonade}" "$plan" script run --helper "$lua" -- "$mode" "$@" > "$dest.tmp" || { rm -f "$dest.tmp"; return 1; }
    IFS= read -r first < "$dest.tmp" || first=""
    case "$first" in
        refused:*) printf '%s\n' "$first" >&2; rm -f "$dest.tmp"; return 1 ;;
        "{"*) mv -f "$dest.tmp" "$dest" ;;
        *) echo "refused:pi-config:helper-gave-no-json:$mode" >&2; rm -f "$dest.tmp"; return 1 ;;
    esac
}

# omp discovers the models itself (openai-models-list); the file names the
# provider, and config.yml disables every built-in one. With an [answer], a
# static `local-router` provider on the chosen model is added and
# config.yml's modelRoles default and plan name it (order 2480-pilr), so omp
# opens with a model even before discovery answers. [base] and [source]
# (ollama) are the CPU fallback: then only local-router is written.
lemonade_omp_config() {
    local dir="$1" answer="${2:-}" source="${4:-lemonade}" base p best="" lua plan
    if [ -n "${3:-}" ]; then base="$(_local_models_safe_url "$3")" || return 1
    else base="$(lemonade_base_url)" || return 1; fi
    mkdir -p "$dir" || return 1
    if [ -n "$answer" ]; then
        lua="$(_local_models_lua)" || { echo "refused:omp-config:helper-missing" >&2; return 1; }
        plan="${TILLANDSIAS_PLAN_BIN:-tillandsias-plan}"
        IFS= read -r best < <(LEMONADE_MODELS_ANSWER="$answer" LEMONADE_CATALOG_FILE="$(_local_models_catalog)" \
            LOCAL_MODELS_SOURCE="$source" "$plan" script run --helper "$lua" -- best 2>/dev/null)
        case "$best" in
            "" | refused:*) echo "${best:-refused:omp-config:no-local-chat-model}" >&2; return 1 ;;
        esac
        # Written into YAML: refuse anything that could add a key.
        if printf '%s' "$best" | grep -q '[^A-Za-z0-9._:/@+-]'; then
            echo "refused:omp-config:unsafe-model-id" >&2
            return 1
        fi
    fi
    {
        echo "# Generated by entrypoint-forge-omp.sh (orders 2455-lomp, 2480-pilr): local models only."
        echo "providers:"
        if [ -n "$best" ]; then
            echo "  local-router:"
            echo "    baseUrl: \"$base\""
            echo "    api: openai-completions"
            echo "    auth: none"
            echo "    models:"
            echo "      - id: \"$best\""
            echo "        name: \"local-router → $best\""
        fi
        if [ "$source" != ollama ]; then
            echo "  lemonade:"
            echo "    baseUrl: \"$base\""
            echo "    api: openai-completions"
            echo "    auth: none"
            echo "    discovery:"
            echo "      type: openai-models-list"
            echo "      injectV1: false"
        fi
    } > "$dir/models.yml.tmp" && mv -f "$dir/models.yml.tmp" "$dir/models.yml" || return 1
    {
        echo "# Generated by entrypoint-forge-omp.sh (order 2455-lomp): no cloud provider."
        if [ -n "$best" ]; then
            echo "modelRoles:"
            echo "  default: \"local-router/$best\""
            echo "  plan: \"local-router/$best\""
        fi
        echo "disabledProviders:"
        for p in $OMP_DISABLED_PROVIDERS; do
            echo "  - $p"
        done
    } > "$dir/config.yml.tmp" && mv -f "$dir/config.yml.tmp" "$dir/config.yml"
}

# The lane's whole model step (order 2480-pilr), ONE command for the
# entrypoint's forge_step_mark/forge_step_done gate. Sets LOCAL_MODELS_STATE:
#   ready     Lemonade answered; local-router is its best model
#   fallback  Lemonade did not; local-router is the forge's CPU ollama
#   none      neither; the lane opens a shell instead of the harness
# Prints the note: line naming the cause. Always returns 0. A relaunch probes
# again, so a Lemonade started later is used with no forge rebuild.
# shellcheck disable=SC2034  # LOCAL_MODELS_STATE is read by the entrypoint
local_models_prepare() {
    LOCAL_MODELS_NOTE=""
    local lane="$1" dir="$2" answer note="" fbbase fbans fbfetched="" best
    LOCAL_MODELS_STATE=none
    answer="$(mktemp "${TMPDIR:-/tmp}/lemonade-models.XXXXXX")" || { echo "note:local-models:lemonade-unavailable (no temp file)"; return 0; }
    if note="$(lemonade_probe "$answer")"; then
        if _local_models_write "$lane" "$dir" "$answer" "" lemonade 2>/dev/null; then
            LOCAL_MODELS_STATE=ready
            rm -f "$answer"
            return 0
        fi
        note="note:local-models:no-local-chat-model (Lemonade lists no downloaded chat or tool-calling model: download one in Lemonade, then relaunch)"
    fi
    rm -f "$answer"
    if fbbase="$(local_fallback_url 2>/dev/null)"; then
        fbans="${LOCAL_MODELS_FALLBACK_ANSWER:-}"
        if [ -z "$fbans" ]; then
            fbfetched="$(mktemp "${TMPDIR:-/tmp}/fallback-models.XXXXXX")" || fbfetched=""
            if [ -n "$fbfetched" ] && curl -fsS --connect-timeout 3 --max-time 5 "$fbbase/models" -o "$fbfetched" 2>/dev/null; then
                fbans="$fbfetched"
            fi
        fi
        if [ -n "$fbans" ] && _local_models_write "$lane" "$dir" "$fbans" "$fbbase" ollama 2>/dev/null; then
            LOCAL_MODELS_STATE=fallback
            best="$(_local_models_best "$fbans" ollama)"
            note="$note; local-router uses the forge's CPU ollama model ${best:-?} at $fbbase, not Lemonade"
        fi
        [ -n "$fbfetched" ] && rm -f "$fbfetched"
    fi
    LOCAL_MODELS_NOTE="$note"
    echo "$note"
    return 0
}

_local_models_best() {
    local lua
    lua="$(_local_models_lua)" || return 0
    LEMONADE_MODELS_ANSWER="$1" LEMONADE_CATALOG_FILE="$(_local_models_catalog)" LOCAL_MODELS_SOURCE="$2" \
        "${TILLANDSIAS_PLAN_BIN:-tillandsias-plan}" script run --helper "$lua" -- best 2>/dev/null | head -n 1
}

# No local model anywhere: keep the terminal open (the spec's "the session
# SHALL stay open") as a login shell in the project, instead of a harness
# that would crash on its first request.
local_models_hold_shell() {
    echo ""
    echo "$1 needs a local model and none is reachable (the note: line above says why)."
    echo "Fix that, then relaunch $1 from the tray; this shell stays open meanwhile."
    exec bash -l
}

# <lane> <dir> <answer> <base or ""> <source>
_local_models_write() {
    case "$1" in
        pi) lemonade_pi_config "$3" "$2" "$4" "$5" ;;
        omp) lemonade_omp_config "$2" "$3" "$4" "$5" ;;
        *) echo "refused:local-models:unknown-lane:$1" >&2; return 1 ;;
    esac
}

# Run the lane's harness (order 2480-pilr, v56.11.30.1): NOT exec, so a
# harness that crashes in raw mode (Pi exited 1 when Lemonade was down and
# spilled control characters) gets the terminal put back. On a non-zero exit:
# stty sane, leave the alternate screen, show the cursor, turn off bracketed
# paste, mouse reporting and the kitty keyboard protocol, then print ONE plain
# line naming the cause and keep a shell open (on a tty). Returns 0 then.
local_models_run_harness() {
    local name="$1" rc url fix
    shift
    "$@"
    rc=$?
    [ "$rc" = 0 ] && return 0
    [ -t 0 ] && stty sane 2>/dev/null
    printf '\033[?1049l\033[?25h\033[?2004l\033[?1000l\033[?1002l\033[?1003l\033[?1006l\033[<u\033[0m\r\n'
    [ "$rc" = 130 ] && return 0  # the user's Ctrl-C: nothing to explain
    url="$(lemonade_base_url 2>/dev/null)" || url="${TILLANDSIAS_LEMONADE_URL:-$LEMONADE_DEFAULT_URL}"
    case "${LOCAL_MODELS_NOTE:-}" in
        *relay-off*) fix="turn on the host relay (TILLANDSIAS_LEMONADE_RELAY=1), restart the tray, then relaunch $name" ;;
        *) fix="start Lemonade on the host, then relaunch $name" ;;
    esac
    case "${LOCAL_MODELS_STATE:-none}" in
        ready) echo "$name exited with code $rc; the terminal was restored." ;;
        *) echo "$name exited with code $rc: Lemonade is not reachable at $url; $fix." ;;
    esac
    [ -t 0 ] && local_models_hold_shell "$name"
    return 0
}
