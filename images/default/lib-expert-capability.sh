#!/bin/sh
# @trace spec:forge-environment-discoverability
# @trace order:569 (forge-experts-capability-honesty)
# @trace plan/issues/claude-mcp-expert-validation-2026-08-01.md §2, §5B
# @trace plan/issues/mcp-server-performance-and-discoverability-audit-2026-08-01.md §2.1
#
# Forge-side EXPERT CAPABILITY SKEW state.
#
# THE FAILURE THIS EXISTS TO NAME
#
# `experts: ready` means the launch BUILD FINISHED. It has never meant the
# binary can answer. Order 531 ran a forge whose mounted checkout was a
# pre-expert `main` snapshot: the launch dutifully compiled that checkout,
# installed the artifact, stamped `ready`, and then every `plan_answer` came back
# `confidence=unsupported` while every health signal read green (validation:
# claude-mcp-expert-validation-2026-08-01 §2, hash-proven). A capability STAMP
# alone would not have been enough either, because the operator's question is
# not "is it capable" but three questions:
#
#   1. what can I use RIGHT NOW, in this session?
#   2. what would I get if this forge were RELAUNCHED — i.e. what do the sources
#      in the mounted checkout actually provide?
#   3. is my current work therefore BLOCKED until that relaunch?
#
# Question 2 is the one nothing answered before. Local edits to the expert crate
# are invisible to the running binary but WILL be present on the next forge run,
# so an agent that cannot see the difference either abandons work that is
# actually one relaunch away, or waits forever for a capability that is never
# coming.
#
# WHY A SEPARATE FILE: lib-common.sh cannot be sourced outside the forge image
# (it hard-fails on the vendor CA bundle) and forge-plan.sh is an MCP server on a
# live stdio socket, so neither can own this logic testably. This helper has no
# import-time side effects, uses no jq and no python, and can be executed
# directly, so litmus:expert-capability-skew-honesty exercises EVERY branch of
# the grammar against fixture binaries on the host.
#
# PINNED GRAMMAR — the machine line agents branch on (peer of `inference_state=`
# and `experts_state=`; same discipline, closed vocabulary, no indeterminate
# state):
#
#   expert_capability: now=<csv|none|stale-binary> after_relaunch=<csv|none> \
#                      skew=<none|pending-build|relaunch-required|relaunch-regresses|rebuild-required|unknown-currency> \
#                      blocked_capabilities=<csv|-> lost_on_relaunch=<csv|->
#
# FIELD VOCABULARIES (all CLOSED):
#
#   now              the subcommand set the INSTALLED binary reports for itself
#                    (`tillandsias-plan capabilities`, embedded at compile time).
#                    `none`         no binary resolved at all.
#                    `stale-binary` a binary IS installed but does not carry the
#                                   capability manifest, i.e. it predates order
#                                   569. Its capabilities are UNKNOWABLE, not
#                                   assumed — so nothing it offers is counted.
#                                   This is a named fact, not an indeterminate
#                                   state: the action is unambiguous (rebuild or
#                                   relaunch).
#   after_relaunch   the subcommand set the MOUNTED CHECKOUT would build, read
#                    straight out of crates/tillandsias-plan/capabilities.txt.
#                    No cargo, no build, no assumption. `none` when the checkout
#                    carries no manifest (not a plan-expert project, an older
#                    checkout, or no checkout resolved).
#
#   skew — THE LOAD-BEARING FIELD, because two of its values demand OPPOSITE
#   actions and conflating them is the whole defect:
#     none                the running binary already covers everything the
#                         checkout provides. Nothing to wait for, nothing to
#                         relaunch for.
#     pending-build       the checkout provides more AND a build is in flight
#                         (experts_state=building). WAIT AND RETRY — capability
#                         legitimately INCREASES mid-session, because
#                         ensure_forge_experts builds asynchronously after
#                         launch.
#     relaunch-required   the checkout provides more and NO build will deliver
#                         it in this session. Retrying is FUTILE. Relaunch the
#                         forge (or rebuild by hand). Telling an agent to wait
#                         here is telling it to wait forever.
#     relaunch-regresses  the running binary provides MORE than the checkout —
#                         a relaunch would REMOVE capability. Observed for real
#                         in the order-557 validation, which hand-installed a
#                         linux-next binary into a `main`-checkout forge. Do not
#                         relaunch; fix the checkout first.
#   Precedence when several apply: pending-build > relaunch-required >
#   relaunch-regresses > none. Missing capability is what BLOCKS work, so it
#   outranks a regression that has not happened yet; `lost_on_relaunch` still
#   reports the regression, so nothing is hidden by the precedence.
#
#   blocked_capabilities  after_relaunch minus now — what this session CANNOT do
#                         but a relaunch would provide. `-` when empty. This is
#                         the direct answer to question 3.
#   lost_on_relaunch      now minus after_relaunch — what a relaunch would TAKE
#                         AWAY. `-` when empty, and always `-` when
#                         after_relaunch=none (see below).
#
# `relaunch-regresses` AND `lost_on_relaunch` are deliberately suppressed when
# after_relaunch=none: "we found no manifest in the checkout" is not evidence of
# regression, and crying one would be a guess. The `after_relaunch=none` token is
# right there in the line, so the reader can see exactly why.
#
# CONTRACT: ALWAYS returns 0, never writes to stdout when sourced, never runs
# longer than the probe timeout. The expert lane is OPTIONAL (order 486
# warn-and-continue) — a capability probe that breaks a forge launch is strictly
# worse than the skew it was measuring.

