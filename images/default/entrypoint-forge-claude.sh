#!/usr/bin/env bash
# entrypoint-forge-claude.sh — Claude Code forge entrypoint.
#
# Lifecycle: source common -> install/update Claude Code -> install OpenSpec ->
#            find project -> openspec init -> banner -> exec claude
#
# Secrets: git identity env plus Claude auth; GitHub token stays in git service.

# 2004-in3v: the start of the forge-entry-total span (bash 5 in the image).
FORGE_ENTRY_T0_US="${EPOCHREALTIME//[.,]/}"

# ORDER 2862-m7m2: the lane is known BEFORE lib-common.sh is sourced, because
# lib-embed-endpoint.sh resolves the embed endpoint at source time and picks
# the forge default (inference:11434) only when it can see this.
export TILLANDSIAS_HOST_KIND="forge"
source /usr/local/lib/tillandsias/lib-common.sh

# @trace gap:ON-008
# Load agent profile configuration from config overlay.
# This exports AGENT_PROFILE, AGENT_SUPPORTS_WEB, and related variables
# based on the user's preferred agent (claude, opencode, opencode-web).
load_agent_profile   # lib-common; 1517-p83m (the /opt path never existed)

# @trace spec:forge-git-identity-anonymization
# Agent attribution for git commit trailers.
export TILLANDSIAS_AGENT_NAME="Claude Code"
export TILLANDSIAS_GENERATED_BY="tool=claude-code"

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
# so it never blocks the agent launch, and fail-soft. Started by
# start_flaky_installs below (order 1951-vv5m).

# @trace plan/issues/forge-harness-every-launch-latest-2026-07-04.md (order 181)
# EVERY_LAUNCH agent harness update; backgrounded, fail-soft.
ensure_forge_harnesses claude >>/tmp/forge-lifecycle.log 2>&1 &

# @trace spec:forge-welcome
trace_lifecycle "entrypoint" "claude-code starting"

# @trace spec:git-mirror-service, spec:forge-offline, spec:cross-platform, spec:wsl-runtime
# Shared dual-transport clone — supports filesystem (Windows/WSL) and git
# daemon (Linux/podman). See lib-common.sh::clone_project_from_mirror.
forge_step_mark
clone_project_from_mirror
forge_step_done clone

# ── Claude Code + OpenSpec (hard-installed) ────────────────
# @trace spec:default-image, spec:forge-shell-tools
forge_step_mark
require_claude
forge_step_done require-harness
[ -x "$CC_BIN" ] || harness_missing_fatal claude-code
forge_step_mark
require_openspec
forge_step_done require-openspec

# @trace spec:forge-offline, spec:podman-secrets-integration, spec:tillandsias-vault
# API-key launches need no OAuth state. Otherwise restore the complete opaque
# Claude credential document (harvested by `tillandsias --claude-login`,
# device flow) from Vault — Codex order-339 pattern; failure is loud before
# the TUI starts and names the login command.
if [ -z "${ANTHROPIC_API_KEY:-}" ]; then
    TILLANDSIAS_OAUTH_PROVIDER=claude /usr/local/bin/provider-oauth-vault restore
    trace_lifecycle "credentials" "claude: OAuth document restored from vault"
else
    trace_lifecycle "credentials" "claude: API-key session (no OAuth restore)"
fi

# @trace spec:forge-environment-discoverability, order:568
# Run after OAuth restore because Claude keeps credentials and MCP registration
# in the same document. The overlay merge preserves every non-MCP field.
forge_step_mark
apply_claude_config_overlay
forge_step_done config-overlay
forge_step_mark
seed_claude_first_run_defaults
forge_step_done first-run-defaults
# @trace spec:default-image, order:1437-y2wu
# Pre-accept the bypass-permissions dialog (forge-gated inside the function
# itself). Must run BEFORE the approvals restore below so the live config
# already carries the consent and a stale/absent vault doc can never bring
# the dialog back.
forge_step_mark
seed_claude_bypass_consent
forge_step_done bypass-consent
# @trace order:1443-we89
# The Bash-tool bridge: merge the image's PreToolUse hook into
# ~/.claude/settings.json (additive, idempotent, forge-gated). The approvals
# restore below only touches ~/.claude.json, so it cannot undo this.
seed_claude_pretooluse_hook || true
seed_claude_sessionstart_hook || true
# order:2017-wtbr: sub-agent worktrees start from the session's HEAD.
seed_claude_worktree_base_head || true
# Operator-approved interactive dialogs, restored from vault (2026-08-31):
# first-ever launch prompts once — those are valid prompts — the watcher
# below harvests the approval, and every later forge launch restores it.
/usr/local/bin/claude-approvals-vault restore || true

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
# Trust the checked-out project so Claude does not ask (forge-gated inside the
# function). It needs PROJECT_DIR, so it runs here: after first-run defaults,
# the bypass seed and the approvals restore above, which a restored document
# therefore cannot undo.
seed_claude_project_trust "$PROJECT_DIR" || true

