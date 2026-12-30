#!/usr/bin/env bash
# lib-local-models.sh — Lemonade model config for the forge's OpenCode lanes.
#
# @trace order:2473-ocla, order:2480-pilr, order:2572-lmpa, spec:default-image
#
# The local lanes talk ONLY to the Lemonade Server the host runs. The endpoint is
# TILLANDSIAS_LEMONADE_URL (default http://localhost:13305/api/v1): inside each forge
# the per-forge relay forwarder (order 2456-lrly) listens there; not this
# file. Nothing here names a cloud model API host.
#
# Pure functions over files, so scripts/lua/test-forge-local-router-failsoft.lua
# runs THIS code against a stub /models answer (no network):
#   lemonade_fetch_models <out file> [timeout s]           → GET $base/models
#   lemonade_opencode_config <config.json> [answer]        → + local-build/local-plan
#   lemonade_classify <curl rc> <http code> <body file>    → the one note: line
#
# The local agents use `local-router` (order 2480-pilr): a generated entry on
# the best local model (lua/local-models.lua says how it is chosen). When
# Lemonade is unreachable the lane says why in ONE note: line and never exits
# non-zero for that. No jq: the generator is lua/local-models.lua on
# tillandsias-plan.

# ORDER 2690-3msj: a missing tillandsias-plan is not a quiet note. Each helper
# caller that finds none says so on stderr AND in the forge lifecycle log, as
# refused:no-plan-binary:<caller>, then still returns 0 (fail-soft launch).
# _lm_plan_or_refuse <caller> — prints the runnable plan binary, or refuses.
_lm_plan_or_refuse() {
    local caller="$1" plan line
    plan="${TILLANDSIAS_PLAN_BIN:-tillandsias-plan}"
    if command -v "$plan" >/dev/null 2>&1; then
        printf '%s\n' "$plan"
        return 0
    fi
    line="refused:no-plan-binary:${caller} — ${plan} is not on PATH, so this helper did nothing (2690-3msj; the forge image must ship /usr/local/bin/tillandsias-plan)"
    echo "$line" >&2
    echo "[lifecycle] local-models | $line" >>"${TILLANDSIAS_LIFECYCLE_LOG:-/tmp/forge-lifecycle.log}" 2>/dev/null || true
    return 1
}

LEMONADE_DEFAULT_URL="http://localhost:13305/api/v1"
LOCAL_FALLBACK_DEFAULT_URL="http://inference:11434/v1"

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
    for c in "${BASH_SOURCE[0]%/*}/lua/local-models.lua" /usr/local/lib/tillandsias/lua/local-models.lua; do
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
    for c in "${BASH_SOURCE[0]%/*}/lua/local-models.lua" /usr/local/lib/tillandsias/lua/local-models.lua; do
        if [ -r "$c" ]; then lua="$c"; break; fi
    done
    if [ -z "$lua" ] || ! plan="$(_lm_plan_or_refuse lemonade_opencode_config)"; then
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
        refused:local-models:no-local-chat-model*) rm -f "$cfg.tmp"; echo "note:opencode-local:no-local-chat-model (Lemonade lists no downloaded chat or tool-calling model)" ;;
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
    # 2574-lmrc: the role-map profile (local-models-roles.json). The launcher
    # exports OPENCODE_ROUTER_HOST_PROFILE from the one selector
    # (crates/tillandsias-headless/src/host_profile.rs, 2609-kncz). The chain
    # below is ONLY the fallback for a launcher that does not export it (a VM
    # guest today; its relay means a Windows host): remove it once every
    # launcher exports the variable (order 2685-jycj).
    local profile="${OPENCODE_ROUTER_HOST_PROFILE:-}"
    if [ -z "$profile" ]; then
        if [ "${TILLANDSIAS_LEMONADE_TRANSPORT:-}" = relay ]; then
            # The tray picks the profile (windows / windows-small by RAM) and its
            # relay reports it in /health as tillandsias_profile; one source.
            profile="$(curl -fsS -m 5 "$base/health" 2>/dev/null \
                | sed -n 's/.*"tillandsias_profile":"\([A-Za-z0-9._-]*\)".*/\1/p')"
            [ -n "$profile" ] || profile=windows
        elif [ "${TILLANDSIAS_INFERENCE_TIER:-}" = gpu-cuda ]; then profile=linux-cuda
        else profile=linux; fi
    fi
    # order 2882-23cm: the config steps after this one (opencode_router_limits,
    # opencode_first_turn_prompt) read the same profile.
    export OPENCODE_ROUTER_HOST_PROFILE="$profile"
    # 2694-na4q: OPENCODE_ROUTER_METER_DUMP passes through by value; unset or empty writes nothing.
    # 2703-fjbp: OPENCODE_ROUTER_METRICS_SOCKET (the tray's curated metrics socket, set by the forge builder) passes through the same way.
    OPENCODE_ROUTER_PORT="$port" TILLANDSIAS_LEMONADE_URL="$base" OPENCODE_ROUTER_HOST_PROFILE="$profile" \
        OPENCODE_ROUTER_METER_DUMP="${OPENCODE_ROUTER_METER_DUMP:-}" \
        OPENCODE_ROUTER_METRICS_SOCKET="${OPENCODE_ROUTER_METRICS_SOCKET:-}" \
        nohup "$node" "$script" </dev/null >>"${TMPDIR:-/tmp}/opencode-router.log" 2>&1 &
    echo "note:opencode-router:started (localhost:$port -> $base, profile $profile, pid $!)"
    return 0
}

