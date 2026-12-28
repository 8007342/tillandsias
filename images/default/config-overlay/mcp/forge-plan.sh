#!/usr/bin/env bash
# MCP Server: Forge Plan + Methodology Query Tools
# freshness: updated 2026-08-16 windows-yolanda-fable5-20260816t0921z
# @trace order:456, order:394b, order:394c, order:1746-4q34, spec:spec-traceability, invariant:plan_is_queried_via_mcp_server_avoiding_heuristic_parsing
# Communicates via JSON-RPC over stdin/stdout (MCP stdio transport)
#
# Tools:
#   plan_check        — integrity + schema validation
#   plan_status       — one packet's status line
#   discipline_show   — the branch-discipline seed as JSON (order 1443-w79y)
#   plan_ready        — ready packets for a pickup role
#   plan_blocked_by   — packets directly blocked by a given packet
#   plan_blocked_on   — a packet's direct unsatisfied prerequisites
#   plan_query        — exact status/role/release/tag projection query
#   plan_closure      — everything transitively downstream of a packet
#   plan_burndown     — release-target children with statuses
#   plan_answer       — the CITED answer envelope (order 394b)
#   methodology_path  — YAML path query over the methodology corpus (order 394c)
#   methodology_ask   — a canonical discipline question, routed to its path (394c)
#
# ORDER 394c lives HERE, in the forge-plan server, rather than in a sibling
# server file. Both corpora are served by the SAME binary
# (`tillandsias-plan`), so a second server would duplicate every line of
# binary resolution and degraded-envelope handling below, and would need a
# registration entry in images/default/config-overlay/opencode/config.json —
# which is outside this slice's file scope. The tools sit beside plan_answer
# and share its one contract: the envelope, on every path.
#
# Wraps the compiled tillandsias-plan CLI for 100% accurate YAML queries.
# The binary is preferred over grep/python because it parses the plan
# ledger via serde_yaml with full dependency-graph awareness.

set -euo pipefail

# 2974-q53a: jq.exe ends every line with CRLF, so `read` took detail="true\r" and plan_status
# ignored detail=true on Windows. --binary writes plain newlines.
case "${OSTYPE:-}" in cygwin*|msys*) jq() { command jq --binary "$@"; } ;; esac

# Launch-state directory written by lib-common.sh::ensure_forge_experts.
# tmpfs — dies with the container. MUST agree with FORGE_EXPERTS_STATE_DIR.
FORGE_EXPERTS_STATE_DIR="${FORGE_EXPERTS_STATE_DIR:-/dev/shm/tillandsias-experts}"

# Canonical install destination for the plan expert binary, produced by
# lib-common.sh::ensure_forge_experts. This literal MUST stay identical on both
# sides — a wrapper probing a path that no build step produces is exactly what
# made this server dead on arrival when order 456 landed it. The agreement is
# pinned structurally by litmus:forge-plan-expert-build-shape.
PLAN_BIN_CANONICAL="$HOME/.local/bin/tillandsias-plan"

# ── ORDER 569: capability honesty ───────────────────────────────────────────
#
# `experts_state=ready` means THE BUILD FINISHED. It has never meant the binary
# can answer. Order 531/557 ran a forge whose mounted checkout was a pre-expert
# `main` snapshot: the launch compiled that checkout, installed it, stamped
# `ready`, and every plan_answer came back confidence=unsupported while every
# health signal read green. The stale binary compounded it by printing usage on
# STDOUT and exiting 0 for an unknown subcommand, so this wrapper could not tell
# incapability from success without sniffing output shape.
#
# The fix is to ASK the artifact what it can do (`tillandsias-plan
# capabilities`, embedded at compile time) and to read what the MOUNTED CHECKOUT
# would provide straight out of its capabilities.txt — the same file, two
# readers, so "available now" and "available after a relaunch" cannot drift.
#
# The helper lives outside this file so litmus can exercise every branch of the
# grammar against fixture binaries; see images/default/lib-expert-capability.sh
# for the pinned line and its closed vocabularies. Probe order: an explicit
# override, this script's own checkout-relative sibling (host + repo runs), then
# the image install path.
EXPERT_CAPABILITY_LIB=""
for _cap_candidate in \
    "${TILLANDSIAS_EXPERT_CAPABILITY_LIB:-}" \
    "${BASH_SOURCE[0]%/*}/../../lib-expert-capability.sh" \
    "/usr/local/lib/tillandsias/lib-expert-capability.sh"; do
    if [ -n "$_cap_candidate" ] && [ -r "$_cap_candidate" ]; then
        EXPERT_CAPABILITY_LIB="$_cap_candidate"
        break
    fi
done
if [ -n "$EXPERT_CAPABILITY_LIB" ]; then
    # shellcheck source=/dev/null
    . "$EXPERT_CAPABILITY_LIB"
fi

# ── ORDER 823-u3k9: WHICH BUILD OF THIS FILE AM I? ──────────────────────────
#
# Captured ONCE, here, at process start — never re-read per request. That is the
# entire point: this value must describe the file AS THIS PROCESS READ IT, so
# that a checker comparing it against the file on disk NOW can tell that a fix
# has landed in the file without reaching this process. Recomputing it per call
# would make it agree with disk always and detect nothing, which is exactly the
# shape of the health probe that spawns its own server.
MCP_SERVER_BUILD_ID_LIB=""
for _bid_candidate in \
    "${TILLANDSIAS_MCP_BUILD_ID_LIB:-}" \
    "${BASH_SOURCE[0]%/*}/../../lib-mcp-build-id.sh" \
    "/usr/local/lib/tillandsias/lib-mcp-build-id.sh"; do
    if [ -n "$_bid_candidate" ] && [ -r "$_bid_candidate" ]; then
        MCP_SERVER_BUILD_ID_LIB="$_bid_candidate"
        break
    fi
done
if [ -n "$MCP_SERVER_BUILD_ID_LIB" ]; then
    # shellcheck source=/dev/null
    . "$MCP_SERVER_BUILD_ID_LIB"
fi
MCP_SERVER_SOURCE="${BASH_SOURCE[0]}"
if command -v tillandsias_mcp_build_id >/dev/null 2>&1; then
    MCP_SERVER_BUILD_ID="$(tillandsias_mcp_build_id "$MCP_SERVER_SOURCE")"
else
    MCP_SERVER_BUILD_ID="unknown"
fi

# The checkout whose sources a relaunch would build. Derived from the resolved
# plan index (…/plan/index.yaml -> …), never assumed: answering "which checkout?"
# wrongly would report another tree's capability set as this session's future.
resolve_checkout_root() {
    _cr_idx="$(resolve_plan_index)"
    if [ -n "$_cr_idx" ]; then
        dirname "$(dirname "$_cr_idx")"
        return 0
    fi
    printf '\n'
}

# expert_capability_refresh — RE-PROBED PER CALL, deliberately.
#
# Capability legitimately INCREASES mid-session: ensure_forge_experts builds
# asynchronously after launch, so a client that connected during the build must
# see the new capabilities as soon as they land. Caching the first answer would
# pin the session at `relaunch-required` for a build that finished seconds later
# — telling the agent to relaunch when waiting was correct.
expert_capability_refresh() {
    [ -n "$PLAN_BIN" ] || PLAN_BIN="$(resolve_plan_bin)"
    if command -v tillandsias_expert_capability >/dev/null 2>&1; then
        tillandsias_expert_capability "$PLAN_BIN" "$(resolve_checkout_root)" || true
    else
        # Named, not silent. An absent probe reporting "no skew" would be the
        # same lie `experts: ready` told.
        TILLANDSIAS_EXPERT_CAP_NOW="none"
        TILLANDSIAS_EXPERT_CAP_SKEW="none"
        TILLANDSIAS_EXPERT_CAPABILITY_LINE="expert_capability: now=none after_relaunch=none skew=none blocked_capabilities=- lost_on_relaunch=- probe=helper-missing"
    fi
    return 0
}

# capability_gap <subcommand> — empty when the running binary can serve it,
# otherwise a full diagnostic naming the gap, the skew verdict and the action.
#
# The subcommand is the one this wrapper is about to exec, so there is no second
# tool->capability table to drift: the gate reads the same token the call site
# passes to the binary.
#
# Returns 0 ALWAYS. This script runs under `set -e`, where a non-zero return
# inside `result=$(...)` kills the server mid-request and the client sees a
# dropped connection instead of the diagnostic. The TEXT is the signal.
capability_gap() {
    _cg_sub="$1"
    expert_capability_refresh
    # 2974-q53a: `none` also means the probe had nothing to run its helper on (no
    # tillandsias-plan on PATH, and PLAN_BIN too old for `script run`). Reading
    # that as "no gap" called the old binary and passed its empty output off as an
    # answer. A binary that is here is asked for its own manifest.
    if [ "${TILLANDSIAS_EXPERT_CAP_NOW:-none}" = none ] && [ -n "$PLAN_BIN" ]; then
        TILLANDSIAS_EXPERT_CAP_NOW="$("$PLAN_BIN" capabilities </dev/null 2>/dev/null \
            | awk '/^[a-z][a-z0-9-]*\r?$/ { sub(/\r$/, ""); printf "%s%s", s, $0; s = "," }' || true)"
        [ -n "$TILLANDSIAS_EXPERT_CAP_NOW" ] || TILLANDSIAS_EXPERT_CAP_NOW="stale-binary"
        [ "${TILLANDSIAS_EXPERT_CAP_BLOCKED:--}" != "-" ] || TILLANDSIAS_EXPERT_CAP_BLOCKED="$_cg_sub"
    fi
    case "${TILLANDSIAS_EXPERT_CAP_NOW:-none}" in
        none)
            # No binary at all — binary_missing_error / the envelope constructors
            # already own that path with their own build-step diagnostics.
            printf ''
            return 0
            ;;
        stale-binary)
            printf 'degraded(stale-binary:pre-capability-manifest) — the installed tillandsias-plan does not report a capability manifest, so it predates order 569 and its abilities are UNKNOWABLE. It may answer `%s` with a usage dump and exit 0, which is indistinguishable from success. %s %s' \
                "$_cg_sub" "${TILLANDSIAS_EXPERT_CAPABILITY_LINE:-}" \
                "$(tillandsias_expert_capability_advice "${TILLANDSIAS_EXPERT_CAP_SKEW:-none}" 2>/dev/null || true)"
            return 0
            ;;
    esac
    case ",${TILLANDSIAS_EXPERT_CAP_NOW}," in
        *",${_cg_sub},"*)
            printf ''
            ;;
        *)
            printf 'degraded(stale-binary:%s) — the installed tillandsias-plan cannot serve `%s`; the binary is STALE relative to the mounted checkout. %s %s' \
                "${TILLANDSIAS_EXPERT_CAP_BLOCKED:-$_cg_sub}" "$_cg_sub" \
                "${TILLANDSIAS_EXPERT_CAPABILITY_LINE:-}" \
                "$(tillandsias_expert_capability_advice "${TILLANDSIAS_EXPERT_CAP_SKEW:-none}" 2>/dev/null || true)"
            ;;
    esac
    return 0
}

# ── Expert usage telemetry (order 575) ──────────────────────────────────────
#
# One JSONL line per expert call, so a cycle can report whether the experts were
# USED and whether they were USEFUL — two different questions that a single
# "expert calls" counter cannot separate.
#
# WHY THE OUTCOME FIELD IS THE LOAD-BEARING ONE: an expert called two hundred
# times that refuses two hundred times is heavily used and completely useless,
# and a bare call count reports that as success. Order 531 was exactly this
# shape in the wild — the expert answered `confidence=unsupported` for every
# query because the forge was seeded from a pre-expert branch, while every
# health signal read green. So the ratio that matters is answered / (answered +
# unsupported), and it is recorded per call rather than derived later.
#
# THIS COUNTER CANNOT REWARD ACTIVITY. `answered` is only reachable when the
# expert returns citations, which the binary emits only when it resolved a real
# packet or YAML path. Calling the tool more cannot raise the ratio; only
# answering more can.
#
# Fail-soft by construction: telemetry must never break a tool call, so every
# write is best-effort and the whole function is guarded. A metric that can take
# down the surface it measures is worse than no metric.
EXPERT_USAGE_LOG="${TILLANDSIAS_EXPERT_USAGE_LOG:-/tmp/forge-expert-usage.jsonl}"

# Packet 682-m8ek: the append-writer now lives in the shared mcp-usage-log.sh so
# EVERY server logs in the same grammar. record_expert_call keeps its richer
# {confidence,citations} trailer by passing them through the shared writer, and
# the record gains a `server` field ("forge-plan") — additive, so this file's
# {ts,tool,outcome,confidence,citations} consumers (cycle-metrics `experts:`)
# still parse. Guarded source + no-op fallback keep it `set -e`-safe.
for _mcp_log_cand in \
    "${BASH_SOURCE[0]%/*}/mcp-usage-log.sh" \
    "/home/forge/.config-overlay/mcp/mcp-usage-log.sh"; do
    if [ -r "$_mcp_log_cand" ]; then . "$_mcp_log_cand" 2>/dev/null && break; fi
done
command -v mcp_log_usage >/dev/null 2>&1 || mcp_log_usage() { return 0; }
# 757-qwqz: the same guarantee for the transport-death trace. A stale shared
# lib must degrade these to no-ops, never abort the server under `set -eu`.
command -v mcp_transport_guard >/dev/null 2>&1 || mcp_transport_guard() { return 0; }
command -v mcp_tg_inflight >/dev/null 2>&1 || mcp_tg_inflight() { return 0; }
command -v mcp_tg_done >/dev/null 2>&1 || mcp_tg_done() { return 0; }
command -v mcp_tg_clean_shutdown >/dev/null 2>&1 || mcp_tg_clean_shutdown() { return 0; }

# Dev-vs-runtime environment hook: on the bare-metal DEVELOPMENT host this
# defaults the inference endpoints to loopback and fires the idempotent
# dev-inference ensure in the background, so the semantic lanes (plan_answer's
# 706-f7mq fallback, spec_answer) have an endpoint to reach; inside the forge
# USER RUNTIME it is a no-op (the enclave owns inference). Guarded source +
# guarded call keep it `set -e`-safe. See lib-dev-env.sh for the design.
for _dev_env_cand in \
    "${BASH_SOURCE[0]%/*}/lib-dev-env.sh" \
    "/home/forge/.config-overlay/mcp/lib-dev-env.sh"; do
    if [ -r "$_dev_env_cand" ]; then . "$_dev_env_cand" 2>/dev/null && break; fi
done
if command -v tillandsias_dev_env_hook >/dev/null 2>&1; then
    tillandsias_dev_env_hook "$PWD" || true
fi

# record_expert_call <tool> <result-text> <unknown-flag>
# Outcome vocabulary (CLOSED SET):
#   answered     — a cited envelope, or a non-envelope tool that produced output
#   unsupported  — the expert REFUSED (confidence=unsupported): no citations
#   degraded     — the expert could not run at all (binary missing / not built)
#   error        — protocol error (unknown tool)
record_expert_call() {
    _rec_tool="$1"
    _rec_result="${2:-}"
    _rec_unknown="${3:-0}"
    _rec_outcome="answered"
    _rec_conf="-"
    _rec_cites=0

    if [ "$_rec_unknown" = "1" ]; then
        _rec_outcome="error"
    else
        # Envelope tools carry a confidence field; the others do not. Parse only
        # when it is actually JSON, so a plain-text status line is never
        # misread as a refusal.
        _rec_conf="$(printf '%s' "$_rec_result" | jq -r '.confidence // "-"' 2>/dev/null || echo '-')"
        _rec_cites="$(printf '%s' "$_rec_result" | jq -r '(.citations // []) | length' 2>/dev/null || echo 0)"
        case "$_rec_conf" in
            unsupported)
                _rec_outcome="unsupported"
                # Distinguish "the expert ran and refused" from "the expert
                # could not run": both surface as unsupported to the caller,
                # but only the first is a retrieval quality signal. Conflating
                # them makes a broken build look like a hard question.
                case "$_rec_result" in
                    *"experts state:"* | *"binary"*) _rec_outcome="degraded" ;;
                esac
                ;;
            not-ready)
                # 2812-hm9s: the spec index is still building; the expert
                # could not run yet, which is the degraded outcome.
                _rec_outcome="degraded"
                ;;
        esac
    fi

    # Best-effort append via the shared writer (packet 682-m8ek). The writer is
    # itself guarded `|| true`, so a full tmpfs, a read-only path, or absent jq
    # must not fail the tool call. `server=forge-plan` tags this row so
    # cycle-metrics can attribute it per server; the confidence/citations
    # trailer is preserved for this file's existing consumers.
    # 2840-98m2: the refusal class is a token from the shared classifier; the
    # answer text itself is never passed to the writer.
    _rec_refusal=""
    case "$_rec_conf" in
        unsupported | not-ready)
            if command -v mcp_refusal_class >/dev/null 2>&1; then
                _rec_refusal="$(mcp_refusal_class "$_rec_result")"
            fi
            ;;
    esac
    mcp_log_usage "forge-plan" "$_rec_tool" "$_rec_outcome" "" "$_rec_conf" "${_rec_cites:-0}" "$_rec_refusal"
    return 0
}

