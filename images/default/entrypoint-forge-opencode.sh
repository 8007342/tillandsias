#!/usr/bin/env bash
# entrypoint-forge-opencode.sh — OpenCode forge entrypoint.
#
# Lifecycle: source common -> install/update OpenCode -> install OpenSpec ->
#            find project -> openspec init -> banner -> exec opencode
#
# Secrets: git identity env only; GitHub token stays in git service.

# 2004-in3v: the start of the forge-entry-total span (bash 5 in the image).
FORGE_ENTRY_T0_US="${EPOCHREALTIME//[.,]/}"

# ── Fleet messaging: pending mail at session start (order 1506-ssb5) ───────
# @trace order:1506-ssb5, openspec/changes/fleet-messaging-poc/design.md
#
# `msg recv --keep` is LOCAL READ BOOKKEEPING (msg_store.rs), never reported
# to the sender, and `--keep` skips the inbox/new -> inbox/cur move entirely,
# so a session start can never silently consume a message the way a bare
# `msg recv` would. See entrypoint-forge-codex.sh for the same block and its
# full rationale (Codex is the harness this order is written for; OpenCode
# gets the identical treatment per task 3.2).
#
# Placed BEFORE `source lib-common.sh` on purpose: this block must run — and
# a fixture must be able to run it — on a bare shell carrying none of this
# forge's runtime. TILLANDSIAS_FORGE_MSG_DRY_RUN=1 is that fixture seam
# (scripts/test-fleet-msg-mcp.sh): it runs exactly this block and exits
# before any of the container-only setup below.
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
source /usr/local/lib/tillandsias/lib-local-models.sh

# @trace gap:ON-008
# Load agent profile configuration from config overlay.
# This exports AGENT_PROFILE, AGENT_SUPPORTS_WEB, and related variables
# based on the user's preferred agent (claude, opencode, opencode-web).
load_agent_profile   # lib-common; 1517-p83m (the /opt path never existed), 1743-h9rz (this lane was missed)

# @trace spec:forge-git-identity-anonymization
# Agent attribution for git commit trailers. These env vars are consumed
# by the prepare-commit-msg hook installed in lib-common.sh.
export TILLANDSIAS_AGENT_NAME="OpenCode"
export TILLANDSIAS_GENERATED_BY="tool=opencode"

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

# @trace spec:forge-hot-cold-split, spec:agent-cheatsheets, spec:forge-opencode-onboarding
# Populate tmpfs hot mount (/opt/cheatsheets) from image-baked lower layer.
# The --tmpfs mount is already in place (podman establishes it before exec).
forge_step_mark
populate_hot_paths
forge_step_done hot-paths

# @trace plan/issues/macos-forge-base-build-arch-and-fragility-2026-07-05.md (order 188)
# FIRST_RUN arch-aware prebuilt dev-tools into the persistent cache; backgrounded
# so it never blocks the agent launch, and fail-soft. Started by
# start_flaky_installs below (order 1951-vv5m).
ensure_forge_harnesses opencode >>/tmp/forge-lifecycle.log 2>&1 &

# @trace spec:forge-welcome
trace_lifecycle "entrypoint" "opencode starting"

# @trace spec:git-mirror-service, spec:forge-offline, spec:cross-platform, spec:wsl-runtime
# Clone via the shared lib-common::clone_project_from_mirror — supports both
# filesystem (Windows/WSL) and git daemon (Linux/podman) transports with
# wipe-before-clone for re-attach idempotency.
forge_step_mark
clone_project_from_mirror
forge_step_done clone

# (Inline clone block removed — shared function above replaces it.)

# ── OpenCode + OpenSpec (hard-installed) ───────────────────
# @trace spec:default-image, spec:forge-shell-tools
forge_step_mark
require_opencode
forge_step_done require-harness
[ -x "$OC_BIN" ] || harness_missing_fatal opencode
forge_step_mark
require_openspec
forge_step_done require-openspec
forge_step_mark
apply_opencode_config_overlay
forge_step_done config-overlay

# @trace order:2573-lmlb
# The Local Models lane: pick the Lemonade URL (relay on Windows,
# inference:13305 on Linux) and say in ONE note: line when it is not
# reachable (Linux falls back to the inference container's CPU ollama).
# Before the config steps, which read TILLANDSIAS_LEMONADE_URL.
if [ "${TILLANDSIAS_OPENCODE_LANE:-}" = local-models ]; then
    forge_step_mark
    local_models_lane_prepare
    forge_step_done local-models-lane
fi