# ORDER 2765-6kud: OpenCode compacts a session only when its model carries a
# limit, and no lemonade or lemonade-router model had one, so a local session
# grew until the router refused it. Write limit.context and limit.output on
# every model of both providers from the router's GET /v1/limits (LIVE: the
# ctx_size each chat model is loaded with, else the profile's chat_ctx_size),
# reached by name on localhost; when the router does not answer in time, from
# the role map's chat_ctx_size for this profile (STATIC). Output is a quarter
# of the context, at most 8192. Prints one note: line; never fails the launch.
# ORDER 2875-3w9v: limit.context is per model, what ONE sequence gets (the
# router's seqLimit, mirrored in the static path below): ctx/np without
# --kv-unified; with it (order 2935-w5e4) the whole pool, since one sequence
# may use all of a unified KV, capped by kv_unified_per_slot when set
# (131072, np 4, unified -> 131072); np 1 -> ctx. The static path reads each
# model's ctx/np/kv_unified/kv_unified_per_slot from its default param_set.
opencode_router_limits() {
    local cfg="$1" roles="" c
    [ -f "$cfg" ] || { echo "note:opencode-limits:no-config:$cfg"; return 0; }
    command -v node >/dev/null 2>&1 || { echo "note:opencode-limits:not-set (no node)"; return 0; }
    for c in "${OPENCODE_ROUTER_ROLES_FILE:-}" "${BASH_SOURCE[0]%/*}/local-models-roles.json" /usr/local/lib/tillandsias/local-models-roles.json; do
        if [ -n "$c" ] && [ -r "$c" ]; then roles="$c"; break; fi
    done
    OC_CFG="$cfg" OC_ROLES="$roles" OC_PORT="${OPENCODE_ROUTER_PORT:-13306}" \
        OC_PROFILE="${OPENCODE_ROUTER_HOST_PROFILE:-}" OC_WAIT_MS="${OPENCODE_ROUTER_LIMITS_WAIT_MS:-8000}" node -e '
const fs = require("fs");
const env = process.env;
// 2952-5rcx: outputLimit of the router (at most 16384: the compaction reserve).
const out = ctx => Math.max(1024, Math.min(16384, Math.floor(ctx / 4)));
// 2943-f7su: inputLimit of the router: per-seq less a tool-burst headroom.
const inp = ctx => ctx > 0 ? ctx - Math.min(16384, Math.floor(ctx / 8)) : 0;
// 2875-3w9v: seqLimit of images/default/opencode-router.mjs, same constants.
const seq = (ctx, np, unified) => {
  ctx = Math.floor(Number(ctx) || 0); if (ctx <= 0) return 0;
  const n = Math.max(1, Math.floor(Number(np) || 1)); if (n === 1) return ctx;
  if (!unified) return Math.floor(ctx / n);
  return ctx; // 2935-w5e4: one sequence may use the whole unified pool
};
(async () => {
  let lim = null;
  const until = Date.now() + Number(env.OC_WAIT_MS);
  while (!lim && Date.now() < until) {
    try {
      const r = await fetch(`http://localhost:${env.OC_PORT}/v1/limits`, { signal: AbortSignal.timeout(4000) });
      if (r.ok) { const b = await r.json(); if (b.context > 0) lim = b; }
    } catch (_) {}
    if (!lim) await new Promise(s => setTimeout(s, 250));
  }
  if (!lim) {
    let ctx = 0, p = {}, map = {};
    try { map = JSON.parse(fs.readFileSync(env.OC_ROLES, "utf8")); p = map.profiles?.[env.OC_PROFILE] || {}; ctx = Number(p.chat_ctx_size) || 0; } catch (_) {}
    if (!ctx) { console.log("note:opencode-limits:not-set (the router did not answer /v1/limits and the role map names no chat_ctx_size)"); return; }
    const models = {};
    for (const f of Object.values(p.param_sets || {})) {
      if (!f || f._treatment === true || !f.model) continue;
      const s0 = seq(Number(f.ctx_size) || ctx, f.np, f.kv_unified === 1);
      const c = Number(f.kv_unified_per_slot) > 0 ? Math.min(s0, Number(f.kv_unified_per_slot)) : s0;
      if (c > 0) models[f.model] = { context: c, input: inp(c), output: out(c) };
    }
    // 2965-g4cx: the routed aliases get the widest agent model of the chat
    // roles whose limit is KNOWN (the router limits() rule): a role model with
    // no param_set loads at chat_ctx_size with its llamacpp_args; with neither
    // its limit is a guess and never sets the alias.
    const args = p.llamacpp_args || {};
    const chat = new Set(["ROUTER", "DELEGATE", "FAST", "CODE", "THINK", "VISION"].flatMap(r => p.roles?.[r] || []));
    for (const id of chat) {
      if (models[id]) continue;
      const a = String(args[id] ?? "");
      const np = Number(a.match(/(?:^|\s)(?:--parallel|-np)[\s=]+(\d+)(?:\s|$)/)?.[1]) || 1;
      const c = seq(ctx, np, /(?:^|\s)(?:--kv-unified|-kvu)(?:\s|$)/.test(a));
      if (c > 0) models[id] = { context: c, input: inp(c), output: out(c), guessed: !Object.hasOwn(args, id) };
    }
    const floor0 = Number(p.first_turn_tokens) || Number(map.first_turn_tokens) || 0;
    const roleM = [...chat].map(id => models[id]).filter(v => v?.context > 0);
    const anyFits = roleM.some(v => v.context >= floor0);
    const agentLim = roleM.filter(v => (!floor0 || !anyFits || v.context >= floor0) && !v.guessed).map(v => v.context);
    const top = (agentLim.length ? Math.max(...agentLim) : Math.max(0, ...Object.values(models).map(v => v.context))) || ctx;
    for (const v of Object.values(models)) delete v.guessed;
    // bare: a lemonade model with no param_set keeps the old limit, chat_ctx_size.
    lim = { context: top, output: out(top), source: "static-profile", models, bare: ctx,
      first_turn_tokens: Number(p.first_turn_tokens) || Number(map.first_turn_tokens) || 0 };
  }
  const cfg = JSON.parse(fs.readFileSync(env.OC_CFG, "utf8"));
  const prov = cfg.provider || {};
  let n = 0;
  for (const name of ["lemonade-router", "lemonade"]) {
    const models = prov[name]?.models || {};
    for (const [key, m] of Object.entries(models)) {
      const own = lim.models?.[m.id || key];
      const ctx = own?.context || (name === "lemonade" && lim.bare) || lim.context;
      m.limit = { context: ctx, input: own?.input || inp(ctx), output: own?.output || out(ctx) };
      n++;
    }
  }
  // 2875-3w9v: a lemonade model whose limit is below first_turn_tokens (the
  // role map constant: OpenCode first turn ~42.3k, coordinator-measured
  // 2026-12-15, plus 10%) is not offered to OpenCode at all, and local-router
  // (the local-build/local-plan agents) is repointed to the widest model, so
  // no agent can pick a model that overflows on turn one. When no model
  // reaches it, nothing is dropped and the note names why.
  let floor = Number(lim.first_turn_tokens) || 0, code = [];
  try {
    const rm = JSON.parse(fs.readFileSync(env.OC_ROLES, "utf8"));
    // order 2882-23cm: a slim profile own first_turn_tokens wins over the top-level one.
    if (!floor) floor = Number(rm.profiles?.[env.OC_PROFILE]?.first_turn_tokens) || Number(rm.first_turn_tokens) || 0;
    code = rm.profiles?.[env.OC_PROFILE]?.roles?.CODE || [];
  } catch (_) {}
  const lem = prov.lemonade?.models || {};
  const dropped = [];
  let firstTurn = "off";
  if (floor) {
    const keys = Object.keys(lem);
    const fits = keys.filter(k => (lem[k].limit?.context || 0) >= floor);
    if (!fits.length) firstTurn = "no-model-reaches-first-turn";
    else {
      firstTurn = "ok";
      // The main model: the CODE role first fitting model, else the widest.
      const widest = code.map(id => fits.find(k => (lem[k].id || k) === id)).find(Boolean) ||
        fits.slice().sort((a, b) => lem[b].limit.context - lem[a].limit.context || a.localeCompare(b))[0];
      for (const k of keys) {
        if (fits.includes(k)) continue;
        if (k === "local-router") {
          const w = lem[widest];
          lem[k] = { ...lem[k], id: w.id || widest, name: "local-router -> " + (w.id || widest) + " (Lemonade, local)", limit: { ...w.limit } };
          dropped.push(k + ":rerouted");
        } else { delete lem[k]; dropped.push(k); }
      }
    }
  }
  // 2943-f7su: OpenCode 1.19.6 compaction knobs for the local lanes: auto
  // (the default, stated so a later edit cannot drop it) and prune, which marks
  // old tool outputs compacted before the window fills. An operator value wins.
  cfg.compaction = { auto: true, prune: true, ...(cfg.compaction || {}) };
  fs.writeFileSync(env.OC_CFG + ".tmp", JSON.stringify(cfg, null, 2) + "\n");
  fs.renameSync(env.OC_CFG + ".tmp", env.OC_CFG);
  console.log(`note:opencode-limits:set (${n} models, context ${lim.context} per-slot, output ${lim.output || out(lim.context)}, source ${lim.source}, first-turn ${firstTurn}${floor ? " " + floor : ""}${dropped.length ? ", not-agent " + dropped.join(" ") : ""})`);
})().catch(e => console.log(`note:opencode-limits:not-set (${e.message})`));
' 2>/dev/null || echo "note:opencode-limits:not-set (config unreadable)"
    return 0
}