# Detect the plan index — prefer TILLANDSIAS_PLAN_INDEX, then the checkout
# this server is ACTUALLY running in ($PWD), then the canonical fallbacks.
# The $PWD check (order 682-z5h8) is load-bearing for host Claude sessions:
# without it, a host session running in /home/tlatoani/claudia/tillandsias
# silently answered from a stale $HOME/src/tillandsias clone (indexed
# 2026-07-30), which is worse than no expert — it reads as authoritative and
# is weeks wrong. Forge-safe: a forge sets TILLANDSIAS_PLAN_INDEX or its cwd
# is the mounted project (whose plan/index.yaml this then correctly finds);
# a non-Tillandsias project has no $PWD/plan/index.yaml and falls through.
# ORDER 963-pdrp — THE LEDGER IS PINNED TO THE REPOSITORY, AND ONLY A LEDGER
# COUNTS. Two ways this used to answer from the wrong plan, both measured by the
# tillandsias.org forge agent against the shipped image:
#   1. a FOREIGN repo with any plan/index.yaml (a Terraform plan, a roadmap
#      index) was promoted into the plan lane, because `-f plan/index.yaml` was
#      the sole discriminator;
#   2. a checkout that lost its marker (git sparse-checkout, --filter=tree:0, a
#      docroot-restricted mount) fell through to the stale $HOME/src/tillandsias
#      clone — 682-z5h8's exact defect, fail-OPEN.
# So: the project root is `git rev-parse --show-toplevel`, never a cwd-relative
# probe; INSIDE ANY git repo the answer is that repo's own ledger or NOTHING (no
# $HOME fallback, whatever is or is not checked out); and a file counts only if
# it is a Tillandsias ledger — a top-level `plan_index:` key, or `packets:` /
# `capabilities:` beside a plan/index.d directory. TILLANDSIAS_PLAN_INDEX stays
# an explicit override (operator pins, test stubs). Outside any repo the old
# fallbacks remain, each held to the same ledger test.
project_toplevel() {
    git -C "$PWD" rev-parse --show-toplevel 2>/dev/null
}
is_tillandsias_ledger() { # <index path>
    [ -f "$1" ] || return 1
    grep -qE '^plan_index:' "$1" 2>/dev/null && return 0
    [ -d "$(dirname "$1")/index.d" ] && grep -qE '^(packets|capabilities):' "$1" 2>/dev/null
}
resolve_plan_index() {
    if [ -n "${TILLANDSIAS_PLAN_INDEX:-}" ] && [ -f "${TILLANDSIAS_PLAN_INDEX}" ]; then
        printf '%s\n' "$TILLANDSIAS_PLAN_INDEX"
        return 0
    fi
    local top candidate
    top="$(project_toplevel)" || top=""
    if [ -n "$top" ]; then
        if is_tillandsias_ledger "$top/plan/index.yaml"; then
            printf '%s\n' "$top/plan/index.yaml"
        else
            printf '\n'
        fi
        return 0
    fi
    for candidate in \
        "$PWD/plan/index.yaml" \
        "$HOME/src/tillandsias/plan/index.yaml" \
        "$HOME/tillandsias/plan/index.yaml" \
        "/opt/cheatsheets/plan-index.yaml"; do
        if is_tillandsias_ledger "$candidate"; then
            printf '%s\n' "$candidate"
            return 0
        fi
    done
    printf '\n'
}

# Locate the tillandsias-plan binary.
#
# The probe list used to cover only INSTALLED locations, which meant this server
# worked exclusively inside a forge — where ensure_forge_experts builds and
# installs to PLAN_BIN_CANONICAL — and returned "the tillandsias-plan binary is
# not installed" everywhere else. On a host checkout the binary normally lives at
# target/release/tillandsias-plan (that is what ./build.sh produces and what the
# coordinator runs all day), so every plan_* tool errored on the host even though
# a perfectly good binary was sitting in the tree. Reproduced 2026-07-30:
# plan_check / plan_ready / plan_status all returned the not-installed
# diagnostic, and plan_answer / methodology_ask degraded to
# confidence=unsupported.
#
# Adding the cargo output path makes ONE server correct in both contexts. The
# installed locations still win: inside a forge the canonical install is the
# artifact ensure_forge_experts just produced and is the one the launch state
# reports on, so preferring a possibly-stale target/release there would make the
# experts state line lie about which binary is answering.
# 770-ehym: an executable BIT is a claim; RUNNING the binary is evidence
# (order 721-nyev, scripts/plan-binary-probe.sh — the shared host probe this
# mirrors). On a shared Windows/WSL checkout the shared target/ path can hold
# the OTHER platform's artifact: `-x` passes on /mnt/c for a Windows PE this
# WSL-hosted server cannot exec, so every tool call died at exec time while
# the initialize handshake stayed green (2026-08-16, forge-plan.sh line 417,
# plan/issues/windows-host-tooling-hits-linux-elves-in-target-2026-08-16.md).
# `capabilities` is the probe subcommand for the same reason the host probe
# uses it: it exits 0 only on a binary modern enough to serve this wrapper.
# The TILLANDSIAS_PLAN_BIN override stays existence-checked, not probed — an
# explicit override is the caller naming the binary, not a candidate to be
# judged (704-zcgi, first corpus run).
plan_bin_runs() {
    [ -n "$1" ] && "$1" capabilities >/dev/null 2>&1
}

resolve_plan_bin() {
    if [ -n "${TILLANDSIAS_PLAN_BIN:-}" ] && [ -x "${TILLANDSIAS_PLAN_BIN}" ]; then
        printf '%s\n' "$TILLANDSIAS_PLAN_BIN"
        return 0
    fi
    # Bare-metal DEV env: the checkout's own fresh artifact OUTRANKS a stale
    # user-level install. Reproduced live 2026-08-15: ~/.local/bin/tillandsias-plan
    # (installed Aug 12) refused "what is the current Direction?" with the
    # tokens-refusal while the checkout's target/release answered it CITED —
    # the host session was served weeks-old behaviour by the canonical-install
    # preference below, and no capability gap fired because the staleness was
    # behavioural, not a missing subcommand. This is 682-z5h8's stale-clone
    # lesson applied to the BINARY. Inside the forge runtime the installed
    # canonical path still wins (it IS the fresh artifact there).
    if command -v tillandsias_exec_env >/dev/null 2>&1 \
        && [ "$(tillandsias_exec_env)" = "dev" ]; then
        _rpb_idx="$(resolve_plan_index)"
        if [ -n "$_rpb_idx" ]; then
            _rpb_root="$(dirname "$(dirname "$_rpb_idx")")"
            if plan_bin_runs "$_rpb_root/target/release/tillandsias-plan"; then
                printf '%s\n' "$_rpb_root/target/release/tillandsias-plan"
                return 0
            fi
        fi
    fi
    for candidate in \
        "$PLAN_BIN_CANONICAL" \
        "/usr/local/bin/tillandsias-plan" \
        "/usr/bin/tillandsias-plan"; do
        if plan_bin_runs "$candidate"; then
            printf '%s\n' "$candidate"
            return 0
        fi
    done
    # Fallback: a cargo-built binary in the checkout this server is serving.
    # Derived from the resolved index rather than assumed, so it follows
    # TILLANDSIAS_PLAN_INDEX and the probe order above.
    _idx="$(resolve_plan_index)"
    if [ -n "$_idx" ]; then
        _root="$(dirname "$(dirname "$_idx")")"
        if plan_bin_runs "$_root/target/release/tillandsias-plan"; then
            printf '%s\n' "$_root/target/release/tillandsias-plan"
            return 0
        fi
    fi
    printf '\n'
}

# Render the experts launch state using the grammar pinned in lib-common.sh:
#   ready | building(<n>s) | degraded(<reason>)
experts_state_line() {
    local state="" started=0 now=0 elapsed=0
    if [ -r "$FORGE_EXPERTS_STATE_DIR/state" ]; then
        state="$(cat "$FORGE_EXPERTS_STATE_DIR/state" 2>/dev/null || true)"
    fi
    case "$state" in
        ready) printf 'ready\n' ;;
        building)
            started="$(cat "$FORGE_EXPERTS_STATE_DIR/started_at" 2>/dev/null || echo 0)"
            case "$started" in
                '' | *[!0-9]*) started=0 ;;
            esac
            now="$(date +%s 2>/dev/null || echo 0)"
            elapsed=$((now - started))
            [ "$elapsed" -ge 0 ] || elapsed=0
            budget="${FORGE_EXPERTS_BUILD_BUDGET_SECS:-300}"
            if [ "$elapsed" -gt "$budget" ]; then
                printf 'degraded(build-abandoned-after-%ss)\n' "$elapsed"
            else
                printf 'building(%ss)\n' "$elapsed"
            fi
            ;;
        degraded:*) printf 'degraded(%s)\n' "${state#degraded:}" ;;
        *) printf 'degraded(not-built:never-started)\n' ;;
    esac
}

# Precise, actionable "binary absent" text. A bare "not found" told an agent
# nothing about whether the condition was transient or permanent, or which step
# was supposed to produce the binary. This names the build step, the canonical
# install path, and the current launch state.
binary_missing_error() {
    local state
    state="$(experts_state_line)"
    printf 'ERROR: the tillandsias-plan binary is not installed.\n'
    printf '  probed: %s, /usr/local/bin/tillandsias-plan, /usr/bin/tillandsias-plan\n' "$PLAN_BIN_CANONICAL"
    printf '  produced by: lib-common.sh::ensure_forge_experts — backgrounded at forge launch\n'
    printf '               immediately after clone_project_from_mirror; it runs\n'
    printf '               `cargo build --release -p tillandsias-plan` and installs the\n'
    printf '               artifact to %s.\n' "$PLAN_BIN_CANONICAL"
    printf '  experts state: %s\n' "$state"
    case "$state" in
        building*)
            printf '  TRANSIENT: the build is still running. Retry this tool in a few seconds.\n'
            ;;
        'degraded(build-abandoned-after-'*)
            printf '  FAILED/ABANDONED: the background build exceeded its budget without installing\n'
            printf '  the binary (it may have been OOM-killed or failed). Build it manually:\n'
            printf '  cargo build --release -p tillandsias-plan &&\n'
            printf '  install -m0755 target/release/tillandsias-plan %s\n' "$PLAN_BIN_CANONICAL"
            ;;
        'degraded(no-plan-crate)')
            printf '  NOT APPLICABLE: this project has no crates/tillandsias-plan, so there is no\n'
            printf '  plan expert to build. The forge-plan MCP server has nothing to serve here.\n'
            ;;
        'degraded(not-built'*)
            printf '  The expert build never started in this container (no project clone in this\n'
            printf '  lane, or the launch predates the build step). Build it by hand from the\n'
            printf '  checkout: cargo build --release -p tillandsias-plan &&\n'
            printf '  install -m0755 target/release/tillandsias-plan %s\n' "$PLAN_BIN_CANONICAL"
            ;;
        *)
            printf '  PERMANENT for this session. See /tmp/forge-lifecycle.log for the failure,\n'
            printf '  then rebuild by hand from the checkout:\n'
            printf '  cargo build --release -p tillandsias-plan &&\n'
            printf '  install -m0755 target/release/tillandsias-plan %s\n' "$PLAN_BIN_CANONICAL"
            ;;
    esac
    printf '  This never affected your session: expert construction is fail-soft by contract.\n'
}

# Resolved once at startup, then RE-RESOLVED lazily per call while unresolved.
# The expert build is backgrounded, so an MCP client that connects during the
# build would otherwise cache an empty path and stay broken for the whole
# session even after the binary appears.
PLAN_INDEX="$(resolve_plan_index)"
PLAN_BIN="$(resolve_plan_bin)"

plan_query() {
    local cmd="$1"
    shift
    [ -n "$PLAN_BIN" ] || PLAN_BIN="$(resolve_plan_bin)"
    [ -n "$PLAN_INDEX" ] || PLAN_INDEX="$(resolve_plan_index)"
    # NOTE: these paths return 0, deliberately. The call sites capture this
    # function with `result=$(plan_query ...)`, and this script runs under
    # `set -e` — a non-zero return there KILLS the MCP server mid-request, so
    # the client sees a dropped connection instead of the diagnostic. The error
    # text on stdout IS the signal; it is delivered as the tool result.
    if [ -z "$PLAN_BIN" ]; then
        binary_missing_error
        return 0
    fi
    if [ -z "$PLAN_INDEX" ]; then
        echo "ERROR: plan/index.yaml not found (probed \$TILLANDSIAS_PLAN_INDEX, \$HOME/src/tillandsias/plan/index.yaml, \$HOME/tillandsias/plan/index.yaml, /opt/cheatsheets/plan-index.yaml)"
        return 0
    fi
    # ORDER 569. Refuse BEFORE exec'ing a subcommand this artifact cannot serve.
    # A pre-569 binary answers an unknown subcommand with a usage dump on stdout
    # and exit 0, which this wrapper would forward as a successful tool result —
    # and a model reads a usage dump as an ANSWER. Checking capability first is
    # what turns that silent wrong-answer into a named, actionable refusal.
    _gap="$(capability_gap "$cmd")"
    if [ -n "$_gap" ]; then
        printf 'ERROR: %s\n' "$_gap"
        printf '  This never affected your session: expert construction is fail-soft by contract.\n'
        return 0
    fi
    "$PLAN_BIN" --index "$PLAN_INDEX" "$cmd" "$@" 2>&1 || true
}

# The two order-606 constraint-aware tools need the CLI's EXIT TYPE. Existing
# tools deliberately use plan_query's fail-soft text contract; changing it
# would make a non-zero command substitution kill this `set -e` server. This
# sibling keeps missing/stale expert paths fail-soft, but preserves a real CLI
# rc=2 so the dispatcher can translate invalid constraints to JSON-RPC -32602.
plan_query_typed() {
    local cmd="$1"
    shift
    [ -n "$PLAN_BIN" ] || PLAN_BIN="$(resolve_plan_bin)"
    [ -n "$PLAN_INDEX" ] || PLAN_INDEX="$(resolve_plan_index)"
    if [ -z "$PLAN_BIN" ]; then
        binary_missing_error
        return 0
    fi
    if [ -z "$PLAN_INDEX" ]; then
        echo "ERROR: plan/index.yaml not found (probed \$TILLANDSIAS_PLAN_INDEX, \$HOME/src/tillandsias/plan/index.yaml, \$HOME/tillandsias/plan/index.yaml, /opt/cheatsheets/plan-index.yaml)"
        return 0
    fi
    _gap="$(capability_gap "$cmd")"
    if [ -n "$_gap" ]; then
        printf 'ERROR: %s\n' "$_gap"
        printf '  This never affected your session: expert construction is fail-soft by contract.\n'
        return 0
    fi
    "$PLAN_BIN" --index "$PLAN_INDEX" "$cmd" "$@" 2>&1
}

# ── ORDER 394b: the answer envelope at the WRAPPER boundary ─────────────────
#
# `plan_answer` promises the ratified §4 envelope
# ({answer, citations[], freshness, confidence}), so its DEGRADED paths must
# answer with an envelope too — not the prose diagnostic the other six tools
# return. Two failures are being closed here at once:
#
#   * a client that parses plan_answer's output must never be handed something
#     unparseable just because the expert build has not finished; and
#   * the load-bearing rule — ZERO CITATIONS RENDERS AS "unsupported", NEVER A
#     GUESS — must hold on this side of the boundary as well as inside the
#     engine. This function is the ONLY degraded-path constructor and it
#     hardcodes `citations: []` together with `confidence: "unsupported"`, so
#     the two can never drift apart.
#
# The reason string carries the truthful launch state from experts_state_line
# (ready | building(<n>s) | degraded(<reason>)) — the same grammar
# binary_missing_error reports for the other tools — so "I cannot answer yet"
# and "I will never be able to answer" are distinguishable by the caller.
unsupported_envelope() {
    jq -cn --arg reason "$1" \
        '{answer: ("unsupported: " + $reason),
          citations: [],
          freshness: {source_commit: "unknown", indexed_at: "unknown"},
          confidence: "unsupported"}'
}

plan_answer_envelope() {
    local question="$1" state out hint
    [ -n "$PLAN_BIN" ] || PLAN_BIN="$(resolve_plan_bin)"
    [ -n "$PLAN_INDEX" ] || PLAN_INDEX="$(resolve_plan_index)"
    state="$(experts_state_line)"
    if [ -z "$question" ]; then
        unsupported_envelope "no question was supplied"
        return 0
    fi
    if [ -z "$PLAN_BIN" ]; then
        # Same TRANSIENT / NOT APPLICABLE / PERMANENT triage that
        # binary_missing_error gives the other six tools — an agent must be
        # able to tell "retry shortly" from "never, this session" without
        # reading prose written for a human.
        case "$state" in
            building*)
                hint="TRANSIENT: the build is still running — retry in a few seconds."
                ;;
            'degraded(no-plan-crate)')
                hint="NOT APPLICABLE: this project has no crates/tillandsias-plan, so there is no plan expert here."
                ;;
            'degraded(not-built'*)
                hint="The expert build never started in this container. Build it by hand: cargo build --release -p tillandsias-plan && install -m0755 target/release/tillandsias-plan ${PLAN_BIN_CANONICAL}"
                ;;
            *)
                hint="PERMANENT for this session — see /tmp/forge-lifecycle.log, then rebuild by hand: cargo build --release -p tillandsias-plan && install -m0755 target/release/tillandsias-plan ${PLAN_BIN_CANONICAL}"
                ;;
        esac
        unsupported_envelope "the plan expert cannot answer — experts state: ${state}. The binary is produced by lib-common.sh::ensure_forge_experts and installed to ${PLAN_BIN_CANONICAL}. ${hint}"
        return 0
    fi
    if [ -z "$PLAN_INDEX" ]; then
        unsupported_envelope "no plan/index.yaml was found to answer from (probed \$TILLANDSIAS_PLAN_INDEX, \$HOME/src/tillandsias/plan/index.yaml, \$HOME/tillandsias/plan/index.yaml, /opt/cheatsheets/plan-index.yaml) — experts state: ${state}"
        return 0
    fi
    # ORDER 569. The capability gate is the difference between "the plan has no
    # answer" and "this ARTIFACT cannot answer". Both used to surface as
    # confidence=unsupported, and order 531 spent a whole cycle reading the
    # second as the first.
    hint="$(capability_gap "answer")"
    if [ -n "$hint" ]; then
        unsupported_envelope "the plan expert cannot answer — ${hint}"
        return 0
    fi
    out="$("$PLAN_BIN" --index "$PLAN_INDEX" answer "$question" 2>/dev/null || true)"
    # Anything that is not an envelope (engine crash, argument error, a cached
    # pre-394b binary that has no `answer` subcommand) is DOWNGRADED rather
    # than forwarded. Forwarding prose from a tool that promises JSON is how a
    # diagnostic gets read as a finding.
    if printf '%s' "$out" | jq -e 'type == "object" and has("answer") and has("citations") and has("confidence")' >/dev/null 2>&1; then
        printf '%s\n' "$out"
    else
        unsupported_envelope "the plan expert returned no envelope for this question — experts state: ${state}"
    fi
}

