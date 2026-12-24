#!/usr/bin/env bash
# entrypoint-forge-codex.sh — Codex code analysis agent forge entrypoint.
#
# Lifecycle: source common -> populate hot paths -> setup CA -> find project -> banner -> exec codex
#
# @trace spec:codex-tray-launcher, spec:forge-hot-cold-split

# ── Fleet messaging: pending mail at session start (order 1506-ssb5) ───────
# @trace order:1506-ssb5, openspec/changes/fleet-messaging-poc/design.md
#
# Codex is a PLAN-ONLY PEER (no MCP, no vendor message channel): today its
# only channel is the git-pushed, gate-costly plan/inbox/codex.md. `msg recv
# --keep` is the minimum that makes it first-class — LOCAL READ BOOKKEEPING
# (msg_store.rs), never reported to the sender, and `--keep` skips the
# inbox/new -> inbox/cur move entirely, so a session start can never silently
# consume a message the way a bare `msg recv` would.
#
# Placed BEFORE `source lib-common.sh` on purpose: this block must run — and
# a fixture must be able to run it — on a bare shell carrying none of this
# forge's runtime. TILLANDSIAS_FORGE_MSG_DRY_RUN=1 is that fixture seam
# (scripts/test-fleet-msg-mcp.sh): it runs exactly this block and exits
# before any of the container-only setup below (sourcing lib-common.sh,
# cloning, project discovery, the harness launch), so the print and the
# "nothing moved out of inbox/new" property are testable in isolation.
# 2004-in3v: the start of the forge-entry-total span (bash 5 in the image).
FORGE_ENTRY_T0_US="${EPOCHREALTIME//[.,]/}"

tillandsias_print_pending_fleet_messages() {
    command -v tillandsias-plan >/dev/null 2>&1 || return 0
    local out count who
    out="$(tillandsias-plan msg recv --keep 2>/dev/null)" || return 0
    count=$(printf '%s\n' "$out" | grep -cE '^(gap:)?msg:' 2>/dev/null) || true
    case "$count" in '' | *[!0-9]*) count=0 ;; esac
    if [ "$count" -gt 0 ]; then
        who="$(tillandsias-plan msg whoami 2>/dev/null)" || who="unknown"
        printf '[fleet-msg] %s pending message(s) in %s -- run `tillandsias-plan msg recv` to read them\n' \
            "$count" "$who"
    fi
}
tillandsias_print_pending_fleet_messages
if [ "${TILLANDSIAS_FORGE_MSG_DRY_RUN:-}" = "1" ]; then
    exit 0
fi

# ORDER 2862-m7m2: the lane is known BEFORE lib-common.sh is sourced, because
# lib-embed-endpoint.sh resolves the embed endpoint at source time and picks
# the forge default (inference:11434) only when it can see this.
export TILLANDSIAS_HOST_KIND="forge"
source /usr/local/lib/tillandsias/lib-common.sh
# shellcheck source=codex-safe-state.sh
source /usr/local/lib/tillandsias/codex-safe-state.sh

# @trace gap:ON-008
# Load agent profile configuration from config overlay.
# This exports AGENT_PROFILE, AGENT_SUPPORTS_WEB, and related variables
# based on the user's preferred agent (claude, opencode, opencode-web).
load_agent_profile   # lib-common; 1517-p83m (the /opt path never existed)

# @trace spec:forge-git-identity-anonymization
# Agent attribution for git commit trailers.
export TILLANDSIAS_AGENT_NAME="OpenAI Codex"
export TILLANDSIAS_GENERATED_BY="tool=codex"

# @trace spec:simplified-tray-ux
# EXIT trap: pause on error so the popup terminal stays open long enough to
# read the failure. Without this an entrypoint/exec failure closes the window
# instantly (operator repro 2026-07-12: Antigravity lane "crashed right away"
# with no readable error). Mirrors entrypoint-terminal.sh::exit_pause; a
# successful `exec <agent>` replaces the shell, so the trap never fires on
# the happy path.
exit_pause() {
    local exit_code=$?
    if [ $exit_code -ne 0 ] && [ -t 0 ]; then
        echo ""
        echo "═══════════════════════════════════════════════════════"
        echo "ERROR: forge agent launch failed (exit code: $exit_code)"
        echo "═══════════════════════════════════════════════════════"
        echo ""
        # 1457-r8yi: when the host holds the window (tillandsias --hold-window
        # passes TILLANDSIAS_HOST_HOLDS_WINDOW=1 by name), it asks for the one
        # keypress; pausing here too asked for two. Other lanes (macOS, Windows,
        # an operator's own terminal) do not set it and still pause here.
        if [ "${TILLANDSIAS_HOST_HOLDS_WINDOW:-}" != 1 ]; then
            echo "Press any key to exit..."
            read -r -n 1 -s 2>/dev/null || true
        fi
    fi
}
trap 'exit_pause' EXIT