# ORDER 2882-23cm (slim first turn): OpenCode's first turn in a forge is ~42k
# tokens (agent prompt, nine instruction files, the skills listing, the MCP
# tool schemas, the built-in tools). On a tier whose best local model takes
# less per sequence (windows-small 8192, linux 32768) every local agent
# overflowed on turn one. The role map names, per profile, a first_turn_prompt
# (first_turn_prompts in local-models-roles.json); opencode-first-turn.mjs
# applies it to <config.json>, then MEASURES each local agent's first turn with
# the project's AGENTS.md (else CLAUDE.md) and, over chat_ctx_size / 1.10, says
# first-turn-over-budget:<n> and drops drop_order pieces until it fits (else
# first-turn-over-budget:unfixable:<n>); the step project:agents-md defers the
# project file to one pointer line (order 2916-irmp, first-turn-defer.json beside
# <config.json>, applied by the router). A profile with no first_turn_prompt
# (linux-cuda, windows, macos, macos-large) is left byte-identical.
# scripts/lua/test-router-first-turn-guard.lua runs THIS function. Note: lines
# only (the measure: line goes to the lifecycle log); never fails the launch.
opencode_first_turn_prompt() {
    local cfg="$1" roles="" mjs="" pieces="" c out
    [ -f "$cfg" ] || { echo "note:first-turn-prompt:no-config:$cfg"; return 0; }
    command -v node >/dev/null 2>&1 || { echo "note:first-turn-prompt:not-set (no node)"; return 0; }
    for c in "${OPENCODE_ROUTER_ROLES_FILE:-}" "${BASH_SOURCE[0]%/*}/local-models-roles.json" /usr/local/lib/tillandsias/local-models-roles.json; do
        if [ -n "$c" ] && [ -r "$c" ]; then roles="$c"; break; fi
    done
    for c in "${BASH_SOURCE[0]%/*}/opencode-first-turn.mjs" /usr/local/lib/tillandsias/opencode-first-turn.mjs; do
        if [ -r "$c" ]; then mjs="$c"; pieces="${c%.mjs}.json"; break; fi
    done
    [ -n "$mjs" ] || { echo "note:first-turn-prompt:not-set (opencode-first-turn.mjs missing)"; return 0; }
    out="$(OC_ROLES="$roles" OC_PROFILE="${OPENCODE_ROUTER_HOST_PROFILE:-}" OC_PIECES="$pieces" \
        OC_OVERLAY="${OC_OVERLAY:-/home/forge/.config-overlay}" OC_SKILLS="${OC_SKILLS:-/opt/skills}" \
        OC_PROJECT="${OC_PROJECT:-$PWD}" node "$mjs" "$cfg" 2>/dev/null)" \
        || out="note:first-turn-prompt:not-set (config unreadable)"
    printf '%s\n' "$out" | grep -v '^measure:'
    printf '%s\n' "$out" | sed -n 's/^measure:/[lifecycle] first-turn | measure:/p' >>"${TILLANDSIAS_LIFECYCLE_LOG:-/tmp/forge-lifecycle.log}" 2>/dev/null || true
    [ -n "${OC_MEASURE_OUT:-}" ] && printf '%s\n' "$out" | sed -n 's/^measure://p' >"$OC_MEASURE_OUT"
    return 0
}