# ── ORDER 606-xu52: the cold-start selector at the WRAPPER boundary ─────────
#
# `plan_next` promises the same §4 envelope on EVERY path as plan_answer,
# including the degraded ones: at most five cited claimable packets ranked
# deterministically, or the typed `unsupported: no claimable work ...`
# refusal. Constraint violations never reach this function — the dispatcher's
# closed-schema validator translates them to JSON-RPC -32602 first.
plan_next_envelope() {
    local state out
    [ -n "$PLAN_BIN" ] || PLAN_BIN="$(resolve_plan_bin)"
    [ -n "$PLAN_INDEX" ] || PLAN_INDEX="$(resolve_plan_index)"
    state="$(experts_state_line)"
    if [ -z "$PLAN_BIN" ]; then
        unsupported_envelope "the plan expert cannot rank next work — experts state: ${state}. Same recovery triage as plan_answer: the binary is produced by lib-common.sh::ensure_forge_experts."
        return 0
    fi
    if [ -z "$PLAN_INDEX" ]; then
        unsupported_envelope "no plan/index.yaml was found to select next work from — experts state: ${state}"
        return 0
    fi
    _gap="$(capability_gap "next")"
    if [ -n "$_gap" ]; then
        unsupported_envelope "the plan expert cannot rank next work — ${_gap}"
        return 0
    fi
    out="$("$PLAN_BIN" --index "$PLAN_INDEX" next "$@" 2>/dev/null || true)"
    # Anything that is not an envelope is DOWNGRADED rather than forwarded,
    # for the same reason as plan_answer: prose from a tool that promises
    # JSON is how a diagnostic gets read as a finding.
    if printf '%s' "$out" | jq -e 'type == "object" and has("answer") and has("citations") and has("confidence")' >/dev/null 2>&1; then
        printf '%s\n' "$out"
    else
        unsupported_envelope "the plan expert returned no envelope for plan_next — experts state: ${state}"
    fi
}

# ── ORDER 394c: the methodology L0 path query ───────────────────────────────
#
# A DIFFERENT corpus from the plan ledger: methodology.yaml plus
# methodology/**/*.yaml, rooted at the checkout. The root is derived from the
# resolved plan index (…/plan/index.yaml -> …), because in the forge both live
# in the same clone; TILLANDSIAS_METHODOLOGY_ROOT overrides for anything else.
# It is probed for methodology.yaml, never assumed: answering "which checkout?"
# wrongly would cite line numbers from a different tree.
resolve_methodology_root() {
    local candidate
    if [ -n "${TILLANDSIAS_METHODOLOGY_ROOT:-}" ] && [ -f "${TILLANDSIAS_METHODOLOGY_ROOT}/methodology.yaml" ]; then
        printf '%s\n' "$TILLANDSIAS_METHODOLOGY_ROOT"
        return 0
    fi
    [ -n "$PLAN_INDEX" ] || PLAN_INDEX="$(resolve_plan_index)"
    if [ -n "$PLAN_INDEX" ]; then
        candidate="$(dirname "$(dirname "$PLAN_INDEX")")"
        if [ -f "$candidate/methodology.yaml" ]; then
            printf '%s\n' "$candidate"
            return 0
        fi
    fi
    for candidate in "$HOME/src/tillandsias" "$HOME/tillandsias"; do
        if [ -f "$candidate/methodology.yaml" ]; then
            printf '%s\n' "$candidate"
            return 0
        fi
    done
    printf '\n'
}

METHODOLOGY_ROOT="$(resolve_methodology_root)"

# One helper for both methodology tools. Same discipline as
# plan_answer_envelope: the ENVELOPE is the contract on every path, including
# the degraded ones, and `unsupported_envelope` is the single degraded-path
# constructor so `citations: []` and `confidence: "unsupported"` cannot drift.
methodology_envelope() {
    local subcommand="$1" argument="$2" state out
    [ -n "$PLAN_BIN" ] || PLAN_BIN="$(resolve_plan_bin)"
    [ -n "$METHODOLOGY_ROOT" ] || METHODOLOGY_ROOT="$(resolve_methodology_root)"
    state="$(experts_state_line)"
    if [ -z "$argument" ]; then
        unsupported_envelope "no ${subcommand} argument was supplied"
        return 0
    fi
    if [ -z "$PLAN_BIN" ]; then
        unsupported_envelope "the methodology expert cannot answer — experts state: ${state}. The binary is produced by lib-common.sh::ensure_forge_experts and installed to ${PLAN_BIN_CANONICAL}."
        return 0
    fi
    if [ -z "$METHODOLOGY_ROOT" ]; then
        unsupported_envelope "no methodology corpus was found to answer from (probed \$TILLANDSIAS_METHODOLOGY_ROOT, the checkout holding \$TILLANDSIAS_PLAN_INDEX, \$HOME/src/tillandsias, \$HOME/tillandsias) — experts state: ${state}"
        return 0
    fi
    # ORDER 569, same gate as plan_answer: `methodology-ask` did not exist before
    # 394c, so a cached pre-394c binary answers it with usage. Name that as an
    # ARTIFACT problem instead of letting it read as "the methodology has no
    # such rule".
    _gap="$(capability_gap "$subcommand")"
    if [ -n "$_gap" ]; then
        unsupported_envelope "the methodology expert cannot answer — ${_gap}"
        return 0
    fi
    out="$("$PLAN_BIN" "$subcommand" --root "$METHODOLOGY_ROOT" "$argument" 2>/dev/null || true)"
    # Anything that is not an envelope (an argument error, or a cached
    # pre-394c binary with no methodology subcommand) is DOWNGRADED, never
    # forwarded: prose from a tool that promises JSON reads as a finding.
    if printf '%s' "$out" | jq -e 'type == "object" and has("answer") and has("citations") and has("confidence")' >/dev/null 2>&1; then
        printf '%s\n' "$out"
    else
        unsupported_envelope "the methodology expert returned no envelope for ${subcommand} ${argument} — experts state: ${state}"
    fi
}

# ORDER 548. The FAT spec expert: RAG over the whole-spec corpus (openspec/specs
# + cheatsheets + methodology). The compiled binary does the network-free
# chunk/retrieve/envelope (order 547); embedding + synthesis are curl over /v1.
# Fail-soft on EVERY missing prerequisite: this tool must be VISIBLE in the MCP
# panel (so the harness knows the capability exists) and return a typed
# `unsupported` envelope — never a crash, never a guess — when the index or an
# endpoint is absent. The GPU fat model / NPU fallback is a config choice: point
# TILLANDSIAS_SPEC_EXPERT_ENDPOINT at whichever /v1 the policy router selected.
#
# ORDER 801-a2by: the index moved OUT of $FORGE_EXPERTS_STATE_DIR (tmpfs, dies
# with this container) into the DURABLE tier — a podman named volume mounted
# here read-only at /opt/tillandsias/spec-index. The forge keeps every
# ephemerality guarantee it had; it just stops owning state that outlives it.
# Entries are content-addressed by the corpus+model fingerprint and are
# IMMUTABLE once published, so this reader takes NO lock: it opens a directory
# that is either wholly absent or wholly complete.
#
# >>> BEGIN spec-index resolution (801-a2by) — BYTE-IDENTICAL in three files:
#       scripts/spec-index-ensure.sh                     (the producer)
#       images/default/config-overlay/mcp/forge-plan.sh  (spec_answer)
#       images/default/lib-expert-capability.sh          (the capability line)
#     A producer that writes where the reader does not look builds an index that
#     is silently ABSENT rather than loudly missing, which is how the embedding
#     step stayed unwritten on every host for weeks. Agreement is proven
#     BEHAVIOURALLY — the block is extracted from each file and executed under
#     one env — by scripts/lua/check-spec-index-resolution-agreement.lua. Edit all
#     three together or that guard goes red.
#
#     Precedence, highest first:
#       1. FORGE_SPEC_INDEX_DIR   — an EXACT serving directory, honoured
#          verbatim so the 789-nc2s stale-override diagnostics keep working.
#       2. FORGE_SPEC_INDEX_ROOT  — an explicit durable root. The forge launcher
#          injects this (/opt/tillandsias/spec-index, the read-only volume
#          mount), so nothing inside the enclave ever shells out to podman.
#       3. The project's podman named volume — what makes the host builder and
#          every forge share ONE store. INSPECT only: creating it is the
#          producer's job, never a reader's.
#       4. <checkout>/.cache/spec-index — THE CHECKOUT IS THE ONE
#          THING TWO USERLANDS SHARE (order 931-p26p, added 2026-08-29).
#          Rungs 1-3 are unchanged and still win, so a host that reaches one of
#          them behaves EXACTLY as before: Linux and macOS hit the podman volume
#          at rung 3 and never see this. It exists for the Windows lane, where
#          rung 5 is not a constant. Measured on yolanda: the producer runs in
#          Git Bash with HOME=/c/Users/bullo and builds at
#          /c/Users/bullo/.cache/...; the forge-plan MCP server answers from
#          HOME=/root and looks in /root/.cache/... — a directory that does not
#          exist in Git Bash at all. Identical code, divergent $HOME, two roots,
#          one host, and spec_answer refuses against an index that was built
#          twenty seconds earlier. The checkout is immune to that because both
#          userlands genuinely share it, merely spelling it differently
#          (/c/Users/... and /mnt/c/Users/...) — the same property that fixed
#          890-t9pu's timing log, which is the precedent this follows.
#          Discovery is self-contained so all three carriers agree without a
#          shared runtime: an explicit TILLANDSIAS_SPEC_INDEX_CHECKOUT, else the
#          checkout holding $TILLANDSIAS_PLAN_INDEX, else the nearest ancestor
#          of $PWD containing plan/index.yaml. Unresolvable, or resolvable but
#          not writable, falls through to (5) — a reader in a read-only enclave
#          must not be dragged onto a rung it cannot use.
#       5. $XDG_CACHE_HOME/tillandsias/spec-index — durable, podman-free, for
#          hosts and harnesses with no podman (macOS/Windows bare metal).
#     Every podman step is fail-soft: a hiccup degrades to (4)/(5), never to an
#     error. POSIX sh — lib-expert-capability.sh is not bash.
#
#     ── 1003-v3dc: NOT PERMITTED IS NOT ABSENT, AND RUNG 4 IS NOT target/ ────
#
#     Two corrections, both measured on lenovinha 2026-09-04 (Fedora Silverblue,
#     rootless podman), where 23,154 embeddings were published into a directory
#     the next Start-Of-Day `cargo clean` would have removed.
#
#     (a) RUNG 3 USED `[ ! -d "$_tsi_root" ]` AS ITS LIVENESS TEST. Under
#     rootless podman the volume mountpoint lives under the user's container
#     storage and stat fails with EACCES from OUTSIDE the user namespace — so
#     that test failed for PERMISSION and was read as ABSENCE, silently demoting
#     every host of this class. The discriminator does not need a container
#     probe: a SUCCESSFUL `podman volume inspect` is itself the existence
#     oracle. If podman names a mountpoint, the volume EXISTS; if we then cannot
#     stat it, that is EACCES and the tier is unavailable-to-us, which is a
#     different fact from ENOENT and is now reported as one. Readers inside the
#     enclave never reach this rung — the launcher injects FORGE_SPEC_INDEX_ROOT
#     at rung 2 — so no reader gains a podman dependency here.
#
#     (b) RUNG 4 WAS `target/`, WHICH IS WHERE CACHES GO TO DIE. Start-Of-Day
#     maintenance runs `cargo clean`, which removes target/ WHOLESALE.
#     scripts/metrics-log-path.sh already refused target/ for exactly this
#     reason and moved the metrics log to `.cache/`; the spec index is far more
#     expensive to rebuild than a metrics log and had the same exposure. Rung 4
#     is now `<checkout>/.cache/spec-index`, which is gitignored host-local
#     state, is not swept, and keeps the 931-p26p property that made the
#     checkout the right carrier: both Windows userlands genuinely share it.
#
#     THE DEMOTION IS NO LONGER SILENT. The resolver prints a THIRD line — a
#     reason token, empty when the preferred rung won. `--where` renders it, so
#     a durable tier that was skipped says so instead of reporting
#     serving-exists=yes with `volume=` and `root=` disagreeing and nothing
#     naming the discrepancy.
_tillandsias_spec_index_paths() {
    _tsi_reason=""
    _tsi_root="${FORGE_SPEC_INDEX_ROOT:-}"
    if [ -z "$_tsi_root" ] && [ "${TILLANDSIAS_SPEC_INDEX_NO_PODMAN:-0}" != "1" ] \
       && command -v podman >/dev/null 2>&1; then
        _tsi_vol="${TILLANDSIAS_SPEC_INDEX_VOLUME:-tillandsias-spec-index-${TILLANDSIAS_PROJECT:-tillandsias}}"
        _tsi_root="$(podman volume inspect -f '{{.Mountpoint}}' "$_tsi_vol" 2>/dev/null)" || _tsi_root=""
        # 1003-v3dc. A successful inspect is the EXISTENCE oracle; `[ -d ]` is
        # only a REACHABILITY test. Keeping them apart is the whole fix: under
        # rootless podman the second fails with EACCES on a volume the first
        # just proved exists, and conflating them demoted the durable tier in
        # silence.
        if [ -n "$_tsi_root" ] && [ ! -d "$_tsi_root" ]; then
            _tsi_reason="durable-tier-not-permitted:${_tsi_vol}"
            _tsi_root=""
        elif [ -z "$_tsi_root" ]; then
            _tsi_root=""   # ENOENT: no such volume. Quiet, and correct.
        fi
    fi
    if [ -z "$_tsi_root" ]; then
        # Rung 4 — repo-relative (931-p26p). See the precedence note above.
        _tsi_co="${TILLANDSIAS_SPEC_INDEX_CHECKOUT:-}"
        if [ -z "$_tsi_co" ] && [ -n "${TILLANDSIAS_PLAN_INDEX:-}" ]; then
            _tsi_co="$(dirname "$(dirname "$TILLANDSIAS_PLAN_INDEX")" 2>/dev/null)" || _tsi_co=""
        fi
        if [ -z "$_tsi_co" ]; then
            _tsi_p="$PWD"
            while [ -n "$_tsi_p" ] && [ "$_tsi_p" != / ]; do
                if [ -f "$_tsi_p/plan/index.yaml" ]; then _tsi_co="$_tsi_p"; break; fi
                _tsi_p="$(dirname "$_tsi_p")"
            done
        fi
        # Writability is tested, not assumed: a read-only checkout mount would
        # otherwise capture resolution and strand the reader on a rung nothing
        # can publish into.
        if [ -n "$_tsi_co" ] && [ -d "$_tsi_co" ]            && { [ -w "$_tsi_co/.cache" ] || { [ ! -e "$_tsi_co/.cache" ] && [ -w "$_tsi_co" ]; }; }; then
            _tsi_root="$_tsi_co/.cache/spec-index"
        fi
    fi
    if [ -z "$_tsi_root" ]; then
        _tsi_root="${XDG_CACHE_HOME:-$HOME/.cache}/tillandsias/spec-index"
    fi
    _tsi_dir="${FORGE_SPEC_INDEX_DIR:-}"
    if [ -z "$_tsi_dir" ]; then
        # `current` is written last and RENAMED into place, so it never names a
        # half-published entry. With no pointer yet, name the ROOT so a refusal
        # points at a real directory a human can inspect.
        _tsi_fp="$(cat "$_tsi_root/current" 2>/dev/null | tr -d '[:space:]')"
        if [ -n "$_tsi_fp" ]; then _tsi_dir="$_tsi_root/$_tsi_fp"; else _tsi_dir="$_tsi_root"; fi
    fi
    printf '%s\n%s\n%s\n' "$_tsi_root" "$_tsi_dir" "$_tsi_reason"
}
# <<< END spec-index resolution (801-a2by)