# Where the checkout keeps its manifest. MUST stay identical to the path
# `include_str!` embeds in crates/tillandsias-plan/src/main.rs — if these two
# disagree, `after_relaunch` silently reads `none` on a perfectly good checkout
# and every skew verdict collapses to `none`. Pinned by
# litmus:expert-capability-skew-honesty.
TILLANDSIAS_EXPERT_MANIFEST_REL="crates/tillandsias-plan/capabilities.txt"

# tillandsias_expert_capability [<binary>] [<checkout>]
#
# <binary>   path to the installed tillandsias-plan (may be empty/absent).
# <checkout> the mounted project checkout (may be empty/absent).
#
# Sets TILLANDSIAS_EXPERT_CAP_{NOW,AFTER,SKEW,BLOCKED,LOST} and
# TILLANDSIAS_EXPERT_CAPABILITY_LINE.
#
# ORDER 2396-x2x9 (openspec forge-lua-helpers D3.6, task 1.7): the manifest reads,
# the set differences, the build-in-flight probe and the build-id / source-revision
# currency check are lua/expert-capability.lua on `tillandsias-plan script run
# --helper` (beside this file in a checkout, /usr/local/lib/tillandsias/lua/ in
# the image), where they were 18 processes of awk | sort, tr | sed, sed | head and
# timeout (measured in the forge image). The skew vocabulary is the helper's and is
# CLOSED. The helper runs on TILLANDSIAS_PLAN_BIN, else tillandsias-plan on PATH,
# else the probed binary itself. With none of them able to run it, every field
# stays at its default and skew=unknown-currency with probe=no-plan-binary on the
# line: currency cannot be established, so writes are suspect, never "no skew".
#
# The build-in-flight distinction (pending-build "wait, it is coming" vs
# relaunch-required "retrying is futile") is the helper's: FORGE_EXPERTS_STATE_DIR
# and FORGE_EXPERTS_BUILD_BUDGET_SECS are passed to it as arguments, because the
# helper door hands it an allowlisted environment (2029-39bt).
tillandsias_expert_capability() {
    _tec_bin="${1:-}"
    _tec_checkout="${2:-}"
    TILLANDSIAS_EXPERT_CAP_NOW="none"
    TILLANDSIAS_EXPERT_CAP_AFTER="none"
    TILLANDSIAS_EXPERT_CAP_SKEW="unknown-currency"
    TILLANDSIAS_EXPERT_CAP_BLOCKED="-"
    TILLANDSIAS_EXPERT_CAP_LOST="-"
    TILLANDSIAS_EXPERT_CAP_PROBE="no-plan-binary"
    _tec_lua=""
    for _tec_c in "${BASH_SOURCE:+${BASH_SOURCE%/*}/lua/expert-capability.lua}" \
                  "${0%/*}/lua/expert-capability.lua" \
                  /usr/local/lib/tillandsias/lua/expert-capability.lua; do
        if [ -n "$_tec_c" ] && [ -r "$_tec_c" ]; then _tec_lua="$_tec_c"; break; fi
    done
    # A runner counts only when its answer is in the grammar: the binary under
    # test may itself be a stale or stub binary that answers `script run` with a
    # usage dump, and the next candidate must then be tried.
    if [ -n "$_tec_lua" ] && [ -z "${TILLANDSIAS_PLAN_BIN:-}" ] && ! command -v tillandsias-plan >/dev/null 2>&1 \
        && ! command -v "$_tec_bin" >/dev/null 2>&1; then
        { printf 'refused:no-plan-binary:tillandsias_expert_capability — %s is not on PATH, so this helper did nothing (2690-3msj; the forge image must ship /usr/local/bin/tillandsias-plan)\n' "tillandsias-plan" >&2; printf '[lifecycle] tillandsias_expert_capability | refused:no-plan-binary:tillandsias_expert_capability — %s is not on PATH (2690-3msj)\n' "tillandsias-plan" >>"${TILLANDSIAS_LIFECYCLE_LOG:-/tmp/forge-lifecycle.log}" 2>/dev/null || true; }
    fi
    if [ -n "$_tec_lua" ]; then
        for _tec_run in "${TILLANDSIAS_PLAN_BIN:-}" tillandsias-plan "$_tec_bin"; do
            [ -n "$_tec_run" ] && command -v "$_tec_run" >/dev/null 2>&1 || continue
            _tec_vals="$("$_tec_run" script run --helper "$_tec_lua" -- "$_tec_bin" "$_tec_checkout" \
                "${FORGE_EXPERTS_STATE_DIR:-/dev/shm/tillandsias-experts}" "${FORGE_EXPERTS_BUILD_BUDGET_SECS:-300}" 2>/dev/null)" || _tec_vals=""
            [ -n "$_tec_vals" ] || continue
            { IFS= read -r _tec_n; IFS= read -r _tec_a; IFS= read -r _tec_s; IFS= read -r _tec_b; IFS= read -r _tec_l; } <<_TEC_EOF
$_tec_vals
_TEC_EOF
            case "$_tec_s" in
                none|pending-build|relaunch-required|relaunch-regresses|rebuild-required|unknown-currency)
                    TILLANDSIAS_EXPERT_CAP_NOW="${_tec_n:-none}"
                    TILLANDSIAS_EXPERT_CAP_AFTER="${_tec_a:-none}"
                    TILLANDSIAS_EXPERT_CAP_SKEW="$_tec_s"
                    TILLANDSIAS_EXPERT_CAP_BLOCKED="${_tec_b:--}"
                    TILLANDSIAS_EXPERT_CAP_LOST="${_tec_l:--}"
                    TILLANDSIAS_EXPERT_CAP_PROBE=""
                    break ;;
                *) TILLANDSIAS_EXPERT_CAP_PROBE="helper-out-of-grammar" ;;
            esac
        done
    fi

    _tillandsias_expert_capability_emit
    return 0
}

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