# @trace order:2473-ocla, order:2456-lrly
# Local-model Tab agents (local-build, local-plan) on the host's Lemonade
# Server, added only when it answers with a usable model; otherwise nothing
# is added and one note: line says why. Lemonade is reached directly.
lemonade_export_no_proxy || true
forge_step_mark
lemonade_opencode_config /home/forge/.config/opencode/config.json
forge_step_done local-agents

# @trace order:2550-lrtr, spec:inference-policy-router
# The "Router LemonadeLocal" mode is in the overlay unconditionally; its
# router starts here on localhost:13306 and answers "Lemonade is unreachable"
# itself when it is, so the mode never vanishes. Never fails the launch.
opencode_router_start
# @trace order:2765-6kud: context/output limits on the lemonade models, so OpenCode compacts.
opencode_router_limits /home/forge/.config/opencode/config.json

# @trace order:2573-lmlb: the Local Models lane opens on the local router.
if [ "${TILLANDSIAS_OPENCODE_LANE:-}" = local-models ]; then
    local_models_default_agent /home/forge/.config/opencode/config.json
    # 2690-asxv: offline defaults (model, small_model, default agent) via node.
    local_models_offline_defaults /home/forge/.config/opencode/config.json
fi

# @trace spec:default-image, spec:tillandsias-vault
# Preserve the existing Gemini credential source, but adapt it inside the
# container to OpenCode's no-file environment contract. Both the actual
# credential and the installed-binary contract are verified before launch.
forge_step_mark
prepare_opencode_vault_auth
forge_step_done vault-auth
forge_step_mark
opencode_actual_auth_ok "$OC_BIN"
forge_step_done auth-check

# @trace order:2551-rclc, order:2554-acgr, spec:inference-policy-router
# Cloud subagents for "Router Cloud + LemonadeLocal": Big Pickle always, the
# latest OpenAI Luna/Terra/Sol/Astra only with an OpenAI login. After the auth
# check so `opencode auth list` sees the login. Never fails the launch.
opencode_cloud_agents_config "$OC_BIN" /home/forge/.config/opencode/config.json
# @trace order:2882-23cm: the slim first-turn prompt of a small tier (role map
# first_turn_prompt), after every agent exists. Other tiers: unchanged.
opencode_first_turn_prompt /home/forge/.config/opencode/config.json

trace_lifecycle "entrypoint" "opencode ready"

# ── Inference probe (async-inference-launch contract) ───────
# The inference container is started asynchronously off the forge's critical
# path (see spec:async-inference-launch). Probe the endpoint with a short
# timeout; log for accountability but do NOT block — opencode's config.json
# points at http://inference:11434 and opencode itself will surface a clear
# provider error if the user invokes a local-LLM action before inference
# is ready. If the user never uses local inference, it doesn't matter that
# the probe failed.
# @trace spec:async-inference-launch, spec:inference-container
if command -v curl &>/dev/null; then
    if curl -m 1 -sf "http://inference:11434/api/version" >/dev/null 2>&1; then
        trace_lifecycle "inference" "ready (probe passed)"
    else
        trace_lifecycle "inference" "not-ready (probe failed; opencode will surface provider error if you try local inference)"
    fi
fi

# ── SSH key auto-discovery ──────────────────────────────────
# @trace gap:ON-007
# Automatically discover and export SSH keys/agent from the host.
# This enables SSH-based git operations without manual configuration.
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
openspec_init_if_absent "$PROJECT_DIR" opencode
forge_step_done openspec-init
# 3001-mpym: dark unless the host passed TILLANDSIAS_AGENT_ROLES=1.
agent_roles_install opencode /home/forge/.config/opencode/config.json /home/forge/.config/opencode/config.json

# ── Startup context injection ───────────────────────────────
# @trace spec:project-bootstrap-readme
forge_step_mark
inject_startup_context "$PROJECT_DIR"
forge_step_done startup-context

# ── Banner ──────────────────────────────────────────────────
forge_step_mark
show_banner "opencode"
forge_step_done banner

# ── TUI detail defaults (operator 2026-12-11) ──────────────
# Thinking, timestamps and generic tool output are shown by default in the
# OpenCode and Local Models lanes. Only ABSENT keys are seeded, so a choice the
# user made in OpenCode's settings survives the next launch.
_oc_kv="$HOME/.local/state/opencode/kv.json"
mkdir -p "${_oc_kv%/*}" 2>/dev/null || true
node -e '
const fs = require("fs"), f = process.argv[1];
let kv = {};
try { kv = JSON.parse(fs.readFileSync(f, "utf8")) || {}; } catch {}
const want = { thinking_mode: "show", timestamps: "show", generic_tool_output_visibility: true, tool_details_visibility: true };
let changed = false;
for (const [k, v] of Object.entries(want)) if (!(k in kv)) { kv[k] = v; changed = true; }
if (changed) fs.writeFileSync(f, JSON.stringify(kv));
' "$_oc_kv" 2>/dev/null || echo "[entrypoint] note: could not seed OpenCode TUI defaults in $_oc_kv" >&2