# Resolved PER CALL, not once at load: this server is long-lived, the durable
# store is shared, and a builder can publish a new entry (moving `current`)
# while this process is running. Caching the path at startup would pin a
# long-running MCP server to whatever the index was when it booted — the exact
# "a fix in a file does not reach a process that already read it" shape that
# 789-nc2s and 783-6rik both landed on.
SPEC_INDEX_ROOT="$(_tillandsias_spec_index_paths | sed -n 1p)"
SPEC_INDEX_DIR="$(_tillandsias_spec_index_paths | sed -n 2p)"
# ORDER 718-ja7g. Ask the ONE tier probe and expose its advice sentence.
# Sourced lazily and at most once per process: the probe opens a socket, and a
# refusal path is not a place to pay that twice.
FP_EXPERTS_ADVICE=""
FP_EXPERTS_PROBED=""
_fp_experts_advice() {
    [ -n "$FP_EXPERTS_PROBED" ] && return 0
    FP_EXPERTS_PROBED=1
    FP_EXPERTS_ADVICE=""
    for _fpe_lib in \
        "${BASH_SOURCE[0]%/*}/../../lib-experts-probe.sh" \
        "/usr/local/lib/tillandsias/lib-experts-probe.sh"; do
        if [ -n "$_fpe_lib" ] && [ -r "$_fpe_lib" ]; then
            # shellcheck source=/dev/null
            . "$_fpe_lib"
            tillandsias_experts_probe "${PLAN_BIN:-}" || true
            case "${TILLANDSIAS_EXPERTS_ADVICE:--}" in
                -|"") FP_EXPERTS_ADVICE="" ;;
                *)    FP_EXPERTS_ADVICE="TIER PROBE: ${TILLANDSIAS_EXPERTS_ADVICE}" ;;
            esac
            return 0
        fi
    done
    # Absent helper is its own named fact, never a silent empty string that
    # reads as "the probe had nothing to add".
    FP_EXPERTS_ADVICE="TIER PROBE: unavailable (lib-experts-probe.sh not found) — tier liveness is UNKNOWN, not absent"
    return 0
}

# ORDER 2681-apqb (hybrid lane Y1, MCP half). The embedding endpoint is
# derived PER CALL, not only at launch. lib-dev-env.sh runs the one derivation
# (lib-embed-endpoint.sh resolve_embed_endpoint, 967-xq5e) when this server
# starts; a server that a bare-host Claude session started before the inference
# container answered stayed without semantic retrieval for the whole session.
# This wrapper adds only what a long-lived server needs on top of it:
#   - an endpoint already set (explicit, or derived at launch) is used as is;
#   - a success is cached for the life of this server;
#   - a failure is re-derived at most every FP_EMBED_REPROBE_SECS (30).
# The cache is a file keyed on this server's pid, because each tool call runs
# in a $(...) subshell and a shell variable would die with it. Call it
# DIRECTLY (not in a substitution): like resolve_embed_endpoint, it exports.
FP_EMBED_CACHE="${FP_EMBED_CACHE:-${XDG_RUNTIME_DIR:-${TMPDIR:-/tmp}}/tillandsias-mcp-embed.$$}"
# ORDER 2749-mune: the cache holds a PAIR (endpoint + model) for one index
# model, and the pair comes from lib-embed-endpoint.sh resolve_embed_pair — the
# same resolver the capability line and the expert lane use. Measured on
# macuahuitl v56.12.9.1: this server carried TILLANDSIAS_EMBED_MODEL=
# nomic-embed-text and Lemonade answered "Model not found: nomic-embed-text";
# an inherited endpoint was used as-is without asking whether it serves the
# model. Now every endpoint, inherited or derived, must LIST the model.
# Cache line: `ok <ts> <want> <endpoint> <model>` | `fail <ts> <want> <verdict>`.
mcp_embed_pair() {
    local dir="${1:-}" now kind ts want cwant ep model lib
    now="$(date +%s)"
    if ! command -v resolve_embed_pair >/dev/null 2>&1; then
        for lib in "${BASH_SOURCE[0]%/*}/../../lib-embed-endpoint.sh" \
                   "/usr/local/lib/tillandsias/lib-embed-endpoint.sh"; do
            # shellcheck source=/dev/null
            [ -r "$lib" ] && { . "$lib"; break; }
        done
    fi
    command -v resolve_embed_pair >/dev/null 2>&1 || {
        TILLANDSIAS_EMBED_ENDPOINT_VERDICT="skip:embed-pair:resolver-missing"
        TILLANDSIAS_EMBED_REMEDY="this-image-lib-embed-endpoint.sh-predates-resolve_embed_pair-2749-mune:update-the-forge-image-or-set-TILLANDSIAS_EMBED_ENDPOINT"
        return 1
    }
    want="$(embed_index_model "$dir" 2>/dev/null)" || want=""
    want="${want:--}"
    if [ -r "$FP_EMBED_CACHE" ] && IFS=' ' read -r kind ts cwant ep model < "$FP_EMBED_CACHE" \
        && [ "$cwant" = "$want" ]; then
        case "$kind:$ts" in
            ok:*) export TILLANDSIAS_EMBED_ENDPOINT="$ep" TILLANDSIAS_EMBED_MODEL="$model"; return 0 ;;
            fail:*[!0-9]* | fail:) ;;
            fail:*)
                if [ $((now - ts)) -lt "${FP_EMBED_REPROBE_SECS:-30}" ]; then
                    TILLANDSIAS_EMBED_ENDPOINT_VERDICT="$ep"
                    return 1
                fi
                ;;
        esac
    fi
    if resolve_embed_pair "$dir" >/dev/null 2>&1; then
        printf 'ok %s %s %s %s\n' "$now" "$want" "$TILLANDSIAS_EMBED_ENDPOINT" "$TILLANDSIAS_EMBED_MODEL" > "$FP_EMBED_CACHE" 2>/dev/null || true
        return 0
    fi
    printf 'fail %s %s %s\n' "$now" "$want" "${TILLANDSIAS_EMBED_ENDPOINT_VERDICT:-none}" > "$FP_EMBED_CACHE" 2>/dev/null || true
    return 1
}

# experts_retrieve_envelope <question> — ORDER 2768-kxhz (yoga's forge repro).
# The binary reads TILLANDSIAS_EMBED_ENDPOINT and nothing else, so this server
# used to exec it bare and answer "unsupported: no embedding endpoint" in every
# forge whose env did not already carry the endpoint (the stock one), while the
# same call with the endpoint set retrieved at 0.733. The pair always comes
# from mcp_embed_pair -> lib-embed-endpoint.sh
# resolve_embed_pair, the one resolver expert-serve and expert_capability use
# (2749-mune), and is exported for the exec. A pair that cannot be resolved is
# refused with the RESOLVER's verdict and remedy, never a bare "unsupported".
# Run it in $(...): the exports stay in that subshell.
# 2778-zczq: the lane tag on every Experts HTTP call this server makes (spec_answer's
# curl); experts_retrieve's embed goes through tillandsias-plan, which sends the same
# header (pipeline::EXPERT_LANE_HEADER).
FP_EXPERT_LANE_HEADER="X-Tillandsias-Lane: expert"

# ORDER 2812-hm9s: spec_index_not_ready <root> <question>. While
# scripts/spec-index-ensure.sh is building (it writes <root>/.build.progress as
# "<done> <todo> <chunks> <started-epoch>" under <root>/.build.lock), print the typed not-ready
# JSON and return 0; otherwise print nothing and return 1. A stale progress file
# never blocks: no lock dir, a lock and progress both untouched for longer than
# TILLANDSIAS_SPEC_INDEX_STALE_S (2995-u4dq), or a dead lock pid with progress no
# newer than the published `current`, is a killed builder's leftover. Same rule as
# tillandsias_plan::spec_index::build_in_progress.
spec_index_not_ready() {
    local root="$1" question="${2:-}" done todo _chunks started _rest pid live=0 token written retry="" beat
    [ -n "$root" ] && [ -r "$root/.build.progress" ] || return 1
    read -r done todo _chunks started _rest < "$root/.build.progress" 2>/dev/null || return 1
    case "$done:$todo" in *[!0-9:]* | :* | *:) return 1 ;; esac
    [ -d "$root/.build.lock" ] || return 1
    beat="$root/.build.lock/pid"
    [ -e "$beat" ] || beat="$root/.build.lock"
    [ "$root/.build.progress" -nt "$beat" ] && beat="$root/.build.progress"
    beat="$(date -r "$beat" +%s 2>/dev/null)" || beat=""
    case "$beat" in
        '' | *[!0-9]*) ;;
        *) [ $(( $(date +%s) - beat )) -gt "${TILLANDSIAS_SPEC_INDEX_STALE_S:-900}" ] && return 1 ;;
    esac
    if [ ! -f "$root/.build.lock/pid" ]; then
        live=1
    else
        pid="$(tr -d '[:space:]' < "$root/.build.lock/pid" 2>/dev/null)"
        case "$pid" in
            '' | *[!0-9]*) live=0 ;;
            *) if [ -d /proc/self ]; then [ -d "/proc/$pid" ] && live=1; else live=1; fi ;;
        esac
    fi
    if [ "$live" != 1 ]; then
        # Another pid namespace may hold the builder: trust the progress only
        # while it is newer than the published index.
        [ -e "$root/current" ] && ! [ "$root/.build.progress" -nt "$root/current" ] && return 1
    fi
    # retry_after_s = (todo - done) / rate, rate = done / (progress mtime -
    # started-at, the 4th field). Omitted when no rate is measured yet.
    case "$started" in
        '' | *[!0-9]*) ;;
        *)
            written="$(date -r "$root/.build.progress" +%s 2>/dev/null)" || written=""
            case "$written" in
                '' | *[!0-9]*) ;;
                *) if [ "$done" -gt 0 ] && [ "$written" -gt "$started" ]; then
                       retry=$(( ( (todo > done ? todo - done : 0) * (written - started) + done - 1 ) / done ))
                   fi ;;
            esac ;;
    esac
    token="not-ready:spec-index:building:${done}/${todo}"
    jq -cn --arg t "$token" --arg q "$question" --argjson d "$done" --argjson n "$todo" --arg r "$retry" \
        '{confidence: "not-ready", answer: $t, not_ready: $t, done: $d, todo: $n,
          query: $q, citations: [], results: []}
         + (if $r == "" then {} else {retry_after_s: ($r | tonumber)} end)'
    return 0
}

experts_retrieve_envelope() {
    local question="$1" sidx
    # ORDER 2886-v3eh: mode / max_results / expand, validated here so a bad
    # value is a typed refusal, never a word appended to the question.
    local mode="${2:-}" max_results="${3:-}" expand="${4:-}"
    local -a shape=()
    case "$mode" in
        ""|survey|exact) ;;
        *) unsupported_envelope "mode must be exact or survey (got ${mode})"; return 0 ;;
    esac
    case "$expand" in
        ""|section|chunk) ;;
        *) unsupported_envelope "expand must be section or chunk (got ${expand})"; return 0 ;;
    esac
    if [ -n "$max_results" ] && ! [[ "$max_results" =~ ^[1-8]$ ]]; then
        unsupported_envelope "max_results must be 1..8 (got ${max_results})"
        return 0
    fi
    [ -n "$mode" ] && shape+=(--mode "$mode")
    [ -n "$max_results" ] && shape+=(--max-results "$max_results")
    [ -n "$expand" ] && shape+=(--expand "$expand")
    if [ -n "$PLAN_BIN" ] && [ -z "$question" ]; then
        unsupported_envelope "no question was supplied"
        return 0
    fi
    if [ -n "$question" ] && spec_index_not_ready "$(sed -n 1p <<< "$(_tillandsias_spec_index_paths)")" "$question"; then
        return 0
    fi
    if [ -z "$PLAN_BIN" ]; then
        unsupported_envelope "no tillandsias-plan binary resolved — why: experts_retrieve runs tillandsias-plan experts-retrieve; remedy: cargo build --release -p tillandsias-plan && install -m0755 target/release/tillandsias-plan ${PLAN_BIN_CANONICAL}, then call again (this server re-resolves the binary per call) — experts state: $(experts_state_line)"
        return 0
    fi
    if [ "${#shape[@]}" -gt 0 ] && [ -n "$(capability_gap "experts-retrieve-exact")" ]; then
        unsupported_envelope "this tillandsias-plan (${PLAN_BIN}) predates mode/max_results/expand (2886-v3eh) — remedy: install a current one (cargo build --release -p tillandsias-plan && install -m0755 target/release/tillandsias-plan ${PLAN_BIN_CANONICAL}), or call again without mode, max_results and expand for a survey answer — experts state: $(experts_state_line)"
        return 0
    fi
    if [ -n "$(capability_gap "experts-retrieve")" ]; then
        unsupported_envelope "this tillandsias-plan (${PLAN_BIN}) predates experts-retrieve (2677-iicq) — why: the binary this server resolved cannot serve the subcommand; remedy: install a current one (cargo build --release -p tillandsias-plan && install -m0755 target/release/tillandsias-plan ${PLAN_BIN_CANONICAL}) and call again, since this server re-resolves the binary on every call; if it still answers this, restart the MCP server (or the agent session) — experts state: $(experts_state_line)"
        return 0
    fi
    # ORDER 2998-gz4j: always pair, as spec_answer does. A forge's launch exports
    # an endpoint, so pairing only when it was unset sent the index's Lemonade
    # model to ollama (404). An endpoint that lists the model is still used first.
    sidx="$(sed -n 2p <<< "$(_tillandsias_spec_index_paths)")"
    if ! mcp_embed_pair "$sidx"; then
        unsupported_envelope "no embedding pair for the index model $(embed_index_model "$sidx" 2>/dev/null || printf 'backend-default') — why: ${TILLANDSIAS_EMBED_ENDPOINT_VERDICT:-unreachable:embed-pair:none} (lib-embed-endpoint.sh resolve_embed_pair); remedy: ${TILLANDSIAS_EMBED_REMEDY:-start-the-inference-service-or-set-TILLANDSIAS_EMBED_ENDPOINT} — experts state: $(experts_state_line)"
        return 0
    fi
    "$PLAN_BIN" experts-retrieve --root "${TILLANDSIAS_REPO_ROOT:-.}" ${shape[@]+"${shape[@]}"} -- "$question" 2>/dev/null \
        || unsupported_envelope "tillandsias-plan experts-retrieve exited non-zero — why: the binary failed after the embed pair resolved (${TILLANDSIAS_EMBED_ENDPOINT:-?} ${TILLANDSIAS_EMBED_MODEL:-?}); remedy: run tillandsias-plan experts-retrieve -- <question> by hand and fix what it prints — experts state: $(experts_state_line)"
    return 0
}

# mathlib_search_envelope <query> <mode> <k> <goal> — ORDER 3073-mlsr. The
# project's lean-search service (lemma-finder, 127.0.0.1:7701, with its
# lean-finder layer fused into hybrid) through tillandsias-plan mathlib-search,
# which prints one judged JSON object on every path. No embed pair: the service
# embeds the query itself.
mathlib_search_envelope() {
    local query="$1" mode="${2:-}" k="${3:-}" goal="${4:-}"
    local -a shape=()
    case "$mode" in
        ""|hybrid|name|vector|text) ;;
        *) unsupported_envelope "mode must be hybrid, name, vector or text (got ${mode})"; return 0 ;;
    esac
    if [ -n "$k" ] && ! [[ "$k" =~ ^[0-9]+$ && "$k" -ge 1 && "$k" -le 100 ]]; then
        unsupported_envelope "k must be 1..100 (got ${k})"
        return 0
    fi
    if [ -z "$query" ] && [ -z "$goal" ]; then
        unsupported_envelope "no query or goal was supplied"
        return 0
    fi
    if [ -z "$PLAN_BIN" ]; then
        unsupported_envelope "no tillandsias-plan binary resolved — why: mathlib_search runs tillandsias-plan mathlib-search; remedy: cargo build --release -p tillandsias-plan && install -m0755 target/release/tillandsias-plan ${PLAN_BIN_CANONICAL}, then call again"
        return 0
    fi
    if [ -n "$(capability_gap "mathlib-search")" ]; then
        unsupported_envelope "this tillandsias-plan (${PLAN_BIN}) predates mathlib-search — remedy: install a current one (cargo build --release -p tillandsias-plan && install -m0755 target/release/tillandsias-plan ${PLAN_BIN_CANONICAL}) and call again; meanwhile lean_local_search finds a lemma by name"
        return 0
    fi
    [ -n "$mode" ] && shape+=(--mode "$mode")
    [ -n "$k" ] && shape+=(--k "$k")
    [ -n "$goal" ] && shape+=(--goal "$goal")
    "$PLAN_BIN" mathlib-search --root "${TILLANDSIAS_REPO_ROOT:-.}" ${shape[@]+"${shape[@]}"} -- "$query" 2>/dev/null \
        || unsupported_envelope "tillandsias-plan mathlib-search exited non-zero — remedy: run tillandsias-plan mathlib-search -- <query> by hand and fix what it prints"
    return 0
}

# ORDER 2693-masq: the shell fallback embeds the query with the same prefix
# as spec_index::query_prefix_for — Qwen3-Embedding takes its instruction,
# a nomic index built with a document prefix takes `search_query: `, anything
# else is bare. Keyed on the index's model, never on the host.
_fp_query_prefix() {
    local m="${1:-}"
    case "${m,,}" in
        *qwen3-embedding*)
            printf 'Instruct: Given a question about this project, retrieve the relevant spec, code or documentation passage\nQuery: ' ;;
        *)
            local p=""
            { read -r p < "${SPEC_INDEX_DIR:-/nonexistent}/.prefix"; } 2>/dev/null || true
            [ -z "$p" ] || printf 'search_query: '
            ;;
    esac
    return 0
}