# ── Export project environment ───────────────────────────────
# @trace spec:forge-environment-discoverability
# Export discovery env vars: TILLANDSIAS_PROJECT_PATH, TILLANDSIAS_PROJECT_GENUS
forge_step_mark
export_project_env
forge_step_done project-env

# ── OpenSpec init (only when absent, silent) ────────────────
# Never rewrites a committed /opsx set: a launch must not modify tracked
# files (order 1422-w3p8; see openspec_init_if_absent in lib-common.sh).
# The CLI is the project's pinned version when openspec/cli-version exists
# (order 1441-myz3; see ensure_openspec_pinned).
forge_step_mark
ensure_openspec_pinned "$PROJECT_DIR"
forge_step_done openspec-pin
# Flaky-optional installs (dev tools, prebuilt tools) run in
# the background with status files and first-use shims (order 1951-vv5m).
forge_step_mark
start_flaky_installs
forge_step_done flaky-installs
forge_step_mark
openspec_init_if_absent "$PROJECT_DIR" claude
forge_step_done openspec-init

# ── Startup context injection ───────────────────────────────
# @trace spec:project-bootstrap-readme
forge_step_mark
inject_startup_context "$PROJECT_DIR"
forge_step_done startup-context

# ── Banner ──────────────────────────────────────────────────
forge_step_mark
show_banner "claude"
forge_step_done banner

# ── Launch Claude Code ──────────────────────────────────────
trace_lifecycle "entrypoint" "claude launching"
forge_step_line total "$((($(_forge_now_us) - ${FORGE_ENTRY_T0_US:-$(_forge_now_us)}) / 1000))"
trace_lifecycle "exec" "launching claude-code ($CC_BIN)"
# Rotation harvest (Codex order-340 pattern): the session wrapper watches the
# credential file and persists refresh-token rotations back to Vault before
# --rm teardown, so the NEXT launch does not re-prompt.
export TILLANDSIAS_OAUTH_PROVIDER=claude
export TILLANDSIAS_CODEX_VAULT_HELPER=/usr/local/bin/provider-oauth-vault
# Approvals watcher: $$ becomes claude's pid at exec below, so the watch
# tracks the session itself and performs a final harvest when it exits —
# the operator's first-ever approval reaches vault within seconds.
/usr/local/bin/claude-approvals-vault watch $$ &
# Mirror of the codex full-auto gate (order 358 family; operator repro
# 2026-07-16: interactive Claude prompted for every tool call inside the
# forge — 'regular mode is too slow'). The forge IS the external sandbox
# (--cap-drop=ALL, enclave egress, credential quarantine order 170), so
# per-action permission prompts add no security and stall both attended
# and unattended sessions. Gated on TILLANDSIAS_HOST_KIND=forge so a
# non-forge invocation keeps Claude's normal permission posture.
claude_forge_args=()
if [ "${TILLANDSIAS_HOST_KIND:-}" = "forge" ]; then
    claude_forge_args+=(--dangerously-skip-permissions)
fi
# Remote Control by default (2026-11-13): the launcher sets
# TILLANDSIAS_CLAUDE_SESSION_NAME=<project>-forge for `--claude` (opt out with
# `--no-remote-control`). Joined only when the installed claude advertises
# --remote-control; otherwise fall back silently to a plain session.
append_claude_remote_control_args() {
    local name="${TILLANDSIAS_CLAUDE_SESSION_NAME:-}"
    [ -n "$name" ] || return 0
    local help
    help="$("$CC_BIN" --help 2>/dev/null)" || true
    case "$help" in *--remote-control*) ;; *) return 0 ;; esac
    claude_forge_args+=(--remote-control "$name" --name "$name")
}
append_claude_remote_control_args
# Coordinator-minted sessions (2026-08-31): an initial prompt threaded from
# `tillandsias <project> --claude --prompt "<text>"` opens the INTERACTIVE
# session with the message already submitted — typically "report to the
# coordinator for directions" — so a fleet coordinator can launch sibling
# forge agents and direct them over the remote-control channel.
if [ -n "${TILLANDSIAS_CLAUDE_PROMPT:-}" ]; then
    claude_forge_args+=("$TILLANDSIAS_CLAUDE_PROMPT")
fi
# 3075-4qsd: no claude.ai account connectors in a forge. Signed in with a
# claude.ai subscription, Claude Code fetches the account's connectors
# (mail, calendar, drive, docs, ...) as MCP servers. A forge must not reach the
# operator's personal accounts (yoga 2026-12-24: 80 mcp__claude_ai_* tools in
# a fresh lean forge). The documented switch, per process
# (code.claude.com/docs/en/env-vars): "Set to `false` to stop Claude Code from
# fetching claude.ai MCP servers." It is an environment variable, not a
# settings key, so a settings.json restored from the vault cannot undo it.
export ENABLE_CLAUDEAI_MCP_SERVERS=false
exec /usr/local/bin/codex-oauth-session -- "$CC_BIN" "${claude_forge_args[@]}" "$@"