# ── Synthetic first prompt (startup skill) ─────────────────
# @trace spec:project-bootstrap-readme
# Write a synthetic first message to OpenCode's init-prompt path so the
# routing decision (/startup) is taken inside the OpenCode session.
# This survives OpenCode upgrades and is idempotent across container restarts.
OPENCODE_INIT_PROMPT="/tmp/opencode-init-prompt.txt"
# Order 805-yzhw: this guard used to be `[ -w "$(dirname ...)" ]`, which tests
# PERMISSION and says nothing about SPACE. On a full tmpfs the guard passes,
# the redirect then fails, and the operator gets a bare
# `line NNN: echo: write error: No space left on device` that never mentions
# /tmp — the condition that actually broke the lane. Write first, then check
# whether the write landed, and name the filesystem when it did not.
_oc_write_init_prompt() {
    if [ -n "${TILLANDSIAS_OPENCODE_PROMPT:-}" ]; then
        {
            echo "run /startup"
            printf '\n%s\n' "$TILLANDSIAS_OPENCODE_PROMPT"
        } > "$OPENCODE_INIT_PROMPT" 2>/dev/null
    else
        echo "run /startup" > "$OPENCODE_INIT_PROMPT" 2>/dev/null
    fi
    [ -s "$OPENCODE_INIT_PROMPT" ]
}

if _oc_write_init_prompt; then
    trace_lifecycle "startup" "synthetic startup prompt written to $OPENCODE_INIT_PROMPT"
    export OPENCODE_INIT_PROMPT_FILE="$OPENCODE_INIT_PROMPT"
else
    rm -f "$OPENCODE_INIT_PROMPT" 2>/dev/null || true
    echo "[entrypoint] WARNING: could not write $OPENCODE_INIT_PROMPT — the /startup routing prompt will not be injected." >&2
    echo "[entrypoint] /tmp usage in this container:" >&2
    df -h /tmp >&2 2>/dev/null || true
    echo "[entrypoint] If /tmp is full this is order 805-yzhw: a failed vendor harness install can leave a ~127MB tree behind on a 256MB tmpfs." >&2
    trace_lifecycle "startup" "synthetic first prompt NOT written (see /tmp usage above)"
fi

# ── Renderer environment: full-TUI parity with native Linux / WSL2 ─────────
# The macOS attach chain (Terminal.app -> screen -> vsock -> guest PTY ->
# container) delivers only TERM to the child (host-shell env_clear), so OpenCode
# renders without truecolor and can fall back to a reduced layout (no sidebar).
# Advertise a capable terminal explicitly so OpenCode uses the SAME renderer it
# does on Linux/WSL2: FORCE_COLOR pins Node/Ink color depth, COLORTERM signals
# truecolor, TERM stays a real 256-color entry if none arrived.
export TERM="${TERM:-xterm-256color}"
export COLORTERM="${COLORTERM:-truecolor}"
export FORCE_COLOR="${FORCE_COLOR:-3}"
# ── Non-interactive tool shells (order 2870-5zz8) ───────────────────────────
# The agent's bash tool has no TTY to answer a pager, an editor or a credential
# prompt. A local-model agent prefixed ~every git command with
# `CI=true GIT_TERMINAL_PROMPT=0 GIT_PAGER=cat PAGER=cat GIT_EDITOR=: ...` out
# of fear of hanging. Set them once here so its commands stay short. Each keeps
# a value that arrived from outside.
export GIT_TERMINAL_PROMPT="${GIT_TERMINAL_PROMPT:-0}"
export GCM_INTERACTIVE="${GCM_INTERACTIVE:-never}"
export GIT_PAGER="${GIT_PAGER:-cat}"
export PAGER="${PAGER:-cat}"
export GIT_EDITOR="${GIT_EDITOR:-:}"
export GIT_MERGE_AUTOEDIT="${GIT_MERGE_AUTOEDIT:-no}"
export DEBIAN_FRONTEND="${DEBIAN_FRONTEND:-noninteractive}"
# One-line renderer self-diagnostic: size/colors/terminfo say instantly whether a
# still-degraded render is a WIDTH problem (screen-on-serial winsize not seeding
# the guest) or a MISSING-TERMINFO problem (ncurses-term absent in the image).
{
    _oc_size="$(stty size </dev/tty 2>/dev/null || echo '? ?')"
    _oc_colors="$(tput colors 2>/dev/null || echo '?')"
    _oc_tinfo="$(infocmp "$TERM" >/dev/null 2>&1 && echo present || echo MISSING)"
    echo "[opencode] renderer: TERM=$TERM COLORTERM=$COLORTERM FORCE_COLOR=$FORCE_COLOR size(rows cols)=[$_oc_size] colors=$_oc_colors terminfo=$_oc_tinfo" >&2
} 2>/dev/null || true