_tillandsias_expert_spec_index_state() {
    _tec_index_dir="$(_tillandsias_spec_index_paths | sed -n 2p)"
    if [ -s "$_tec_index_dir/chunks.jsonl" ] && [ -s "$_tec_index_dir/vectors.jsonl" ]; then
        printf 'present\n'
    else
        printf 'absent\n'
    fi
}

# _tillandsias_expert_embed_state — ORDER 712-r5x8.
#
# The 2026-08-13 in-forge finding: spec_answer refused (correctly,
# confidence=unsupported) in a fresh forge because the embedding endpoint is
# not provisioned at launch — but NOTHING advertised that, so the delegate
# debugged the expert instead of the endpoint. This field makes the
# degradation DISCOVERABLE: `unset` means the launch never wired
# TILLANDSIAS_EMBED_ENDPOINT (the fresh-forge gap itself); `unreachable`
# means it is wired but not answering (probe bounded at 3s so a dead
# endpoint cannot stall a capability call); `reachable` means spec_answer's
# embedding half will actually serve. GET <ep>/models is the cheap
# OpenAI-shape liveness probe the /v1 base guarantees.
_tillandsias_expert_embed_state() {
    _tec_ep="${TILLANDSIAS_EMBED_ENDPOINT:-}"
    if [ -z "$_tec_ep" ]; then
        printf 'unset\n'
        return 0
    fi
    if command -v curl >/dev/null 2>&1 \
        && curl -fsS -m 3 -o /dev/null "$_tec_ep/models" 2>/dev/null; then
        printf 'reachable\n'
    else
        printf 'unreachable\n'
    fi
}

