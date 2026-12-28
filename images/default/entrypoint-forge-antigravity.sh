#!/usr/bin/env bash
# entrypoint-forge-antigravity.sh — Antigravity agent forge entrypoint.
#
# Lifecycle: source common -> populate hot paths -> setup CA -> find project -> banner -> exec agy
#
# @trace spec:forge-hot-cold-split

# 2004-in3v: the start of the forge-entry-total span (bash 5 in the image).
FORGE_ENTRY_T0_US="${EPOCHREALTIME//[.,]/}"

# ORDER 2862-m7m2: the lane is known BEFORE lib-common.sh is sourced, because
# lib-embed-endpoint.sh resolves the embed endpoint at source time and picks
# the forge default (inference:11434) only when it can see this.
export TILLANDSIAS_HOST_KIND="forge"
source /usr/local/lib/tillandsias/lib-common.sh

# @trace gap:ON-008
# Load agent profile configuration from config overlay.
load_agent_profile   # lib-common; 1517-p83m (the /opt path never existed)

# @trace spec:forge-git-identity-anonymization
# Agent attribution for git commit trailers.
export TILLANDSIAS_AGENT_NAME="Google Antigravity"
export TILLANDSIAS_GENERATED_BY="tool=antigravity"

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
# Refresh every provider harness on each forge launch.  The updater is
# idempotent and fail-soft; require_antigravity below remains the primary
# lane's actionable gate when no cached binary exists.
ensure_forge_harnesses antigravity >>/tmp/forge-lifecycle.log 2>&1 &

# @trace spec:forge-welcome
trace_lifecycle "entrypoint" "antigravity starting"

# @trace spec:git-mirror-service, spec:forge-offline, spec:cross-platform, spec:wsl-runtime
forge_step_mark
clone_project_from_mirror
forge_step_done clone

# ── SSH key auto-discovery ──────────────────────────────────
# @trace gap:ON-007
export_ssh_env || true

# ── Find project directory ──────────────────────────────────
forge_step_mark
find_project_dir
forge_step_done find-project

# ── Export project environment ───────────────────────────────
# @trace spec:forge-environment-discoverability
# Export discovery env vars: TILLANDSIAS_PROJECT_PATH, TILLANDSIAS_PROJECT_GENUS
forge_step_mark
export_project_env
forge_step_done project-env

[ -n "$PROJECT_DIR" ] && cd "$PROJECT_DIR"
forge_step_mark
configure_git_identity
forge_step_done git-identity
trace_lifecycle "project" "dir=${PROJECT_DIR:-<none>}"
# @trace order:1447-nmq3
# Trust the checked-out project in agy's settings.json (trustedWorkspaces), so
# the "Do you trust the contents of this project?" dialog does not appear.
seed_agy_workspace_trust "/home/forge/src" || true
seed_agy_workspace_trust "$PROJECT_DIR" || true

# @trace order:1678-62p7, spec:host-browser-mcp
# Configure forge MCP servers (forge-plan, project-info, host-browser, git-tools)
apply_antigravity_config_overlay || true

# ── Startup context injection ───────────────────────────────
# @trace spec:project-bootstrap-readme
forge_step_mark
inject_startup_context "$PROJECT_DIR"
forge_step_done startup-context

# ── Banner ──────────────────────────────────────────────────
forge_step_mark
show_banner "antigravity"
forge_step_done banner

# ── Ensure the Antigravity CLI (agy) — EVERY_LAUNCH, latest ─────
# @trace plan/issues/forge-harness-every-launch-latest-2026-07-04.md (order 181)
# require_antigravity lives in lib-common.sh (shared with the --agy-login
# ephemeral login container; operator repro 2026-07-15).
if ! require_antigravity; then
    trace_lifecycle "error" "agy not found on PATH after 3 install attempts"
    echo ""
    echo "═══════════════════════════════════════════════════════"
    echo "ERROR: Antigravity CLI (agy) could not be installed."
    echo ""
    # 3022-zp9b: the failing step's own words, not a guess.
    echo "Failed 3 times, last at the ${AGY_INSTALL_STEP:-install} step. Its output:"
    printf '  %s\n' "${AGY_INSTALL_ERROR:-(it printed nothing)}"
    if [ "${AGY_INSTALL_STEP:-}" = download ]; then
        echo ""
        echo "The download of https://antigravity.google/cli/install.sh failed: check"
        echo "the forge proxy's egress for antigravity.google."
    fi
    echo "═══════════════════════════════════════════════════════"
    echo ""
    exit 1