# Router Cloud + LemonadeLocal (order 2551-rclc, FORGE-ROUTER-1/3): add the
# cloud subagents to OpenCode's config. Big Pickle is in the overlay; with an
# OpenCode OpenAI login the latest Luna, Terra, Sol and Astra (and -fast) are
# added. Login PRESENCE comes from `opencode auth list` (provider names only);
# no credential is read here. The helper prints the config (line 1) and the
# allowed list (`cloud-list:` lines); THIS shell writes the list to the
# router's OPENCODE_ROUTER_CLOUD_FILE, the same default path the router reads.
# The helper cannot: the file is in $TMPDIR, outside the repository root that
# the runtime's fs.* is scoped to (order 2809-uwxq). Fail soft: one note: line,
# return 0.
opencode_cloud_agents_config() {
    local oc="$1" cfg="$2" lua="" c plan dir first
    local list="${OPENCODE_ROUTER_CLOUD_FILE:-${TMPDIR:-/tmp}/opencode-router-cloud.txt}"
    [ -f "$cfg" ] || { echo "note:cloud-agents:no-config:$cfg"; return 0; }
    for c in "${BASH_SOURCE[0]%/*}/lua/opencode-cloud-agents.lua" /usr/local/lib/tillandsias/lua/opencode-cloud-agents.lua; do
        if [ -r "$c" ]; then lua="$c"; break; fi
    done
    if [ -z "$lua" ] || ! plan="$(_lm_plan_or_refuse opencode_cloud_agents_config)"; then echo "note:cloud-agents:helper-missing"; return 0; fi
    dir="$(mktemp -d "${TMPDIR:-/tmp}/cloud-agents.XXXXXX")" || return 0
    timeout 20 "$oc" auth list </dev/null >"$dir/auth" 2>/dev/null || true
    timeout 20 "$oc" models openai </dev/null >"$dir/models" 2>/dev/null || true
    OPENCODE_CONFIG_FILE="$cfg" OPENCODE_AUTH_LIST_FILE="$dir/auth" OPENCODE_MODELS_FILE="$dir/models" \
        "$plan" script run --helper "$lua" > "$dir/out" 2>/dev/null || true
    IFS= read -r first < "$dir/out" || first=""
    case "$first" in
        "{"*) printf '%s\n' "$first" > "$cfg.tmp" && mv -f "$cfg.tmp" "$cfg"
              sed -n 's/^cloud-list://p' "$dir/out" > "$list.tmp" && mv -f "$list.tmp" "$list"
              rm -rf "$dir"; echo "note:cloud-agents:added ($(tr '\n' ' ' < "$list" 2>/dev/null))" ;;
        *) rm -rf "$dir"; echo "note:cloud-agents:not-added (${first:-helper gave no output})" ;;
    esac
    return 0
}