# _tillandsias_expert_embed_resolve — ORDER 2749-mune. PROBE, never just read
# the environment. Measured on macuahuitl v56.12.9.1: this line printed
# embed_endpoint=unset while expert-serve was serving, because the entrypoint's
# env was never derived (the source-time probe ran cold). It now resolves the
# endpoint AND model through the one resolver every consumer uses
# (lib-embed-endpoint.sh resolve_embed_pair), against the spec index this line
# reports, and says reachable or unreachable truthfully. `unset` remains only
# for a shell where the resolver itself is missing. Called DIRECTLY, never in
# $(...): its exports are what the rest of the entrypoint should use.
_tillandsias_expert_embed_resolve() {
    TILLANDSIAS_EMBED_REMEDY=""
    if ! declare -F resolve_embed_pair >/dev/null 2>&1; then
        for _tec_lib in "${BASH_SOURCE[0]%/*}/lib-embed-endpoint.sh" \
                        /usr/local/lib/tillandsias/lib-embed-endpoint.sh; do
            # shellcheck source=lib-embed-endpoint.sh
            [ -r "$_tec_lib" ] && { . "$_tec_lib"; break; }
        done
    fi
    if ! declare -F resolve_embed_pair >/dev/null 2>&1; then
        TILLANDSIAS_EXPERT_CAP_EMBED="$(_tillandsias_expert_embed_state)"
        return 0
    fi
    # Inside the forge-plan MCP this line is refreshed PER CALL; its cached
    # wrapper (mcp_embed_pair) keeps the MCP's re-probe window instead of
    # probing on every tool call. Same resolver underneath either way.
    _tec_resolver=resolve_embed_pair
    declare -F mcp_embed_pair >/dev/null 2>&1 && _tec_resolver=mcp_embed_pair
    if "$_tec_resolver" "$(_tillandsias_spec_index_paths | sed -n 2p)" >/dev/null 2>&1; then
        TILLANDSIAS_EXPERT_CAP_EMBED="reachable"
        TILLANDSIAS_EMBED_REMEDY="none"
    else
        TILLANDSIAS_EXPERT_CAP_EMBED="unreachable"
        case "${TILLANDSIAS_EMBED_ENDPOINT_VERDICT:-}" in
            model-not-served:*) TILLANDSIAS_EMBED_REMEDY="load-the-index-model-on-the-inference-service-or-rebuild-the-spec-index" ;;
            skip:*no-curl*) TILLANDSIAS_EMBED_REMEDY="install-curl-in-this-image" ;;
            *) TILLANDSIAS_EMBED_REMEDY="start-the-inference-service-or-set-TILLANDSIAS_EMBED_ENDPOINT" ;;
        esac
    fi
}