spec_answer_envelope() {
    SPEC_INDEX_ROOT="$(_tillandsias_spec_index_paths | sed -n 1p)"
    SPEC_INDEX_DIR="$(_tillandsias_spec_index_paths | sed -n 2p)"
    local question="$1"
    # ORDER 2812-hm9s: a build in progress is a typed not-ready, decided
    # before the embed pair (whose refusal would read as "unsupported").
    if [ -n "$question" ] && spec_index_not_ready "$SPEC_INDEX_ROOT" "$question"; then
        return 0
    fi
    [ -n "$PLAN_BIN" ] || PLAN_BIN="$(resolve_plan_bin)"
    local embed_ep embed_model pair_refusal=""
    # ORDER 2749-mune: endpoint and model as ONE decision. On failure nothing
    # is handed over: an endpoint that does not list the model would only 404.
    if mcp_embed_pair "$SPEC_INDEX_DIR"; then
        embed_ep="$TILLANDSIAS_EMBED_ENDPOINT"
        embed_model="$TILLANDSIAS_EMBED_MODEL"
    else
        unset TILLANDSIAS_EMBED_ENDPOINT
        embed_ep=""
        embed_model="$(embed_index_model "$SPEC_INDEX_DIR" 2>/dev/null)" || embed_model=""
        if [ -n "$embed_model" ]; then export TILLANDSIAS_EMBED_MODEL="$embed_model"; else unset TILLANDSIAS_EMBED_MODEL; fi
        case "${TILLANDSIAS_EMBED_ENDPOINT_VERDICT:-}" in
            model-not-served:*)
                pair_refusal="no reachable embedding endpoint serves the index's model ${embed_model:-?} (${TILLANDSIAS_EMBED_ENDPOINT_VERDICT}) — why: a query embedded by another model, or sent to a backend without it, cannot retrieve; remedy: load ${embed_model:-the index model} on the inference service, or rebuild the spec index with a model it serves" ;;
        esac
    fi
    local synth_ep="${TILLANDSIAS_SPEC_EXPERT_ENDPOINT:-$embed_ep}"
    local synth_model="${TILLANDSIAS_SPEC_EXPERT_MODEL:-}"
    if [ -z "$question" ]; then
        unsupported_envelope "no question was supplied"
        return 0
    fi
    if [ -n "$pair_refusal" ]; then
        unsupported_envelope "$pair_refusal"
        return 0
    fi
    if [ -z "$PLAN_BIN" ]; then
        unsupported_envelope "the spec expert needs the tillandsias-plan binary (spec-retrieve/spec-envelope) — experts state: $(experts_state_line)"
        return 0
    fi
    # ORDER 1823-4kwh. ONE expert client: a binary that reports `ask` answers
    # through the same run_grounded as expert-serve, so the context pack, the
    # num_ctx budget on /api/chat, the margin + lexical refusal and the model
    # choice are decided once. The shell chain below is the fallback for a
    # staged binary that predates `ask`; it is not where fixes go.
    if [ -z "$(capability_gap "ask")" ]; then
        # The spec expert's own model override wins; unset leaves the
        # pipeline's TILLANDSIAS_INFERENCE_MODEL default in charge.
        # ORDER 2763-q2jq: stderr is CAPTURED, not discarded. A failing `ask`
        # used to surface as "exited non-zero — experts state: degraded(...)",
        # which blamed the experts state for whatever the binary had said
        # (live: "read plan/index.yaml" in a project with no plan/).
        local ask_err ask_out ask_rc=0
        ask_err="$(mktemp "${TMPDIR:-/tmp}/forge-plan-ask.XXXXXX")" || ask_err=/dev/null
        if [ -n "${TILLANDSIAS_SPEC_EXPERT_MODEL:-}" ]; then
            ask_out="$(TILLANDSIAS_INFERENCE_MODEL="$TILLANDSIAS_SPEC_EXPERT_MODEL" \
                "$PLAN_BIN" ask --root "${TILLANDSIAS_REPO_ROOT:-.}" -- "$question" 2>"$ask_err")" || ask_rc=$?
        else
            ask_out="$("$PLAN_BIN" ask --root "${TILLANDSIAS_REPO_ROOT:-.}" -- "$question" 2>"$ask_err")" || ask_rc=$?
        fi
        if [ "$ask_rc" -eq 0 ] && [ -n "$ask_out" ]; then
            printf '%s\n' "$ask_out"
        else
            local ask_msg=""
            [ "$ask_err" = /dev/null ] || ask_msg="$(grep -v '^warning:' "$ask_err" | tail -n 3 | tr '\n' ' ')"
            unsupported_envelope "tillandsias-plan ask exited $ask_rc: ${ask_msg:-no stderr} — why: the spec expert binary failed before answering, so this is that error, not a missing index; remedy: fix what the error names (a stale binary: rebuild tillandsias-plan; then experts_retrieve still answers from the index) — experts state: $(experts_state_line)"
        fi
        [ "$ask_err" = /dev/null ] || rm -f "$ask_err"
        return 0
    fi
    # ORDER 569. spec-retrieve/spec-envelope arrived with order 547; anything
    # older cannot serve them. Refuse before spending an embedding round-trip on
    # a binary that will answer with usage.
    local gap
    gap="$(capability_gap "spec-retrieve")"
    [ -n "$gap" ] || gap="$(capability_gap "spec-envelope")"
    if [ -n "$gap" ]; then
        unsupported_envelope "the spec expert cannot answer — ${gap}"
        return 0
    fi
    if [ ! -s "$SPEC_INDEX_DIR/chunks.jsonl" ] || [ ! -s "$SPEC_INDEX_DIR/vectors.jsonl" ]; then
        # Order 799-j4xd. Two things this refusal got wrong, both measured.
        #
        # (1) It RECITED the build as prose — chunk, then embed each chunk via
        #     /embeddings into vectors.jsonl. A real producer exists now
        #     (scripts/spec-index-ensure.sh, orders 552 / 760-hzi4). Reciting an
        #     algorithm instead of naming a command is precisely how the
        #     embedding step stayed unimplemented on EVERY host for weeks: 552
        #     found it "existed on no host in any language -- only as English
        #     prose inside forge-plan.sh's refusal string". This string.
        #
        # (2) When FORGE_SPEC_INDEX_DIR points somewhere unreachable here,
        #     "build it at <path>" is impossible advice that reads as a merely
        #     missing index. Observed on macuahuitl 2026-08-17: a LINUX session
        #     answered with /mnt/c/Users/.../target/spec-index, inherited from a
        #     tracked config that 2b1f8d188 had already fixed — a fix in a file
        #     does not reach a process that already read it. The env override is
        #     invisible in the message, so the reader debugs the index.
        #
        # (3) Order 801-a2by. The durable root and the served ENTRY are now two
        #     different things, and only naming the entry hides the interesting
        #     half. "Nothing is published in the root yet" and "the pointer names
        #     an entry that is not there" are different faults with different
        #     fixes, so the refusal reports the root as well as the directory.
        local _si_note=""
        if [ -n "${FORGE_SPEC_INDEX_DIR:-}" ] && [ ! -d "$(dirname "$SPEC_INDEX_DIR")" ]; then
            _si_note=" NOTE: that location came from FORGE_SPEC_INDEX_DIR in this process's environment and its parent does not exist on this host, so the override is stale rather than the index missing. Unset it (or restart the server) to use the durable root ${SPEC_INDEX_ROOT}."
        elif [ ! -d "$SPEC_INDEX_ROOT" ]; then
            _si_note=" NOTE: the durable index root ${SPEC_INDEX_ROOT} does not exist on this host, so nothing has ever been published — this is a cold tier, not a lost index."
        elif [ ! -s "$SPEC_INDEX_ROOT/current" ]; then
            _si_note=" NOTE: the durable index root ${SPEC_INDEX_ROOT} exists but publishes no 'current' pointer, so no entry has finished building there yet."
        fi
        # 2889-t2mk: the remedy names the step for THIS kind of host (the same
        # text as spec_index::no_index_remedy in the binary).
        local _si_remedy="remedy: on a development host run scripts/dev-host-experts.sh --enable && scripts/spec-index-ensure.sh (the first declares this host a dev environment so the index is built and refreshed; the second builds it now)"
        [ "${TILLANDSIAS_HOST_KIND:-}" = "forge" ] && _si_remedy="remedy: relaunch the forge (the launcher builds and publishes the spec index; on a cold host the first build takes minutes and answers not-ready: meanwhile), or run scripts/spec-index-ensure.sh inside it"
        unsupported_envelope "the spec RAG index is not built at ${SPEC_INDEX_DIR} (need chunks.jsonl + vectors.jsonl; durable root ${SPEC_INDEX_ROOT}; orders 552, 760-hzi4, 801-a2by) — ${_si_remedy}.${_si_note}"
        return 0
    fi
    if [ -z "$embed_ep" ]; then
        # ORDER 718-ja7g: the refusal carries the SHARED probe's advice instead
        # of this server's own sentence. Both MCP servers now answer "which
        # tier is live" from tillandsias-plan experts-probe, so a reader cannot
        # get two different diagnoses of one host depending on which tool they
        # happened to call.
        _fp_experts_advice
        unsupported_envelope "no embedding endpoint — set TILLANDSIAS_EMBED_ENDPOINT to a /v1 base that serves ${embed_model}. ${FP_EXPERTS_ADVICE}"
        return 0
    fi
    local work qv top synth env
    work="$(mktemp -d "${TMPDIR:-/tmp}/spec-answer.XXXXXX")"
    qv="$work/query-vec.json"; top="$work/top.json"; synth="$work/synth.txt"; env="$work/env.json"
    # 1) embed the query (fail-soft)
    # 2778-zczq (FORGE-ROUTER-7): every Experts call carries lane=expert, so the
    # one Local Router serves it on the Experts lane; untagged means main.
    if ! curl -fsS "$embed_ep/embeddings" -H 'Content-Type: application/json' -H "$FP_EXPERT_LANE_HEADER" \
        -d "$(jq -nc --arg m "$embed_model" --arg q "$(_fp_query_prefix "$embed_model")$question" '{model:$m, input:$q}')" 2>/dev/null \
        | jq -c '.data[0].embedding' > "$qv" 2>/dev/null || [ ! -s "$qv" ]; then
        rm -rf "$work"
        # NAME THE /v1-VS-ROOT DISTINCTION (the macbook's finding, 718-ja7g).
        # A live Ollama at its ROOT url is the single most common shape of this
        # failure: /api/tags answers, so every other probe on the host says
        # READY, while /embeddings 404s because the OpenAI-compatible surface
        # lives under /v1. Saying only "did not answer" sends the reader to
        # look at a server that is working.
        _fp_experts_advice
        unsupported_envelope "the embedding endpoint ${embed_ep} did not answer for model ${embed_model} — the spec expert cannot retrieve. ${FP_EXPERTS_ADVICE}"
        return 0
    fi
    # 2) retrieve (network-free)
    if ! "$PLAN_BIN" spec-retrieve --index-dir "$SPEC_INDEX_DIR" --query-vec "$qv" --k 6 > "$top" 2>/dev/null || [ ! -s "$top" ]; then
        rm -rf "$work"
        unsupported_envelope "spec-retrieve produced no candidates from ${SPEC_INDEX_DIR}"
        return 0
    fi
    # 2b) coverage floors (orders 821-73es / 920-pxg6). Cosine top-k ALWAYS
    #     returns k chunks, so without a floor an out-of-corpus question
    #     dresses six real-but-irrelevant citations as a confident answer —
    #     measured on yoga 2026-08-18 (sourdough -> confidence=retrieved,
    #     citations=6) and again on darwin 2026-08-29. `spec-floor` applies
    #     the SAME dual floors the grounded pipeline uses
    #     (TILLANDSIAS_RETRIEVE_REFUSAL_FLOOR gates the BEST score,
    #     TILLANDSIAS_RETRIEVE_MIN_SCORE each chunk), and they stop the FAR
    #     band only: measured near-misses overlap the in-corpus band
    #     (824-6qxh, relabelled n=561: overlap 0.2058, thresholds refuted on
    #     five axes), so near-miss refusal belongs to the 853-6gz3 validation
    #     layer, not to a bigger number here. FAIL-OPEN when the staged
    #     binary predates spec-floor: unfloored answering is the pre-floor
    #     behavior, and refusing every question over version skew would be
    #     the worse lie.
    if [ -z "$(capability_gap "spec-floor")" ]; then
        local floored floor_verdict
        floored="$work/floored.json"
        # --query arms the lexical-overlap rule (1820-m2kq); a binary from
        # before that flag gets the score-only floor rather than none.
        if { "$PLAN_BIN" spec-floor --chunks-json "$top" --query "$question" > "$floored" 2>/dev/null \
             || "$PLAN_BIN" spec-floor --chunks-json "$top" > "$floored" 2>/dev/null; } && [ -s "$floored" ]; then
            floor_verdict="$(jq -r 'if type == "object" then .refused // empty else "kept" end' "$floored" 2>/dev/null)"
            if [ "$floor_verdict" = "out-of-coverage" ]; then
                local floor_reason
                floor_reason="$(jq -r '.reason // "retrieval scored below the coverage floor"' "$floored" 2>/dev/null)"
                rm -rf "$work"
                unsupported_envelope "$floor_reason"
                return 0
            fi
            if [ "$floor_verdict" = "kept" ] && [ "$(jq -r 'length' "$floored" 2>/dev/null)" -gt 0 ] 2>/dev/null; then
                mv "$floored" "$top"
            fi
        fi
    fi
    # 3) synthesize over the cited spans; instruct the model to echo the keys so
    #    the citations survive verify(). Fail-soft to a retrieval-only answer.
    local ctx keys sys payload ok=0
    ctx="$(jq -r '.[] | "=== \(.key) (\(.path)) ===\n\(.text)\n"' "$top")"
    keys="$(jq -r '.[].key' "$top" | paste -sd '; ')"
    sys="You are the Tillandsias spec expert. Answer the question using ONLY the retrieved spec sections below. Be concise. Then on a FINAL line write 'Sources:' followed by the exact section names you used, comma-separated, copied verbatim from: ${keys}.

${ctx}"
    if [ -n "$synth_ep" ]; then
        payload="$(jq -nc --arg m "$synth_model" --arg s "$sys" --arg u "$question" \
            '{messages:[{role:"system",content:$s},{role:"user",content:$u}], max_tokens:320, temperature:0.2} + (if $m=="" then {} else {model:$m} end)')"
        if curl -fsS "$synth_ep/chat/completions" -H 'Content-Type: application/json' -H "$FP_EXPERT_LANE_HEADER" -d "$payload" 2>/dev/null \
            | jq -r '.choices[0].message.content // empty' > "$synth" 2>/dev/null && [ -s "$synth" ]; then
            ok=1
        fi
    fi
    # cited retrieval-only digest: keys present by construction, so it always
    # verifies with ZERO model tokens — the fail-soft floor.
    retrieval_only() {
        jq -r '.[] | "- \(.key) [\(.path):\(.line_start)-\(.line_end)]"' "$top" > "$synth"
        { echo; echo "Sources: $keys"; } >> "$synth"
    }
    [ "$ok" = 1 ] || retrieval_only
    # ORDER 801-g9nn — THE FRAME THIS ANSWER WAS READ IN, not the frame this
    # process is standing in. The durable index is content-addressed and SHARED:
    # a warm entry mounted read-only into this forge was very likely built by a
    # different harness at a different commit (801-a2by). Stamping our own HEAD
    # onto spans we did not read here would be a confident lie, so the commit
    # comes from the entry itself and the flag is simply omitted when an older,
    # frameless entry is being served.
    _sa_frame=()
    if [ -s "$SPEC_INDEX_DIR/.commit" ]; then
        _sa_commit="$(tr -d '[:space:]' < "$SPEC_INDEX_DIR/.commit" 2>/dev/null)"
        case "$_sa_commit" in
            *[!0-9a-fA-F]* | '') : ;;
            *) _sa_frame=(--corpus-commit "$_sa_commit") ;;
        esac
    fi
    # 4) build a VERIFIED envelope (keeps only citations the answer used). If the
    #    synthesized prose grounded in NO key (small model paraphrased away the
    #    section names), the envelope comes back unsupported — fall back to the
    #    cited digest so good retrieval still yields a verifiable cited answer,
    #    rather than refusing a question we actually found spec sections for.
    "$PLAN_BIN" spec-envelope --chunks-json "$top" --answer-file "$synth" --root "${TILLANDSIAS_REPO_ROOT:-.}" "${_sa_frame[@]+"${_sa_frame[@]}"}" > "$env" 2>/dev/null || true
    if [ "$ok" = 1 ] && { [ ! -s "$env" ] || [ "$(jq -r '.confidence // "unsupported"' "$env" 2>/dev/null)" = "unsupported" ]; }; then
        retrieval_only
        "$PLAN_BIN" spec-envelope --chunks-json "$top" --answer-file "$synth" --root "${TILLANDSIAS_REPO_ROOT:-.}" "${_sa_frame[@]+"${_sa_frame[@]}"}" > "$env" 2>/dev/null || true
    fi
    if [ -s "$env" ]; then
        cat "$env"
    else
        unsupported_envelope "spec-envelope could not build a verifiable answer from the retrieved chunks"
    fi
    rm -rf "$work"
}

# ORDER 569. The agent-facing answer to "what can I use now / what would a
# relaunch give me / am I blocked", as a tool rather than a file an agent has to
# know to read. Plain text on purpose: it is the pinned machine line plus its
# one-sentence action, so it is greppable by a script and readable by a model.
expert_capability_report() {
    expert_capability_refresh
    printf '%s\n' "${TILLANDSIAS_EXPERT_CAPABILITY_LINE:-expert_capability: now=none after_relaunch=none skew=none blocked_capabilities=- lost_on_relaunch=- probe=helper-missing}"
    printf 'experts state: %s\n' "$(experts_state_line)"
    # ORDER 823-u3k9. The one fact only the RUNNING process can supply. A caller
    # that compares this against the id of the file on disk can distinguish "the
    # server is current" from "the server predates a fix that already landed" —
    # a distinction no probe that spawns its own instance can ever make.
    printf 'server_build: forge-plan=%s source=%s\n' \
        "${MCP_SERVER_BUILD_ID:-unknown}" "${MCP_SERVER_SOURCE:--}"
    tillandsias_expert_capability_advice "${TILLANDSIAS_EXPERT_CAP_SKEW:-none}" 2>/dev/null || \
        printf 'The capability probe helper is not present, so the fields above are placeholders — treat expert capability as UNVERIFIED.\n'
    return 0
}