# Keep the broad CODEX_HOME ephemeral and worker-isolated while restoring only
# the reviewed non-credential state whitelist. This must precede the
# background harness probe as well as the foreground Codex launch. Persistence
# is a performance aid, not an availability gate: if its narrow setup fails,
# provider authentication remains ephemeral and helper-owned direct links are
# rolled back when possible. Record detail only in the lifecycle log (no new
# user-visible UX surface).
if ! codex_safe_state_setup; then
    unset CODEX_SQLITE_HOME TILLANDSIAS_CODEX_SAFE_STATE_ROOT \
        TILLANDSIAS_CODEX_SAFE_STATE_READY
    export TILLANDSIAS_CODEX_SAFE_STATE_DISABLED=1
    printf '%s\n' "[codex-state] persistence setup incomplete; provider auth remains ephemeral" \
        >>/tmp/forge-lifecycle.log
fi

# @trace spec:forge-hot-cold-split, spec:agent-cheatsheets
# Populate tmpfs hot mount (/opt/cheatsheets) from image-baked lower layer.
# The --tmpfs mount is already in place (podman establishes it before exec).
forge_step_mark
populate_hot_paths
forge_step_done hot-paths

# @trace plan/issues/macos-forge-base-build-arch-and-fragility-2026-07-05.md (order 188)
# FIRST_RUN arch-aware prebuilt dev-tools into the persistent cache; backgrounded
# so it never blocks the agent launch, and fail-soft.
# Flaky-optional installs run in the background with status files and
# first-use shims (order 1951-vv5m).
forge_step_mark
start_flaky_installs
forge_step_done flaky-installs
ensure_forge_harnesses codex >>/tmp/forge-lifecycle.log 2>&1 &
# 3071-q44e: require_codex below waits for THIS refresh. It reinstalls
# @openai/codex@latest into the persistent prefix, and npm replaces the
# package tree even at the same version, so a codex started meanwhile runs
# from a directory being rewritten (yoga 2026-12-24: the package was rewritten
# 02:57:13-16Z, and codex failed "host executable was not found" for
# codex-code-mode-host at 02:57:15.89Z, then could run no shell command).
HARNESS_REFRESH_PID=$!

# @trace spec:forge-welcome
trace_lifecycle "entrypoint" "codex starting"

# @trace spec:git-mirror-service, spec:forge-offline, spec:cross-platform, spec:wsl-runtime
# Shared dual-transport clone — supports filesystem (Windows/WSL) and git
# daemon (Linux/podman). See lib-common.sh::clone_project_from_mirror.
forge_step_mark
clone_project_from_mirror
forge_step_done clone

# ── SSH key auto-discovery ──────────────────────────────────
# @trace gap:ON-007
# Automatically discover and export SSH keys/agent from the host.
# This enables SSH-based git operations without manual configuration.
export_ssh_env || true

# ── Find project directory ──────────────────────────────────
forge_step_mark
find_project_dir
forge_step_done find-project
[ -n "$PROJECT_DIR" ] && cd "$PROJECT_DIR"
forge_step_mark
configure_git_identity
forge_step_done git-identity
trace_lifecycle "project" "dir=${PROJECT_DIR:-<none>}"
# @trace order:1447-nmq3
# Trust the checked-out project in the worker's (ephemeral) CODEX_HOME so Codex
# does not ask; append-only, forge-gated inside the function.
seed_codex_project_trust "$PROJECT_DIR" || true

# ── Startup context injection ───────────────────────────────
# @trace spec:project-bootstrap-readme
forge_step_mark
inject_startup_context "$PROJECT_DIR"
forge_step_done startup-context

# ── Agent binary (EVERY_LAUNCH install/update) ─────────────
# @trace plan/issues/forge-harness-every-launch-latest-2026-07-04.md (order 181)
forge_step_mark
# 3071-q44e: never start codex while its own refresh rewrites it (see above).
# Bounded: a refresh still running at 180 s is left to finish on its own.
_hr_waited=0
while kill -0 "$HARNESS_REFRESH_PID" 2>/dev/null && [ "$_hr_waited" -lt 180 ]; do
    sleep 1
    _hr_waited=$((_hr_waited + 1))
done
trace_lifecycle "harness" "codex refresh wait: ${_hr_waited}s$(kill -0 "$HARNESS_REFRESH_PID" 2>/dev/null && printf ' (still running at the bound)')"
require_codex
forge_step_done require-harness
[ -x "$CX_BIN" ] || harness_missing_fatal codex
# 3071-q44e: codex runs every shell command through its code-mode host, a
# vendor binary of the platform package. Without it the TUI starts and can
# run nothing, so refuse before it starts.
if ! codex_code_mode_host_present "$CX_BIN"; then
    trace_lifecycle "harness" "refused:forge-codex:code-mode-host-missing — no codex-code-mode-host under the @openai/codex install that $CX_BIN runs"
    harness_missing_fatal codex
fi