# ── Local Models lane (order 2573-lmlb) ──────────────────────────────────
# The tray's "Local Models" launcher runs OpenCode on the host's Lemonade
# models only. Which Lemonade:
#   Windows  the tray's relay sets TILLANDSIAS_LEMONADE_URL and
#            TILLANDSIAS_LEMONADE_TRANSPORT=relay (2562-lxwr); used as is.
#   Linux    no relay: Lemonade runs in the inference container,
#            $TILLANDSIAS_LOCAL_MODELS_LINUX_URL (default below).
# When Lemonade does not answer /models:
#   Windows  ONE note: line saying Lemonade is not reachable, and why. There
#            is no CPU fallback on Windows (no ollama container there); the
#            router then answers each turn with the reason itself.
#   Linux    the inference container's CPU ollama
#            (TILLANDSIAS_LOCAL_FALLBACK_URL) when it answers, and the note
#            says so; otherwise the same one-line reason.
# Sets LOCAL_MODELS_STATE (ready | fallback | none) and exports
# TILLANDSIAS_LEMONADE_URL for the router. Always returns 0.
# LOCAL_MODELS_FALLBACK_ANSWER is a test seam: a file standing for ollama's
# answer, used instead of probing it.
LOCAL_MODELS_LINUX_DEFAULT_URL="http://inference:13305/api/v1"