# ── ORDER 1506-ssb5: msg_send / msg_recv / msg_list / msg_status ───────────
#
# Every msg tool wraps `tillandsias-plan msg <verb>` behind the SAME capability
# probe every other tool uses. `msg` is ONE capability token in
# capabilities.txt covering every verb, so a single `capability_gap "msg"`
# check gates all four tools — an old binary answers the degraded envelope,
# never a fake success.
#
# THE DEGRADED PATH IS THE JSON ENVELOPE, deliberately unlike plan_query's
# plain-text "ERROR: ...": operator rulings 2026-09-29 amended this packet's
# exit criteria to require "every msg tool answers the degraded envelope with
# confidence=unsupported" — the same {answer, citations, freshness,
# confidence} shape plan_answer's degraded path uses (`unsupported_envelope`),
# so a caller that already knows to read `.confidence` handles a stale-binary
# msg_send exactly like a stale-binary plan_answer. The ANSWERED path is left
# alone: it is the CLI's own plain-text grammar (`ok:msg:queued:<id>`,
# `pending`, `acked:<host>/<lane>@<ts>` …), because msg_send / msg_status name
# that grammar directly in their exit criteria.
#
# NO msg_ack TOOL EXISTS AND NONE IS ADDED HERE. The ack is written by the
# infrastructure (the mover or the receiving mailbox daemon) after fsync,
# never by an agent or a verb — `tillandsias-plan msg ack` is itself refused
# as an unknown verb (msg_store.rs). Read the ack with msg_status.
#
# A message BODY travels on STDIN, never argv: msg_send_tool takes it as a
# shell variable (built from the JSON-RPC arguments, never re-typed into the
# tillandsias-plan argv) and PIPES it, so it can never appear in `ps` or shell
# history the way a `--body`/`-m` flag would (msg_store.rs refuses those
# flags outright for the same reason).
#
# The lazy re-resolve lives in msg_resolve, called in the CALLER's shell, never
# inside msg_capability_gap: the callers capture the gap as "$(...)", a
# subshell, so a path resolved there died with it. A server started while the
# experts were still building resolved the binary for the gap check only, then
# exec'd an empty "$PLAN_BIN" ("line 1207: : command not found") on every msg
# call for the rest of the session (1746-4q34).
msg_resolve() {
    [ -n "$PLAN_BIN" ] || PLAN_BIN="$(resolve_plan_bin)"
    [ -n "$PLAN_INDEX" ] || PLAN_INDEX="$(resolve_plan_index)"
}

msg_capability_gap() {
    if [ -z "$PLAN_BIN" ]; then
        printf 'the msg tools need tillandsias-plan — experts state: %s' "$(experts_state_line)"
        return 0
    fi
    capability_gap "msg"
}

# msg_query <verb> [args...] — recv | list | status. Reads no stdin (msg_send
# is the only verb that consumes a body, and it has its own function below).
msg_query() {
    local verb="$1"
    shift
    local gap
    msg_resolve
    gap="$(msg_capability_gap)"
    if [ -n "$gap" ]; then
        unsupported_envelope "$gap"
        return 0
    fi
    # `|| true`: an assignment from a failing substitution exits the WHOLE
    # server under `set -e` (`out=$(cmd)` where cmd's exit status is nonzero is
    # the assignment's own exit status) — every refusal below status=1/2 and
    # this is the one guard that keeps a refused msg_status from taking the
    # transport down with it, exactly like plan_query's own `|| true`.
    if [ -n "$PLAN_INDEX" ]; then
        "$PLAN_BIN" --index "$PLAN_INDEX" msg "$verb" "$@" </dev/null 2>&1 || true
    else
        "$PLAN_BIN" msg "$verb" "$@" </dev/null 2>&1 || true
    fi
}

# msg_send_tool <body> [args...] — the body is piped to the CLI's stdin.
msg_send_tool() {
    local body="$1"
    shift
    local gap
    msg_resolve
    gap="$(msg_capability_gap)"
    if [ -n "$gap" ]; then
        unsupported_envelope "$gap"
        return 0
    fi
    if [ -n "$PLAN_INDEX" ]; then
        printf '%s' "$body" | "$PLAN_BIN" --index "$PLAN_INDEX" msg send "$@" 2>&1 || true
    else
        printf '%s' "$body" | "$PLAN_BIN" msg send "$@" 2>&1 || true
    fi
}

# ── JSON-RPC FRAMING (order 569) ────────────────────────────────────────────
#
# Every frame below is BUILT BY jq, never by string concatenation.
#
# THE FAILURES THIS CLOSES. The old framing pasted `$id` and `$method` straight
# into a JSON string literal and emitted the frame with `echo`:
#
#   * `"id":"'"$id"'"` re-typed every id as a STRING. Real MCP clients send
#     numeric ids, and JSON-RPC 2.0 requires the response id to equal the
#     request id — a client correlating on type sees a reply to a request it
#     never made. --argjson preserves the id VERBATIM, type included.
#   * an id or method containing a quote or backslash produced a frame that is
#     not JSON at all. jq escapes both, so no input can break the envelope.
#   * `echo` is not a portable byte pipe: a payload of exactly `-n`/`-e` is
#     eaten as an option, and under any shell whose echo interprets escapes
#     (dash, bash with xpg_echo) the binary's strictly-valid `\n`/`\t` become
#     RAW control bytes inside the JSON string — which a strict parser rejects.
#     That is the defect the order-557 validation reproduced: the same frame was
#     refused by a strict JSON parser and accepted by a lenient one.
#     `printf '%s\n'` cannot do either.
#
# If this is replaced by string concatenation again, the wire format becomes
# shell-dependent and a strict MCP client starts dropping frames it cannot
# parse — with no error anywhere in this server.
# 2694-wkz5: ONE writer at a time on stdout. The background resources/subscribe
# relay writes here too, and a frame over PIPE_BUF (4096) is not one atomic
# write, so every complete frame is written under an exclusive lock.
FORGE_PLAN_STDOUT_LOCK="${TMPDIR:-/tmp}/forge-plan-stdout.$$.lock"
emit_frame() {
    if command -v flock >/dev/null 2>&1; then
        { flock 9; printf '%s\n' "$1"; } 9>>"$FORGE_PLAN_STDOUT_LOCK"
    else
        until mkdir "$FORGE_PLAN_STDOUT_LOCK.d" 2>/dev/null; do sleep 0.01; done
        printf '%s\n' "$1"; rmdir "$FORGE_PLAN_STDOUT_LOCK.d"
    fi
}

rpc_result_text() {
    _rr_id="$1"
    _rr_text="$2"
    # THE ANSWER GOES IN ON STDIN, NOT IN ARGV. Order 865-b3xf.
    #
    # This was `--arg text "$_rr_text"`, and $_rr_text is the EXPERT'S WHOLE
    # ANSWER — the one value here that grows with the corpus rather than with
    # the request. Past the kernel's argv limit, execve returns E2BIG and the
    # frame is never built:
    #
    #   images/default/config-overlay/mcp/forge-plan.sh: line 953:
    #   /usr/bin/jq: Argument list too long
    #
    # Reproduced at 300 KB on macuahuitl (rc=126). What makes it worse than a
    # size limit is WHERE it lands: the server has already done the work and
    # fails while framing the reply, so the client sees no result and no error
    # it can attribute — and the message names jq, which is the last honest
    # component in the chain. The bigger and more useful the answer, the more
    # certainly it is lost. litmus:expert-capability-skew-honesty caught it.
    #
    # `-Rs` slurps the whole payload from STDIN as one string, with no argv
    # involvement -- which is the property this line exists for, and it is
    # preserved. Verified byte-identical to the old form on small payloads
    # containing quotes and embedded newlines; `printf '%s'` (no trailing
    # newline) is what keeps them equal.
    #
    # ORDER 1186-w3ph. THIS WAS `--rawfile text /dev/stdin` AND THAT IS NOT
    # PORTABLE. On MSYS (Git Bash), jq resolves /dev/stdin through its
    # /proc/self/fd/0 symlink to /proc/<pid>/fd/0, and MSYS's procfs does not
    # publish an fd directory for that pid, so the open fails:
    #
    #   jq: Bad JSON in --rawfile text /proc/self/fd/0: Could not open ...
    #
    # Note the message names the RESOLVED path, not the one passed, which is
    # why the string /proc/self/fd/0 appears nowhere in this tree. /dev/fd/0
    # fails the same way and is not an escape.
    #
    # It is not a guest-only concern: litmus arms run this script directly with
    # `bash` at whatever locus the suite runs on, which is exactly how the MCP
    # surface is meant to be tested end to end. Measured on yolanda 2026-09-14,
    # four BEHAVIOURAL arms across three specs failed with that single line as
    # their entire output -- forge-plan-expert-build-shape 10/17,
    # methodology-path-query-citability 18/21, expert-groundtruth-harness 18/31,
    # expert-capability-skew-honesty 16/29 -- each reproduced individually,
    # because a shared error text is a symptom match and not membership.
    #
    # Byte-identity was proved INSIDE the Linux distro, where both forms run,
    # over four payload shapes: quotes/newlines/tabs/trailing spaces, empty, and
    # a payload with a trailing newline. It could not be proved on the host,
    # because there the old form does not run at all.
    emit_frame "$(printf '%s' "$_rr_text" | jq -cRs --argjson id "$_rr_id" \
        '{jsonrpc:"2.0", id:$id, result:{content:[{type:"text", text:.}]}}')"
}

# 2694-wkz5: resources/* go to the Lua relay, run by the plan binary.
forge_plan_resources() {
    [ -n "$PLAN_BIN" ] || PLAN_BIN="$(resolve_plan_bin)" || true
    [ -x "$PLAN_BIN" ] || { echo "refused:no-plan-binary:forge-plan-resources" >&2; rpc_error "$id_json" -32002 "refused:no-plan-binary:forge-plan-resources"; return 0; }
    "$PLAN_BIN" script run --helper "${BASH_SOURCE[0]%/*}/forge-plan-resources.lua" -- "$1" </dev/null \
        | while IFS= read -r _fpr; do emit_frame "$_fpr"; done || true
}

rpc_error() {
    _re_id="$1"
    _re_code="$2"
    _re_msg="$3"
    emit_frame "$(jq -cn --argjson id "$_re_id" --argjson code "$_re_code" --arg msg "$_re_msg" \
        '{jsonrpc:"2.0", id:$id, error:{code:$code, message:$msg}}')"
}

# 757-qwqz: from here on this process IS the session transport — arm the
# mid-session death trace (shared guard in mcp-usage-log.sh).
mcp_transport_guard "forge-plan"

# Read JSON-RPC requests from stdin, respond on stdout
while IFS= read -r line; do
    # `|| true` on both: a malformed line is a client bug, and letting `set -e`
    # kill the server over it drops every subsequent request too.
    method=$(echo "$line" | jq -r '.method // empty' 2>/dev/null || true)
    id=$(echo "$line" | jq -r '.id // empty' 2>/dev/null || true)
    # The id with its JSON TYPE intact, for the response frames.
    id_json=$(printf '%s' "$line" | jq -c '.id // null' 2>/dev/null || true)
    [ -n "$id_json" ] || id_json='null'

    case "$method" in
        "initialize")
            emit_frame "$(jq -cn --argjson id "$id_json" \
                '{jsonrpc:"2.0", id:$id, result:{protocolVersion:"2024-11-05", capabilities:{tools:{}, resources:{subscribe:true}}, serverInfo:{name:"forge-plan", version:"1.0.0"}}}')"
            ;;
        "tools/list")
            # The tool table is a literal here (it contains no interpolation, so
            # it cannot be broken by input) but it is still piped through jq so
            # the id keeps its type and the frame is emitted as ONE line —
            # line-delimited JSON-RPC has no other framing.
            # DRAFT (3071-mt64): msg_send's `body` description, agent-facing
            # wording awaiting the operator's OK. It teaches the shape check's
            # line-1 rule with one example the check accepts; the marker stays
            # here, never in the shipped text (test-fleet-msg-mcp arm 13).
            emit_frame "$(jq -c --argjson id "$id_json" '{jsonrpc:"2.0", id:$id, result:{tools:.}}' <<'TOOLS_JSON'