_tillandsias_expert_capability_emit() {
    TILLANDSIAS_EXPERT_CAP_SPEC_INDEX="$(_tillandsias_expert_spec_index_state)"
    _tillandsias_expert_embed_resolve
    # ORDER 919-vvyv exit criterion 4. embed_endpoint= says whether an endpoint
    # ANSWERS; it cannot say which model the answer path will ask it for, and a
    # mismatch between the model the corpus was embedded with and the model the
    # query uses 404s while presenting as a missing index (the 760-hzi4 defect-i
    # shape). Reporting the name makes that comparison possible from the startup
    # context alone. APPENDED, never inserted, for the same substring-matching
    # readers named below.
    TILLANDSIAS_EXPERT_CAP_EMBED_MODEL="${TILLANDSIAS_EMBED_MODEL:-unset}"
    # spec_index and embed_endpoint are APPENDED, never inserted: the
    # existing fields are matched by substring in
    # litmus:capability-manifest-guard and
    # litmus:expert-capability-skew-honesty, so growing the line at the end
    # is additive for every current reader.
    # ORDER 1747-e9d6: embed_verdict= says WHY embed_endpoint is unset (the
    # resolve_embed_endpoint verdict: unreachable:, no-curl:, ok:...), not only
    # that it is. Appended last, like the fields above.
    TILLANDSIAS_EXPERT_CAPABILITY_LINE="expert_capability: now=${TILLANDSIAS_EXPERT_CAP_NOW} after_relaunch=${TILLANDSIAS_EXPERT_CAP_AFTER} skew=${TILLANDSIAS_EXPERT_CAP_SKEW} blocked_capabilities=${TILLANDSIAS_EXPERT_CAP_BLOCKED} lost_on_relaunch=${TILLANDSIAS_EXPERT_CAP_LOST} spec_index=${TILLANDSIAS_EXPERT_CAP_SPEC_INDEX} embed_endpoint=${TILLANDSIAS_EXPERT_CAP_EMBED} embed_model=${TILLANDSIAS_EXPERT_CAP_EMBED_MODEL} embed_verdict=${TILLANDSIAS_EMBED_ENDPOINT_VERDICT:-none}${TILLANDSIAS_EMBED_REMEDY:+ embed_remedy=${TILLANDSIAS_EMBED_REMEDY}}${TILLANDSIAS_EXPERT_CAP_PROBE:+ probe=${TILLANDSIAS_EXPERT_CAP_PROBE}}"
}

# tillandsias_expert_capability_advice — the one-sentence action for the verdict.
# Kept beside the vocabulary it explains so a new skew value cannot be added
# without an action being written for it.
tillandsias_expert_capability_advice() {
    case "${1:-none}" in
        pending-build)
            printf 'TRANSIENT: the expert build is still running and WILL deliver the missing capabilities in this session — wait a few seconds and retry the same call.\n'
            ;;
        relaunch-required)
            printf 'BLOCKED PENDING RELAUNCH: the mounted checkout provides capabilities this running binary does not, and no build in this session will deliver them — retrying is futile. Relaunch the forge, or rebuild by hand: cargo build --release -p tillandsias-plan && install -m0755 target/release/tillandsias-plan "$HOME/.local/bin/tillandsias-plan".\n'
            ;;
        relaunch-regresses)
            printf 'DO NOT RELAUNCH YET: the running binary provides MORE than the mounted checkout, so a relaunch would REMOVE capability. Move the checkout to a base that carries the expert sources first.\n'
            ;;
        rebuild-required)
            printf 'BEHAVIOUR SKEW: the running binary has every subcommand the checkout declares, but was compiled from DIFFERENT sources — so a subcommand can exist in both and do something else. This is the 984-i4k2 case: four hosts kept writing append-event output into plan/index.yaml instead of a fragment while the skew line read `none`. Rebuild: cargo build --release -p tillandsias-plan && install -m0755 target/release/tillandsias-plan "$HOME/.local/bin/tillandsias-plan".\n'
            ;;
        unknown-currency)
            printf 'CURRENCY UNKNOWN: this binary cannot report which sources it was built from (no `build-id`), so whether its subcommands still BEHAVE as the checkout expects cannot be established. Treat writes as suspect until it is rebuilt. A binary this old predates 823e3ac0d, which is the population that wrote to the wrong ledger channel silently.\n'
            ;;
        *)
            printf 'No capability skew: everything the mounted checkout provides is already available in this session.\n'
            ;;
    esac
}

# Run directly (litmus / operator diagnostics) vs sourced (lib-common.sh,
# forge-plan.sh): when this file IS the program, $0 ends in its own basename.
case "${0##*/}" in
    lib-expert-capability.sh)
        tillandsias_expert_capability "$@"
        printf '%s\n' "$TILLANDSIAS_EXPERT_CAPABILITY_LINE"
        tillandsias_expert_capability_advice "$TILLANDSIAS_EXPERT_CAP_SKEW"
        ;;
esac