# shellcheck disable=SC2034  # LOCAL_MODELS_STATE is read by the entrypoint
local_models_lane_prepare() {
    local answer note fb
    LOCAL_MODELS_STATE=none
    if [ -z "${TILLANDSIAS_LEMONADE_URL:-}" ] && [ "${TILLANDSIAS_LEMONADE_TRANSPORT:-}" != relay ]; then
        export TILLANDSIAS_LEMONADE_URL="${TILLANDSIAS_LOCAL_MODELS_LINUX_URL:-$LOCAL_MODELS_LINUX_DEFAULT_URL}"
    fi
    answer="$(mktemp "${TMPDIR:-/tmp}/lemonade-models.XXXXXX")" || { echo "note:local-models:lemonade-not-reachable (no temp file to probe with)"; return 0; }
    if note="$(lemonade_probe "$answer" "${TILLANDSIAS_LOCAL_MODELS_PROBE_TIMEOUT:-10}")"; then
        rm -f "$answer"
        LOCAL_MODELS_STATE=ready
        return 0
    fi
    rm -f "$answer"
    if [ "${TILLANDSIAS_LEMONADE_TRANSPORT:-}" = relay ]; then
        echo "note:local-models:lemonade-not-reachable (${note#note:local-models:})"
        return 0
    fi
    if fb="$(local_fallback_url 2>/dev/null)"; then
        if [ -n "${LOCAL_MODELS_FALLBACK_ANSWER:-}" ] && [ -r "$LOCAL_MODELS_FALLBACK_ANSWER" ] \
            || curl -fsS --connect-timeout 3 --max-time 5 -o /dev/null "$fb/models" 2>/dev/null; then
            export TILLANDSIAS_LEMONADE_URL="$fb"
            LOCAL_MODELS_STATE=fallback
            echo "note:local-models:cpu-fallback (Lemonade is not reachable: ${note#note:local-models:}; Local Models uses the forge's CPU ollama at $fb, not Lemonade)"
            return 0
        fi
    fi
    echo "note:local-models:lemonade-not-reachable (${note#note:local-models:})"
    return 0
}

# Make the local router the session's default agent: OpenCode's
# default_agent becomes "Router LemonadeLocal" (the overlay's mode backed by
# opencode-router.mjs). Fail soft: one note: line, return 0.
local_models_default_agent() {
    local cfg="$1" lua plan first
    [ -f "$cfg" ] || { echo "note:local-models:no-config:$cfg"; return 0; }
    lua="$(_local_models_lua)" || { echo "note:local-models:helper-missing"; return 0; }
    plan="$(_lm_plan_or_refuse local_models_default_agent)" || { echo "note:local-models:helper-missing"; return 0; }
    OPENCODE_CONFIG_FILE="$cfg" "$plan" script run --helper "$lua" -- default-agent "Router LemonadeLocal" > "$cfg.tmp" 2>/dev/null || true
    IFS= read -r first < "$cfg.tmp" || first=""
    case "$first" in
        "{"*) mv -f "$cfg.tmp" "$cfg" ;;
        *) rm -f "$cfg.tmp"; echo "note:local-models:default-agent-not-set (${first:-helper gave no output})" ;;
    esac
    return 0
}