[
                {"name":"plan_check","description":"Run integrity + schema validation on the plan ledger (shell: tillandsias-plan check)","inputSchema":{"type":"object","properties":{}}},
                {"name":"plan_status","description":"Get the status line of a packet by id or order number; detail=true adds the claim-relevant fields (title, owned_files, unscoreable, verifiable_closure, exit_criteria, the effective next_action and the newest events), each capped","inputSchema":{"type":"object","properties":{"reference":{"type":"string"},"detail":{"type":"boolean"}},"required":["reference"]}},
                {"name":"forge_host","description":"Which host this forge runs on: host, os, how the launcher knew, project and lane. Inside a forge HOSTNAME and uname name the container.","inputSchema":{"type":"object","properties":{}}},
                {"name":"discipline_show","description":"BRANCH DISCIPLINE. The project's branch-discipline seed (.tillandsias/branch-discipline.yaml) as JSON: level (0 bare, 1 integration branch + PRs, 2 work refs), per-rule enforcement (advised|warn|enforced), default_branch, integration branch per platform, work_ref and salvage grammar, and the seed's sha256 digest. source=default level=0 means the project has no seed and nothing is refused.","inputSchema":{"type":"object","properties":{}}},
                {"name":"plan_ready","description":"List ready packets, optionally filtered by pickup role","inputSchema":{"type":"object","properties":{"role":{"type":"string"}}}},
                {"name":"plan_blocked_by","description":"List packets directly blocked by a given packet","inputSchema":{"type":"object","properties":{"reference":{"type":"string"}},"required":["reference"]}},
                {"name":"plan_blocked_on","description":"List a packet's direct unsatisfied depends_on prerequisites. This is the upstream inverse of plan_blocked_by; completed, obsoleted, and archived prerequisites are omitted.","inputSchema":{"type":"object","properties":{"reference":{"type":"string","minLength":1}},"required":["reference"],"additionalProperties":false}},
                {"name":"plan_query","description":"Query the folded plan ledger with exact status and desired_release constraints, pickup_role substring matching, all-match capability tags, and a structured JSON projection carrying desired_release and release_target. Unknown releases or arguments are protocol errors, never ignored constraints.","inputSchema":{"type":"object","properties":{"status":{"type":"string","minLength":1},"pickup_role":{"type":"string","minLength":1},"desired_release":{"type":"string","minLength":1},"capability_tags":{"type":"array","items":{"type":"string","minLength":1}},"limit":{"type":"integer","minimum":0}},"additionalProperties":false}},
                {"name":"plan_closure","description":"List everything transitively downstream of a given packet","inputSchema":{"type":"object","properties":{"reference":{"type":"string"}},"required":["reference"]}},
                {"name":"plan_burndown","description":"List all children of a milestone/release-target with their statuses","inputSchema":{"type":"object","properties":{"reference":{"type":"string"}},"required":["reference"]}},
                {"name":"plan_answer","description":"Answer a plan question as the CITED envelope {answer, citations[], freshness, confidence}. Every citation carries a repo-relative path and a line range whose span contains the packet it is offered as evidence for; verify with `tillandsias-plan verify-answer`. An answer with zero citations is returned as confidence=unsupported — the expert refuses rather than guesses.","inputSchema":{"type":"object","properties":{"question":{"type":"string"}},"required":["question"]}},
                {"name":"plan_next","description":"Cold-start selector: at most FIVE cited, release-aware, role-compatible, dependency-clear, unleased claimable packets, ranked deterministically (priority, release-targeted first, order), each with why it ranked and its concrete next action. Release defaults from the folded '## ACTIVE RELEASE' heading beside the index; milestones and criteria holders are never offered as claims; no matching work returns the typed refusal 'unsupported: no claimable work ...'. Natural-language aliases via plan_answer: \"what's next?\" and \"what v0.5 work can I do on linux?\".","inputSchema":{"type":"object","properties":{"pickup_role":{"type":"string","minLength":1},"desired_release":{"type":"string","minLength":1},"limit":{"type":"integer","minimum":1,"maximum":5}},"additionalProperties":false}},
                {"name":"methodology_path","description":"METHODOLOGY EXPERT (L0). Look up a YAML path in methodology.yaml and methodology/**/*.yaml and return the matched block plus a resolvable file:line, in the same CITED envelope as plan_answer. Query by full dotted path (methodology.runtime_language_policy.tlatoani_hard_no_python.rule), by path suffix (forge_cycle_budget.rule), or with * wildcards. An unknown path returns confidence=unsupported with zero citations — never the nearest key, never a guess.","inputSchema":{"type":"object","properties":{"path":{"type":"string"}},"required":["path"]}},
                {"name":"methodology_ask","description":"METHODOLOGY EXPERT (L0). Route a canonical discipline question to its YAML path and answer it in the CITED envelope. Deterministic routing only: a question matching no route, or two routes, is refused as confidence=unsupported and the refusal lists the routed forms so you can re-ask methodology_path directly. Send a STANDALONE question naming the file, function, spec or concept, not \"what about that?\".","inputSchema":{"type":"object","properties":{"question":{"type":"string"}},"required":["question"]}},
                {"name":"spec_answer","description":"FAT SPEC EXPERT (L1 RAG, orders 547/548). Answer a cross-cutting question about the whole spec corpus (openspec/specs + cheatsheets + methodology, ~950k tokens — too big for any context) as the same CITED envelope {answer, citations[], freshness, confidence=retrieved}. Retrieves the top spec sections (cosine over a local embedding index), synthesizes prose grounded ONLY in them, and keeps ONLY citations the answer actually used — verify with `tillandsias-plan verify-answer`. Use for JOIN-across-specs questions the deterministic plan/methodology experts refuse; those single-node lookups still go to plan_answer/methodology_ask. Fail-soft: returns confidence=unsupported (never a guess) when the index or an inference endpoint is unavailable, or when nothing retrieved scores above the coverage floor (out-of-corpus refusal, orders 821-73es/920-pxg6; TILLANDSIAS_RETRIEVE_REFUSAL_FLOOR / TILLANDSIAS_RETRIEVE_MIN_SCORE tune it). Send a STANDALONE question naming the file, function, spec or concept, not \"what about that?\".","inputSchema":{"type":"object","properties":{"question":{"type":"string"}},"required":["question"]}},
                {"name":"mathlib_search","description":"SEARCH MATHLIB for a lemma or definition, in a Lean project whose lake-manifest.json pins Mathlib. Asks the project's own lean-search service (lemma-finder, local, nothing leaves the forge); its hybrid mode also asks lean-finder, a second embedder, and fuses both by rank. Use it instead of grepping .lake/packages/mathlib. Give query in words (\"sum of two squares iff\") or a likely name (\"card_le_card\"). Returns {status, mathlib_commit, hits[{name, kind, signature, module, line, score, source}]}: hits are ranked, the ORDER counts, not the score; source says which layer found it (name, vector, lean-finder, vector+lean-finder). Optional goal (binders : statement, e.g. \"(a b : ℕ) (h : a ∣ b) (hb : 0 < b) : a ≤ b\") also has Lean try the nearest theorems on it: closes lists lemmas that prove it alone, applies those that fit with something left. status no-confident-hit means nothing in Mathlib cleared the floor (nearest holds leads below it, not answers); not-running, not-ready, mathlib-commit-mismatch, no-mathlib and unavailable carry a remedy. Verify a name with lean_local_search or lean_hover_info before using it.","inputSchema":{"type":"object","properties":{"query":{"type":"string","description":"what the lemma says, in words, or a likely name"},"mode":{"type":"string","enum":["hybrid","name","vector","text"],"description":"hybrid (default): names first when the query looks like one, then meaning, both layers. name: names only. vector: meaning only. text: word match, no floor, cannot say Mathlib lacks it."},"k":{"type":"integer","minimum":1,"maximum":100,"description":"at most this many hits (default 8)"},"goal":{"type":"string","description":"optional: binders : statement, what follows `example`, for Lean to try the nearest theorems on"}}}},
                {"name":"experts_retrieve","_meta":{"anthropic/alwaysLoad":true},"description":"RETRIEVE-ONLY LOCAL EXPERT (hybrid lane). For a cloud agent: the top scored excerpts for a question, from the local embedding index over specs, code, cheatsheets and methodology, with NO local-model synthesis. Returns {confidence, results[{path, line_start, line_end, key, kind, score, above_floor, excerpt}], freshness, rag_source_commit}; excerpts total at most 6000 chars. relevance.verdict=no_relevant_hit means nothing cleared the index embedder's refusal floor (coverage names the floor and its source): the excerpts are listed anyway as the nearest chunks, not answers; do not cite them, follow relevance.remedy and fall back to search_code/grep_code. A hit is trustworthy only when above_floor is true. When any hit clears the floor, results list the above-floor hits first by score across tiers, then the below-floor ones (above_floor=false, kept as nearest chunks); each hit names its tier (project or cheatsheet) and ordering says which order applied. In a Lean project whose lake-manifest.json pins Mathlib, the answer also has a mathlib object from the Mathlib search of the project (order 3024-zimc): status ok with hits[{name, kind, signature, module, line, score, source}], each already above the floor of that search; or a status of no-confident-hit, not-ready, not-running, mathlib-commit-mismatch or unavailable with a remedy, which means do not assume Mathlib has it. Use this first to gain context instead of grepping; read the cited span before acting on it. Use this first to gain context instead of grepping; read the cited span before acting on it. Send a STANDALONE question naming the file, function, spec or concept, not \"what about that?\". TARGETED QUERY: when you know WHICH thing you want, pass mode=exact. You get ONE result (the best above-floor hit, its whole section in result.text, uncut), or confidence=ambiguous with at most 3 candidate names (path#key) to pick from and ask again, or a typed unsupported: when nothing clears the floor. Never a long list. Use the default mode=survey to explore; max_results caps it.","inputSchema":{"type":"object","properties":{"question":{"type":"string"},"mode":{"type":"string","enum":["survey","exact"],"description":"survey (default): up to max_results scored excerpts. exact: exactly this one, full detail."},"max_results":{"type":"integer","minimum":1,"maximum":8,"description":"survey only: at most this many results (default 8)."},"expand":{"type":"string","enum":["section","chunk"],"description":"exact only: section (default) returns the hit's whole section; chunk returns the hit alone."}},"required":["question"]}},
                {"name":"plan_decompose","description":"ADVERSARIAL DECOMPOSITION. Decompose a natural-language query into adversarial prompt variants for concurrent hallucination-reducing dispatch. Returns a JSON array of {prompt, kind} pairs. Consumer is unaware this happens — transparent black box.","inputSchema":{"type":"object","properties":{"query":{"type":"string","description":"The natural-language query to decompose, e.g. \"how does the plan expert work\""}},"required":["query"]}},
                {"name":"plan_collect","description":"COLLECTION DEDUP. Collect and deduplicate validated adversarial inference responses (first-wins seen-set dedup). Reads a JSON array of response objects from stdin, returns the collected envelope. All validated responses survive — no confidence threshold, no merging.","inputSchema":{"type":"object","properties":{"responses":{"type":"array","description":"Array of validated response objects with answer, citations, confidence, query_kind, source_prompt, why, affordances, why_not fields"}},"required":["responses"]}},
                {"name":"expert_capability","_meta":{"anthropic/alwaysLoad":true},"description":"Answer three questions about this session's expert WITHOUT reading source: what can I use RIGHT NOW, what would be available if this forge were RELAUNCHED (i.e. what the mounted checkout's sources provide), and is my current work therefore BLOCKED pending a relaunch. Returns the pinned machine line `expert_capability: now=<csv|none|stale-binary> after_relaunch=<csv|none> skew=<none|pending-build|relaunch-required|relaunch-regresses> blocked_capabilities=<csv|-> lost_on_relaunch=<csv|->` plus the one-sentence action. Read `skew` first: `pending-build` means WAIT AND RETRY (the async launch build will deliver it in this session); `relaunch-required` means retrying is FUTILE and you must relaunch the forge or rebuild by hand. Call this whenever an expert tool returns confidence=unsupported — it distinguishes 'the plan has no answer' from 'this binary cannot answer'.","inputSchema":{"type":"object","properties":{}}},
                {"name":"msg_send","description":"FLEET MESSAGING. Send a message from this lane to one or more <host>/<lane> addresses or @groups. The body travels as a JSON-RPC argument, never as a CLI argv token — it is piped to the CLI on stdin. Prints the stable receipt id at once (`ok:msg:queued:<id>`); msg_status answers whether it was delivered. Refused, with why + remedy, when the body is over the 600-byte/8-line KIND-first budget, looks secret-shaped (a GitHub/Vault/AWS token, a private key, a bearer/JWT-shaped string, …), the TTL is out of 60..604800 bounds, or the reply target is unknown or a broadcast. THERE IS NO msg_ack TOOL: an ack means the destination mailbox durably accepted the message and is written by the infrastructure alone, never by an agent (operator ruling 2026-09-29) — read it with msg_status.","inputSchema":{"type":"object","properties":{"to":{"type":"array","items":{"type":"string","minLength":1},"description":"one or more <host>/<lane> addresses (ask the recipient for msg_recv's whoami line), or @group / @all-hosts / @<host>/*"},"body":{"type":"string","description":"Line 1 is <KIND>:<subject>:<clause>, with KIND one of HEADS-UP, ACK, LANDED, BLOCKED, ASK, FYI, e.g. `FYI:1506-nvqt:store landed`. Every further line starts `- ` and carries a ref (a commit, an order token, work/<order> or a repo path). At most 8 lines and 600 bytes in all; anything else is refused."},"kind":{"type":"string","description":"must agree with the KIND on line 1 of body when both are given"},"row":{"type":"string","description":"a ledger order token this message is about, e.g. 1506-ssb5"},"in_reply_to":{"type":"string","description":"an id this lane received or sent; refused when that id named a broadcast"},"ttl":{"type":"integer","minimum":60,"maximum":604800,"description":"seconds before an unread message is dropped; default 86400"},"id":{"type":"string","minLength":1,"description":"an idempotent id; a repeated id is skip:msg:duplicate:<id> rather than a second send"},"traceparent":{"type":"string"}},"required":["to","body"],"additionalProperties":false}},
                {"name":"msg_recv","description":"FLEET MESSAGING. List this lane's inbox (new then cur, ordered by from/seq). Reading is LOCAL bookkeeping only and is NEVER reported back to the sender — there is no read receipt. `keep:true` leaves inbox/new untouched instead of moving read messages to cur (what a session start uses, so it can never silently consume mail); the default moves them. A seq gap since the last recv in this lane is printed with a `gap:` prefix. Messages past their TTL are dropped and not printed.","inputSchema":{"type":"object","properties":{"keep":{"type":"boolean","description":"leave inbox/new untouched instead of moving read messages to inbox/cur"},"wait":{"type":"integer","minimum":0,"maximum":3600,"description":"block up to this many seconds for a new message to arrive"}},"additionalProperties":false}},
                {"name":"msg_list","description":"FLEET MESSAGING. List envelope headers in this lane's inbox, outbox and/or dead boxes (id, from, to, kind, ts). Unlike msg_recv this never moves anything and never drops expired messages.","inputSchema":{"type":"object","properties":{"box":{"type":"string","enum":["inbox","outbox","dead"],"description":"omit to list all three"}},"additionalProperties":false}},
                {"name":"fleet_agents","description":"FLEET AGENTS. List the agents running in forges on this host, whatever their harness. One line per agent: its <host>/<lane> address, which msg_send takes, then harness, project and since. An agent leaves the list within three minutes of its forge stopping. Agents on other hosts are not listed yet. Prints `none` when no agent is listed.","inputSchema":{"type":"object","properties":{},"additionalProperties":false}},
                {"name":"coord","description":"FLEET COORDINATOR. A best-effort warm cache in front of the git ledger. Every answer carries `source`. action next: the ledger's next work minus orders other hosts hold live overlays on (source coordinator+git-ledger); when the coordinator is unconfigured or unreachable it still answers from the git ledger (source git-ledger). Other actions: join, send (body), recv (since), overview_get, claim_overlay (order), release (order, token), claims; offline they return source unavailable with the reason. An overlay is never authoritative: the git claim event still flips status. No receipts or acks.","inputSchema":{"type":"object","properties":{"action":{"type":"string","enum":["join","send","recv","overview_get","claim_overlay","release","claims","next"]},"ns":{"type":"string","minLength":1},"body":{"type":"string","minLength":1},"order":{"type":"string","minLength":1},"token":{"type":"string","minLength":1},"since":{"type":"integer","minimum":0},"ttl_s":{"type":"integer","minimum":1},"pickup_role":{"type":"string","minLength":1}},"required":["action"],"additionalProperties":false}},
                {"name":"msg_status","description":"FLEET MESSAGING. Read one message's receipt by the id msg_send returned: `pending` | `acked:<host>/<lane>@<ts>` then `via:<rung>` | `undelivered:<reason>`; a broadcast prints `broadcast:<n>` then one line per recipient. THERE IS NO msg_ack TOOL — this is the only way to learn whether a send was delivered; the ack itself is written by the infrastructure, never by an agent (operator ruling 2026-09-29).","inputSchema":{"type":"object","properties":{"id":{"type":"string","minLength":1,"description":"the id msg_send printed after ok:msg:queued:"}},"required":["id"],"additionalProperties":false}}
]
TOOLS_JSON
            )"
            ;;
        "tools/call")
            tool=$(echo "$line" | jq -r '.params.name')
            args=$(echo "$line" | jq -r '.params.arguments // {}')
            # 757-qwqz: a death between here and mcp_tg_done below is a
            # mid-request transport failure and must name the tool it took.
            mcp_tg_inflight "$tool"
            result=""
            unknown_tool=0
            invalid_params=0
            invalid_message=""
            # ORDER 2768-kxhz: the binary is RE-RESOLVED on every call. A value
            # cached at launch outlived an in-session install: yoga's forge put
            # a current tillandsias-plan in ~/.local/bin, and this long-running
            # server kept the image's older one, refusing "predates
            # experts-retrieve" while the state line read ready. Resolving is a
            # `capabilities` exec per candidate, cheap beside the call itself.
            # An empty result keeps the old value, so a candidate that briefly
            # vanishes mid-install does not blank a working server.
            _fp_rebin="$(resolve_plan_bin)"
            [ -z "$_fp_rebin" ] || PLAN_BIN="$_fp_rebin"
            case "$tool" in
                "plan_check")
                    result=$(plan_query "check")
                    ;;
                "plan_status")
                    # 1386-xht9: one jq read for both arguments (no new call site).
                    IFS=$'\t' read -r ref detail < <(echo "$args" | jq -r '"\(.reference)\t\(.detail // false)"')
                    if [ "$detail" = "true" ]; then
                        result=$(plan_query "status" "$ref" "--detail")
                    else
                        result=$(plan_query "status" "$ref")
                    fi
                    ;;
                "forge_host")
                    # ORDER 2863-wyby: the launcher's host facts, read, never derived.
                    result="host=${TILLANDSIAS_HOST_NAME:-unknown} os=${TILLANDSIAS_HOST_OS:-unknown} source=${TILLANDSIAS_HOST_SOURCE:-unset}; you are in a Tillandsias forge, project ${TILLANDSIAS_PROJECT:-unknown}, lane ${TILLANDSIAS_AGENT:-unknown}; you push with git, not gh"
                    ;;
                "discipline_show")
                    # Order 1443-w79y. Same JSON as `discipline show --json`;
                    # the root is the checkout of the resolved plan index.
                    result=$(plan_query "discipline" "show" "--json")
                    ;;
                "plan_ready")
                    role=$(echo "$args" | jq -r '.role // ""')
                    if [ -n "$role" ]; then
                        result=$(plan_query "ready" "$role")
                    else
                        result=$(plan_query "ready")
                    fi
                    ;;
                "plan_blocked_by")
                    ref=$(echo "$args" | jq -r '.reference')
                    result=$(plan_query "blocked-by" "$ref")
                    ;;
                "plan_blocked_on")
                    if ! printf '%s' "$args" | jq -e '
                        type == "object"
                        and ([keys[] | select(. != "reference")] | length == 0)
                        and ((.reference | type) == "string")
                        and ((.reference | length) > 0)
                    ' >/dev/null 2>&1; then
                        invalid_params=1
                        invalid_message="Invalid plan_blocked_on arguments: expected exactly one non-empty string field 'reference'"
                    else
                        ref=$(echo "$args" | jq -r '.reference')
                        if result=$(plan_query_typed "dependencies-of" "$ref"); then
                            :
                        else
                            _typed_rc=$?
                            if [ "$_typed_rc" = "2" ]; then
                                invalid_params=1
                                invalid_message="$result"
                            fi
                        fi
                    fi
                    ;;
                "plan_query")
                    if ! printf '%s' "$args" | jq -e '
                        type == "object"
                        and ([keys[] | select(
                            . != "status"
                            and . != "pickup_role"
                            and . != "desired_release"
                            and . != "capability_tags"
                            and . != "limit"
                        )] | length == 0)
                        and ((has("status") | not) or (
                            (.status | type) == "string" and (.status | length) > 0
                        ))
                        and ((has("pickup_role") | not) or (
                            (.pickup_role | type) == "string" and (.pickup_role | length) > 0
                        ))
                        and ((has("desired_release") | not) or (
                            (.desired_release | type) == "string" and (.desired_release | length) > 0
                        ))
                        and ((has("capability_tags") | not) or (
                            (.capability_tags | type) == "array"
                            and all(.capability_tags[]; type == "string" and length > 0)
                        ))
                        and ((has("limit") | not) or (
                            (.limit | type) == "number"
                            and .limit >= 0
                            and (.limit | floor) == .limit
                        ))
                    ' >/dev/null 2>&1; then
                        invalid_params=1
                        invalid_message="Invalid plan_query arguments: use only string status/pickup_role/desired_release, string-array capability_tags, and non-negative integer limit"
                    else
                        _pq_args=()
                        _pq_status=$(echo "$args" | jq -r '.status // empty')
                        _pq_role=$(echo "$args" | jq -r '.pickup_role // empty')
                        _pq_release=$(echo "$args" | jq -r '.desired_release // empty')
                        _pq_limit=$(echo "$args" | jq -r '.limit // 20')
                        [ -n "$_pq_status" ] && _pq_args+=(--status "$_pq_status")
                        [ -n "$_pq_role" ] && _pq_args+=(--role "$_pq_role")
                        [ -n "$_pq_release" ] && _pq_args+=(--release "$_pq_release")
                        while IFS= read -r _pq_tag; do
                            [ -n "$_pq_tag" ] && _pq_args+=(--tag "$_pq_tag")
                        done < <(echo "$args" | jq -r '.capability_tags[]? // empty')
                        _pq_args+=(--limit "$_pq_limit" --json)
                        if result=$(plan_query_typed "query" "${_pq_args[@]}"); then
                            :
                        else
                            _typed_rc=$?
                            if [ "$_typed_rc" = "2" ]; then
                                invalid_params=1
                                invalid_message="$result"
                            fi
                        fi
                    fi
                    ;;
                "plan_closure")
                    ref=$(echo "$args" | jq -r '.reference')
                    result=$(plan_query "blocked-closure" "$ref")
                    ;;
                "plan_burndown")
                    ref=$(echo "$args" | jq -r '.reference')
                    result=$(plan_query "burndown" "$ref")
                    ;;
                "plan_answer")
                    # Order 394b. Routed through plan_answer_envelope, NOT
                    # plan_query: this tool's contract is the JSON envelope on
                    # every path, including the degraded ones.
                    question=$(echo "$args" | jq -r '.question // ""')
                    result=$(plan_answer_envelope "$question")
                    ;;
                "plan_decompose")
                    # ORDER 920-pxg6. Adversarial decomposition via the grounded pipeline crate.
                    # Same binary/resolution chain as plan_answer.
                    [ -n "$PLAN_BIN" ] || PLAN_BIN="$(resolve_plan_bin)"
                    [ -n "$PLAN_INDEX" ] || PLAN_INDEX="$(resolve_plan_index)"
                    state="$(experts_state_line)"
                    query=$(echo "$args" | jq -r '.query // ""')
                    if [ -z "$query" ]; then
                        result=$(unsupported_envelope "no query was supplied to plan_decompose")
                    elif [ -z "$PLAN_BIN" ]; then
                        result=$(unsupported_envelope "the plan expert cannot decompose — experts state: ${state}")
                    else
                        hint="$(capability_gap "decompose")"
                        if [ -n "$hint" ]; then
                            result=$(unsupported_envelope "the plan expert cannot decompose — ${hint}")
                        else
                            out="$("$PLAN_BIN" --index "$PLAN_INDEX" decompose "$query" 2>/dev/null || true)"
                            if printf '%s' "$out" | jq -e 'type == "array"' >/dev/null 2>&1; then
                                result="$out"
                            else
                                result=$(unsupported_envelope "the plan expert returned no decomposition — experts state: ${state}")
                            fi
                        fi
                    fi
                    ;;
                "plan_collect")
                    # ORDER 920-pxg6. First-wins collection via the Lua collect script.
                    # Reads responses from the arguments, pipes to stdin.
                    [ -n "$PLAN_BIN" ] || PLAN_BIN="$(resolve_plan_bin)"
                    [ -n "$PLAN_INDEX" ] || PLAN_INDEX="$(resolve_plan_index)"
                    state="$(experts_state_line)"
                    responses_json=$(echo "$args" | jq -c '.responses // []')
                    if [ -z "$PLAN_BIN" ]; then
                        result=$(unsupported_envelope "the plan expert cannot collect — experts state: ${state}")
                    else
                        hint="$(capability_gap "collect")"
                        if [ -n "$hint" ]; then
                            result=$(unsupported_envelope "the plan expert cannot collect — ${hint}")
                        else
                            out="$(printf '%s' "$responses_json" | "$PLAN_BIN" --index "$PLAN_INDEX" collect 2>/dev/null || true)"
                            if printf '%s' "$out" | jq -e 'type == "array"' >/dev/null 2>&1; then
                                result="$out"
                            else
                                result=$(unsupported_envelope "the plan expert returned no collection — experts state: ${state}")
                            fi
                        fi
                    fi
                    ;;
                "plan_next")
                    # Order 606-xu52. Envelope on every path like plan_answer;
                    # invalid constraints are protocol errors like plan_query.
                    if ! printf '%s' "$args" | jq -e '
                        type == "object"
                        and ([keys[] | select(
                            . != "pickup_role"
                            and . != "desired_release"
                            and . != "limit"
                        )] | length == 0)
                        and ((has("pickup_role") | not) or (
                            (.pickup_role | type) == "string" and (.pickup_role | length) > 0
                        ))
                        and ((has("desired_release") | not) or (
                            (.desired_release | type) == "string" and (.desired_release | length) > 0
                        ))
                        and ((has("limit") | not) or (
                            (.limit | type) == "number"
                            and .limit >= 1 and .limit <= 5
                            and (.limit | floor) == .limit
                        ))
                    ' >/dev/null 2>&1; then
                        invalid_params=1
                        invalid_message="Invalid plan_next arguments: use only string pickup_role, string desired_release, and integer limit in 1..=5 — plan_next is capped at five on purpose"
                    else
                        # 2371-u43z: an empty array is "unbound" under set -u before bash 4.4 (macOS
                        # has 3.2), so every list below that can be empty is expanded guarded.
                        _pn_args=()
                        _pn_role=$(echo "$args" | jq -r '.pickup_role // empty')
                        _pn_release=$(echo "$args" | jq -r '.desired_release // empty')
                        _pn_limit=$(echo "$args" | jq -r '.limit // empty')
                        [ -n "$_pn_role" ] && _pn_args+=("$_pn_role")
                        [ -n "$_pn_release" ] && _pn_args+=(--release "$_pn_release")
                        [ -n "$_pn_limit" ] && _pn_args+=(--limit "$_pn_limit")
                        result=$(plan_next_envelope ${_pn_args[@]+"${_pn_args[@]}"})
                    fi
                    ;;
                "methodology_path")
                    # Order 394c. Envelope on every path, same as plan_answer.
                    ypath=$(echo "$args" | jq -r '.path // ""')
                    result=$(methodology_envelope "methodology" "$ypath")
                    ;;
                "methodology_ask")
                    question=$(echo "$args" | jq -r '.question // ""')
                    result=$(methodology_envelope "methodology-ask" "$question")
                    ;;
                "spec_answer")
                    # Order 548. RAG over the whole-spec corpus; envelope on every
                    # path (fail-soft to unsupported), same contract as plan_answer.
                    question=$(echo "$args" | jq -r '.question // ""')
                    result=$(spec_answer_envelope "$question")
                    ;;
                "experts_retrieve")
                    # Order 2677-iicq (hybrid lane Y2). Scored excerpts, zero chat
                    # calls; the binary prints one JSON object on every path.
                    # `|| question=""`: under set -e a binary that cannot exec
                    # (an override built against another glibc) would kill the
                    # server here instead of reaching the envelope's diagnostics.
                    question=""
                    if [ -n "$PLAN_BIN" ]; then
                        question=$("$PLAN_BIN" json get -r '.question // ""' <<< "$args") || question=""
                    fi
                    # 2886-v3eh: the targeted-query shape (all optional).
                    r_mode="" r_max="" r_expand=""
                    if [ -n "$PLAN_BIN" ]; then
                        r_mode=$("$PLAN_BIN" json get -r '.mode // ""' <<< "$args") || r_mode=""
                        r_max=$("$PLAN_BIN" json get -r '.max_results // ""' <<< "$args") || r_max=""
                        r_expand=$("$PLAN_BIN" json get -r '.expand // ""' <<< "$args") || r_expand=""
                    fi
                    result=$(experts_retrieve_envelope "$question" "$r_mode" "$r_max" "$r_expand")
                    ;;
                "mathlib_search")
                    # Order 3073-mlsr. One judged JSON object from the binary on
                    # every path (see mathlib_search_envelope).
                    m_query="" m_mode="" m_k="" m_goal=""
                    if [ -n "$PLAN_BIN" ]; then
                        m_query=$("$PLAN_BIN" json get -r '.query // ""' <<< "$args") || m_query=""
                        m_mode=$("$PLAN_BIN" json get -r '.mode // ""' <<< "$args") || m_mode=""
                        m_k=$("$PLAN_BIN" json get -r '.k // ""' <<< "$args") || m_k=""
                        m_goal=$("$PLAN_BIN" json get -r '.goal // ""' <<< "$args") || m_goal=""
                    fi
                    result=$(mathlib_search_envelope "$m_query" "$m_mode" "$m_k" "$m_goal")
                    ;;
                "expert_capability")
                    # Order 569. Takes no arguments on purpose: the answer is a
                    # property of THIS session's artifact and THIS forge's
                    # mounted checkout, and letting a caller parameterise it
                    # would invite asking about a tree nobody is running.
                    result=$(expert_capability_report)
                    ;;
                "msg_send")
                    # Order 1506-ssb5. Strict schema (additionalProperties
                    # false via the keys check) so a typo'd field name is a
                    # protocol error, not a silently-ignored argument.
                    if ! printf '%s' "$args" | jq -e '
                        type == "object"
                        and ([keys[] | select(
                            . != "to" and . != "body" and . != "kind"
                            and . != "row" and . != "in_reply_to"
                            and . != "ttl" and . != "id" and . != "traceparent"
                        )] | length == 0)
                        and ((.to | type) == "array") and ((.to | length) > 0)
                        and (all(.to[]; type == "string" and length > 0))
                        and ((.body | type) == "string")
                        and ((has("kind") | not) or ((.kind|type)=="string" and (.kind|length)>0))
                        and ((has("row") | not) or ((.row|type)=="string" and (.row|length)>0))
                        and ((has("in_reply_to") | not) or ((.in_reply_to|type)=="string" and (.in_reply_to|length)>0))
                        and ((has("id") | not) or ((.id|type)=="string" and (.id|length)>0))
                        and ((has("traceparent") | not) or ((.traceparent|type)=="string"))
                        and ((has("ttl") | not) or ((.ttl|type)=="number" and (.ttl|floor)==.ttl))
                    ' >/dev/null 2>&1; then
                        invalid_params=1
                        invalid_message="Invalid msg_send arguments: 'to' (non-empty string array) and 'body' (string) are required; optional kind/row/in_reply_to/id are non-empty strings and ttl is an integer"
                    else
                        _ms_args=()
                        while IFS= read -r _ms_to; do
                            [ -n "$_ms_to" ] && _ms_args+=(--to "$_ms_to")
                        done < <(printf '%s' "$args" | jq -r '.to[]')
                        _ms_kind=$(printf '%s' "$args" | jq -r '.kind // empty')
                        _ms_row=$(printf '%s' "$args" | jq -r '.row // empty')
                        _ms_irt=$(printf '%s' "$args" | jq -r '.in_reply_to // empty')
                        _ms_ttl=$(printf '%s' "$args" | jq -r '.ttl // empty')
                        _ms_id=$(printf '%s' "$args" | jq -r '.id // empty')
                        _ms_tp=$(printf '%s' "$args" | jq -r '.traceparent // empty')
                        [ -n "$_ms_kind" ] && _ms_args+=(--kind "$_ms_kind")
                        [ -n "$_ms_row" ] && _ms_args+=(--row "$_ms_row")
                        [ -n "$_ms_irt" ] && _ms_args+=(--in-reply-to "$_ms_irt")
                        [ -n "$_ms_ttl" ] && _ms_args+=(--ttl "$_ms_ttl")
                        [ -n "$_ms_id" ] && _ms_args+=(--id "$_ms_id")
                        [ -n "$_ms_tp" ] && _ms_args+=(--traceparent "$_ms_tp")
                        # The body itself is the ONE value here that must never
                        # touch argv; msg_send_tool pipes it to the CLI's stdin.
                        _ms_body=$(printf '%s' "$args" | jq -r '.body')
                        result=$(msg_send_tool "$_ms_body" ${_ms_args[@]+"${_ms_args[@]}"})
                    fi
                    ;;
                "msg_recv")
                    if ! printf '%s' "$args" | jq -e '
                        type == "object"
                        and ([keys[] | select(. != "keep" and . != "wait")] | length == 0)
                        and ((has("keep") | not) or (.keep|type)=="boolean")
                        and ((has("wait") | not) or (
                            (.wait|type)=="number" and (.wait|floor)==.wait and .wait>=0
                        ))
                    ' >/dev/null 2>&1; then
                        invalid_params=1
                        invalid_message="Invalid msg_recv arguments: optional boolean keep and non-negative integer wait"
                    else
                        _mr_args=()
                        _mr_keep=$(printf '%s' "$args" | jq -r '.keep // false')
                        [ "$_mr_keep" = "true" ] && _mr_args+=(--keep)
                        _mr_wait=$(printf '%s' "$args" | jq -r '.wait // empty')
                        [ -n "$_mr_wait" ] && _mr_args+=(--wait "$_mr_wait")
                        result=$(msg_query recv ${_mr_args[@]+"${_mr_args[@]}"})
                    fi
                    ;;
                "msg_list")
                    if ! printf '%s' "$args" | jq -e '
                        type == "object"
                        and ([keys[] | select(. != "box")] | length == 0)
                        and ((has("box") | not) or (.box=="inbox" or .box=="outbox" or .box=="dead"))
                    ' >/dev/null 2>&1; then
                        invalid_params=1
                        invalid_message="Invalid msg_list arguments: optional box is one of inbox, outbox, dead"
                    else
                        _ml_box=$(printf '%s' "$args" | jq -r '.box // empty')
                        if [ -n "$_ml_box" ]; then
                            result=$(msg_query list --box "$_ml_box")
                        else
                            result=$(msg_query list)
                        fi
                    fi
                    ;;
                "fleet_agents") result=$(msg_query agents) ;;
                "msg_status")
                    if ! printf '%s' "$args" | jq -e '
                        type == "object"
                        and ([keys[] | select(. != "id")] | length == 0)
                        and ((.id | type) == "string") and ((.id | length) > 0)
                    ' >/dev/null 2>&1; then
                        invalid_params=1
                        invalid_message="Invalid msg_status arguments: expected exactly one non-empty string field 'id'"
                    else
                        _mst_id=$(printf '%s' "$args" | jq -r '.id')
                        result=$(msg_query status "$_mst_id")
                    fi
                    ;;
                "coord")
                    # Order 1826-gi8e. The arguments object goes to the plan
                    # binary verbatim, which checks the closed schema itself
                    # (exit 2 = invalid -> -32602), so this arm adds no jq.
                    # Every other outcome, offline included, is a result that
                    # names its own source.
                    [ -n "$PLAN_BIN" ] || PLAN_BIN="$(resolve_plan_bin)"
                    [ -n "$PLAN_INDEX" ] || PLAN_INDEX="$(resolve_plan_index)"
                    _co_gap=""
                    [ -n "$PLAN_BIN" ] && _co_gap="$(capability_gap "coord")"
                    if [ -z "$PLAN_BIN" ] || [ -n "$_co_gap" ] || [ -z "$PLAN_INDEX" ]; then
                        result='{"source":"unavailable","reason":"the plan binary, its coord capability, or plan/index.yaml is missing in this forge"}'
                    else
                        _co_rc=0
                        result=$("$PLAN_BIN" --index "$PLAN_INDEX" coord --mcp-args "$args" 2>&1) || _co_rc=$?
                        if [ "$_co_rc" = "2" ]; then
                            invalid_params=1
                            invalid_message="$result"
                            result=""
                        fi
                    fi
                    ;;
                *)
                    # An unhandled tool name is a PROTOCOL error, not a successful
                    # answer whose text happens to say "Unknown tool". Returning it
                    # as a result made this server the textbook instance of the
                    # project's own ratified anti-pattern
                    # `silent-drop-on-unhandled-control-variant`
                    # (methodology/multi-host-development.yaml:435-447): a caller
                    # sees success, the model reads the sentence as an ANSWER, and a
                    # typo'd or renamed tool degrades into a plausible reply instead
                    # of a loud failure. The tray's MCP socket already answers
                    # -32601 here (crates/tillandsias-headless/src/tray/mod.rs:798),
                    # so the two host MCP surfaces disagreed on the same contract.
                    # Flag and branch AFTER the case: an early `return`/`exit` inside
                    # this command-substitution context is what previously killed the
                    # server mid-session rather than reporting (order 456 event,
                    # 2026-07-29T03:10Z).
                    unknown_tool=1
                    ;;
            esac
            # Order 568: the single chokepoint every tool call passes through,
            # so usage is recorded in ONE place rather than at nine call sites
            # that could each drift.
            _telemetry_error="${unknown_tool:-0}"
            [ "${invalid_params:-0}" = "1" ] && _telemetry_error=1
            record_expert_call "$tool" "${result:-${invalid_message:-}}" "$_telemetry_error"
            if [ "${unknown_tool:-0}" = "1" ]; then
                unknown_tool=0
                rpc_error "$id_json" -32601 "Unknown tool: $tool"
            elif [ "${invalid_params:-0}" = "1" ]; then
                rpc_error "$id_json" -32602 "$invalid_message"
            else
                rpc_result_text "$id_json" "$result"
            fi
            # 757-qwqz: response is on the wire — the request is no longer
            # in flight.
            mcp_tg_done
            ;;
        "prompts/list")
            emit_frame "$(jq -cn --argjson id "$id_json" '{jsonrpc:"2.0", id:$id, result:{prompts:[]}}')"
            ;;
        # 2694-wkz5: hand-off only; the relay to the lane is forge-plan-resources.lua.
        "resources/subscribe") forge_plan_resources "$line" & ;;
        "resources/"*) forge_plan_resources "$line" ;;
        "notifications/initialized")
            ;;
        *)
            if [ -n "$id" ]; then
                rpc_error "$id_json" -32601 "Method not found: $method"
            fi
            ;;
    esac
done

# 757-qwqz: stdin EOF is the one sanctioned shutdown; everything else records.
mcp_tg_clean_shutdown