# ── Launch OpenCode ─────────────────────────────────────────
trace_lifecycle "entrypoint" "opencode launching"
forge_step_line total "$((($(_forge_now_us) - ${FORGE_ENTRY_T0_US:-$(_forge_now_us)}) / 1000))"

# Detect if `--print` is in the arguments.
IS_DIAGNOSTICS=false
for arg in "$@"; do
    if [ "$arg" = "--print" ]; then
        IS_DIAGNOSTICS=true
    fi
done

# Permission bypass flag (order 429). This passed
# `--dangerously-skip-permissions` for a long time — a flag opencode DOES NOT
# HAVE. Verified against the installed opencode 1.18.3: it is absent from
# `opencode run --help`, and yargs is non-strict so unknown flags are silently
# swallowed. The lane's permissive behaviour has therefore been coming entirely
# from `"permission": "allow"` in the config overlay, not from this flag. The
# real flag is `--auto` ("auto-approve permissions that are not explicitly
# denied"), so pass that and make the intent actual rather than accidental.
oc_auto_args=(--auto)
# 2573-lmlb: the Local Models lane auto-approves in the TUI too, as the other
# harnesses do (opencode ignores flags it does not know, so this is safe).
oc_tui_args=()
if [ "${TILLANDSIAS_OPENCODE_LANE:-}" = local-models ]; then oc_tui_args=(--auto); fi

# Structured output (order 429), opt-in. Delegated runs need a machine-readable
# transcript so the dispatcher can tell success from failure from timeout;
# interactive/human runs must keep the formatted default. `--format json` emits
# raw JSON events with text and finish reasons nested under `part`.
oc_format_args=()
if [ "${TILLANDSIAS_AGENT_RESULT_FORMAT:-}" = "json" ]; then
    oc_format_args=(--format json)
fi

# 767-nkkq: NON-INTERACTIVE runs go through the PID-1 crash supervisor — a
# Bun/JSC SIGSEGV (the 604-vmcg class) becomes a loud
# `fail:harness-crashed:...` verdict + evidence file + truthful nonzero exit
# instead of a silent status-139 container death that loses in-flight work.
# The supervisor NEVER restarts the agent (a crashed drain cycle must not
# re-run its prompt unattended). The INTERACTIVE lane below stays a direct
# exec on purpose: a human is watching that tty (a crash there is seen), and
# keeping the TUI as PID 1 preserves its signal/job-control semantics.
export TILLANDSIAS_CRASH_LAST_OUTPUT="/tmp/forge-lifecycle.log"
# 1941-rlim: while a provider usage limit recorded by an earlier run has not
# lifted, refuse BEFORE calling the provider (every call before the deadline
# only burns more of a quota the whole fleet shares). Exit 75 = try later.
# shellcheck source=/dev/null
if [ -r /usr/local/lib/tillandsias/lib-provider-limit.sh ] \
    && . /usr/local/lib/tillandsias/lib-provider-limit.sh \
    && provider_limit_refuse opencode; then
    trace_lifecycle "exec" "refused: opencode usage limit has not lifted (1941-rlim)"
    exit 75