# ORDER 2690-asxv: the Local Models lane works offline. The overlay's top-level
# model and small_model are cloud (opencode/big-pickle, opencode/gpt-5-nano),
# so with no internet every default turn and every session-title call failed
# (doris 2026-12-08, EPROTO). In this lane both become lemonade-router/auto
# and the default agent is the local router; cloud agents stay selectable.
# 3019-w9zn: the direct "lemonade" provider is removed and agents on it move to
# lemonade-router/auto, so every local load goes through the router.
# Node, not tillandsias-plan: the forge image has no plan binary (measured
# 2026-12-08), which is why local_models_default_agent was a silent no-op.
# CAP rule (A1): when $TILLANDSIAS_CAPABILITY_FILE (JSON) says
# local_chat:false, the config is left as is; absent or unreadable CAP means
# the lane's own promise (local) applies. Prints one note: line; never fails.
local_models_offline_defaults() {
    local cfg="$1"
    [ -f "$cfg" ] || { echo "note:local-models:no-config:$cfg"; return 0; }
    command -v node >/dev/null 2>&1 || { echo "note:local-models:offline-defaults-not-set (no node)"; return 0; }
    OC_CFG="$cfg" OC_CAP="${TILLANDSIAS_CAPABILITY_FILE:-/run/tillandsias/capability.json}" node -e '
const fs = require("fs");
const cfgPath = process.env.OC_CFG;
let cap = null;
try { cap = JSON.parse(fs.readFileSync(process.env.OC_CAP, "utf8")); } catch (_) {}
if (cap && cap.local_chat === false) { console.log("note:local-models:offline-defaults-skipped (CAP local_chat false)"); process.exit(0); }
const cfg = JSON.parse(fs.readFileSync(cfgPath, "utf8"));
cfg.model = "lemonade-router/auto";
cfg.small_model = "lemonade-router/auto";
// 3019-w9zn: agents see only the router. A direct lemonade/<id> model reached
// Lemonade past the router and relay, and Lemonade loaded it on demand with
// the lane global defaults (ctx 32768, no -ngl): on an 8 GB card a direct pick
// put Qwen3-14B beside the 4B, both spilling to RAM. Drop the direct provider
// and move any agent on it to the router; a model a project needs gets a router
// lane (raw_lanes, as bfs-prover). Lua workers that call inference directly
// are not OpenCode and are not touched.
let repointed = 0;
if (cfg.provider) delete cfg.provider.lemonade;
for (const a of Object.values(cfg.agent || {})) {
  if (a && typeof a.model === "string" && a.model.startsWith("lemonade/")) { a.model = "lemonade-router/auto"; repointed++; }
}
if (cfg.agent && cfg.agent["Router LemonadeLocal"]) cfg.default_agent = "Router LemonadeLocal";
fs.writeFileSync(cfgPath + ".tmp", JSON.stringify(cfg, null, 2) + "\n");
fs.renameSync(cfgPath + ".tmp", cfgPath);
console.log("note:local-models:offline-defaults model=lemonade-router/auto small_model=lemonade-router/auto default_agent=" + (cfg.default_agent || "-") + " direct-provider=removed agents-repointed=" + repointed);
' 2>/dev/null || echo "note:local-models:offline-defaults-not-set (config unreadable)"
    return 0
}

# ORDER 2918-9caj: what the PROMPTED `opencode run` of the Local Models lane
# runs on. The config already says it (local_models_offline_defaults wrote
# model and default_agent), but `opencode run` without --agent/--model ran
# OpenCode's own default (build · big-pickle) anyway. Reads the SAME values
# from the config, never hardcodes them. Prints the agent (may be empty) on
# line 1 and the model on line 2. A model that is not local (lemonade-router/*
# or lemonade/*) is refused, never silently run on the cloud: prints
# refused:local-models:cloud-model-selected:<model> and returns 1.
local_models_run_selection() {
    local cfg="$1" sel="" agent="" model=""
    sel="$(jq -r '(.default_agent // "" | tostring), (.model // "" | tostring)' "$cfg" 2>/dev/null)" || sel=""
    { IFS= read -r agent; IFS= read -r model; } <<<"$sel" || true
    case "$model" in
        lemonade-router/?*|lemonade/?*) ;;
        *) echo "refused:local-models:cloud-model-selected:${model:--}"; return 1 ;;
    esac
    printf '%s\n%s\n' "$agent" "$model"
}