# API-key launches need no OAuth state. Otherwise restore the complete opaque
# Codex credential document from the scoped Vault lease mounted only for this
# agent mode; failure is loud before the TUI starts.
#
# Gate on CODEX_API_KEY, NOT OPENAI_API_KEY (order 430). Codex ignores
# OPENAI_API_KEY as an env var — it is only a FIELD NAME inside auth.json — so
# gating on it meant an injected OPENAI_API_KEY suppressed this restore while
# supplying no usable credential, leaving the lane unauthenticated by
# construction.
if [ -z "${CODEX_API_KEY:-}" ]; then
    /usr/local/bin/codex-oauth-vault restore
fi

# ── Expert MCP registration ────────────────────────────────────
# @trace order:605-u9g5, spec:forge-environment-discoverability
# Register forge-plan and project-info as Codex stdio MCP servers through the
# supported `codex mcp add` interface, so a fresh Codex session lists the
# expert tools with zero out-of-band setup. Runs after require_codex (the CLI
# must exist) and before either launch path below. Fail-soft on purpose: a
# registration defect must never block a forge launch — it only costs this
# session the expert tools, and the lifecycle log records why.
if [ -x /usr/local/bin/register-codex-experts ]; then
    if /usr/local/bin/register-codex-experts >>/tmp/forge-lifecycle.log 2>&1; then
        : # registered (or already registered)
    else
        printf '%s\n' "[codex-mcp] expert registration failed; continuing without forge-plan/project-info tools" \
            >>/tmp/forge-lifecycle.log
    fi
fi

# ── Banner ──────────────────────────────────────────────────────
forge_step_mark
show_banner "codex"
forge_step_done banner

# ── Launch Codex ────────────────────────────────────────────
# @trace plan/issues/codex-forge-yolo-defaults-2026-07-04.md (order 171)
# Full-auto inside the forge. The forge container IS the containment boundary
# (--cap-drop=ALL, --security-opt=no-new-privileges, --userns=keep-id,
# proxy-only egress on the --internal enclave network), so Codex's own approval
# prompts and inner seccomp/landlock sandbox add no meaningful security — they
# only stall unattended /meta-orchestration loops and (because the default inner
# sandbox can restrict egress) can block the agent's own network calls.
# `--dangerously-bypass-approvals-and-sandbox` is documented by Codex 0.137.0 as
# "intended solely for running in environments that are externally sandboxed",
# which is exactly this forge. Gated on TILLANDSIAS_HOST_KIND=forge so it can
# only ever engage inside the forge; a non-forge invocation keeps Codex's normal
# approval/sandbox posture. Does NOT weaken the host credential boundary (that is
# the source-mount quarantine, order 170) — it governs command execution and the
# inner sandbox only.
codex_forge_args=()
if [ "${TILLANDSIAS_HOST_KIND:-}" = "forge" ]; then
    codex_forge_args+=(--dangerously-bypass-approvals-and-sandbox)
fi

# ── Non-interactive prompt mode (e2e smoke / unattended loops) ──
# @trace spec:codex-tray-launcher
# When the host launcher passes a prompt (TILLANDSIAS_CODEX_PROMPT, set by
# `tillandsias --codex <project> --prompt "<text>"`), run Codex HEADLESS via
# its `exec` subcommand instead of the interactive TUI — the mirror of the
# OpenCode lane's `opencode run --auto "<prompt>"`.
# This is what lets a forge smoke agent run `/meta-orchestration` as Codex
# alongside OpenCode so their results can be compared. The bypass flag rides
# the exec subcommand (documented on `codex exec`); it stays forge-gated
# above. No TTY is claimed (the launcher already drops --interactive --tty
# for a prompt run), so a background harness never wedges in T-state.
if [ -n "${TILLANDSIAS_CODEX_PROMPT:-}" ]; then
    trace_lifecycle "entrypoint" "codex launching (non-interactive exec)"
    trace_lifecycle "exec" "launching codex exec"
    # Structured output (order 429), opt-in. Delegated runs need a
    # machine-readable transcript so the dispatcher can distinguish success from
    # failure from timeout; interactive/human runs keep the formatted default.
    # `codex exec --json` emits JSONL (thread.started, turn.started/completed/
    # failed, item.completed with nested agent_message text, error). The host
    # captures this stdout directly; no container result path is accepted.
    codex_result_args=()
    if [ "${TILLANDSIAS_AGENT_RESULT_FORMAT:-}" = "json" ]; then
        codex_result_args+=(--json)
    fi
    # 767-nkkq: non-interactive prompted lane is crash-supervised (see the
    # opencode entrypoint for the full rationale; same class, every harness).
    export TILLANDSIAS_CRASH_LAST_OUTPUT="/tmp/forge-lifecycle.log"
    exec /usr/local/bin/harness-supervisor codex \
        /usr/local/bin/codex-oauth-session -- \
        codex exec "${codex_forge_args[@]}" "${codex_result_args[@]}" "$TILLANDSIAS_CODEX_PROMPT"
fi

trace_lifecycle "entrypoint" "codex launching"
forge_step_line total "$((($(_forge_now_us) - ${FORGE_ENTRY_T0_US:-$(_forge_now_us)}) / 1000))"
trace_lifecycle "exec" "launching codex"
exec /usr/local/bin/codex-oauth-session -- codex "${codex_forge_args[@]}" "$@"