fi

# ── Forge bypass: auto-approve permissions without prompting ───
# `--dangerously-skip-permissions` is documented by agy --help as the
# non-interactive / skip-approvals flag, analogous to OpenCode's
# `--dangerously-skip-permissions` and Codex's
# `--dangerously-bypass-approvals-and-sandbox`. Gated on
# TILLANDSIAS_HOST_KIND=forge so it only activates inside the already-
# sandboxed forge container. Verified against `agy --help` on 2026-07-06.
agy_forge_args=()
if [ "${TILLANDSIAS_HOST_KIND:-}" = "forge" ]; then
    agy_forge_args+=(--dangerously-skip-permissions)
fi

# ── Credentials ─────────────────────────────────────────────
# @trace spec:tillandsias-vault
# API-key launches need no OAuth state. Otherwise restore the opaque agy
# credential from Vault (harvested by `tillandsias --agy-login`). Upstream
# antigravity-cli issue #479: the FILE token store can be write-only for
# fresh headless processes, so the restore also materializes an
# ANTIGRAVITY_TOKEN env file (the sanctioned headless channel) which we
# source before exec — both channels populated.
if [ -z "${GEMINI_API_KEY:-}" ]; then
    TILLANDSIAS_OAUTH_PROVIDER=antigravity /usr/local/bin/provider-oauth-vault restore
    # shellcheck disable=SC1091
    [ -f /tmp/agy-token.env ] && . /tmp/agy-token.env
    trace_lifecycle "credentials" "antigravity: OAuth restored (file + ANTIGRAVITY_TOKEN env)"
else
    trace_lifecycle "credentials" "antigravity: API-key session (no OAuth restore)"
fi

# ── Provider limit ──────────────────────────────────────────
# 3095-dnsi: agy writes its quota refusal to its own CLI log, not to the lane
# (`HTTP 429 RESOURCE_EXHAUSTED: Individual quota reached … Resets in 3h8m1s`).
# Follow the log this run creates and record the limit, so the message mover
# tells senders this lane is rate limited until it resets. It outlives the
# exec below as agy's child and ends with the container.
# shellcheck source=/dev/null
if [ -r /usr/local/lib/tillandsias/lib-provider-limit.sh ]; then
    (
        . /usr/local/lib/tillandsias/lib-provider-limit.sh
        logdir="$HOME/.gemini/antigravity-cli/log"
        mark="$(mktemp)"
        log=""
        for _ in $(seq 1 120); do
            log="$(find "$logdir" -maxdepth 1 -name 'cli-*.log' -newer "$mark" 2>/dev/null | head -n 1)"
            [ -n "$log" ] && break
            sleep 1
        done
        rm -f "$mark"
        [ -n "$log" ] || exit 0
        tail -n 0 -F "$log" 2>/dev/null | while IFS= read -r line; do
            provider_limit_watch_line antigravity "$line" >/dev/null
        done
    ) </dev/null >/dev/null 2>&1 &
fi

# ── Launch Antigravity ──────────────────────────────────────
trace_lifecycle "entrypoint" "antigravity launching"
forge_step_line total "$((($(_forge_now_us) - ${FORGE_ENTRY_T0_US:-$(_forge_now_us)}) / 1000))"
trace_lifecycle "exec" "launching agy"
export TILLANDSIAS_OAUTH_PROVIDER=antigravity
export TILLANDSIAS_CODEX_VAULT_HELPER=/usr/local/bin/provider-oauth-vault
exec /usr/local/bin/codex-oauth-session -- agy "${agy_forge_args[@]}" "$@"