fi
if [ -n "${TILLANDSIAS_OPENCODE_PROMPT:-}" ]; then
    # 2918-9caj: the Local Models lane runs the prompt on the agent and model
    # its config names (--agent/--model, opencode 1.19.6 `run`); otherwise
    # OpenCode's own default (build · big-pickle) wins. A cloud model under
    # --local-models is refused before anything runs. Other lanes: unchanged.
    oc_lane_args=()
    if [ "${TILLANDSIAS_OPENCODE_LANE:-}" = local-models ]; then
        if ! _oc_sel="$(local_models_run_selection /home/forge/.config/opencode/config.json)"; then
            echo "$_oc_sel"
            trace_lifecycle "exec" "$_oc_sel (2918-9caj)"
            exit 78
        fi
        { IFS= read -r _oc_agent; IFS= read -r _oc_model; } <<<"$_oc_sel"
        [ -n "$_oc_agent" ] && oc_lane_args+=(--agent "$_oc_agent")
        oc_lane_args+=(--model "$_oc_model")
    fi
    # 2609-pqts: the guard's verdict on the lane log, measured, not inferred.
    forge_print_credential_guard_verdict "${PROJECT_DIR:-$PWD}"
    trace_lifecycle "exec" "launching prompted opencode run (supervised, 767-nkkq)"
    # 1385-h6uz: `opencode run` prints a tool call only when it FINISHES, so a
    # long call (a build) was silent for hours. Announce each call as it
    # starts, from opencode's own log, on this lane's stdout (which streams to
    # the host). Started before the exec so it outlives this shell; it says so
    # loudly if the log never appears. Best-effort: absent, the run is as before.
    if [ -x /usr/local/bin/opencode-tool-start-follower ]; then
        /usr/local/bin/opencode-tool-start-follower &
    fi
    # 2952-5rcx: `opencode run` exits 1 on any session error; one the local
    # router marked recoverable (overflow, transient) continues the session
    # (`run --continue`), at most TILLANDSIAS_OPENCODE_CONTINUE_MAX times, each
    # announced (harness-supervisor). 0 turns it off.
    export HARNESS_CONTINUE_MAX="${TILLANDSIAS_OPENCODE_CONTINUE_MAX:-2}"
    export HARNESS_CONTINUE_MARKER="${OPENCODE_ROUTER_RECOVERABLE_FILE:-/tmp/opencode-router-recoverable}"
    export HARNESS_CONTINUE_FLAG="--continue"
    export HARNESS_CONTINUE_PROMPT="Continue the task from where it stopped. The last step ended on a recoverable error (context size or a busy model); check the current state before repeating any action."
    # 2965-g4cx: after a context overflow the lane starts a FRESH session with
    # this handoff, the original prompt, and the approved continuation sentence
    # (harness-supervisor.sh), never --continue on the session that overflowed.
    export HARNESS_CONTINUE_OVERFLOW_PROMPT="A previous attempt at this task ran out of context and its session was closed. This is a new session with the same task. Check the current state (git status, git log, the files already changed) before repeating any step, and do not redo work that is already done. The task was:"
    export HARNESS_CONTINUE_OVERFLOW_TAIL="Continue with the remaining steps. When everything is done, end with DONE. If you cannot continue, end with BLOCKED: <reason>."
    # 2957-d7vr: a small local model may end its turn mid-task and `opencode run`
    # then exits 0. The prompt ends with the completion suffix, and an exit 0
    # whose final text does not end with DONE or BLOCKED: <reason> continues the
    # session with the SAME continuation sentence as the overflow reseed (one
    # constant), at most TILLANDSIAS_OPENCODE_IDLE_CONTINUE_MAX times (default
    # 5; 0 turns it off), on its own counter.
    OC_COMPLETION_SUFFIX="When the task is complete, end your final message with DONE; if you are blocked, end with BLOCKED: <reason>."
    export HARNESS_COMPLETION_SUFFIX="$OC_COMPLETION_SUFFIX"
    export HARNESS_IDLE_CONTINUE_MAX="${TILLANDSIAS_OPENCODE_IDLE_CONTINUE_MAX:-5}"
    export HARNESS_IDLE_CONTINUE_PROMPT="$HARNESS_CONTINUE_OVERFLOW_TAIL"
    export HARNESS_IDLE_READER="/usr/local/bin/opencode-session-tail"
    exec /usr/local/bin/harness-supervisor opencode \
        "$OC_BIN" run "${oc_auto_args[@]}" "${oc_lane_args[@]}" "${oc_format_args[@]}" "$TILLANDSIAS_OPENCODE_PROMPT

$OC_COMPLETION_SUFFIX"
elif [ "$IS_DIAGNOSTICS" = "true" ]; then
    trace_lifecycle "exec" "launching unattended opencode run (supervised, 767-nkkq)"
    # Execute the unattended loop run command.
    # We ignore the other passed arguments (--print, --output-format, json) as they are intended for the orchestrator,
    # and instead run opencode unattended using the synthetic prompt or command.
    exec /usr/local/bin/harness-supervisor opencode \
        "$OC_BIN" run "${oc_auto_args[@]}" "${oc_format_args[@]}" "run /startup"
else
    trace_lifecycle "exec" "launching opencode ($OC_BIN)"
    exec "$OC_BIN" "${oc_tui_args[@]}" "$@"
fi
