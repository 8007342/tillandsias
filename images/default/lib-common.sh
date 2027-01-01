#!/usr/bin/env bash
# lib-common.sh — Shared setup for all Tillandsias entrypoints.
#
# This file is SOURCED (not executed) by per-type entrypoint scripts.
# It must NOT contain `exit` or `exec` statements.
#
# Location in image: /usr/local/lib/tillandsias/lib-common.sh
# @trace spec:ephemeral-guarantee

set -euo pipefail

# ── Certificate Authority injection ──────────────────────────
# @trace spec:transparent-https-caching
# The image preserves Fedora's vendor roots at an immutable path and points
# Fedora's standard extracted bundle symlink at this forge-owned /run target.
# Compose the per-install CA into that target atomically, before any network
# client starts. The forge remains rootless and can only alter its own
# ephemeral trust bundle; no environment-specific CA path is required.
init_runtime_ca_trust() {
    local vendor_bundle="/usr/local/share/tillandsias/vendor-ca-bundle.crt"
    # 2007-uvtl: the read-only cert-only directory; the single-file bind is
    # what an older launcher still provides.
    local runtime_ca="/run/tillandsias/ca/intermediate.crt"
    [ -r "$runtime_ca" ] || runtime_ca="/run/tillandsias/ca-chain.crt"
    local trust_bundle="/run/tillandsias/ca-bundle.crt"
    local temporary_bundle

    if [ ! -r "$vendor_bundle" ]; then
        echo "[trust] ERROR: image vendor CA bundle is missing: $vendor_bundle" >&2
        return 1
    fi
    if [ ! -w "$(dirname "$trust_bundle")" ]; then
        echo "[trust] ERROR: runtime trust boundary is not writable: $(dirname "$trust_bundle")" >&2
        return 1
    fi

    temporary_bundle="$(mktemp "${trust_bundle}.XXXXXX")"
    if [ -r "$runtime_ca" ]; then
        # Each marker on a whole line of its own, as `grep -q '^…$'` judged
        # it (2751-de95: two grep forks before; bash-3.2 read loop).
        local _ca_line _ca_begin=1 _ca_end=1
        while IFS= read -r _ca_line || [ -n "$_ca_line" ]; do
            case "$_ca_line" in
                '-----BEGIN CERTIFICATE-----') _ca_begin=0 ;;
                '-----END CERTIFICATE-----') _ca_end=0 ;;
            esac
        done <"$runtime_ca" || _ca_begin=1   # unreadable: grep's rc 2, refused
        if [ "$_ca_begin" -ne 0 ] || [ "$_ca_end" -ne 0 ]; then
            rm -f "$temporary_bundle"
            echo "[trust] ERROR: runtime proxy CA is not a PEM certificate" >&2
            return 1
        fi
        if ! cat "$vendor_bundle" "$runtime_ca" >"$temporary_bundle"; then
            rm -f "$temporary_bundle"
            echo "[trust] ERROR: could not compose runtime CA bundle" >&2
            return 1
        fi
    else
        echo "[trust] WARNING: runtime proxy CA is not mounted; using vendor roots only" >&2
        if ! cp "$vendor_bundle" "$temporary_bundle"; then
            rm -f "$temporary_bundle"
            echo "[trust] ERROR: could not initialize vendor CA bundle" >&2
            return 1
        fi
    fi
    chmod 0444 "$temporary_bundle"
    mv -f "$temporary_bundle" "$trust_bundle"
}
init_runtime_ca_trust
unset -f init_runtime_ca_trust

# 2006-srcr: record /home/forge/src's high-water mark once a minute (operator
# policy: non-real-time checks at minutes), so the next launch of this project
# sizes its tmpfs from it, and keep the latest near-limit warning where an
# agent or tillandsias-doctor can read it. One recorder per forge.
start_src_room_recorder() {
    command -v tillandsias-room >/dev/null 2>&1 || return 0
    [ -d /home/forge/src ] || return 0
    local pidfile=/tmp/tillandsias-room-recorder.pid
    local pid
    { pid="$(<"$pidfile")"; } 2>/dev/null || pid=""
    if [ -r "$pidfile" ] && kill -0 "$pid" 2>/dev/null; then
        return 0
    fi
    (
        while :; do
            tillandsias-room --record --quiet >/tmp/tillandsias-room.warn 2>/dev/null || true
            sleep 60
        done
    ) </dev/null >/dev/null 2>&1 &
    echo $! >"$pidfile"
}
start_src_room_recorder
unset -f start_src_room_recorder

# Ensure all files created by this script and any process it execs are
# user-writable. Without this, tools running inside the container may
# create files on bind-mounted directories with restrictive modes.
umask 0022

# Kill background jobs (spinners) on signal, but do NOT call exit —
# this file is sourced by entrypoints that end with `exec`, and an
# `exit` in the EXIT trap would prevent the exec from replacing the shell.
_cleanup() { jobs -p | xargs -r kill 2>/dev/null || true; }
trap '_cleanup' SIGTERM SIGINT
trap '_cleanup' EXIT

# ── Locale detection ─────────────────────────────────────────
# Extract the 2-letter language code from the OS locale environment.
# Priority: LC_ALL > LC_MESSAGES > LANG > LANGUAGE (POSIX standard).
_LOCALE_RAW="${LC_ALL:-${LC_MESSAGES:-${LANG:-en}}}"
_LOCALE="${_LOCALE_RAW%%_*}"  # Strip region: "es_MX.UTF-8" -> "es_MX"
_LOCALE="${_LOCALE%%.*}"      # Strip encoding: "es.UTF-8" -> "es"
_LOCALE_FILE="/etc/tillandsias/locales/${_LOCALE}.sh"
[ -f "$_LOCALE_FILE" ] || _LOCALE_FILE="/etc/tillandsias/locales/en.sh"
# shellcheck source=/dev/null
[ -f "$_LOCALE_FILE" ] && source "$_LOCALE_FILE"
unset _LOCALE_RAW _LOCALE _LOCALE_FILE

# ── Secrets directories ─────────────────────────────────────
# Forge containers carry ZERO credentials. Git identity is the only
# artifact the forge needs on disk; the gh CLI is not wired to a token
# here — authenticated git traffic flows through the git mirror service,
# which bridges to the host OS keyring via D-Bus.
# @trace spec:secrets-management
touch ~/.gitconfig 2>/dev/null || true

# ── Shell configs ───────────────────────────────────────────
# Deploy configs from /etc/skel/ to $HOME if not already present.
for f in .bashrc .zshrc; do
    [ -f "$HOME/$f" ] || cp "/etc/skel/$f" "$HOME/$f" 2>/dev/null || true
done
mkdir -p "$HOME/.config/fish"
[ -f "$HOME/.config/fish/config.fish" ] || \
    cp "/etc/skel/.config/fish/config.fish" "$HOME/.config/fish/config.fish" 2>/dev/null || true

# ── Common PATH setup ───────────────────────────────────────
# @trace spec:cross-platform, spec:wsl-runtime, spec:forge-shell-tools
# Pin /usr/bin and /usr/sbin at the front so rustc/cargo/git/python are
# discoverable even when child processes (opencode, agent CLIs, build tools)
# inherit a sanitized $PATH that drops standard system dirs. On Fedora-based
# forges, rustc lives at /usr/bin/rustc and cargo at /usr/bin/cargo — both
# packaged by `microdnf install rust cargo`. WSL2 inherits a long Windows
# $PATH by default (every C:\ tool); without explicit prefixing, $PATH walk
# order can land on a Windows tool of the same name first.
CACHE="$HOME/.cache/tillandsias"
export PATH="$CACHE/openspec/bin:$HOME/.local/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:$PATH"

# ── Standard environment variable setup ─────────────────────
# (Ghost trace to the never-written forge-git-ergonomics spec removed, 877 —
# this block is generic environment setup, not a git contract.)
# Set locale if not already set, to avoid locale-sensitive tool warnings.
export LANG="${LANG:-en_US.UTF-8}"

# Derive JAVA_HOME from the java binary path if available.
if [ -z "${JAVA_HOME:-}" ] && command -v java &>/dev/null; then
    _java_home="$(readlink -f "$(command -v java)" 2>/dev/null || true)"
    _java_home="${_java_home%/bin/java}"
    if [ -n "$_java_home" ] && [ -d "$_java_home" ]; then
        export JAVA_HOME="$_java_home"
    fi
    unset _java_home
fi

# Derive GOROOT from go if available.
if [ -z "${GOROOT:-}" ] && command -v go &>/dev/null; then
    _go_root="$(go env GOROOT 2>/dev/null || true)"
    if [ -n "$_go_root" ]; then
        export GOROOT="$_go_root"
    fi
    unset _go_root
fi

# Unset FLUTTER_ROOT if the Flutter SDK directory does not exist.
if [ -n "${FLUTTER_ROOT:-}" ] && [ ! -d "$FLUTTER_ROOT" ]; then
    unset FLUTTER_ROOT
fi

# Avoid git "dubious ownership" on host-mounted repos with different UID.
# Pre-injected by the launcher (order 224) — skip if already present so the
# command does not fail against the read-only injected global config.
if ! git config --global --get-all safe.directory 2>/dev/null | grep -Fxq "/home/forge/src/*"; then
    git config --global --add safe.directory /home/forge/src/\* 2>/dev/null || true
fi

# ── External-logs consumer path ─────────────────────────────
# @trace spec:external-logs-layer
# Canonical path where external logs from enclave service containers are
# mounted RO inside forge/maintenance containers. Tools (tillandsias-logs,
# agent scripts) that want the path without shelling out to the CLI can
# reference this env var directly.
# Producer containers see their own role subdir here (RW); consumers see
# the full parent dir (RO). The var is always exported for consistency —
# on non-consumer containers the directory may not be mounted.
export TILLANDSIAS_EXTERNAL_LOGS="/var/log/tillandsias/external"

# ── Pull-on-demand cheatsheet cache root ────────────────────
# @trace spec:cheatsheets-license-tiered
# @cheatsheet runtime/cheatsheet-pull-on-demand.md
# Per-project cache root for materialized pull-on-demand cheatsheet sources.
# The agent reads this env var instead of hardcoding the path; the layout
# under it mirrors URL host structure so downstream tooling can map any
# `https://<host>/<path>` cited in a `### Source` block onto a deterministic
# disk location.
#
# Layout: ~/.cache/tillandsias/cheatsheets-pulled/<project>/<host>/<path>
#
# Project name resolution chain (mirrors populate_hot_paths()):
#   1. $PROJECT_ROOT — set by entrypoints AFTER find_project_dir(); empty
#      when this function runs early.
#   2. $TILLANDSIAS_PROJECT — set by the tray launcher; names the directory
#      under /home/forge/src/.
#   3. First /home/forge/src/*/ entry (filesystem fallback).
#
# Idempotent: re-exporting on each entrypoint invocation is harmless.
# Per-project isolation is preserved BY CONSTRUCTION — the cache root is
# already per-project, so cross-project reads/writes are impossible without
# explicitly overriding TILLANDSIAS_PULL_CACHE.

# ── Lifecycle tracing (forward declaration) ─────────────────────
# trace_lifecycle MUST be defined before export_pull_cache_path() runs
# because the latter calls it. With `set -euo pipefail` at the top of
# this file, an undefined-function call exits with code 127 — observed
# on Windows/WSL where the entrypoint died with:
#   "lib-common.sh: line 116: trace_lifecycle: command not found"
# (Linux/podman tolerated it before because of slightly different sourcing
# order; WSL exec surfaces the dispatch-time bug.)
# Format: [lifecycle] <phase> | <detail>
# Mirrors output to /tmp/forge-lifecycle.log so runtime-diagnostics-stream
# can surface lifecycle events back to the calling terminal.
# @trace spec:cross-platform, spec:wsl-runtime, spec:runtime-diagnostics-stream
trace_lifecycle() {
    # Write to the file log unconditionally so agents can always observe
    # expert build state (order 797-thbw). Gate stderr only — in production,
    # these clutter the terminal (stderr shares the display).
    local phase="$1"
    shift
    local line="[lifecycle] $phase | $*"
    echo "$line" >> "${TILLANDSIAS_LIFECYCLE_LOG:-/tmp/forge-lifecycle.log}" 2>/dev/null || true
    # if-form, NOT `[ ... ] && echo`: as the function's LAST statement the
    # &&-chain returns 1 whenever DEBUG is unset, and under this file's own
    # `set -e` that killed EVERY sourcing shell at the first source-time
    # trace call (export_pull_cache_path) — silently, before any function
    # was defined past line ~240. Broke litmus:lane-observed-startup-log
    # fleet-wide within the hour it landed.
    if [ -n "${TILLANDSIAS_DEBUG:-}" ]; then
        echo "$line" >&2
    fi
}

# ORDER 2690-3msj: a helper that needs tillandsias-plan and finds none says so
# LOUDLY — refused:no-plan-binary:<caller> on stderr (not gated on DEBUG) and
# in the lifecycle log — and the caller still returns 0 (fail-soft launch).
refuse_no_plan_binary() {
    local caller="$1"
    shift
    local line="refused:no-plan-binary:${caller} — $* (2690-3msj; the forge image must ship /usr/local/bin/tillandsias-plan)"
    echo "$line" >&2
    echo "[lifecycle] ${caller} | $line" >> "${TILLANDSIAS_LIFECYCLE_LOG:-/tmp/forge-lifecycle.log}" 2>/dev/null || true
    return 0
}

# 2004-in3v: the forge entrypoint's bring-up step timer, the 1915-brst shape.
#
#   forge_step_mark
#   some_step "$arg"
#   forge_step_done some-step
#
# logs `bringup: step=forge-entry-some-step ms=<n>` from timestamps at the
# step's two boundaries; no poll. The step itself stays a bare line: `set -e`
# and every litmus that pins the call (e.g. ^clone_project_from_mirror$)
# see it unchanged, and a step that fails exits before its line, as before.
# The line goes to the lifecycle log, and to stderr only under
# TILLANDSIAS_DEBUG (stderr is the agent's screen).
_forge_now_us() {
    local t="${EPOCHREALTIME:-}"
    if [ -n "$t" ]; then
        echo "${t//[.,]/}"
    else
        echo "$(($(date +%s) * 1000000))"
    fi
}

forge_step_line() {
    local line="bringup: step=forge-entry-$1 ms=$2"
    echo "$line" >>"${TILLANDSIAS_LIFECYCLE_LOG:-/tmp/forge-lifecycle.log}" 2>/dev/null || true
    if [ -n "${TILLANDSIAS_DEBUG:-}" ]; then
        echo "$line" >&2
    fi
}

forge_step_mark() {
    FORGE_STEP_T0_US="$(_forge_now_us)"
}

forge_step_done() {
    local now
    now="$(_forge_now_us)"
    forge_step_line "$1" "$(((now - ${FORGE_STEP_T0_US:-$now}) / 1000))"
    FORGE_STEP_T0_US="$now"
}

export_pull_cache_path() {
    local project_root="${PROJECT_ROOT:-}"
    local project_name=""

    if [ -z "$project_root" ] && [ -n "${TILLANDSIAS_PROJECT:-}" ]; then
        if [ -d "/home/forge/src/${TILLANDSIAS_PROJECT}" ]; then
            project_root="/home/forge/src/${TILLANDSIAS_PROJECT}"
        fi
    fi
    if [ -z "$project_root" ]; then
        for _d in /home/forge/src/*/; do
            [ -d "$_d" ] && project_root="${_d%/}" && break
        done
    fi

    if [ -n "$project_root" ]; then
        project_name="$(basename "$project_root")"
    elif [ -n "${TILLANDSIAS_PROJECT:-}" ]; then
        project_name="${TILLANDSIAS_PROJECT}"
    else
        project_name="unknown"
    fi

    local cache_root="${HOME}/.cache/tillandsias/cheatsheets-pulled/${project_name}"
    mkdir -p "$cache_root" 2>/dev/null || true
    chmod 0755 "$cache_root" 2>/dev/null || true
    export TILLANDSIAS_PULL_CACHE="$cache_root"
    trace_lifecycle "pull-cache" "TILLANDSIAS_PULL_CACHE=$cache_root"
}

# Run the export early — agents may consult $TILLANDSIAS_PULL_CACHE before
# populate_hot_paths() lands. Failures are non-fatal (mkdir under $HOME
# is virtually always permitted).
export_pull_cache_path

# Lifecycle tracing — function defined earlier in this file. See the forward
# declaration block above.

# @trace spec:git-mirror-service, spec:forge-hot-cold-split
# Materialise the git index if the gitdir facade left it absent (order 425).
#
# THIS PREVENTS A MASS-DELETION COMMIT. The host-side facade builder
# (write_forge_index) cannot run `git read-tree` when the launching host has no
# git binary — WSL2 and VZ guests ship none — so it returns early, leaving
# .git/index absent and a comment promising "in-container materialization".
# Nothing implemented that promise; `grep -rn read-tree images/` returned zero.
#
# An absent index is NOT merely inconvenient. Verified empirically:
#
#   $ rm .git/index && git status --porcelain
#   D  a.txt          <- every tracked file reads as STAGED-DELETED
#   ?? a.txt          <- and simultaneously untracked
#   $ git commit -am "work"
#   3 files changed, 3 deletions(-)   <- HEAD is now EMPTY
#
# The working tree still holds every file, so nothing looks wrong locally — and
# through the mirror relay that commit is pushed straight to GitHub. An agent
# doing the most ordinary thing in the world, `git commit -am`, wipes the repo.
#
# Every forge image carries git, which is what the original comment assumed, so
# keeping the promise is a one-liner. Fails LOUD rather than proceeding into the
# dangerous state.
ensure_forge_git_index() {
    local dir="${1:-$PWD}"
    git -C "$dir" rev-parse --is-inside-work-tree >/dev/null 2>&1 || return 0

    local gitdir
    gitdir="$(git -C "$dir" rev-parse --absolute-git-dir 2>/dev/null)" || return 0
    [ -n "$gitdir" ] || return 0
    [ -e "$gitdir/index" ] && return 0

    # No HEAD yet (freshly initialised repo) — an absent index is correct.
    git -C "$dir" rev-parse --verify HEAD >/dev/null 2>&1 || return 0

    trace_lifecycle "git" "index absent — materialising from HEAD (order 425)"
    if git -C "$dir" read-tree HEAD 2>/dev/null; then
        trace_lifecycle "git" "index materialised from HEAD"
        return 0
    fi

    echo "" >&2
    echo "ERROR: git index is absent and could not be rebuilt from HEAD." >&2
    echo "  Repo: $dir" >&2
    echo "  Committing in this state would record the DELETION of every tracked" >&2
    echo "  file — 'git commit -am' would empty the repository and the mirror" >&2
    echo "  would relay that upstream. Refusing to continue silently." >&2
    echo "  Fix: run 'git read-tree HEAD' in the repo, or relaunch the forge." >&2
    echo "" >&2
    return 1
}

# forge_src_budget_report <dir> — order 1445-7u63 criterion 3. /home/forge/src is
# a kernel-capped tmpfs sized per launch (997-e4v2). When it fills, git dies with
# a bare write error and the clone path used to blame the mirror ("unreachable or
# has not finished initialising"). This names the real cause. It prints one line
# and returns 0 when the filesystem holding <dir> is at or above 95% used, and
# prints nothing and returns 1 otherwise, so a caller can put it in front of a
# generic failure message.
forge_src_budget_report() {
    local dir="${1:-/home/forge/src}" line pct size used
    [ -d "$dir" ] || dir="$(dirname "$dir")"
    # df's second line, fields 2, 3 and 5 (2721-dr8r: was `| awk 'NR == 2'`)
    { read -r line && read -r line size used line pct line; } < <(df -P -h "$dir" 2>/dev/null) || return 1
    pct="${pct%\%}"
    case "$pct" in ''|*[!0-9]*) return 1 ;; esac
    [ "$pct" -ge 95 ] || return 1
    echo "[forge] /home/forge/src is FULL: ${used} of ${size} (${pct}%). The forge's source budget is exhausted, so git fails with a bare write error; this is not a mirror or network fault. Relaunch the forge (the budget is sized from the mirror at launch, 1445-7u63), or grow it live from the host with a tmpfs remount."
    return 0
}

configure_git_identity() {
    # @trace spec:secrets-management, spec:git-mirror-service
    # GitHub Login stores identity on the host; launchers pass it in as env.
    # Write repo-local config too so `git config user.*` and tools that inspect
    # config see the same identity that Git uses for commits.
    #
    # Order 425: materialise the index FIRST. Every lane already calls this
    # function after find_project_dir, so hooking here covers them all without
    # touching five entrypoints.
    ensure_forge_git_index "${PROJECT_DIR:-$PWD}" || true

    # Order 1453-7rzd (spec forge-git-identity-anonymization): the identity is
    # the GitHub App user (or a project-scoped fallback) plus this host and a
    # per-forge tillandsia name, written as git CONFIG. It is NEVER exported as
    # GIT_AUTHOR_*/GIT_COMMITTER_*: exported, those override a scratch repo's
    # own `-c user.name`, which is how test-discipline-derive went 4/5 red in
    # every forge. Anything an older launcher still passes is dropped here.
    unset GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL
    local name="${TILLANDSIAS_GIT_NAME:-}"
    local email="${TILLANDSIAS_GIT_EMAIL:-}"
    local host="${TILLANDSIAS_GIT_HOST:-unknown-host}"

    if [[ -z "$name" || -z "$email" ]]; then
        trace_lifecycle "git-identity" "not configured (the launcher passed no TILLANDSIAS_GIT_NAME/EMAIL)"
        _install_agent_trailer_hook
        _install_expert_refresh_hook
        return 0
    fi

    # Order 1668-8jmq: written to git's XDG global file, NOT `--global`. The
    # agent lanes bind-mount the host-written forge gitconfig READ-ONLY at
    # ~/.gitconfig, so `git config --global` failed (rc 4: it renames a lock
    # file over a mount point), the `|| true` hid it, and a fresh lane's first
    # commit died with "Author identity unknown". Git reads this file as global
    # config alongside ~/.gitconfig, so the mounted redirects still apply.
    local species xdg_git
    species="$(forge_tillandsia_species)"
    xdg_git="${XDG_CONFIG_HOME:-$HOME/.config}/git/config"
    if mkdir -p "$(dirname "$xdg_git")" 2>/dev/null \
        && git config --file "$xdg_git" user.name "$name ($host · tillandsia-$species)" \
        && git config --file "$xdg_git" user.email "$email"; then
        trace_lifecycle "git-identity" "configured from ${TILLANDSIAS_GIT_IDENTITY_SOURCE:-unknown} as tillandsia-$species on $host"
    else
        trace_lifecycle "git-identity" "NOT configured: could not write $xdg_git"
    fi
    _install_agent_trailer_hook
    _install_expert_refresh_hook
}

# The forge's tillandsia species (order 1453-7rzd): chosen ONCE per forge and
# stable for its life, so every commit a forge makes carries the same name. The
# choice is kept under $HOME, which dies with the container.
TILLANDSIA_SPECIES=(
    xerographica ionantha bulbosa caput-medusae usneoides aeranthos
    brachycaulos capitata stricta tectorum juncea harrisii funckiana
    streptophylla velutina fasciculata cyanea abdita
)
forge_tillandsia_species() {
    local f="$HOME/.cache/tillandsias/tillandsia-species"
    if [ -s "$f" ]; then
        # Its one caller is $(...), which strips trailing newlines either way.
        printf '%s\n' "$(<"$f")"
        return 0
    fi
    local s="${TILLANDSIA_SPECIES[RANDOM % ${#TILLANDSIA_SPECIES[@]}]}"
    mkdir -p "$(dirname "$f")" 2>/dev/null || true
    printf '%s\n' "$s" >"$f" 2>/dev/null || true
    printf '%s\n' "$s"
}

# install_project_guard_hooks — ORDER 969-nhh7. Give the PROJECT CHECKOUT the
# pre-commit and pre-push guards every other host has.
#
# THE GAP. `_install_agent_trailer_hook` sets `core.hooksPath` GLOBALLY so the
# forge's own two hooks reach every repo. A global hooksPath also REPLACES
# `.git/hooks` for every repo, and nothing in the launch ran
# `scripts/install-hooks.sh`, so a forge carried exactly two hooks:
# prepare-commit-msg and post-commit. Neither is a guard. Measured on
# macuahuitl-tillandsias-forge 2026-09-02 and confirmed by the coordinator on
# both live forges plus the operator's own.
#
# WHY IT MATTERS MORE THAN IT SOUNDS: push CI no longer exists on any working
# branch (litmus:github-actions-budget), so `pre-push-local-gate.sh` is the ONLY
# automated trunk protection there is — and inside a forge it was wired to
# nothing. Trunk protection was convention. That is not a property a system can
# rely on, and it failed the same day it was found: a cycle on this host ran
# `./build.sh --check`, got a REFUSAL, and pushed anyway because the commit and
# push were chained unconditionally. No hook existed to stop it. The agent
# mistake will recur on every host forever; the missing hook is why it reached
# the trunk.
#
# THE GUARDS GO IN REPO-LOCAL, AND THAT IS THE WHOLE DESIGN. Installing them
# into the global dir is the obvious move and it is KNOWN-BAD: a global guard
# fires in every repo on the box, including each /tmp fixture repo a litmus
# test creates. Measured in a forge guest on 2026-09-01 — `git commit` became
# impossible outside the checkout, six litmus suites failed as collateral, and
# `build.sh --check` died at the 877-mynm fixture; removing the global hook
# alone took it from 6/5 to 11/0. So a repo-local `core.hooksPath` is set for
# the project checkout ONLY, which overrides the global one for that repo and
# for nothing else.
#
# The trailer hook is carried across because the repo-local path shadows the
# global dir entirely: without copying it, commits in the project would lose
# their agent attribution. install-hooks.sh's own post-commit supersedes the
# forge's global one (both are the same order-396 expert-refresh concern, and
# the installer's version also chains the dashboard refresh), so it is left to
# the installer rather than copied.
#
# FAIL-SOFT on every rung, like every other lifecycle step here: a missing
# checkout, a missing installer, or a failed install each log one line and
# return 0. A forge without guards is worse than one with them, but it is not
# a reason to refuse the launch.
#
# ANY OTHER PROJECT (order 1446-xqi6, operator ruling 7): a checkout that is not
# Tillandsias gets its discipline hooks from the plan binary's embedded
# templates, `tillandsias-plan discipline install-hooks`, at the level its own
# seed names (level 0 when it has none: advisory only, pushes to main allowed).
# Same repo-local core.hooksPath and trailer copy as below. The forge's global
# post-commit expert refresh is shadowed there too; it exits at once in any
# repository without plan/index.yaml, so a non-Tillandsias project loses nothing.
install_project_guard_hooks() {
    local project_dir="${1:-}"
    [ -n "$project_dir" ] && [ -d "$project_dir/.git" ] || {
        trace_lifecycle "git-hook" "guards skipped (no checkout at ${project_dir:-<unset>})"
        return 0
    }
    local installer="$project_dir/scripts/install-hooks.sh"
    [ -r "$installer" ] || {
        install_project_discipline_hooks "$project_dir"
        return 0
    }

    local local_hooks="$project_dir/.git/hooks"
    mkdir -p "$local_hooks" 2>/dev/null || return 0
    # Repo-local beats global. Without this the global dir keeps winning and
    # install-hooks.sh — which correctly resolves via `git rev-parse
    # --git-path hooks` — would install into the GLOBAL dir, recreating the
    # 2026-09-01 collateral this function exists to avoid.
    git -C "$project_dir" config core.hooksPath "$local_hooks" 2>/dev/null || return 0

    local global_hooks="$HOME/.cache/tillandsias/git-hooks"
    if [ -r "$global_hooks/prepare-commit-msg" ]; then
        cp "$global_hooks/prepare-commit-msg" "$local_hooks/prepare-commit-msg" 2>/dev/null || true
        chmod 0755 "$local_hooks/prepare-commit-msg" 2>/dev/null || true
    fi

    if ( cd "$project_dir" && bash "$installer" ) >>/tmp/forge-lifecycle.log 2>&1; then
        trace_lifecycle "git-hook" "project guards installed (core.hooksPath=${local_hooks})"
    else
        trace_lifecycle "git-hook" "project guard install FAILED — this checkout has no pre-push gate (969-nhh7)"
        echo "[forge] WARNING: scripts/install-hooks.sh failed; this checkout has NO pre-push gate." >&2
        echo "[forge] Push CI is gone, so nothing but your own discipline is checking the trunk." >&2
    fi
    return 0
}

# install_project_discipline_hooks <project_dir> — order 1446-xqi6. The
# non-Tillandsias half of install_project_guard_hooks. Fail-soft: no plan binary
# or a refused install logs one line and returns 0.
install_project_discipline_hooks() {
    local project_dir="$1" plan out
    plan="${TILLANDSIAS_PLAN_BIN:-$(command -v tillandsias-plan 2>/dev/null)}"
    if [ -z "$plan" ] || ! "$plan" capabilities >/dev/null 2>&1; then
        trace_lifecycle "git-hook" "discipline hooks skipped (no runnable tillandsias-plan) — not a Tillandsias checkout"
        [ -n "$plan" ] || refuse_no_plan_binary install_project_discipline_hooks "no tillandsias-plan on PATH; discipline hooks not installed"
        return 0
    fi
    local local_hooks="$project_dir/.git/hooks"
    mkdir -p "$local_hooks" 2>/dev/null || return 0
    git -C "$project_dir" config core.hooksPath "$local_hooks" 2>/dev/null || return 0
    local global_hooks="$HOME/.cache/tillandsias/git-hooks"
    if [ -r "$global_hooks/prepare-commit-msg" ]; then
        cp "$global_hooks/prepare-commit-msg" "$local_hooks/prepare-commit-msg" 2>/dev/null || true
        chmod 0755 "$local_hooks/prepare-commit-msg" 2>/dev/null || true
    fi
    out="$("$plan" discipline install-hooks --root "$project_dir" 2>>/tmp/forge-lifecycle.log)"
    case "$out" in
        ok:discipline:hooks-installed:*)
            trace_lifecycle "git-hook" "discipline hooks installed: ${out#ok:discipline:hooks-installed:} (core.hooksPath=${local_hooks})" ;;
        *)
            trace_lifecycle "git-hook" "discipline hook install refused: ${out:-no verdict}" ;;
    esac
    return 0
}

# forge_hook_state_line — ORDER 969-nhh7. One machine-readable line for the
# startup context, so "this forge has no pre-push gate" is a STATED FACT rather
# than something an agent discovers by accident while checking something else.
#
# That is exactly how it was found: a cycle went looking for whether its push
# had taken the plan-only lane and discovered there was no hook at all. An
# unobservable guard is indistinguishable from a missing one — the same lesson
# check-daily-maintenance.sh's marker learned (801-qasc).
forge_hook_state_line() {
    local project_dir="${1:-}" hooks_dir="" gate="absent" precommit="absent"
    if [ -n "$project_dir" ] && [ -d "$project_dir/.git" ]; then
        hooks_dir="$(git -C "$project_dir" rev-parse --path-format=absolute --git-path hooks 2>/dev/null)"
    fi
    if [ -n "$hooks_dir" ]; then
        [ -x "$hooks_dir/pre-push" ] && gate="present"
        [ -x "$hooks_dir/pre-commit" ] && precommit="present"
    fi
    printf 'hooks: pre_push=%s pre_commit=%s dir=%s\n' \
        "$gate" "$precommit" "${hooks_dir:-unresolved}"
}

# @trace spec:forge-git-identity-anonymization
# Install a prepare-commit-msg hook that appends agent attribution trailers
# (Co-Authored-By, Generated-By) when TILLANDSIAS_AGENT_NAME is set at
# commit time. Uses core.hooksPath in global git config so the host's
# .git/hooks/ is never touched.
_install_agent_trailer_hook() {
    local hooks_dir="$HOME/.cache/tillandsias/git-hooks"
    local hook_file="$hooks_dir/prepare-commit-msg"
    mkdir -p "$hooks_dir" 2>/dev/null || return 0

    # Idempotent: skip if THIS version of the hook is installed. The marker is
    # the host trailer (order 1453-7rzd), so a forge holding the older
    # agent-only hook gets the new one.
    # model-provenance-v1 (order 2886-qv5i) replaces the 1453-7rzd marker.
    if [ -f "$hook_file" ] && grep -q "model-provenance-v1" "$hook_file" 2>/dev/null; then
        return 0
    fi

    cat > "$hook_file" <<-'HOOK'
#!/usr/bin/env bash
# prepare-commit-msg hook — Tillandsias forge attribution (auto-installed)
# @trace spec:forge-git-identity-anonymization
# Every commit gets a Tillandsias-Host trailer (order 1453-7rzd): the fleet's
# host attribution reads it, because a noreply author email has no host domain.
# Agentic commits (TILLANDSIAS_AGENT) also get Co-Authored-By and Generated-By,
# plus model-provenance-v1 (order 2886-qv5i): one Model: line per model that
# worked since the previous commit and an aggregate Lane: line, printed by
# tillandsias-model-provenance from the harness session data. The forge
# writes them, not the model; an agent cannot omit them by forgetting.
COMMIT_MSG_FILE="$1"
COMMIT_SOURCE="${2:-}"

case "${COMMIT_SOURCE}" in
    merge|squash|commit) exit 0 ;;
esac

if [ -n "${TILLANDSIAS_GIT_HOST:-}" ] && ! grep -q "^Tillandsias-Host:" "$COMMIT_MSG_FILE" 2>/dev/null; then
    git interpret-trailers --in-place --trailer "Tillandsias-Host: ${TILLANDSIAS_GIT_HOST}" "$COMMIT_MSG_FILE" 2>/dev/null \
        || printf '\nTillandsias-Host: %s\n' "${TILLANDSIAS_GIT_HOST}" >> "$COMMIT_MSG_FILE"
fi

[ -n "${TILLANDSIAS_AGENT_NAME:-}" ] || exit 0

if ! grep -q "^Model:" "$COMMIT_MSG_FILE" 2>/dev/null; then
    _prov="$(tillandsias-model-provenance 2>/dev/null || true)"
    [ -n "$_prov" ] || _prov="$(printf 'Model: unknown reason=no-helper\nLane: unknown')"
    _args=()
    while IFS= read -r _l; do
        [ -n "$_l" ] && _args+=(--trailer "$_l")
    done <<< "$_prov"
    git interpret-trailers --in-place "${_args[@]}" "$COMMIT_MSG_FILE" 2>/dev/null \
        || { echo ""; printf '%s\n' "$_prov"; } >> "$COMMIT_MSG_FILE"
fi

grep -q "^Generated-By:" "$COMMIT_MSG_FILE" 2>/dev/null && exit 0

git interpret-trailers --in-place \
    --trailer "Co-Authored-By: ${TILLANDSIAS_AGENT_NAME} <noreply@tillandsias>" \
    --trailer "Generated-By: ${TILLANDSIAS_GENERATED_BY:-tool=${TILLANDSIAS_AGENT_NAME}}" \
    "$COMMIT_MSG_FILE" 2>/dev/null || {
    echo ""
    echo "Co-Authored-By: ${TILLANDSIAS_AGENT_NAME} <noreply@tillandsias>"
    echo "Generated-By: ${TILLANDSIAS_GENERATED_BY:-tool=${TILLANDSIAS_AGENT_NAME}}"
} >> "$COMMIT_MSG_FILE"
HOOK

    chmod 0755 "$hook_file" 2>/dev/null || true
    git config --global core.hooksPath "$hooks_dir" 2>/dev/null || true
    trace_lifecycle "git-hook" "agent trailer hook installed (core.hooksPath=${hooks_dir})"
}

# @trace packet:experts-refresh-on-commit
# Install a post-commit hook that triggers incremental expert refresh.
# Never blocks the commit — forks background work immediately.
# The hook's source lives at scripts/hooks/post-commit-expert-refresh.sh
# in the tillandsias repository; this inlines it into the hooks dir.
_install_expert_refresh_hook() {
    local hooks_dir="$HOME/.cache/tillandsias/git-hooks"
    local hook_file="$hooks_dir/post-commit"
    mkdir -p "$hooks_dir" 2>/dev/null || return 0

    # Idempotent: skip if hook already installed with our marker
    if [ -f "$hook_file" ] && grep -q "experts-refresh-on-commit" "$hook_file" 2>/dev/null; then
        return 0
    fi

    cat > "$hook_file" <<-'HOOK'
#!/usr/bin/env bash
# post-commit hook — Tillandsias forge expert refresh (auto-installed, order 396)
# @trace packet:experts-refresh-on-commit
HOOK

    # Append the refresh logic (shared from repository source)
    # This is inlined so the hook is self-contained with no source dependency.
    cat >> "$hook_file" <<-'REFRESH'
set -uo pipefail

HOOK_NAME="post-commit-expert-refresh"
HOOK_START=$(date +%s%N 2>/dev/null || echo 0)

REPO_ROOT=$(git rev-parse --show-toplevel 2>/dev/null) || exit 0
[ -f "$REPO_ROOT/plan/index.yaml" ] || exit 0

CHANGED=$(git diff-tree --no-commit-id --name-only -r HEAD 2>/dev/null) || exit 0
[ -n "$CHANGED" ] || exit 0

HOOK_LOG="${TILLANDSIAS_HOOK_LOG:-/tmp/tillandsias-hooks.log}"

# L0: plan/ and methodology/ — engine reads files fresh at query time.
# When L1 prose indexes are added, re-index changed corpora here.

# Crate changes → async binary rebuild (bounded, loud on failure)
if echo "$CHANGED" | grep -qE '^crates/tillandsias-plan/'; then
    (
        BIN_DIR="${FORGE_EXPERTS_BIN_DIR:-$HOME/.local/bin}"
        mkdir -p "$BIN_DIR" 2>/dev/null || true
        BIN_PATH="$BIN_DIR/tillandsias-plan"
        BUILD_TIMEOUT="${FORGE_EXPERTS_BUILD_TIMEOUT:-600}"

        if command -v cargo &>/dev/null; then
            timeout "$BUILD_TIMEOUT" cargo build --release -p tillandsias-plan \
                >> "$HOOK_LOG" 2>&1 \
                && {
                    mkdir -p "$BIN_DIR" 2>/dev/null
                    cp "target/release/tillandsias-plan" "$BIN_PATH" 2>/dev/null
                    echo "[$HOOK_NAME] $(date -u +%Y-%m-%dT%H:%M:%SZ) binary rebuilt from commit $(git rev-parse --short HEAD 2>/dev/null)" >> "$HOOK_LOG"
                } \
                || echo "[$HOOK_NAME] $(date -u +%Y-%m-%dT%H:%M:%SZ) FAILED: binary rebuild exited $? (timeout=${BUILD_TIMEOUT}s)" >> "$HOOK_LOG"
        else
            echo "[$HOOK_NAME] $(date -u +%Y-%m-%dT%H:%M:%SZ) SKIP: cargo not available" >> "$HOOK_LOG"
        fi
    ) &
    disown 2>/dev/null || true
fi

# Measure latency (fork-only, must be <50ms)
HOOK_END=$(date +%s%N 2>/dev/null || echo 0)
if [ "$HOOK_START" -ne 0 ] && [ "$HOOK_END" -ne 0 ]; then
    HOOK_LATENCY_MS=$(( (HOOK_END - HOOK_START) / 1000000 ))
    echo "[$HOOK_NAME] latency=${HOOK_LATENCY_MS}ms budget_commit=<50ms budget_total=<50ms" >> "$HOOK_LOG" 2>/dev/null || true
fi

exit 0
REFRESH

    chmod 0755 "$hook_file" 2>/dev/null || true
    trace_lifecycle "git-hook" "expert refresh hook installed (post-commit)"
}

# @trace spec:git-mirror-service, spec:forge-offline, spec:enclave-network
# rewrite_origin_for_enclave_push — host-mount-only remote rewrite.
#
# When TILLANDSIAS_PROJECT_HOST_MOUNT=1, the project workspace at
# /home/forge/src/<project> is a bind-mount of the host's working tree. The
# bind-mounted `.git/config` carries the host's `origin = https://github.com/...`,
# but the forge has zero credentials and no DNS for github.com — direct push fails
# with "Could not resolve host: github.com".
#
# This routine installs a container-ephemeral `url.<mirror>.insteadOf <github>`
# rule in `~/.gitconfig` (NOT the bind-mounted `.git/config`, which must stay
# pristine so the host's normal workflow keeps working). The rule redirects
# any push or fetch against the GitHub URL onto the enclave-local git mirror
# reachable at its per-project name `git://git-<project>/<project>`
# (order 659-8faj). The mirror owns the GitHub token (fetched from Vault at
# push time by the post-receive hook via vault-cli) and post-receive hook.
#
# Net effect inside the forge:
#   - `git remote -v` still shows the GitHub URL (matches user expectation).
#   - `git push origin <branch>` silently routes to `git://git-<project>/<project>`.
#   - The host's `.git/config` is never modified.
#
# Diagnostic forensics: the original origin URL is preserved under
# `tillandsias.original-origin` in the global config so debug runs can see
# what was rewritten without touching the bind-mounted repo config.
#
# Idempotent — re-running on each forge attach overwrites the same global
# config keys.

# @trace spec:git-mirror-service
# Order 659-8faj: the mirror's DNS identity is PER-PROJECT — the shared
# `tillandsias-git` / `git-service` aliases are retired and no longer resolve.
# The launcher injects the authoritative name (git_mirror_service_identity in
# tillandsias-headless, `git-{sanitized-project}`) as TILLANDSIAS_GIT_SERVICE.
# The fallback mirrors that derivation for simple project names and exists
# only for lanes where the launcher does not inject the variable (host-mount).
# Every mirror URL in this file MUST derive its host here — never a constant.
git_mirror_host() {
    printf '%s' "${TILLANDSIAS_GIT_SERVICE:-git-${TILLANDSIAS_PROJECT}}"
}

# Probe the git mirror for reachability BEFORE the clone loop, distinguishing
# the two failure classes the old one-shot fatal conflated (order 691-ssw9):
#
#   - the mirror ALIAS is not DNS-resolvable ("unable to look up <host>") —
#     a startup-order / alias-migration fault (a forge asking for a name the
#     mirror no longer registers, e.g. the retired shared `tillandsias-git`
#     vs the per-project `git-<project>` of order 659-8faj), NOT a seed delay;
#   - the alias resolves but the daemon is not yet SERVING (connection refused
#     / no refs) — the mirror is still coming up or seeding.
#
# Uses `git ls-remote` only (git is always present — it does the clone), so it
# needs no getent/nslookup that a minimal forge image may lack.
#
# CONSERVATIVE BY DESIGN: it fast-fails ONLY on the `alias-unresolvable` class —
# a name fault (the operator's DOA: a forge asking for a DNS alias no mirror
# registers) that will NEVER self-heal, so burning the full seed-retry budget on
# it is pure latency and a misleading "still initialising" verdict. For every
# OTHER outcome — resolvable-but-not-serving, serving-but-no-refs (genuinely
# seeding), or a probe that simply times out without ever seeing the name fault —
# it returns 0 and defers to the existing seed-tolerant clone retry loop, so the
# generous seed window is preserved and a slow-seeding mirror is NOT regressed.
# Returns 0 to proceed; returns 1 ONLY for a confirmed unresolvable alias.
# forge_mirror_relay_gate <mirror-url> — order 1310-rec6 step 4 (forge class).
# @trace spec:git-mirror-service
# Reads the mirror's published relay-state (publish-relay-state, step 2). When
# it is BROKEN (two failing ticks) the answer depends on the LANE, which the
# entrypoint already knows (coordinator ruling 2026-09-30):
#   an AUTONOMOUS lane (a prompted Codex or OpenCode run: it will commit and
#   push unattended) must not start hours of work it cannot land: hard stop;
#   an INTERACTIVE forge (a human, or Claude with --prompt, which stays
#   interactive) starts with a loud banner so it can still read, debug and
#   fix; its first push gets the mirror's own refusal.
# The remedy is by failing layer: credential means the operator re-seeds the
# GitHub token (a forge rebuild would not help); transport means ask for a
# tillandsias upgrade and a forge rebuild, since a forge cannot fix upstream.
# An unreadable or absent relay-state gates nothing (older mirrors publish
# none), so this can never be the thing that stops a healthy launch.
forge_mirror_relay_gate() {
    local url="$1" st cls remedy
    st="$(git ls-remote "$url" 'refs/tillandsias/relay-state/*' 2>/dev/null | awk '{ print $2; exit }')"
    case "$st" in refs/tillandsias/relay-state/broken/*) ;; *) return 0 ;; esac
    cls="${st#refs/tillandsias/relay-state/broken/}"; cls="${cls%%/*}"
    case "$cls" in
        credential) remedy="the operator re-seeds the GitHub token (tillandsias --github-login); a forge rebuild will not help" ;;
        *) remedy="ask the operator for a tillandsias upgrade and a forge rebuild; a forge cannot repair the mirror's upstream" ;;
    esac
    if [ -n "${TILLANDSIAS_CODEX_PROMPT:-}${TILLANDSIAS_OPENCODE_PROMPT:-}" ]; then
        echo "[forge] FATAL: the git mirror cannot relay to upstream (relay-state: broken/$cls), and this is an unattended lane that would work for hours and be unable to land it." >&2
        echo "  why: the mirror failed to relay at the $cls layer on two consecutive ticks and refuses every push until it recovers" >&2
        echo "  remedy: $remedy" >&2
        echo "blocked:mirror-broken:$cls" >&2
        return 1
    fi
    echo "[forge] ================================================================" >&2
    echo "[forge] WARNING: the git mirror cannot relay to upstream (relay-state: broken/$cls)." >&2
    echo "[forge]   Reading, debugging and fixing work; every PUSH will be refused until it recovers." >&2
    echo "[forge]   remedy: $remedy" >&2
    echo "[forge] ================================================================" >&2
    return 0
}

probe_mirror_reachable() {
    local host="$1" project="$2"
    local url="git://${host}/${project}"
    local lsout lsrc class
    # ORDER 1922-unwt: asked ONCE. The launcher's readiness gate (1922-gate)
    # starts this forge only after the mirror's ready event, so there is no
    # seed window left to wait out here; this only names the DOA alias fault.
    # LC_ALL=C on THIS invocation only (773-f5ma). The classifier below greps
    # git's stderr for English phrases; on a French-locale host git emits
    # `fatal : impossible de rechercher ... (Nom ou service inconnu)`, the
    # grep never matches, and a DOA alias silently degrades to the slow
    # seed-tolerant path instead of fast-failing with its remedy. Scoped to
    # the command whose stderr is parsed, never exported: the forge's own
    # locale is the operator's and must not be rewritten by a probe.
    lsout="$(LC_ALL=C git ls-remote "$url" 2>&1)"; lsrc=$?
    if [[ $lsrc -eq 0 && -n "$lsout" ]]; then
        return 0                       # resolvable AND serving refs
    fi
    # Case-blind, as `grep -qi` judged it: no alternative can span a line, so
    # one [[ =~ ]] over the whole text agrees (2751-de95; bash-3.2 nocasematch).
    local _dns=1 _nc=1 _dns_re='unable to look up|Name or service not known|Could not resolve'
    shopt -q nocasematch && _nc=0
    shopt -s nocasematch
    [[ $lsout =~ $_dns_re ]] && _dns=0
    [ "$_nc" -eq 0 ] || shopt -u nocasematch
    if [ "$_dns" -eq 0 ]; then
        class="alias-unresolvable"
    elif [[ $lsrc -eq 0 ]]; then
        class="serving-but-no-refs"
    else
        class="resolvable-not-serving"
    fi
    # Only the unresolvable-alias class is a confirmed unrecoverable fault; every
    # other class is left to the clone below, which refuses an empty tree loudly.
    if [[ "$class" == "alias-unresolvable" ]]; then
        echo "[forge] mirror reachability probe: ALIAS UNRESOLVABLE for ${url}." >&2
        echo "[forge]   The forge asked for '${host}' but no mirror registers that DNS alias on the enclave —" >&2
        echo "[forge]   a name/startup fault, NOT a seed delay. Likely a stale forge image from before the" >&2
        echo "[forge]   per-project alias migration (order 659-8faj), or an image built from bundled assets that" >&2
        echo "[forge]   lag the launcher (order 683-g7p6). Rebuild the forge/git images from current source so the" >&2
        echo "[forge]   injected TILLANDSIAS_GIT_SERVICE matches the mirror's --network-alias." >&2
        return 1
    fi
    trace_lifecycle "git-mirror" "reachability probe: ${class}; deferring to the clone"
    return 0
}

rewrite_origin_for_enclave_push() {
    # Only act when host-mount mode is active. Other transports (filesystem
    # /Windows-WSL, git daemon /Linux-podman) handle their own remote setup
    # in the clone branches below.
    [[ "${TILLANDSIAS_PROJECT_HOST_MOUNT:-}" == "1" ]] || return 0
    [[ -n "${TILLANDSIAS_PROJECT:-}" ]] || return 0

    local original
    original="$(git remote get-url origin 2>/dev/null || true)"
    if [[ -z "$original" ]]; then
        trace_lifecycle "git-mirror" "no origin on host-mounted repo; skipping rewrite"
        return 0
    fi

    # Only rewrite when the host's origin is a remote URL the forge cannot
    # reach (GitHub HTTPS/SSH). If it's already a local/enclave URL leave it.
    local needs_rewrite=0
    case "$original" in
        https://github.com/*|http://github.com/*|git@github.com:*|ssh://git@github.com/*)
            needs_rewrite=1
            ;;
    esac
    if [[ "$needs_rewrite" -ne 1 ]]; then
        trace_lifecycle "git-mirror" "origin ${original} is not GitHub; leaving as-is"
        return 0
    fi

    local mirror_url="git://$(git_mirror_host)/${TILLANDSIAS_PROJECT}"

    # Check whether the redirect is already installed (pre-injected by the
    # launcher's write_forge_gitconfig in order 224). If so, skip redundant
    # writes that would fail on the read-only injected global config mount.
    if git config --global --get-all "url.${mirror_url}.insteadOf" 2>/dev/null | grep -Fxq "$original"; then
        trace_lifecycle "git-mirror" "redirect already installed for ${original}; skipping"
        return 0
    fi

    # Stash the original under tillandsias.* in the GLOBAL config (ephemeral
    # ~/.gitconfig inside the forge — NOT the bind-mounted .git/config).
    # Forensic only; no functional dependency.
    git config --global "tillandsias.original-origin" "$original" 2>/dev/null || true
    git config --global "tillandsias.mirror-url" "$mirror_url" 2>/dev/null || true

    # Install the insteadOf redirect so `git push origin <branch>` (and any
    # explicit operation against the GitHub URL) routes through the mirror.
    # Use --global so this lands in ~/.gitconfig, NEVER in the bind-mounted
    # .git/config. Setting it under --local would persist to the host repo.
    git config --global --replace-all "url.${mirror_url}.insteadOf" "$original" 2>/dev/null || true

    # For SSH-style remotes also pre-compute the HTTPS equivalent and redirect
    # that too, so a user who runs `git push https://github.com/<org>/<repo>`
    # by hand also hits the mirror.
    if [[ "$original" == git@github.com:* ]]; then
        local nwo="${original#git@github.com:}"
        nwo="${nwo%.git}"
        local https_form="https://github.com/${nwo}.git"
        git config --global --add "url.${mirror_url}.insteadOf" "$https_form" 2>/dev/null || true
    fi

    trace_lifecycle "git-mirror" "host-mount origin rewrite: ${original} -> ${mirror_url}"
    echo "[forge] git push origin <branch> routes to the enclave mirror (${mirror_url}); upstream is ${original}."
}

# @trace spec:cross-platform, spec:git-mirror-service
# COMMON TAIL of clone_project_from_mirror (order 501, repair B6 —
# plan/issues/git-branching-methodology-research-2026-07-28.md §5.2): runs on
# EVERY clone transport (Linux git-daemon network, Windows/WSL filesystem,
# macOS staged filesystem) so no transport is left with the sticky-HEAD
# hazard. The host-mount path also runs this convergence step: the launcher
# already captured the operator checkout's branch as the launch-gated seed, and
# the mounted checkout may have moved between that gate and container startup.
# A failed switch remains fail-soft and is surfaced by the startup context as
# base_state=mismatch; the verdict never judges the branch by name.
#
# The mirror's HEAD symref is global and STICKY: a persisted mirror volume
# can hand a fresh clone branch Y after this launch's gate passed on branch
# X. The launcher pins the launch-gated branch in
# TILLANDSIAS_FORGE_SEED_BRANCH; check it out here via a fallback chain:
#   already on <seed>            -> no-op
#   git fetch origin <seed>      -> tolerated failure (mirror mid-reconcile
#                                   in its 120s window, or never-pushed seed)
#   <seed> local or origin/<seed> -> git switch <seed>
#   otherwise                    -> LOUD warning, stay on the clone's HEAD
# A hard `git clone -b <seed>` is FORBIDDEN (B6): it hard-fails the whole
# launch for a never-pushed branch and inside the reconcile window. This
# tail NEVER hard-fails — worst case is the clone's HEAD, which is exactly
# the pre-501 behavior. Unset/empty env -> no-op, byte-identical to today
# (end-user transparency).
#
# Caveat: a REUSED (not recreated) container carries creation-time env, so a
# stale seed is possible until the container is recreated.
#
# ORDER 1362-u8ww — A CLONE NEVER TAKES ITS BRANCH FROM THE MIRROR'S HEAD.
# A cloud launch (`--cloud owner/repo`) has no host checkout, so the launcher
# injects no seed, and the clone checked out whatever the mirror's HEAD named:
# measured on pirria 2026-09-22, /srv/git/tillandsias HEAD -> work/1325-ygq5,
# the branch that host happened to be working on, and the operator saw a
# "remote" project open on a local work branch. The clone transports now pass
# `resolve`, and an unset seed is RESOLVED instead of skipped, in this order:
#   1. TILLANDSIAS_FORGE_SEED_BRANCH (the launch-gated branch; unchanged)
#   2. the project's discipline seed (.tillandsias/branch-discipline.yaml):
#      its forge integration branch (integration.forge, else .linux), else
#      its default_branch
#   3. main, else master, as the remote default by convention
#   4. only then the clone's HEAD, with a LOUD line saying it is the mirror's
# and the forge SAYS which it chose and why. Two hosts whose mirrors sit on
# different HEADs therefore seed the same, named branch. A HOST-MOUNTED
# checkout never resolves: it is the user's own tree and is never switched.
resolve_forge_seed_branch() { # in the clone; prints "<branch>|<source>"
    local ref text b
    if [[ -n "${TILLANDSIAS_FORGE_SEED_BRANCH:-}" ]]; then
        printf '%s|TILLANDSIAS_FORGE_SEED_BRANCH (the branch this launch was gated on)\n' "$TILLANDSIAS_FORGE_SEED_BRANCH"
        return 0
    fi
    # The seed is a project constant, read from the conventional defaults
    # first and from the clone's own tree last (it names BRANCHES; it does not
    # make HEAD the answer).
    for ref in origin/main origin/master HEAD; do
        text="$(git show "${ref}:.tillandsias/branch-discipline.yaml" 2>/dev/null)" || continue
        [[ -n "$text" ]] || continue
        for key in forge linux; do
            b="$(_seed_yaml_value integration "$key" <<<"$text")"
            if [[ -n "$b" ]] && git show-ref --verify --quiet "refs/remotes/origin/${b}"; then
                printf '%s|the discipline seed'"'"'s integration.%s (.tillandsias/branch-discipline.yaml at %s)\n' "$b" "$key" "$ref"
                return 0
            fi
        done
        b="$(_seed_yaml_value "" default_branch <<<"$text")"
        if [[ -n "$b" ]] && git show-ref --verify --quiet "refs/remotes/origin/${b}"; then
            printf '%s|the discipline seed'"'"'s default_branch (.tillandsias/branch-discipline.yaml at %s)\n' "$b" "$ref"
            return 0
        fi
        break
    done
    for b in main master; do
        if git show-ref --verify --quiet "refs/remotes/origin/${b}"; then
            printf '%s|the remote default by convention (origin/%s exists; the mirror'"'"'s HEAD is not consulted)\n' "$b" "$b"
            return 0
        fi
    done
    return 1
}

# _seed_yaml_value <section> <key> — the awk resolve_forge_seed_branch used to
# fork (2721-dr8r, paying forge-helper-shell): on stdin, the first line whose
# first field is "<key>:" (inside the top-level `<section>:` block when
# <section> is non-empty; the block ends at the next line starting with
# neither blank nor #) prints its second field with " and ' removed.
_seed_yaml_value() {
    local section="$1" key="$2:" line f1 f2 inb=0
    while IFS= read -r line || [[ -n "$line" ]]; do
        if [[ -n "$section" ]]; then
            if [[ "$line" == "$section:"* ]]; then inb=1; continue; fi
            [[ $inb = 1 && "$line" =~ ^[^[:space:]#] ]] && inb=0
            [[ $inb = 1 ]] || continue
        fi
        read -r f1 f2 _ <<<"$line"
        if [[ "$f1" == "$key" ]]; then
            printf '%s\n' "${f2//[\"\']/}"
            return 0
        fi
    done
}

checkout_forge_seed_branch() {
    local seed="${TILLANDSIAS_FORGE_SEED_BRANCH:-}"
    if [[ -z "$seed" && "${1:-}" == resolve ]]; then
        local resolved
        if resolved="$(resolve_forge_seed_branch)"; then
            seed="${resolved%%|*}"
            echo "[forge] Seed branch: '${seed}' — ${resolved#*|}."
            trace_lifecycle "git-mirror" "seed branch ${seed} resolved from: ${resolved#*|}"
        else
            local head_now
            head_now="$(git symbolic-ref --short -q HEAD 2>/dev/null || echo detached)"
            echo "[forge] WARNING: no seed branch could be resolved (no TILLANDSIAS_FORGE_SEED_BRANCH, no discipline seed, no origin/main or origin/master); staying on '${head_now}', which is whatever the MIRROR'S HEAD names and may be another host's work branch." >&2
            return 0
        fi
    fi
    [[ -n "$seed" ]] || return 0

    local current
    current="$(git symbolic-ref --short -q HEAD 2>/dev/null || true)"
    if [[ "$current" == "$seed" ]]; then
        trace_lifecycle "git-mirror" "clone already on seed branch ${seed}"
        return 0
    fi

    # Refresh origin's view of the seed branch; tolerate failure (the mirror
    # may still be inside its reconcile window, or the branch may never have
    # been pushed). The clone itself already carries all mirror heads, so
    # this only narrows the race, it is not load-bearing.
    git fetch origin "$seed" >/dev/null 2>&1 || true

    if git show-ref --verify --quiet "refs/heads/${seed}" || \
       git show-ref --verify --quiet "refs/remotes/origin/${seed}"; then
        # `git switch` DWIMs a local tracking branch from origin/<seed> when
        # no local branch exists yet.
        if git switch "$seed" >/dev/null 2>&1; then
            trace_lifecycle "git-mirror" "checked out launch-gated seed branch ${seed} (clone HEAD was ${current:-detached})"
            echo "[forge] Checked out '${seed}' — the branch this launch was gated on."
        else
            echo "[forge] WARNING: seed branch '${seed}' exists but 'git switch ${seed}' failed; staying on '${current:-HEAD}'." >&2
            echo "[forge] Work will land on '${current:-HEAD}', which may NOT be the branch this launch was gated on." >&2
        fi
    else
        echo "[forge] WARNING: launch-gated seed branch '${seed}' was not found in the mirror clone; staying on '${current:-HEAD}'." >&2
        echo "[forge] The mirror may still be reconciling (120s window) or '${seed}' was never pushed. Work will land on '${current:-HEAD}'." >&2
    fi
    return 0
}

# @trace spec:cross-platform, spec:wsl-runtime, spec:git-mirror-service, spec:forge-offline
# Shared clone-from-mirror routine for ALL forge entrypoints (opencode,
# claude, opencode-web, terminal). Two transports:
#   - filesystem  : TILLANDSIAS_GIT_MIRROR_PATH=/path/to/bare/mirror (Windows/WSL)
#   - git daemon  : TILLANDSIAS_GIT_SERVICE=host:port (Linux/podman)
#
# Idempotent: if /home/forge/src/<project> is a host-mounted project selected
# by the launcher, use it in place and never wipe it. Otherwise, if a stale
# ephemeral working tree exists, wipe it before cloning so re-attaches don't
# fail with "destination already exists".
#
# Returns 0 on successful clone, exits 1 on hard failure.
#
# NOTE (order 456 / 394 rung 1): the PUBLIC entry point is the thin
# `clone_project_from_mirror` wrapper defined immediately after this
# implementation. The wrapper is what every entrypoint calls; it delegates here
# and then starts the backgrounded expert build. The split exists because this
# implementation has FOUR success returns (host-mount, filesystem transport,
# git-daemon transport, fallback tail) — a hook appended to the last one would
# silently skip the other three, which is precisely the class of drift that
# left order 456's MCP server without a binary.
_clone_project_from_mirror_impl() {
    local clone_dir
    if [[ -z "${TILLANDSIAS_PROJECT:-}" ]]; then
        return 0  # nothing to clone — non-project session
    fi
    clone_dir="/home/forge/src/${TILLANDSIAS_PROJECT}"

    # Direct CLI/tray launches bind-mount the real host checkout at the same
    # path the mirror clone would normally occupy. Treat that as authoritative
    # project state. Wiping it would delete the user's checkout through the
    # bind mount.
    if [[ "${TILLANDSIAS_PROJECT_HOST_MOUNT:-}" == "1" ]] && [[ -d "$clone_dir" ]]; then
        trace_lifecycle "git-mirror" "using mounted project ${clone_dir}; mirror clone skipped"
        cd "$clone_dir" || return 1
        configure_git_identity
        # @trace spec:git-mirror-service, spec:forge-offline, spec:enclave-network
        # The bind-mounted `.git/config` carries the HOST's `origin = https://github.com/...`,
        # which the offline, credential-free forge cannot reach. Without rewriting,
        # `git push origin <branch>` fails with "Could not resolve host: github.com".
        #
        # Fix: install a `url.<mirror>.insteadOf <github>` rule in the container-ephemeral
        # `~/.gitconfig` (NOT in `.git/config`, which is bind-mounted from the host and
        # must stay pristine). This redirects any push/fetch against the GitHub URL to
        # the enclave-local git mirror, which has the GitHub token and runs the
        # post-receive hook to forward the push.
        #
        # `git remote -v` continues to show the GitHub URL (matches host expectation),
        # but the actual transport is the enclave mirror. The host's `.git/config` is
        # never modified — the host can keep using its own `origin` directly.
        rewrite_origin_for_enclave_push
        # Order 534: a bind-mounted checkout must converge just like every clone
        # transport. This is intentionally seed-based, never a Tillandsias
        # branch-name allowlist; end-user projects keep their own conventions.
        checkout_forge_seed_branch
        return 0
    fi

    # Wipe stale working tree (ephemeral-tree contract).
    if [[ -d "$clone_dir" ]]; then
        trace_lifecycle "git-mirror" "wiping stale working tree ${clone_dir}"
        if ! rm -rf "$clone_dir"; then
            echo "[forge] FATAL: refusing to continue after failing to remove stale working tree: ${clone_dir}" >&2
            echo "[forge] If this path is a mounted project, the launcher must set TILLANDSIAS_PROJECT_HOST_MOUNT=1." >&2
            exit 1
        fi
    fi

    # Filesystem transport (Windows/WSL).
    if [[ -n "${TILLANDSIAS_GIT_MIRROR_PATH:-}" ]]; then
        local src="${TILLANDSIAS_GIT_MIRROR_PATH}"
        trace_lifecycle "git-mirror" "cloning from filesystem ${src}"
        # /mnt/c/... reports root ownership via 9p; whitelist this specific
        # path so git won't refuse with "dubious ownership".
        git config --global --add safe.directory "${src}" 2>/dev/null || true
        if git clone "${src}" "$clone_dir" 2>&1; then
            trace_lifecycle "git-mirror" "clone successful (filesystem)"
            cd "$clone_dir" || return 1
            # @trace spec:cross-platform, spec:wsl-runtime, spec:git-mirror-service
            # UX-friendly remote alignment: present the GitHub URL as `origin`
            # so `git remote -v` shows what users expect, while operations
            # still flow through the credential-isolated local mirror.
            #
            #   - read GitHub URL from the bare mirror (it has the token-in-URL)
            #   - strip the token before exposing it inside the forge
            #   - set forge's origin to the clean GitHub URL (cosmetic)
            #   - use git config `url.<local>.insteadOf <github>` so any push
            #     or fetch the user runs against the GitHub URL silently
            #     redirects to the local bare mirror (which has the token
            #     and runs the post-receive hook to GitHub).
            #
            # Forge therefore stays credential-free (no token in its env or
            # config) and the user sees the canonical GitHub remote.
            local mirror_origin
            # `git -C` resolves the gitdir for BOTH bare mirrors (Windows/WSL)
            # and non-bare staged checkouts (macOS clone lane, order 342).
            # `GIT_DIR=$src` only worked for bare repos: on a non-bare checkout
            # it reads <checkout>/config (absent) -> empty -> the push URL fell
            # back to the read-only staged path and every in-forge push died.
            # plan/issues/macos-clone-lane-push-remote-misalignment-2026-07-16.md
            mirror_origin="$(git -C "${src}" config --get remote.origin.url 2>/dev/null || true)"
            local github_url=""
            if [[ -n "$mirror_origin" ]]; then
                # Strip user[:password]@ prefix if present.
                github_url="$(_ctx_strip_url_creds "$mirror_origin")"
            fi
            if [[ -n "$github_url" ]] && [[ "$github_url" != "$src" ]]; then
                git remote set-url origin "$github_url" 2>/dev/null || true
                # Route GitHub-URL traffic back to ${src} ONLY when it is a
                # bare mirror (accepts pushes, forwards via post-receive with
                # the vault token). A non-bare staged checkout (macOS clone
                # lane) can never accept a push — it is mounted read-only and
                # denyCurrentBranch besides — so routing there just moves the
                # failure. Keep the honest GitHub origin instead: pushes fail
                # with a clear network/credential error until mirror routing
                # for this lane lands (same plan issue as above).
                if [[ "$(git -C "${src}" rev-parse --is-bare-repository 2>/dev/null)" == "true" ]]; then
                    git config --local "url.${src}.insteadOf" "$github_url" 2>/dev/null || true
                    trace_lifecycle "git-mirror" "origin presented as ${github_url}; routes to ${src}"
                elif [[ -n "${TILLANDSIAS_GIT_SERVICE:-}" ]]; then
                    # macOS clone lane (order 342): the staged source is non-bare
                    # + read-only and cannot accept a push, but the enclave git
                    # mirror IS running and relays to GitHub via the Vault token.
                    # Route pushes there — the same transport the network lane
                    # (git daemon, below) already uses — keeping the fast local
                    # clone while giving the forge a real push route.
                    git remote set-url --push origin "git://${TILLANDSIAS_GIT_SERVICE}/${TILLANDSIAS_PROJECT}" 2>/dev/null || true
                    trace_lifecycle "git-mirror" "origin presented as ${github_url}; pushes route to git://${TILLANDSIAS_GIT_SERVICE}/${TILLANDSIAS_PROJECT}"
                else
                    trace_lifecycle "git-mirror" "origin presented as ${github_url}; no push route (non-bare staged source)"
                fi
            else
                # No real GitHub remote on the mirror — keep the local path.
                git remote set-url --push origin "${src}" 2>/dev/null || true
            fi
            configure_git_identity
            # COMMON TAIL (order 501, B6): every transport, incl. this
            # Windows/WSL + macOS staged path, must defeat sticky-HEAD.
            checkout_forge_seed_branch resolve
            echo "[forge] All changes must be committed to persist. Uncommitted work is lost on stop."
            return 0
        else
            forge_src_budget_report "${PROJECT_DIR:-/home/forge/src}" >&2 || true
            echo "[forge] FATAL: filesystem clone failed from ${src}" >&2
            echo "[forge] Mirror path not visible inside distro? Check /mnt/c/... mount." >&2
            exit 1
        fi
    fi

    # Network transport (Linux/podman).
    if [[ -n "${TILLANDSIAS_GIT_SERVICE:-}" ]]; then
        trace_lifecycle "git-mirror" "cloning from git://$(git_mirror_host)/${TILLANDSIAS_PROJECT}"
        # Order 691-ssw9: classify reachability BEFORE cloning so a name/alias
        # fault fails loud with the right remedy instead of masquerading as a
        # generic "not ready" after the retry budget burns down. A resolvable,
        # serving mirror returns immediately; an unresolvable alias is named as
        # such (the operator's DOA class) rather than blamed on seeding.
        if ! probe_mirror_reachable "$(git_mirror_host)" "${TILLANDSIAS_PROJECT}"; then
            echo "[forge] FATAL: git mirror $(git_mirror_host) is not reachable for clone (see the classified reason above)." >&2
            exit 1
        fi
        # Order 1310-rec6: a reachable mirror may still be unable to RELAY.
        forge_mirror_relay_gate "git://$(git_mirror_host)/${TILLANDSIAS_PROJECT}" || exit 1
        # Retry budget: the launcher's readiness gate (1922-gate) starts this
        # forge only after the mirror's seeded event when the project has an
        # upstream, so this loop is the fail-loud BACKSTOP, not the primary
        # wait. Still, a first seed is a full-repo fetch from GitHub
        # through the proxy (~minutes on slow links, and the gate can be
        # skipped on lanes without a remote), so back off to ~60s instead of
        # the old 5x1s that guaranteed a crash during any real seed window.
        local max_retries=12
        local backoff
        for i in $(seq 1 $max_retries); do
            if [[ $i -le 6 ]]; then backoff=2; else backoff=5; fi
            if git clone "git://$(git_mirror_host)/${TILLANDSIAS_PROJECT}" "$clone_dir" 2>&1; then
                # @trace spec:git-mirror-service
                # A git daemon serving a mid-seed (still-empty) bare repo returns
                # a SUCCESSFUL clone of an EMPTY repository — git only prints
                # "warning: You appear to have cloned an empty repository" and
                # exits 0. That silently drops the agent into a checkout with no
                # HEAD and no files (the "forge had no checkout" symptom,
                # 2026-07-20). Assert ground truth: the clone MUST have a
                # resolvable HEAD. If not, the mirror has not finished seeding
                # from upstream — treat it like a not-ready mirror and RETRY
                # rather than proceeding, and FAIL LOUD (never launch on an empty
                # tree) once retries are exhausted.
                if ! git -C "$clone_dir" rev-parse --verify --quiet HEAD >/dev/null 2>&1; then
                    # @trace order:1759-6z2m
                    # An EMPTY PROJECT (no files, no commits) is the one HEAD-less
                    # clone that is correct: the onboarding entry point. It is told
                    # apart by two facts the mirror advertises, BOTH required: no
                    # refs/heads/* at all (its own refs/tillandsias/* state refs are
                    # always there, so "no refs" never holds), and the upstream-auth
                    # verdict `local-only` (no origin, so no seed is coming;
                    # images/git/probe-upstream-auth.sh). With an upstream, or with no
                    # verdict yet, the retry and refusal below stay in force.
                    local advertised_now
                    advertised_now=$'\n'"$(git ls-remote "git://$(git_mirror_host)/${TILLANDSIAS_PROJECT}" 2>/dev/null || true)"
                    if [[ "$advertised_now" != *$'\trefs/heads/'* ]] && \
                       [[ "$advertised_now" == *$'\trefs/tillandsias/upstream-auth/local-only/'* ]]; then
                        cd "$clone_dir" || return 1
                        if [[ -n "${TILLANDSIAS_FORGE_SEED_BRANCH:-}" ]]; then
                            git symbolic-ref HEAD "refs/heads/${TILLANDSIAS_FORGE_SEED_BRANCH}" 2>/dev/null || true
                        fi
                        git remote set-url --push origin "git://$(git_mirror_host)/${TILLANDSIAS_PROJECT}" 2>/dev/null || \
                            echo "[entrypoint] WARNING: Failed to set push URL — git push may not work" >&2
                        configure_git_identity
                        rewrite_origin_for_enclave_push
                        trace_lifecycle "git-mirror" "empty project: no branches and no upstream; starting on unborn '$(git symbolic-ref --short -q HEAD)'"
                        echo "[forge] New empty project: starting on branch '$(git symbolic-ref --short -q HEAD)' with no commits yet."
                        echo "[forge] All changes must be committed to persist. Uncommitted work is lost on stop."
                        return 0
                    fi
                    rm -rf "$clone_dir" 2>/dev/null || true
                    if [[ $i -lt $max_retries ]]; then
                        trace_lifecycle "git-mirror" "clone returned an EMPTY tree (mirror still seeding), retrying ($i/$max_retries, ${backoff}s)..."
                        sleep "$backoff"
                        continue
                    fi
                    echo "[forge] FATAL: git clone from git://$(git_mirror_host)/${TILLANDSIAS_PROJECT} produced an EMPTY checkout (no HEAD) after $max_retries attempts." >&2
                    # Distinguish the two failure classes so the operator fixes
                    # the right thing (they previously shared one misleading
                    # message that blamed seeding for a mirror-side defect):
                    #   - refs advertised but no HEAD line -> the mirror's HEAD
                    #     is unset/unborn (mirror defect; ensure-mirror-head in
                    #     the git image repairs this — the running container is
                    #     probably an OLD image);
                    #   - no refs at all -> the mirror has not finished seeding
                    #     from upstream, or upstream is genuinely empty.
                    local advertised
                    advertised="$(git ls-remote "git://$(git_mirror_host)/${TILLANDSIAS_PROJECT}" 2>/dev/null || true)"
                    if [[ -n "$advertised" ]] && ! _ctx_lists_head "$advertised"; then
                        echo "[forge] The mirror ADVERTISES refs but its HEAD is unset (unborn-HEAD mirror defect)." >&2
                        echo "[forge] Restart/rebuild the tillandsias-git container so ensure-mirror-head repairs it (images/git/ensure-mirror-head.sh)." >&2
                    else
                        echo "[forge] The mirror is reachable but advertised no cloneable refs. Three known causes (777-i7hf): (a) the first seed is still fetching (large repo, slow link); (b) the upstream is genuinely empty; (c) the mirror's upstream fetch cannot AUTHENTICATE (private upstream) — check the tillandsias-git container log for 'Seed fetch failed: UPSTREAM AUTH REFUSED' and repair GitHub Login/Vault before blaming the upstream." >&2
                    fi
                    echo "[forge] Refusing to launch an agent on an empty working tree." >&2
                    exit 1
                fi
                trace_lifecycle "git-mirror" "clone successful"
                cd "$clone_dir" || return 1
                git remote set-url --push origin "git://$(git_mirror_host)/${TILLANDSIAS_PROJECT}" 2>/dev/null || \
                    echo "[entrypoint] WARNING: Failed to set push URL — git push may not work" >&2
                configure_git_identity
                rewrite_origin_for_enclave_push
                # COMMON TAIL (order 501, B6): every transport, incl. this
                # network path, must defeat sticky-HEAD.
                checkout_forge_seed_branch resolve
                echo "[forge] All changes must be committed to persist. Uncommitted work is lost on stop."
                return 0
            fi
            if [[ $i -lt $max_retries ]]; then
                trace_lifecycle "git-mirror" "git service not ready, retrying ($i/$max_retries, ${backoff}s)..."
                sleep "$backoff"
            else
                trace_lifecycle "git-mirror" "clone failed after $max_retries attempts"
            fi
        done
        forge_src_budget_report "${PROJECT_DIR:-/home/forge/src}" >&2 || true
        echo "[forge] FATAL: git clone failed from git://$(git_mirror_host)/${TILLANDSIAS_PROJECT}" >&2
        echo "[forge] The git mirror service is unreachable or has not finished initialising." >&2
        exit 1
    fi

    # Fallback rewrite attempt for any remaining transport or edge case
    # where TILLANDSIAS_PROJECT_HOST_MOUNT may not have been propagated.
    rewrite_origin_for_enclave_push
    return 0
}

# clone_project_from_mirror — PUBLIC entry point for every forge lane.
#
# @trace order:456, plan/issues/experts-construction-research-2026-07-29.md §3
# Delegates to the implementation above, then starts the EXPERTS build in the
# background. Hooking here rather than in each `entrypoint-forge-*.sh` covers
# ALL agent lanes that get a checkout (opencode, opencode-web, claude, codex,
# antigravity, terminal) from a single site, so a new lane cannot ship without
# its plan expert. The research's hook point ("immediately after
# clone_project_from_mirror") is honoured exactly — the call is simply on the
# callee side of the boundary so it cannot be forgotten by a caller.
#
# The exit status of the clone is preserved verbatim: the expert build NEVER
# changes whether a launch proceeds.
clone_project_from_mirror() {
    local _clone_rc=0
    _clone_project_from_mirror_impl "$@" || _clone_rc=$?
    start_forge_router_fail_soft || true
    start_forge_experts_async || true
    return "$_clone_rc"
}

# start_forge_router_fail_soft — ORDER 2778-zczq (FORGE-ROUTER-7). The one
# Local Router (opencode-router.mjs on localhost:${OPENCODE_ROUTER_PORT:-13306})
# starts in EVERY forge lane, whatever the harness, beside expert-serve: it is
# the endpoint both the main lane's local models and Local Experts' chat calls
# go through. Hooked from clone_project_from_mirror, the one site every lane
# calls, so a new lane cannot ship without it. No configuration: the starter is
# lib-local-models.sh::opencode_router_start (sourced here when the lane did
# not), which fails soft and prints one note: line. The OpenCode Local Models
# lane starts it itself, AFTER local_models_lane_prepare has chosen Lemonade,
# so it is skipped here for that lane only. Never fails the launch.
start_forge_router_fail_soft() {
    if [ "${TILLANDSIAS_OPENCODE_LANE:-}" = local-models ]; then
        trace_lifecycle "router" "deferred (the Local Models lane starts it after choosing Lemonade)"
        return 0
    fi
    if ! declare -F opencode_router_start >/dev/null; then
        local lib
        for lib in "${BASH_SOURCE[0]%/*}/lib-local-models.sh" /usr/local/lib/tillandsias/lib-local-models.sh; do
            # shellcheck source=lib-local-models.sh
            if [ -r "$lib" ]; then . "$lib"; break; fi
        done
    fi
    if ! declare -F opencode_router_start >/dev/null; then
        trace_lifecycle "router" "not-started (lib-local-models.sh missing)"
        return 0
    fi
    # The router.decision span names the harness: the lane's entrypoint name
    # (entrypoint-forge-claude.sh -> claude; the terminal lane -> terminal).
    if [ -z "${OPENCODE_ROUTER_HARNESS:-}" ]; then
        local h="${0##*/}"; h="${h%.sh}"; h="${h#entrypoint-}"; h="${h#forge-}"
        case "$h" in ""|*[!A-Za-z0-9._-]*) h=forge ;; esac
        export OPENCODE_ROUTER_HARNESS="$h"
    fi
    # Not in a command substitution: opencode_router_start exports NO_PROXY
    # (localhost direct) for the harness, and a subshell would drop it.
    local out="${TMPDIR:-/tmp}/forge-router-start.$$" note=""
    opencode_router_start >"$out" 2>&1 || true
    [ -r "$out" ] && note="$(tail -n 1 "$out")"
    rm -f "$out"
    trace_lifecycle "router" "${note:-note:opencode-router:no-output}"
    return 0
}

# ── Forge EXPERTS: launch-time build of the L0 plan query engine ─────────────
# @trace order:456, order:394 (rung 1, slice 1)
# @trace plan/issues/experts-construction-research-2026-07-29.md §3
# @trace spec:forge-environment-discoverability
#
# An "expert" is a CITED RETRIEVAL SURFACE behind an MCP tool, not a model. The
# plan expert is the compiled `tillandsias-plan` CLI, wrapped by the
# `forge-plan` MCP server (config-overlay/mcp/forge-plan.sh). Order 456 shipped
# that wrapper WITHOUT its payload: nothing in the image ever built or installed
# `tillandsias-plan`, so every MCP call answered "binary not found". This block
# is the payload.
#
# WHY BUILT AT LAUNCH INSTEAD OF BAKED INTO THE IMAGE
#   - `podman build` has NO enclave network (operator finding, order 459), so a
#     `cargo fetch`/`cargo build` in a Containerfile cannot resolve crates.io.
#   - The toolchain IS already in the image (Containerfile.base:23 installs
#     `rust cargo clippy rustfmt rust-analyzer cargo-deny`).
#   - `.crates.io` is allowlisted through the enclave proxy
#     (images/proxy/allowlist.txt:18) — the build goes through the proxy, never
#     direct egress.
#   - CARGO_HOME and CARGO_TARGET_DIR live on the persistent project cache
#     (see the cache block above), so a cold build is ~5s and a warm one is a
#     cargo no-op.
#
# IDEMPOTENT + EPHEMERAL
#   - Idempotent: keyed on a content hash of the plan crate's sources plus the
#     workspace lockfile. Same sources -> same state, no rebuild. Changed
#     sources -> rebuild and reinstall, converging on the same result.
#   - Ephemeral: the launch state lives in tmpfs (/dev/shm) and dies with the
#     container; the installed binary lives in the container-ephemeral
#     $HOME/.local/bin. The ONLY things that outlive the container are the
#     sanctioned cargo cache AND (order 781-6gys) the probed expert artifact
#     INSIDE it (cargo/prebuilt-plan/) — per the research's §7.3 carve-out a
#     compiled binary in the build cache is a
#     BUILD ARTIFACT, not expert knowledge — and the teardown proofs prune
#     the cargo subtree. Before that
#     artifact cache, EVERY lane re-entered cargo (the tmpfs stamp and the
#     installed binary both die with the container), and on a cold or
#     contended cargo cache that build alone outlives the 600s smoke cap
#     (FORGE_EXIT=124 twice on windows, 2026-08-16). Warm lanes now restore
#     in O(cp), no cargo, no target-dir lock.
#
# NEVER GATES A LAUNCH
#   Every failure mode writes a NAMED degraded reason and returns 0, mirroring
#   order 486's warn-and-continue contract for inference. A missing binary
#   degrades the MCP server; it must never degrade the session.

# Install destination for the plan expert binary.
#
# CRITICAL: this MUST agree with the probe list in
# images/default/config-overlay/mcp/forge-plan.sh. A wrapper probing paths that
# no build step produces is EXACTLY the drift that made order 456 dead on
# arrival, so the agreement is pinned structurally by
# litmus:forge-plan-expert-build-shape.
# $HOME/.local/bin is already on PATH (see the PATH export near the top of this
# file), so the installed binary is reachable as plain `tillandsias-plan`.
FORGE_EXPERTS_BIN_DIR="${FORGE_EXPERTS_BIN_DIR:-$HOME/.local/bin}"
# tmpfs by construction — dies with the container, no reaper needed.
FORGE_EXPERTS_STATE_DIR="${FORGE_EXPERTS_STATE_DIR:-/dev/shm/tillandsias-experts}"
export FORGE_EXPERTS_BIN_DIR FORGE_EXPERTS_STATE_DIR

# ── Embedding env for the L1 spec RAG pipeline (order 919-vvyv) ──────────────
# spec_answer (forge-plan.sh), the capability line's embed_endpoint= probe
# (712-r5x8) and scripts/spec-index-ensure.sh all read these two variables.
# Before this block a fresh forge left BOTH unset: `embed_endpoint=unset` was
# 712-r5x8's own headline finding ("the launch never wired
# TILLANDSIAS_EMBED_ENDPOINT — the fresh-forge gap itself"), and forge-plan.sh's
# fallback model name is the lemonade/LM-Studio `nomic-embed-text-v1-GGUF`,
# which the enclave ollama at inference:11434 404s — so the L1 tier was dead on
# every cold forge (919-vvyv). Same split lib-dev-env.sh draws on the dev side:
# the ENVIRONMENT names the endpoint and the model that matches it; an explicit
# operator value always wins. With no reachable inference service at all the
# endpoint stays unset and spec_answer keeps its typed refusal.
#
# OLLAMA_HOST IS NOT THE SENTINEL FOR "THERE IS AN ENCLAVE INFERENCE SERVICE",
# and treating it as one left this whole block dead on the forge it was written
# for (order 964-fwvh). Measured on macuahuitl-tillandsias-forge 2026-09-02:
# OLLAMA_HOST unset, and yet inference:11434 up and serving eight models, a
# 22682-chunk spec index published at /opt/tillandsias/spec-index, and
# TILLANDSIAS_EMBED_MODEL exported by the unconditional branch immediately
# below. So the launch armed the model and not the endpoint, and every answer
# through the launch-started expert-serve was
# `unsupported: no embedding endpoint` — the 712-r5x8 fresh-forge gap intact,
# in the one configuration built to close it. The enclave service is named by
# TILLANDSIAS_INFERENCE_ENDPOINT (default http://inference:11434, per
# lib-inference-state.sh), which is what lib-dev-env.sh already derives from on
# the dev side; OLLAMA_HOST is one operator's way of spelling it, not the
# fleet's.
#
# PROBE, DO NOT ASSUME. The invariant this block must keep is that a forge with
# no inference service wires nothing and keeps its typed refusal — an endpoint
# exported on faith would replace an honest `unsupported: no embedding
# endpoint` with a misleading `the embedding endpoint did not answer`. So the
# derived candidate is confirmed with the same cheap bounded OpenAI-shape
# liveness probe the capability line uses (_tillandsias_expert_embed_state,
# 712-r5x8): GET <base>/models, 3s ceiling. Refused connections and DNS misses
# return immediately, so a forge without inference pays no measurable launch
# cost. An explicit TILLANDSIAS_EMBED_ENDPOINT is never probed and never
# overridden.
# ORDER 967-xq5e — ONE derivation, in images/default/lib-embed-endpoint.sh.
#
# What used to live here was TWO blocks: the original probe-and-export, plus a
# forge fallback (919-vvyv) added when the first turned out to be inert in the
# very lane it was written for. Two blocks in one file, each knowing how to
# spell the endpoint, is the drift this repo keeps paying for — and a THIRD copy
# existed in config-overlay/mcp/lib-dev-env.sh while the host lane had none at
# all, which is 967-xq5e: spec-index-ensure.sh inherited the variable and
# refused when absent, so the host lane never refreshed an index anywhere.
#
# The helper preserves every property those blocks documented: an explicit
# endpoint is never probed and never overridden; a derived candidate is PROBED
# with the bounded OpenAI-shape liveness check (712-r5x8) so a lane with no
# inference service wires nothing and keeps its typed refusal; a root url gains
# /v1 and one already spelled /v1 does not gain a second. The forge/host split
# moves INTO the helper as the default it picks (`inference` inside the enclave,
# loopback on a host), which is what made the old fallback necessary.
#
# Pinned by scripts/test-embed-endpoint-derivation.sh, whose last arm fails if
# any second `export TILLANDSIAS_EMBED_ENDPOINT=` reappears outside the helper.
_tlc_embed_lib="${BASH_SOURCE[0]%/*}/lib-embed-endpoint.sh"
if [ -r "$_tlc_embed_lib" ]; then
    # shellcheck source=lib-embed-endpoint.sh
    source "$_tlc_embed_lib"
    resolve_embed_endpoint >/dev/null 2>&1 || true
    # ORDER 1747-e9d6: the verdict says WHY an endpoint is unset (unreachable
    # vs no-curl vs explicit); discarding it left a cold-launch race
    # unconfirmable. Logged, never printed: this runs at source time.
    trace_lifecycle "embed-endpoint" "${TILLANDSIAS_EMBED_ENDPOINT_VERDICT:-none}"
fi
unset _tlc_embed_lib
# ORDER 2844-7aax: the default follows the backend. A Lemonade endpoint gets a
# Lemonade id (embed_model_for_backend), and an inherited ollama name against
# Lemonade is refused by name and replaced; nomic-embed-text stays the ollama
# default only.
if declare -F embed_model_guard >/dev/null 2>&1; then
    if [ -n "${TILLANDSIAS_EMBED_MODEL:-}" ] \
        && ! _tlc_guard="$(embed_model_guard "${TILLANDSIAS_EMBED_ENDPOINT:-}" "$TILLANDSIAS_EMBED_MODEL")"; then
        trace_lifecycle "embed-model" "$_tlc_guard"
        unset TILLANDSIAS_EMBED_MODEL
    fi
    unset _tlc_guard
    if [ -z "${TILLANDSIAS_EMBED_MODEL:-}" ]; then
        TILLANDSIAS_EMBED_MODEL="$(embed_model_for_backend "${TILLANDSIAS_EMBED_ENDPOINT:-}")"
        export TILLANDSIAS_EMBED_MODEL
    fi
fi
if [ -z "${TILLANDSIAS_EMBED_MODEL:-}" ]; then
    # The OLLAMA name — what the inference entrypoint pulls at startup
    # (919-vvyv D1) and what spec-index-ensure.sh embeds the corpus with.
    # Keeping producer and query path on one name is load-bearing: an index
    # embedded with one model and queried with another 404s, and the failure
    # looks like a missing index (760-hzi4 scoping note, defect i).
    export TILLANDSIAS_EMBED_MODEL="nomic-embed-text"
fi

# PINNED STATE GRAMMAR (litmus:forge-plan-expert-build-shape):
#   experts: ready
#   experts: building(<n>s)
#   experts: degraded(<reason>)
# reason vocabulary (CLOSED set — never an ad-hoc string, never an ambiguous
# "may still be building"):
#   no-checkout    the expected project checkout is not a directory
#   no-plan-crate  this project has no crates/tillandsias-plan AND the image's
#                  own binary cannot serve. Most projects have no crate: with a
#                  working image binary they are plainly `ready` (3073-dxh5)
#   no-cargo       cargo is not on PATH in this image
#   low-memory     MemTotal is under FORGE_EXPERTS_BUILD_MIN_MEM_MB, so no build is
#                  started; the image's own binary keeps serving (2764-kezp)
#   build-failed   cargo build returned non-zero
#   build-timeout  cargo build exceeded FORGE_EXPERTS_BUILD_TIMEOUT
#   binary-missing cargo succeeded but produced no artifact
#   install-failed the artifact could not be installed to FORGE_EXPERTS_BIN_DIR
#   stale-source   the binary built + installed but its compiled `capabilities`
#                  surface lacks `answer` (or predates the order-569 probe) — the
#                  checkout predates the expert crate (order 531)
#   no-project-cloned  a non-project session: start_forge_experts_async had
#                  nothing to build (ORDER 2862-m7m2: written, never implied)
#   not-built:never-started  RENDERED only, never written: no state file at
#                  all, so start_forge_experts_async never ran in this
#                  container (the lane skipped clone_project_from_mirror, or
#                  the state dir differs between the entrypoint and the reader)
_forge_experts_set_state() {
    local state="$1" reason="${2:-}"
    mkdir -p "$FORGE_EXPERTS_STATE_DIR" 2>/dev/null || return 0
    if [ "$state" = "degraded" ]; then
        printf 'degraded:%s\n' "${reason:-unknown}" \
            > "$FORGE_EXPERTS_STATE_DIR/state" 2>/dev/null || true
    else
        printf '%s\n' "$state" > "$FORGE_EXPERTS_STATE_DIR/state" 2>/dev/null || true
    fi
    if [ "$state" = "building" ]; then
        date +%s > "$FORGE_EXPERTS_STATE_DIR/started_at" 2>/dev/null || true
    fi
    return 0
}

# forge_experts_state_line — render the pinned grammar on stdout.
# Consumed by inject_startup_context and by the forge-plan MCP wrapper's
# error text. Always succeeds; an unreadable/absent state file renders
# `degraded(not-built:never-started)` rather than an empty or ambiguous string.
forge_experts_state_line() {
    local state="" started=0 now=0 elapsed=0
    if [ -r "$FORGE_EXPERTS_STATE_DIR/state" ]; then
        state="$(cat "$FORGE_EXPERTS_STATE_DIR/state" 2>/dev/null || true)"
    fi
    case "$state" in
        ready)
            printf 'ready\n'
            ;;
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
        degraded:*)
            printf 'degraded(%s)\n' "${state#degraded:}"
            ;;
        *)
            # ORDER 2862-m7m2: say WHY, never a bare not-built.
            printf 'degraded(not-built:never-started)\n'
            ;;
    esac
    return 0
}

# _forge_experts_source_hash — content key over the plan crate + lockfile.
# POSIX only (find | sort | cat | sha256sum). Any failure yields "unknown",
# which simply forces a rebuild that cargo itself deduplicates.
#
# ORDER 569: `capabilities.txt` is in the key alongside the .rs sources. It is
# compiled INTO the binary via include_str!, so a change to it changes what the
# expert reports about itself — but it is neither a .rs file nor Cargo.toml, so
# without this predicate the idempotency fast path below would see an unchanged
# hash, skip the rebuild, and leave a binary whose advertised capability set no
# longer matches the checkout. A capability probe that reports a stale answer is
# worse than no probe, because it is believed.
_forge_experts_source_hash() {
    local crate_dir="$1" project_dir="$2" out=""
    if command -v sha256sum >/dev/null 2>&1; then
        out="$(
            {
                find "$crate_dir" -type f \( -name '*.rs' -o -name 'Cargo.toml' -o -name 'capabilities.txt' \) -print0 2>/dev/null \
                    | sort -z | xargs -0 cat 2>/dev/null || true
                cat "$project_dir/Cargo.lock" 2>/dev/null || true
            } | sha256sum 2>/dev/null | { read -r _h _ || :; printf '%s\n' "$_h"; }  # first field (2728-sj4h: cut before)
        )" || out=""
    fi
    printf '%s\n' "${out:-unknown}"
    return 0
}

# _forge_experts_probe_answer_surface — does this freshly-installed binary
# actually carry the expert `answer` subcommand? (order 531)
#
# `experts: ready` has only ever meant "the build finished". A binary built from
# a pre-expert base (no crates/tillandsias-plan/src/answer.rs) installs cleanly
# and reports `ready` truthfully while every plan_answer returns
# confidence=unsupported. This asks the binary what it can do — via the order-569
# `capabilities` subcommand, which prints one lowercase subcommand token per
# line on stdout, exit 0, touching nothing else — and answers one yes/no: is
# `answer` in that compiled surface?
#
# Returns 0 iff `answer` is present. A binary predating order 569 has no
# `capabilities` subcommand at all, so the invocation errors / exits non-zero
# (or emits something other than the token stream); that is ITSELF the stale
# signal, and it reads as 1 (stale) too. Fail-safe: any doubt is stale.
_forge_experts_probe_answer_surface() {
    local bin="$1" caps=""
    [ -x "$bin" ] || return 1
    caps="$("$bin" capabilities 2>/dev/null)" || return 1
    printf '%s\n' "$caps" | grep -qx 'answer'
}

_generic_project_set_state() {
    local state="$1" reason="${2:-}"
    mkdir -p "$FORGE_EXPERTS_STATE_DIR" 2>/dev/null || true
    if [ "$state" = "building" ]; then
        date +%s > "$FORGE_EXPERTS_STATE_DIR/generic_started_at" 2>/dev/null || true
        printf 'building\n' > "$FORGE_EXPERTS_STATE_DIR/generic_state" 2>/dev/null || true
    elif [ "$state" = "ready" ]; then
        printf 'ready\n' > "$FORGE_EXPERTS_STATE_DIR/generic_state" 2>/dev/null || true
    elif [ "$state" = "degraded" ]; then
        printf 'degraded:%s\n' "${reason:-not-built}" > "$FORGE_EXPERTS_STATE_DIR/generic_state" 2>/dev/null || true
    fi
}

# generic_project_state_line — return project-expert state token (C3)
# Grammar: ready | building(<n>s) | degraded(<reason>)
# Closed vocabulary: no-project-path | unreadable-path | index-failed | not-built
generic_project_state_line() {
    local state="" started=0 now=0 elapsed=0
    if [ -r "$FORGE_EXPERTS_STATE_DIR/generic_state" ]; then
        state="$(cat "$FORGE_EXPERTS_STATE_DIR/generic_state" 2>/dev/null || true)"
    fi
    case "$state" in
        ready)
            printf 'ready\n'
            ;;
        building)
            started="$(cat "$FORGE_EXPERTS_STATE_DIR/generic_started_at" 2>/dev/null || echo 0)"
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
        degraded:*)
            printf 'degraded(%s)\n' "${state#degraded:}"
            ;;
        *)
            printf 'degraded(not-built:never-started)\n'
            ;;
    esac
    return 0
}

# discover_generic_project — build project index under tmpfs (C1, C2)
discover_generic_project() {
    local project_path=""
    if [ -n "${TILLANDSIAS_PROJECT_PATH:-}" ]; then
        project_path="$TILLANDSIAS_PROJECT_PATH"
    elif [ -n "${TILLANDSIAS_PROJECT:-}" ]; then
        project_path="/home/forge/src/${TILLANDSIAS_PROJECT}"
    fi
    [ -n "$project_path" ] || project_path="$PWD"

    if [ -z "$project_path" ]; then
        _generic_project_set_state degraded no-project-path
        return 0
    fi
    if [ ! -d "$project_path" ] || [ ! -r "$project_path" ]; then
        _generic_project_set_state degraded unreadable-path
        return 0
    fi

    local index_dir="$FORGE_EXPERTS_STATE_DIR/project-index"
    mkdir -p "$index_dir" 2>/dev/null || true

    # ORDER 669-egjn — the index carries the FULL deterministic subset
    # (commands/layout/actions with citable spans), derived by the baked
    # answer engine (`project-info.sh index`, the order-569 subcommand
    # pattern), so the document persisted here and the document
    # project_answer serves from cannot drift apart. The engine is
    # image-baked (order 459); when it is absent or fails, fall back to the
    # thin pre-669-egjn path/types/meta shape rather than degrading launch.
    local engine=""
    local engine_candidate=""
    for engine_candidate in \
        "${TILLANDSIAS_PROJECT_ENGINE:-}" \
        "/home/forge/.config-overlay/mcp/project-info.sh"; do
        [ -n "$engine_candidate" ] && [ -r "$engine_candidate" ] || continue
        engine="$engine_candidate"
        break
    done
    if [ -n "$engine" ] \
        && bash "$engine" index "$project_path" > "$index_dir/index.json.tmp" 2>/dev/null \
        && [ -s "$index_dir/index.json.tmp" ]; then
        mv -f "$index_dir/index.json.tmp" "$index_dir/index.json" 2>/dev/null || true
        _generic_project_set_state ready
        return 0
    fi
    rm -f "$index_dir/index.json.tmp" 2>/dev/null || true

    local types=""
    types="$(detect_project_types "$project_path" 2>/dev/null || echo "unknown")"
    local meta=""
    meta="$(get_project_metadata "$project_path" 2>/dev/null || echo "{}")"

    if [ -z "$meta" ] || [ "$meta" = "{}" ]; then
        _generic_project_set_state degraded index-failed
        return 0
    fi

    printf '{"path":"%s","types":"%s","meta":%s}\n' "$project_path" "$types" "$meta" > "$index_dir/index.json" 2>/dev/null || true
    _generic_project_set_state ready
    return 0
}

# ── ORDER 2683-3q5h: the image binary first, a source build only when newer ──
# @trace order:2683-3q5h, spec:expert-serve-grounded-pipeline
# The forge image ships /usr/local/bin/tillandsias-plan (1788-qlwq) and
# records the commit it was built from in policy-bin/source-commit
# (scripts/build-forge-plan-bin.sh; flake.nix stagePlanBin). The checkout is
# NEWER when its last commit under crates/tillandsias-plan is not an ancestor
# of that commit, or crates/tillandsias-plan has uncommitted changes. Anything
# unknowable (no record, no git, no history) counts as newer: the only cost
# is a background build, never a stale binary served as current.
FORGE_IMAGE_PLAN_COMMIT_FILE="${FORGE_IMAGE_PLAN_COMMIT_FILE:-/usr/local/lib/tillandsias/policy-bin/source-commit}"

# _forge_experts_checkout_newer_than_image <project_dir> <image_bin>
# rc 0 = newer (build), rc 1 = not newer (use the image binary). The rule is
# lua/plan-image-bin.lua, run on the image binary itself; scripts/
# spec-index-ensure.sh calls the same module. Sets FORGE_EXPERTS_IMAGE_VERDICT.
_forge_experts_checkout_newer_than_image() {
    local project_dir="$1" img="$2" lua="" c
    FORGE_EXPERTS_IMAGE_VERDICT="newer no-helper"
    for c in "${FORGE_PLAN_IMAGE_BIN_LUA:-}" "${BASH_SOURCE:+${BASH_SOURCE%/*}/lua/plan-image-bin.lua}" /usr/local/lib/tillandsias/lua/plan-image-bin.lua; do
        if [ -n "$c" ] && [ -r "$c" ]; then lua="$c"; break; fi
    done
    [ -n "$lua" ] || return 0
    FORGE_EXPERTS_IMAGE_VERDICT="$("$img" script run --helper "$lua" -- "$FORGE_IMAGE_PLAN_COMMIT_FILE" "$project_dir" 2>/dev/null)" \
        || FORGE_EXPERTS_IMAGE_VERDICT="newer helper-failed"
    case "$FORGE_EXPERTS_IMAGE_VERDICT" in
        "image "*) return 1 ;;
    esac
    return 0
}

# forge_experts_use_image_binary — SYNCHRONOUS and cargo-free.
# rc 0: the image binary is installed and the state is ready (no build).
# rc 2: the checkout is newer but the cache volume holds its build, so
#       ensure_forge_experts restores it in O(cp); run it in the lane.
# rc 1: anything else; ensure_forge_experts runs in the background.
forge_experts_use_image_binary() {
    local project_dir crate_dir img src_hash cache_stamp
    project_dir=""
    [ -n "${TILLANDSIAS_PROJECT:-}" ] && project_dir="/home/forge/src/${TILLANDSIAS_PROJECT}"
    [ -n "$project_dir" ] || project_dir="$PWD"
    crate_dir="$project_dir/crates/tillandsias-plan"
    [ -f "$crate_dir/Cargo.toml" ] || return 1
    img="${FORGE_IMAGE_PLAN_BIN:-/usr/local/bin/tillandsias-plan}"
    [ -x "$img" ] || return 1
    if _forge_experts_checkout_newer_than_image "$project_dir" "$img"; then
        cache_stamp="${FORGE_EXPERTS_CACHE_DIR:-${TILLANDSIAS_PROJECT_CACHE:-/home/forge/.cache/tillandsias-project}/cargo/prebuilt-plan}/source-hash"
        src_hash="$(_forge_experts_source_hash "$crate_dir" "$project_dir")"
        if [ "$src_hash" != "unknown" ] && [ "$(cat "$cache_stamp" 2>/dev/null || true)" = "$src_hash" ]; then
            trace_lifecycle "experts" "checkout crate newer than image (${FORGE_EXPERTS_IMAGE_VERDICT}); cache volume holds its build — restoring before expert-serve"
            return 2
        fi
        trace_lifecycle "experts" "checkout crate newer than image (${FORGE_EXPERTS_IMAGE_VERDICT}); building in the background — expert-serve starts on ${img}"
        return 1
    fi
    if ! _forge_experts_probe_answer_surface "$img"; then
        trace_lifecycle "experts" "image binary ${img} lacks the answer surface; building in the background"
        return 1
    fi
    mkdir -p "$FORGE_EXPERTS_BIN_DIR" 2>/dev/null || true
    if ! install -m 0755 "$img" "$FORGE_EXPERTS_BIN_DIR/tillandsias-plan" 2>/dev/null; then
        trace_lifecycle "experts" "could not install ${img} -> ${FORGE_EXPERTS_BIN_DIR}; building in the background"
        return 1
    fi
    trace_lifecycle "experts" "ready (image): crates/tillandsias-plan ${FORGE_EXPERTS_IMAGE_VERDICT} — ${img} installed, no cargo"
    _forge_experts_set_state ready
    return 0
}

# start_forge_experts_async — publish `building` SYNCHRONOUSLY, then fork.
#
# Publishing before the fork removes the race where inject_startup_context
# (which runs later on the critical path) observes no state file at all and has
# to report something ambiguous. After this returns, the state file always
# exists and always carries a truthful token.
start_forge_experts_async() {
    if [ -z "${TILLANDSIAS_PROJECT:-}" ] && [ -z "${TILLANDSIAS_PROJECT_PATH:-}" ]; then
        # Non-project session: nothing was cloned, so there is nothing to build.
        # ORDER 2862-m7m2: the state is WRITTEN before every return, so the
        # experts line names this instead of an unexplained not-built.
        _forge_experts_set_state degraded no-project-cloned
        _generic_project_set_state degraded no-project-cloned
        return 0
    fi
    # ORDER 2862-m7m2: building is recorded FIRST, before the synchronous
    # steps below, so no later step can leave the state file unwritten.
    _forge_experts_set_state building
    _generic_project_set_state building
    # Order 919-vvyv (D2): the spec-index root decision must run HERE, in the
    # entrypoint shell, so the harness and every MCP server it spawns inherit
    # the same FORGE_SPEC_INDEX_ROOT the backgrounded builder writes to. An
    # export from the forked subshell below would reach nobody.
    _forge_spec_index_root_for_session || true
    # ORDER 969-nhh7: SYNCHRONOUS, and that is the point. The guards must exist
    # before the agent can make its first commit; installing them in the
    # background lane below would leave a race in which a fast agent commits
    # and pushes through a checkout that has no gate yet — which is the exact
    # condition being fixed. Cheap (a few file writes) and fail-soft.
    _fgh_project_dir=""
    [ -n "${TILLANDSIAS_PROJECT:-}" ] && _fgh_project_dir="/home/forge/src/${TILLANDSIAS_PROJECT}"
    [ -n "$_fgh_project_dir" ] || _fgh_project_dir="$PWD"
    install_project_guard_hooks "$_fgh_project_dir" || true
    unset _fgh_project_dir
    (
        discover_generic_project >>/tmp/forge-lifecycle.log 2>&1 || true
        # ORDER 2683-3q5h: the image's tillandsias-plan serves unless the
        # checkout's crate is newer than the commit the image was built from.
        # A newer crate builds in the BACKGROUND (the cold build was ~224 s on
        # the critical path to expert-serve); expert-serve starts on the
        # image binary meanwhile. SWAP-IN: the rebuilt binary lands in
        # $FORGE_EXPERTS_BIN_DIR (read per call by the MCP wrapper) and the
        # project cache volume; the running expert-serve keeps the image
        # binary until the next launch, which restores the cached build in
        # O(cp) before serving (forge_experts_use_image_binary rc 2).
        _fe_rc=0
        forge_experts_use_image_binary >>/tmp/forge-lifecycle.log 2>&1 || _fe_rc=$?
        case "$_fe_rc" in
            0) : ;;
            2) ensure_forge_experts >>/tmp/forge-lifecycle.log 2>&1 || true ;;
            *) ( ensure_forge_experts >>/tmp/forge-lifecycle.log 2>&1 || true ) & ;;
        esac
        # ORDER 965-hz3f: warm the tier's selected model BEFORE expert-serve
        # is reachable, so the first real question does not pay the VRAM load
        # inside a tier budget that was only ever a promise about inference
        # latency. Measured cold-vs-warm on an RTX A5000: 7b 23353ms -> 938ms,
        # 14b 9996ms -> 1474ms; both warm figures fit Quick's 3000ms, both
        # cold ones do not. Fail-soft — a cold model is slow, not broken.
        # ORDER 2552-lexl: Windows/macOS hosts serve Local Experts from host
        # Lemonade (relay URL); Linux keeps ollama. Resolved BEFORE the warm,
        # which is an ollama step and is skipped on the lemonade backend.
        if declare -F local_experts_backend_env >/dev/null; then
            local_experts_backend_env >>/tmp/forge-lifecycle.log 2>&1 || true
        fi
        # ORDER 2557-qemb: pick a downloaded embed model before anything
        # embeds; 2799-px3k: the host loads it, this only checks. Fail-soft;
        # no-op off lemonade.
        if declare -F lemonade_embed_prepare >/dev/null; then
            lemonade_embed_prepare >>/tmp/forge-lifecycle.log 2>&1 || true
        fi
        # ORDER 2749-mune: expert-serve takes its endpoint+model from the SAME
        # resolver as the capability line and the forge-plan MCP. Only a
        # resolved pair replaces what the backend step chose; a miss is logged
        # with its verdict and leaves that choice in place (fail-soft).
        if declare -F resolve_embed_pair >/dev/null; then
            _lc_idx=""
            declare -F _tillandsias_spec_index_paths >/dev/null && _lc_idx="$(_tillandsias_spec_index_paths | sed -n 2p)"
            resolve_embed_pair "$_lc_idx" >>/tmp/forge-lifecycle.log 2>&1 || true
            trace_lifecycle "embed-pair" "${TILLANDSIAS_EMBED_ENDPOINT_VERDICT:-none}"
            unset _lc_idx
        fi
        # The lemonade-backend skip lives inside warm_tier_model_fail_soft, so
        # the lane keeps its warm-before-serve order (test-warm-tier-model arm 6).
        warm_tier_model_fail_soft >>/tmp/forge-lifecycle.log 2>&1 || true
        # ORDER 920-pxg6: the grounded OpenAI-compatible endpoint the
        # local-experts OpenCode agent talks to. AFTER ensure_forge_experts,
        # so the capabilities probe sees the freshly installed binary, and
        # after the warm above so "ready" means ready to answer in-budget.
        start_expert_serve_fail_soft >>/tmp/forge-lifecycle.log 2>&1 || true
        # ORDER 919-vvyv (D2): LAST, because it can churn for a long time on
        # CPU (measured: ~2min GPU, ~60min CPU cold; 0.05s warm) and nothing
        # else in this lane depends on it. Needs the tillandsias-plan binary
        # ensure_forge_experts just installed.
        # ORDER 3073-254s: the HEAD before the build, so a commit made during a
        # long cold build is caught on the follower's first tick.
        _si_head="$(git -C "$(_forge_spec_index_project_dir)" rev-parse HEAD 2>/dev/null || true)"
        ensure_forge_spec_index >>/tmp/forge-lifecycle.log 2>&1 || true
        follow_forge_spec_index_head "$_si_head" >>/tmp/forge-lifecycle.log 2>&1 || true
    ) &
    return 0
}

# _forge_spec_index_root_for_session — order 919-vvyv (D2), SYNCHRONOUS.
#
# The launcher injects FORGE_SPEC_INDEX_ROOT=/opt/tillandsias/spec-index, the
# durable named volume, mounted READ-ONLY by design (801-a2by: the ephemeral
# tier structurally cannot corrupt the durable tier). That is the right
# authority whenever it already SERVES an index — but on a host that has never
# built one (the cold CPU-only forge 919-vvyv observed) it is an empty
# directory nothing in-forge can ever write, so spec_answer refuses forever
# and the refusal names a directory no build here could fill.
#
# So: keep the durable root when it serves a complete entry (or is genuinely
# writable); otherwise repoint the SESSION's root at the per-project cache —
# the sanctioned persistent surface for expensive derived artifacts (the same
# volume that carries the cargo cache), so the cold build is paid once per
# host, not once per container. Every reader resolves the root from this env
# per call (forge-plan.sh re-resolves on every spec_answer), so the moment the
# backgrounded builder publishes `current`, answers start serving.
#
# An operator-pinned FORGE_SPEC_INDEX_DIR is an EXACT serving directory and
# outranks the root in every reader; leave the whole decision alone then.
_forge_spec_index_root_for_session() {
    [ -z "${FORGE_SPEC_INDEX_DIR:-}" ] || return 0
    local root fp dir cache_root
    root="${FORGE_SPEC_INDEX_ROOT:-}"
    if [ -n "$root" ]; then
        fp="$(cat "$root/current" 2>/dev/null | tr -d '[:space:]')" || fp=""
        dir="$root${fp:+/$fp}"
        if [ -n "$fp" ] && [ -s "$dir/chunks.jsonl" ] && [ -s "$dir/vectors.jsonl" ]; then
            # The durable tier serves. If the corpus has since moved, the entry
            # is stale-but-announced (801-g9nn stamps each citation with the
            # entry's own commit); refreshing it is the HOST builder's job.
            return 0
        fi
        # A writable root can take the build where it stands (no launcher
        # injection, or a future rw mount).
        [ -w "$root" ] && return 0
    fi
    cache_root="${TILLANDSIAS_PROJECT_CACHE:-/home/forge/.cache/tillandsias-project}/spec-index"
    if ! mkdir -p "$cache_root" 2>/dev/null; then
        # Nowhere writable either — keep the env as it was; the ensure and
        # spec_answer both name the state in their own typed vocabulary.
        trace_lifecycle "spec-index" "root kept at ${root:-unset}: ${cache_root} is not creatable either"
        return 0
    fi
    export FORGE_SPEC_INDEX_ROOT="$cache_root"
    trace_lifecycle "spec-index" "root repointed to ${cache_root} (durable root ${root:-unset} is cold and read-only in-forge — 919-vvyv)"
    return 0
}

# ensure_forge_spec_index — order 919-vvyv (D2). Build/refresh the spec RAG
# index at forge launch, so a cold forge's spec_answer stops refusing for want
# of a producer nobody ran (the 552 class: the system knew what it needed and
# never provisioned it). FAIL-SOFT: always returns 0, never gates a launch —
# the same contract as ensure_forge_experts, which must run first (the ensure
# script resolves the tillandsias-plan binary that lane installs).
#
# The heavy machinery deliberately stays in the checkout's
# scripts/spec-index-ensure.sh (760-hzi4): the fingerprint short-circuit
# (0.05s warm), the mkdir build lock with dead-holder reclaim (one builder per
# root, a burst of launches starts one build not six), delta re-embed, atomic
# publish. This wrapper only decides whether to invoke it and records the
# verdict in the lifecycle log. NO new status grammar: the honest surfaces
# already exist — the capability line's spec_index=present|absent and
# embed_endpoint= fields (712-r5x8/760-hzi4) and spec_answer's typed refusal.
#
# REMAINING RUNG, deliberately not attempted here: shipping the index as a
# PRE-BUILT artifact. The cold build is still paid once per host (~60min on a
# CPU-only host, 919-vvyv measured 21799 chunks at ~6 vectors/s) — making it
# ~0 is a distribution design question (where does a trusted prebuilt index
# come from, keyed how), recorded on the packet as the open half.
ensure_forge_spec_index() {
    local project_dir ensure generic ep model deadline models rc verdict
    # Same resolution as _forge_spec_index_project_dir, written out because
    # fixtures cut this function alone (test-forge-spec-index-follows-head
    # arm 7 holds the two equal).
    project_dir=""
    if [ -n "${TILLANDSIAS_PROJECT:-}" ]; then
        project_dir="/home/forge/src/${TILLANDSIAS_PROJECT}"
    fi
    [ -n "$project_dir" ] || project_dir="$PWD"
    ensure="$project_dir/scripts/spec-index-ensure.sh"
    generic=""
    if [ ! -r "$ensure" ]; then
        # A project without its own producer gets the image's generic one
        # (forge-expert-corpus.sh): its checkout + the forge cheatsheet bundle.
        generic="${FORGE_EXPERT_CORPUS_SH:-/usr/local/lib/tillandsias/forge-expert-corpus.sh}"
        if [ ! -r "$generic" ]; then
            # A named skip, same rule as degraded(no-plan-crate): never leave
            # an agent guessing whether a build failed or was never applicable.
            echo "[spec-index] skipped (no-ensure-script): ${ensure} absent and no ${generic} — this project has no spec index producer"
            return 0
        fi
        # 3121-wbzz: old index copies go at every start, before the waits for
        # an endpoint below, which a forge without inference never leaves.
        bash "$generic" prune 2>>/tmp/forge-lifecycle.log || true
    fi
    # ORDER 1747-e9d6: the source-time probe races a cold inference service
    # (3 s ceiling, once). Re-probe here, bounded, before giving up: measured
    # on yolanda 2026-10-16, the endpoint answered in 29 ms ten minutes after
    # the launch probe had left it unset for the whole session. Called
    # directly, never in $(…): its export must reach this shell.
    if [ -z "${TILLANDSIAS_EMBED_ENDPOINT:-}" ] && declare -F resolve_embed_endpoint >/dev/null; then
        local reprobe_until
        reprobe_until=$(( $(date +%s 2>/dev/null || echo 0) + ${FORGE_EMBED_REPROBE_WAIT:-60} ))
        while :; do
            resolve_embed_endpoint >/dev/null 2>&1 && break
            [ "$(date +%s 2>/dev/null || echo 0)" -ge "$reprobe_until" ] && break
            sleep ${FORGE_EMBED_REPROBE_INTERVAL:-3}
        done
        echo "[spec-index] embed endpoint re-probed: ${TILLANDSIAS_EMBED_ENDPOINT_VERDICT:-none}"
    fi
    # ORDER 2691-th2s: never skipped for the forge's life. The Windows relay
    # forwarder can answer after the window above (doris 2026-12-08), so keep
    # re-probing in this background lane with capped backoff
    # (FORGE_EMBED_RETRY_INITIAL s doubling to FORGE_EMBED_RETRY_CAP s).
    # FORGE_EMBED_RETRY_MAX bounds the attempts for fixtures; unset is forever.
    if [ -z "${TILLANDSIAS_EMBED_ENDPOINT:-}" ] && declare -F resolve_embed_endpoint >/dev/null; then
        local retry_n=0 retry_wait="${FORGE_EMBED_RETRY_INITIAL:-30}"
        echo "[spec-index] waiting (no-embed-endpoint): ${TILLANDSIAS_EMBED_ENDPOINT_VERDICT:-no verdict}; retrying with backoff"
        while [ -z "${TILLANDSIAS_EMBED_ENDPOINT:-}" ]; do
            if [ -n "${FORGE_EMBED_RETRY_MAX:-}" ] && [ "$retry_n" -ge "$FORGE_EMBED_RETRY_MAX" ]; then break; fi
            retry_n=$((retry_n + 1))
            sleep "$retry_wait"
            resolve_embed_endpoint >/dev/null 2>&1 && break
            retry_wait=$((retry_wait * 2))
            [ "$retry_wait" -le "${FORGE_EMBED_RETRY_CAP:-300}" ] || retry_wait="${FORGE_EMBED_RETRY_CAP:-300}"
            [ "$retry_wait" -gt 0 ] || retry_wait=1
        done
        [ -n "${TILLANDSIAS_EMBED_ENDPOINT:-}" ] && echo "[spec-index] embed endpoint resolved after ${retry_n} retr(ies): ${TILLANDSIAS_EMBED_ENDPOINT_VERDICT:-}"
    fi
    ep="${TILLANDSIAS_EMBED_ENDPOINT:-}"
    if [ -z "$ep" ]; then
        echo "[spec-index] skipped (no-embed-endpoint): TILLANDSIAS_EMBED_ENDPOINT is unset (${TILLANDSIAS_EMBED_ENDPOINT_VERDICT:-no verdict}) — spec_answer keeps its typed refusal (712-r5x8)"
        return 0
    fi
    # A cold inference volume is still PULLING the embed model (the inference
    # entrypoint backgrounds that pull — 919-vvyv D1), so give it a bounded
    # window instead of failing the first launch's build on a 404. Bounded,
    # not forever: on timeout the ensure still runs so the failure is typed
    # by the producer, never silent here.
    # 2691-th2s: no hard default; an unset model is the producer's typed refusal.
    model="${TILLANDSIAS_EMBED_MODEL:-}"
    deadline=$(( $(date +%s 2>/dev/null || echo 0) + ${FORGE_SPEC_INDEX_MODEL_WAIT:-600} ))
    [ -n "$model" ] || deadline=0
    while :; do
        models="$(curl -fsS -m 3 "${ep%/}/models" 2>/dev/null)" || models=""
        case "$models" in
            *"$model"*) [ -n "$model" ] && break ;;
        esac
        if [ "$(date +%s 2>/dev/null || echo 0)" -ge "$deadline" ]; then
            echo "[spec-index] embed model ${model} not served at ${ep} after ${FORGE_SPEC_INDEX_MODEL_WAIT:-600}s — running the ensure anyway so the refusal is typed, not silent"
            break
        fi
        sleep 20
    done
    # ORDER 2810-m76n: the per-chunk embedding store lives on the per-project
    # cache volume (tillandsias-forge-cache-<project>, survives --rm), so the
    # next forge reuses every chunk this one finished, even if it is killed
    # mid-build. Keyed inside by embedder id + prefix + dims.
    export TILLANDSIAS_SPEC_INDEX_STORE="${TILLANDSIAS_SPEC_INDEX_STORE:-${TILLANDSIAS_PROJECT_CACHE:-/home/forge/.cache/tillandsias-project}/spec-index-store}"
    rc=0
    if [ -n "$generic" ]; then
        verdict="$(bash "$generic" build "$project_dir" 2>>/tmp/forge-lifecycle.log)" || rc=$?
    else
        verdict="$(bash "$ensure" 2>>/tmp/forge-lifecycle.log)" || rc=$?
    fi
    echo "[spec-index] ${verdict:-no-verdict} (rc=${rc}, root=${FORGE_SPEC_INDEX_ROOT:-unset})"
    return 0
}

# _forge_spec_index_project_dir — the checkout the spec index is built from:
# the launched project, else the shell's cwd. One definition for the build
# and the follower below. ensure_forge_spec_index spells the same rule out
# inline; test-forge-spec-index-follows-head arm 7 holds them equal.
_forge_spec_index_project_dir() {
    if [ -n "${TILLANDSIAS_PROJECT:-}" ]; then
        printf '%s\n' "/home/forge/src/${TILLANDSIAS_PROJECT}"
    else
        printf '%s\n' "$PWD"
    fi
}

# follow_forge_spec_index_head <head-before-the-first-build> — ORDER 3073-254s.
# The launch builds the index once, so every commit after it was invisible to
# experts_retrieve: lean-forge's index sat 4 to 10 commits behind HEAD all
# day (2026-12-23). The post-commit refresh hook cannot carry this: a project
# with its own core.hooksPath shadows it, and it exits at once without
# plan/index.yaml. So this lane re-runs the build whenever HEAD moves, however
# the commit was made. A re-run is cheap: the producers are content-addressed
# and reuse every vector already embedded.
#
# EVENTS, NOT A FAST POLL (operator ruling 2026-10-28: events over faster
# polls; non-real-time means minutes). inotifywait (inotify-tools, in the forge
# base) watches, none of them recursively: the git dir (HEAD), its logs/ (git
# appends logs/HEAD on every HEAD move, a branch switch included), the common
# dir (packed-refs) and the directory holding the current branch's ref (a
# work/x branch lives in refs/heads/work/). After an event it waits until FORGE_SPEC_INDEX_FOLLOW_DEBOUNCE
# seconds (default 10) pass with no other, then compares HEAD, so a burst of
# ref writes is one check and git's lock-file churn with no commit is none.
# With no inotifywait it checks HEAD every FORGE_SPEC_INDEX_FOLLOW_INTERVAL
# seconds (default 300). FAIL-SOFT, for the forge's life.
# FORGE_SPEC_INDEX_FOLLOW=0 turns it off; FORGE_SPEC_INDEX_FOLLOW_WATCHER names
# the watcher (a fixture seam); FORGE_SPEC_INDEX_FOLLOW_MAX bounds the waits.
follow_forge_spec_index_head() {
    local project_dir last head n=0 gd cd ref watcher name inw_pid beat
    local -a dirs=()
    if [ "${FORGE_SPEC_INDEX_FOLLOW:-1}" = 0 ]; then
        echo "[spec-index] follow off (FORGE_SPEC_INDEX_FOLLOW=0)"
        return 0
    fi
    project_dir="$(_forge_spec_index_project_dir)"
    last="${1:-}"
    [ -n "$last" ] || last="$(git -C "$project_dir" rev-parse HEAD 2>/dev/null)" || {
        echo "[spec-index] follow skipped (no-git): ${project_dir} is not a git checkout"
        return 0
    }
    _fsi_check() { # refresh when HEAD moved since the last build
        head="$(git -C "$project_dir" rev-parse HEAD 2>/dev/null)" || return 0
        [ "$head" = "$last" ] && return 0 # 3073-254s:compare
        echo "[spec-index] HEAD moved ${last:0:12} -> ${head:0:12}; refreshing"
        ensure_forge_spec_index || true
        last="$head"
    }
    # A commit made during the first build is caught before any wait.
    _fsi_check
    watcher="${FORGE_SPEC_INDEX_FOLLOW_WATCHER:-inotifywait}"
    gd="$(git -C "$project_dir" rev-parse --absolute-git-dir 2>/dev/null)" || gd=""
    cd="$(cd "$project_dir" 2>/dev/null && cd "$(git rev-parse --git-common-dir 2>/dev/null)" 2>/dev/null && pwd)" || cd=""
    ref="$(git -C "$project_dir" symbolic-ref -q HEAD 2>/dev/null)" || ref=""
    [ -d "$gd" ] && dirs+=("$gd")
    [ -d "$gd/logs" ] && dirs+=("$gd/logs")
    [ -n "$cd" ] && [ "$cd" != "$gd" ] && dirs+=("$cd")
    [ -n "$ref" ] && [ -d "$cd/$(dirname "$ref")" ] && dirs+=("$cd/$(dirname "$ref")")
    if command -v "$watcher" >/dev/null 2>&1 && [ "${#dirs[@]}" -gt 0 ]; then
        echo "[spec-index] following HEAD of ${project_dir} on events (debounce ${FORGE_SPEC_INDEX_FOLLOW_DEBOUNCE:-10}s)"
        exec 4< <("$watcher" -m -q -e close_write,moved_to,create,delete --format '%w%f' "${dirs[@]}" 2>/dev/null)
        inw_pid=$!
        beat="${FORGE_SPEC_INDEX_FOLLOW_BEAT:-300}"
        while :; do
            if [ -n "${FORGE_SPEC_INDEX_FOLLOW_MAX:-}" ] && [ "$n" -ge "$FORGE_SPEC_INDEX_FOLLOW_MAX" ]; then break; fi
            n=$((n + 1))
            if read -r -t "$beat" name <&4; then
                # Debounce: drain until the tree is quiet, then check once.
                while read -r -t "${FORGE_SPEC_INDEX_FOLLOW_DEBOUNCE:-10}" name <&4; do :; done
                _fsi_check
            elif (( $? <= 128 )); then
                echo "[spec-index] the watcher ended; checking every ${FORGE_SPEC_INDEX_FOLLOW_INTERVAL:-300}s instead"
                break
            fi
        done
        kill "$inw_pid" 2>/dev/null || true
        exec 4<&-
        if [ -n "${FORGE_SPEC_INDEX_FOLLOW_MAX:-}" ] && [ "$n" -ge "$FORGE_SPEC_INDEX_FOLLOW_MAX" ]; then return 0; fi
    else
        echo "[spec-index] following HEAD of ${project_dir} every ${FORGE_SPEC_INDEX_FOLLOW_INTERVAL:-300}s (no ${watcher})"
    fi
    while :; do
        if [ -n "${FORGE_SPEC_INDEX_FOLLOW_MAX:-}" ] && [ "$n" -ge "$FORGE_SPEC_INDEX_FOLLOW_MAX" ]; then break; fi
        n=$((n + 1))
        sleep "${FORGE_SPEC_INDEX_FOLLOW_INTERVAL:-300}"
        _fsi_check
    done
    return 0
}

# _tillandsias_select_warm_model — ORDER 965-hz3f. Pure selection: given the
# host's accel class and the models the endpoint actually reports, name the ONE
# model to warm. Echoes the model, or nothing when no candidate is present.
#
# Pure and argument-fed so the policy is testable without an endpoint, an
# accelerator, or a forge — the same reason format_seed_staleness exists on the
# Rust side. scripts/lua/test-warm-tier-model.lua exercises every branch.
#
# THE LADDER IS THE INFERENCE CONTAINER'S, NOT A SECOND ONE. images/inference/
# entrypoint.sh classifies by VRAM/RAM and pulls T2 (qwen2.5:7b) .. T5; this
# picks which of the ALREADY-PRESENT models the expert lane will actually use,
# so it can only ever narrow that set. Re-deriving a tier here would be the
# 704-zcgi shape — two probes for one fact, drifting apart.
_tillandsias_select_warm_model() {
    _wm_class="${1:-cpu-only}"
    _wm_available="${2:-}"
    # GPU lanes get the model that satisfies the citation contract; the CPU
    # floor gets the small default it can actually serve inside a tier budget.
    # 14b-over-7b is the measured floor on ONE regime (macuahuitl RTX A5000,
    # 2026-09-02: through the full pipeline 7b echoed 0 retrieved keys and 14b
    # echoed 3 with a correct Sources line) and is deliberately NOT written as
    # a fleet rule here — it is a preference order over what is present, so a
    # host with only 7b still warms 7b. yoga's ROCm replication (824-6qxh) is
    # what would make it a rule.
    #
    # CPU FLOOR IS 0.5b FIRST, AND NEVER 7b. The selected model is now also the
    # model expert-serve SYNTHESISES with (see the export in
    # warm_tier_model_fail_soft), so this order is a serving decision, not just
    # a warm-up one. 0.5b is the inference image's baked default (always
    # present), the pipeline's own default, lib-dev-env.sh's CPU tier, and the
    # model 927-2q4w measured inside the Quick budget on the CPU floor
    # (927-2885ms, lenovinha). The earlier order (3b, 7b, 0.5b) picked 7b on a
    # 16GB-RAM CPU host whose inference container background-pulls T2 — a
    # multi-GB model the floor cannot serve inside any tier budget.
    case "$_wm_class" in
        workstation-gpu|hybrid-gpu-npu) _wm_order="qwen2.5:14b qwen2.5:7b qwen2.5:3b" ;;
        *)                              _wm_order="qwen2.5:0.5b qwen2.5:3b" ;;
    esac
    for _wm_cand in $_wm_order; do
        case ",${_wm_available}," in
            *",${_wm_cand},"*) printf '%s\n' "$_wm_cand"; return 0 ;;
        esac
    done
    return 1
}

# warm_tier_model_fail_soft — ORDER 965-hz3f (coordinator decision, from the
# 2026-09-02 forge measurement on 927-2q4w).
#
# WHY THIS EXISTS. A tier budget is a promise about INFERENCE latency, and it
# was being charged for a VRAM MODEL LOAD as well. Measured on macuahuitl's
# RTX A5000: the same model, same prompt, cold vs warm — qwen2.5:7b 23353ms
# then 938ms; qwen2.5:14b 9996ms then 1474ms. Both WARM figures sit inside the
# Quick tier's 3000ms; both COLD figures blow through it. So the first query
# against any fresh endpoint times out and every later one fits, which
# presents as "this model is too slow for the budget" and is really "nobody
# warmed the model".
#
# That misreading had already been drawn once: darwin's 10-24s measurements
# (2026-08-29) were read as a model-size floor conflicting with the tier
# budget, and the remedy proposed was to raise the budget. The budget is NOT
# raised here, deliberately — raising it would hide the load behind a longer
# promise instead of removing it from the promise, and a budget the user waits
# out is not a budget. TILLANDSIAS_SYNTH_BUDGET_MS stays as the operator
# escape hatch for genuinely slow lanes.
#
# LOAD IS REPORTED ON ITS OWN LINE, never folded into a tier verdict, so
# "loading" and "slow" stay distinguishable in the startup context.
#
# FAIL-SOFT on every rung, like every other lifecycle step here: no endpoint,
# no candidate model, a failed request, or a missing curl each write a state
# and return 0. A cold model is slow, not broken.
warm_tier_model_fail_soft() {
    # ORDER 2552-lexl: the warm is an ollama step; Windows/macOS hosts serve
    # Local Experts from host Lemonade, so there is nothing to warm.
    if [ "${TILLANDSIAS_LOCAL_EXPERTS_BACKEND:-}" = lemonade ]; then
        trace_lifecycle "warm" "skipped (lemonade-backend): Local Experts use host Lemonade (2552-lexl)"
        return 0
    fi
    local ep model accel_class available started elapsed state_dir
    state_dir="${FORGE_EXPERTS_STATE_DIR:-/dev/shm/tillandsias-experts}"
    mkdir -p "$state_dir" 2>/dev/null || true
    _warm_state() { printf '%s\n' "$1" >"$state_dir/model-warm" 2>/dev/null || true; }
    # Milliseconds since the epoch. GNU date has %N; BSD date prints a literal
    # N, which made the arithmetic below abort under set -e (darwin gate). Fall
    # back to whole seconds rather than a non-number.
    _warm_ms() {
        local t
        t="$(date +%s%3N 2>/dev/null)" || t=""
        case "$t" in '' | *[!0-9]*) t="$(( $(date +%s) * 1000 ))" ;; esac
        printf '%s' "$t"
    }

    ep="${TILLANDSIAS_INFERENCE_ENDPOINT:-http://inference:11434}"
    ep="${ep%/}"
    case "$ep" in */v1) ep="${ep%/v1}" ;; esac
    if ! command -v curl >/dev/null 2>&1; then
        _warm_state "model_warm=- warm_state=skipped warm_reason=no-curl load_ms=-"
        return 0
    fi

    available="$(curl -fsS -m 5 "$ep/api/tags" 2>/dev/null \
        | tr ',' '\n' | sed -n 's/.*"name":"\([^"]*\)".*/\1/p' | paste -sd, - 2>/dev/null)"
    if [ -z "$available" ]; then
        _warm_state "model_warm=- warm_state=skipped warm_reason=endpoint-unreachable load_ms=-"
        echo "[warm] inference endpoint $ep did not list models — nothing to warm (non-fatal)"
        return 0
    fi

    # An explicit operator model always wins, and is warmed even if the
    # preference order would not have picked it.
    if [ -n "${TILLANDSIAS_INFERENCE_MODEL:-}" ]; then
        model="$TILLANDSIAS_INFERENCE_MODEL"
    else
        accel_class="$(printf '%s\n' "${TILLANDSIAS_ACCEL_ENVELOPE:-}" \
            | sed -n 's/.*accel_class=\([a-z-]*\).*/\1/p')"
        model="$(_tillandsias_select_warm_model "${accel_class:-cpu-only}" "$available")" || model=""
    fi
    if [ -z "$model" ]; then
        _warm_state "model_warm=- warm_state=skipped warm_reason=no-candidate-present load_ms=-"
        echo "[warm] no tier-model candidate among: $available (non-fatal)"
        return 0
    fi

    # HAND THE SELECTION TO THE SERVER THAT USES IT. expert-serve, started next
    # in this same lane, synthesises with TILLANDSIAS_INFERENCE_MODEL and falls
    # back to qwen2.5:0.5b when it is unset — and nothing in the lane set it.
    # So a GPU forge warmed 14b and then answered every query with a cold 0.5b:
    # the warm never reached the consumer. Exported (not a subshell) so
    # start_expert_serve_fail_soft inherits it; an operator value was already
    # taken as `model` above, so this never overrides one.
    export TILLANDSIAS_INFERENCE_MODEL="$model"

    # ONE minimal completion. The point is the VRAM load, not the answer, so
    # ask for as few tokens as the server will emit.
    started="$(_warm_ms)"
    if curl -fsS -m 300 -o /dev/null \
        -H 'Content-Type: application/json' \
        -d "{\"model\":\"$model\",\"max_tokens\":1,\"messages\":[{\"role\":\"user\",\"content\":\"warm\"}]}" \
        "$ep/v1/chat/completions" 2>/dev/null; then
        elapsed="$(( $(_warm_ms) - started ))"
        _warm_state "model_warm=$model warm_state=warm warm_reason=- load_ms=$elapsed"
        echo "[warm] $model loaded in ${elapsed}ms — tier budgets now measure inference, not model load (965-hz3f)"
    else
        elapsed="$(( $(_warm_ms) - started ))"
        _warm_state "model_warm=$model warm_state=failed warm_reason=request-failed load_ms=$elapsed"
        echo "[warm] warming $model failed after ${elapsed}ms (non-fatal; first real query pays the load)" >&2
    fi
    return 0
}

# start_expert_serve_fail_soft — ORDER 920-pxg6. Launch the grounded
# `expert-serve` loopback endpoint beside the MCP servers. FAIL-SOFT on every
# rung: a missing binary, a pre-920-pxg6 binary (no `expert-serve` token in
# its capabilities manifest — the relaunch-skew shape order 569 names), or an
# already-bound port each log one line to the lane log and return 0. Launch
# is NEVER blocked on this.
start_expert_serve_fail_soft() {
    local bin port caps project_dir
    bin="$FORGE_EXPERTS_BIN_DIR/tillandsias-plan"
    port="${TILLANDSIAS_EXPERT_SERVE_PORT:-11436}"
    project_dir=""
    if [ -n "${TILLANDSIAS_PROJECT:-}" ]; then
        project_dir="/home/forge/src/${TILLANDSIAS_PROJECT}"
    fi
    [ -n "$project_dir" ] || project_dir="$PWD"

    # A project with no crates/tillandsias-plan builds no binary of its own;
    # the image's copy (/usr/local/bin, 1788-qlwq) carries expert-serve too.
    [ -x "$bin" ] || bin="${FORGE_IMAGE_PLAN_BIN:-/usr/local/bin/tillandsias-plan}"
    if [ ! -x "$bin" ]; then
        trace_lifecycle "expert-serve" "skipped (no-binary): ${FORGE_EXPERTS_BIN_DIR}/tillandsias-plan is not installed and the image ships none"
        refuse_no_plan_binary start_expert_serve_fail_soft "no ${FORGE_EXPERTS_BIN_DIR}/tillandsias-plan and no ${FORGE_IMAGE_PLAN_BIN:-/usr/local/bin/tillandsias-plan}; expert-serve not started"
        return 0
    fi
    # Without its own spec-index producer the project is served from the
    # generic corpus root (checkout links + the forge cheatsheet bundle), the
    # root forge-expert-corpus.sh chunks, so citations validate against it.
    if [ ! -r "$project_dir/scripts/spec-index-ensure.sh" ]; then
        local corpus_sh corpus_root
        corpus_sh="${FORGE_EXPERT_CORPUS_SH:-/usr/local/lib/tillandsias/forge-expert-corpus.sh}"
        if [ -r "$corpus_sh" ]; then
            corpus_root="$(bash "$corpus_sh" root "$project_dir" 2>/dev/null)" || true
            corpus_root="${corpus_root##*$'\n'}"  # last line (2738-x9yj: tail -n 1 before)
            [ -d "$corpus_root" ] && project_dir="$corpus_root"
        fi
    fi
    # Capability probe, not a version guess: a binary without the token
    # predates the subcommand and would die on an unknown arm (order 569's
    # skew line already tells the agent a relaunch delivers it).
    caps="$("$bin" capabilities 2>/dev/null || true)"
    case "$caps" in
        *expert-serve*) : ;;
        *)
            trace_lifecycle "expert-serve" "skipped (stale-binary): installed tillandsias-plan predates expert-serve — relaunch after the async build lands"
            return 0
            ;;
    esac
    # Something already on the port (an earlier lane, a manual server) is a
    # working endpoint, not an error.
    if (exec 3<>"/dev/tcp/localhost/${port}") 2>/dev/null; then
        # fd 3 lived only in the probe subshell; nothing leaks here.
        trace_lifecycle "expert-serve" "skipped (already-listening): localhost:${port} is already served"
        return 0
    fi
    # The server's lifetime is stdin EOF (deliberate: `</dev/null` keeps the
    # capability-sweep litmus fast), so the lane holds its stdin open with a
    # silent pipe that dies with the container. The embed endpoint is resolved
    # ONCE, at source time, by the probed derivation block above (964-fwvh):
    # explicit operator value, else OLLAMA_HOST, else the enclave inference
    # service — and only if it actually answered. Inheriting that decision is
    # the point; re-deriving here from OLLAMA_HOST alone is what left this
    # server serving `unsupported: no embedding endpoint` on a forge whose
    # inference container was up the whole time. With nothing resolved the
    # variable stays empty and the server refuses typed per request — same
    # discipline as spec_answer.
    TILLANDSIAS_EMBED_ENDPOINT="${TILLANDSIAS_EMBED_ENDPOINT:-}" \
        nohup bash -c "tail -f /dev/null | '$bin' expert-serve --port '$port' --root '$project_dir'" \
        >>/tmp/forge-lifecycle.log 2>&1 &
    trace_lifecycle "expert-serve" "starting: ${bin} expert-serve on localhost:${port} (root ${project_dir}, pid $!)"
    return 0
}

# ensure_forge_experts — build + install the plan expert. FAIL-SOFT: always
# returns 0, always leaves a named state behind. Intended to be backgrounded.
ensure_forge_experts() {
    local project_dir crate_dir bin_dst stamp src_hash short_hash target_dir built
    local cache_dir cache_bin cache_stamp _cache_tmp
    local started rc=0 elapsed=0
    started="$(date +%s 2>/dev/null || echo 0)"

    project_dir=""
    if [ -n "${TILLANDSIAS_PROJECT:-}" ]; then
        project_dir="/home/forge/src/${TILLANDSIAS_PROJECT}"
    fi
    [ -n "$project_dir" ] || project_dir="$PWD"

    if [ ! -d "$project_dir" ]; then
        trace_lifecycle "experts" "degraded (no-checkout): ${project_dir} is not a directory"
        _forge_experts_set_state degraded no-checkout
        return 0
    fi

    crate_dir="$project_dir/crates/tillandsias-plan"
    if [ ! -f "$crate_dir/Cargo.toml" ]; then
        # NOT an error. Forges run on arbitrary projects and most have no plan
        # crate: there is nothing to build, and the image's binary is the expert,
        # so the state is a plain ready (3073-dxh5, operator 2026-12-24). Only
        # when that binary is missing or cannot answer is the state degraded,
        # named so a reader never has to guess whether a build failed.
        local img="${FORGE_IMAGE_PLAN_BIN:-/usr/local/bin/tillandsias-plan}"
        if _forge_experts_probe_answer_surface "$img"; then
            trace_lifecycle "experts" "ready (image): this project has no crates/tillandsias-plan — ${img} serves it, nothing to build"
            _forge_experts_set_state ready
            return 0
        fi
        trace_lifecycle "experts" "degraded (no-plan-crate): ${crate_dir}/Cargo.toml absent and ${img} cannot serve — this project has no plan expert"
        _forge_experts_set_state degraded no-plan-crate
        return 0
    fi

    bin_dst="$FORGE_EXPERTS_BIN_DIR/tillandsias-plan"
    stamp="$FORGE_EXPERTS_STATE_DIR/plan-source-hash"
    src_hash="$(_forge_experts_source_hash "$crate_dir" "$project_dir")"
    short_hash="${src_hash:0:12}"

    # Idempotency fast path: same sources + an installed binary => already
    # converged. A relaunched or rebuilt forge lands here.
    if [ "$src_hash" != "unknown" ] && [ -x "$bin_dst" ] && [ -r "$stamp" ] \
        && [ "$(cat "$stamp" 2>/dev/null || true)" = "$src_hash" ]; then
        trace_lifecycle "experts" "ready (cached): ${bin_dst} already matches source ${short_hash}"
        _forge_experts_set_state ready
        return 0
    fi

    # Order 781-6gys: persistent-artifact warm path. The tmpfs stamp and the
    # installed binary die with the container, so before this branch EVERY
    # lane re-entered cargo — fresh-clone mtimes dirty the crate fingerprints
    # and a concurrent agent build holds the shared target-dir lock, so on a
    # cold or contended cache the build alone outlives the 600s smoke cap
    # (FORGE_EXIT=124 twice on windows, 2026-08-16). The compiled binary is a
    # BUILD ARTIFACT under the research's §7.3 carve-out, so it lives INSIDE
    # the cargo build-cache subtree of the per-project volume ($CARGO_HOME is
    # $PROJECT_CACHE/cargo) — deliberately: the ephemerality proofs
    # (litmus:forge-experts-teardown-ephemeral) prune `-name cargo` from
    # their persistent-surface scans, so placing the artifact THERE keeps the
    # carve-out exactly as narrow as the scans encode it. The serving surface
    # stays ephemeral: the artifact is always COPIED OUT into $HOME/.local/bin
    # and the MCP wrapper never probes the volume. Keyed on the SAME source
    # hash as the build (a build-cache key, same family as a cargo
    # fingerprint — never knowledge); the EXEC PROBE — not the stamp — is the
    # install gate, so image/toolchain drift that breaks the cached binary
    # falls through to a fresh build instead of installing a dud.
    # Destroy-safe: deleting the volume costs the next lane one build.
    cache_dir="${FORGE_EXPERTS_CACHE_DIR:-${TILLANDSIAS_PROJECT_CACHE:-/home/forge/.cache/tillandsias-project}/cargo/prebuilt-plan}"
    cache_bin="$cache_dir/tillandsias-plan"
    cache_stamp="$cache_dir/source-hash"
    if [ "$src_hash" != "unknown" ] && [ -x "$cache_bin" ] && [ -r "$cache_stamp" ] \
        && [ "$(cat "$cache_stamp" 2>/dev/null || true)" = "$src_hash" ] \
        && _forge_experts_probe_answer_surface "$cache_bin"; then
        mkdir -p "$FORGE_EXPERTS_BIN_DIR" 2>/dev/null || true
        if install -m 0755 "$cache_bin" "$bin_dst" 2>/dev/null; then
            printf '%s\n' "$src_hash" > "$stamp" 2>/dev/null || true
            trace_lifecycle "experts" "ready (cache-volume): restored ${bin_dst} from ${cache_bin} (src=${short_hash}) — no cargo"
            _forge_experts_set_state ready
            return 0
        fi
        trace_lifecycle "experts" "cache-volume restore could not install ${cache_bin} -> ${bin_dst}; falling through to build"
    fi

    # Order 2764-kezp: no startup compile on a small guest. On a 4 GiB macOS
    # guest one rustc of this crate reached 1.6 GB resident plus 0.5 GB swapped
    # and the kernel killed the whole forge container (2026-12-25), so a job
    # limit does not help. expert-serve is already on the image's binary; an
    # unreadable MemTotal builds as before.
    local mem_mb min_mb
    min_mb="${FORGE_EXPERTS_BUILD_MIN_MEM_MB:-6000}"
    mem_mb="$(awk '/^MemTotal:/{print int($2/1024)}' "${FORGE_EXPERTS_MEMINFO:-/proc/meminfo}" 2>/dev/null)" || mem_mb=""
    if [ -n "$mem_mb" ] && [ "$mem_mb" -lt "$min_mb" ]; then
        trace_lifecycle "experts" "degraded (low-memory): ${mem_mb} MB is under the ${min_mb} MB a tillandsias-plan build needs; staying on the image's binary (FORGE_EXPERTS_BUILD_MIN_MEM_MB=0 builds anyway)"
        _forge_experts_set_state degraded low-memory
        return 0
    fi

    if ! command -v cargo >/dev/null 2>&1; then
        trace_lifecycle "experts" "degraded (no-cargo): cargo is not on PATH"
        _forge_experts_set_state degraded no-cargo
        return 0
    fi

    target_dir="${CARGO_TARGET_DIR:-$project_dir/target}"
    trace_lifecycle "experts" "building tillandsias-plan (src=${short_hash}, target=${target_dir}) — crates.io flows through the enclave proxy"

    # Bounded: a cargo target-dir lock held by a concurrent agent build must not
    # leave the state pinned at `building` forever.
    if command -v timeout >/dev/null 2>&1; then
        ( cd "$project_dir" && timeout "${FORGE_EXPERTS_BUILD_TIMEOUT:-600}" \
            cargo build --release -p tillandsias-plan ) || rc=$?
    else
        ( cd "$project_dir" && cargo build --release -p tillandsias-plan ) || rc=$?
    fi

    if [ "$rc" -eq 124 ]; then
        trace_lifecycle "experts" "degraded (build-timeout): cargo build exceeded ${FORGE_EXPERTS_BUILD_TIMEOUT:-600}s"
        _forge_experts_set_state degraded build-timeout
        return 0
    fi
    if [ "$rc" -ne 0 ]; then
        trace_lifecycle "experts" "degraded (build-failed): cargo build -p tillandsias-plan exited ${rc}"
        _forge_experts_set_state degraded build-failed
        return 0
    fi

    built="$target_dir/release/tillandsias-plan"
    if [ ! -x "$built" ]; then
        trace_lifecycle "experts" "degraded (binary-missing): cargo succeeded but ${built} is absent"
        _forge_experts_set_state degraded binary-missing
        return 0
    fi

    mkdir -p "$FORGE_EXPERTS_BIN_DIR" 2>/dev/null || true
    if ! install -m 0755 "$built" "$bin_dst" 2>/dev/null; then
        trace_lifecycle "experts" "degraded (install-failed): could not install ${built} -> ${bin_dst}"
        _forge_experts_set_state degraded install-failed
        return 0
    fi
    printf '%s\n' "$src_hash" > "$stamp" 2>/dev/null || true

    # Order 531. Installing cleanly is NOT the same as being able to answer. A
    # binary built from a pre-expert base (no src/answer.rs) installs and reports
    # `ready` truthfully while every plan_answer returns confidence=unsupported —
    # the milestone-blocking condition. Probe the compiled surface before
    # claiming ready: if the freshly-installed binary lacks the `answer`
    # subcommand (or predates the order-569 `capabilities` probe entirely), the
    # checkout that built it predates the expert crate. Report an honest
    # `degraded (stale-source)` — distinguishable from an engine failure — rather
    # than a truthful-but-useless `ready`. Fail-soft like every other arm.
    if ! _forge_experts_probe_answer_surface "$bin_dst"; then
        trace_lifecycle "experts" "degraded (stale-source): built binary lacks the \`answer\` subcommand — checkout predates the expert crate (order 531)"
        _forge_experts_set_state degraded stale-source
        return 0
    fi

    # Order 781-6gys: publish the PROBED artifact + stamp into the persistent
    # cache so the next lane restores in O(cp) instead of re-entering cargo.
    # mktemp-then-rename keeps a concurrent lane from ever reading a torn
    # binary (rename is atomic within the volume), and two lanes racing here
    # write identical bytes for identical sources, so the race is idempotent.
    # Best-effort on every step: a full or read-only volume degrades the warm
    # path, never the session. Placed AFTER the answer-surface probe so a
    # stale-source binary is never published for other lanes to restore.
    if mkdir -p "$cache_dir" 2>/dev/null; then
        _cache_tmp="$(mktemp "$cache_dir/.tillandsias-plan.XXXXXX" 2>/dev/null || true)"
        if [ -n "$_cache_tmp" ] \
            && install -m 0755 "$bin_dst" "$_cache_tmp" 2>/dev/null \
            && mv -f "$_cache_tmp" "$cache_bin" 2>/dev/null; then
            { printf '%s\n' "$src_hash" > "$cache_stamp.tmp.$$" \
                && mv -f "$cache_stamp.tmp.$$" "$cache_stamp"; } 2>/dev/null || true
            trace_lifecycle "experts" "cached artifact to ${cache_bin} (src=${short_hash}) for warm lanes"
        else
            rm -f "$_cache_tmp" 2>/dev/null || true
        fi
    fi

    elapsed=$(( $(date +%s 2>/dev/null || echo 0) - started ))
    [ "$elapsed" -ge 0 ] || elapsed=0
    trace_lifecycle "experts" "ready: installed ${bin_dst} (src=${short_hash}) in ${elapsed}s"
    _forge_experts_set_state ready
    return 0
}

# ── Cache directory structure and staleness rules ─────────────────
# @trace spec:forge-cache-dual, spec:forge-staleness, spec:forge-shell-tools
# @cheatsheet runtime/forge-paths-ephemeral-vs-persistent.md
#
# Forge containers use four distinct path categories. Each has a defined
# staleness policy and isolation guarantee:
#
# 1. SHARED CACHE (RO): /nix/store/
#    - Built into image at build time via Nix (reproducible, content-addressed)
#    - Read-only bind-mount from host nix store
#    - Populated only by nix-managed processes (single entry point)
#    - NEVER stale: versioned by image tag, updated only at image rebuild
#    - Isolation: N/A (all projects share the same nix store)
#
# 2. PER-PROJECT CACHE (RW): /home/forge/.cache/tillandsias-project/
#    - Bind-mount from host at ~/.cache/tillandsias/<project>/
#    - Populated by package managers (cargo, go, npm, maven, gradle, etc.)
#    - Expensive artifacts cached across container restarts within same project
#    - STALENESS RULE: compare ~/.cache/tillandsias/<project>/VERSION vs running image tag
#      If versions differ, cache is stale; recommend cache clear and rebuild
#    - Isolation: per-project only; project A cannot read project B's cache
#
# 3. PROJECT WORKSPACE: /home/forge/src/<project>/
#    - User's git repo (bind-mount from host working tree)
#    - SOURCE CODE ONLY — no build artifacts
#    - User-managed; tray never touches this directory
#    - Persistence: committed to git; survives container stop
#
# 4. EPHEMERAL: /tmp, /run/user/1000, and unmounted home dirs
#    - Kernel-enforced size caps: /tmp=256MB, /run/user/1000=64MB
#    - Container's overlayfs upper-dir for other writes (unbounded, backed by host disk)
#    - Lost on container stop (by design)
#    - Non-persistent: working space only
#
# The cache staleness check happens at container launch. Per the spec,
# stale caches are flagged but do NOT block attachment (user can clear manually
# or rebuild to refresh). The VERSION marker is placed by the tray at initial
# attach and compared on subsequent attaches.
#
# @trace spec:forge-cache-dual
export TILLANDSIAS_SHARED_CACHE="/nix/store"
PROJECT_CACHE="/home/forge/.cache/tillandsias-project"
export TILLANDSIAS_PROJECT_CACHE="$PROJECT_CACHE"
export TILLANDSIAS_WORKSPACE="/home/forge/src"
export TILLANDSIAS_EPHEMERAL="/tmp"

# Helper: check if per-project cache is stale relative to the running image.
# Usage: cache_is_stale <project_name> <image_version>
# Returns 0 (true) if stale, 1 (false) if fresh.
# @trace spec:forge-staleness
cache_is_stale() {
    local project="$1" image_version="$2"
    [ -z "$project" ] || [ -z "$image_version" ] && return 1

    local cache_version_file="$HOME/.cache/tillandsias/${project}/VERSION"
    if [ ! -f "$cache_version_file" ]; then
        # Cache version file does not exist — cache is stale.
        return 0
    fi

    local cache_version
    { cache_version="$(<"$cache_version_file")"; } 2>/dev/null || cache_version=""
    [ -z "$cache_version" ] && return 0

    # Compare versions. If they differ, cache is stale.
    [ "$cache_version" != "$image_version" ]
}

# Helper: record the image version in the per-project cache directory.
# Called once at first attach to establish the staleness baseline.
# Usage: record_cache_version <project_name> <image_version>
# @trace spec:forge-staleness
record_cache_version() {
    local project="$1" image_version="$2"
    [ -z "$project" ] || [ -z "$image_version" ] && return 1

    local cache_dir="$HOME/.cache/tillandsias/${project}"
    mkdir -p "$cache_dir" 2>/dev/null || return 1

    echo "$image_version" > "$cache_dir/VERSION" 2>/dev/null || return 1
    trace_lifecycle "cache" "recorded version ${image_version} for project ${project}"
    return 0
}

# @tombstone superseded:forge-cache-architecture — kept for three releases
# (until 0.1.169.232). Old paths pointed at $CACHE/<lang>/ which was the
# cheatsheets-cache mount, NOT bind-mounted to the host. Every container
# restart re-downloaded everything for every language. Verified pre-fix
# in the planner's PLAN-from-java-audits.md cache discipline audit.
#
# OLD (removed in this change):
# export NPM_CONFIG_PREFIX="$CACHE/npm-global"
# export CARGO_HOME="$CACHE/cargo"
# export GOPATH="$CACHE/go"
# export PIP_USER=1
# export PYTHONUSERBASE="$CACHE/pip"

# Cargo
export CARGO_HOME="$PROJECT_CACHE/cargo"
export CARGO_TARGET_DIR="$PROJECT_CACHE/cargo/target"

# Go
export GOPATH="$PROJECT_CACHE/go"
export GOMODCACHE="$PROJECT_CACHE/go/pkg/mod"

# Maven (note: MAVEN_OPTS is the standard knob; -Dmaven.repo.local is the property name)
export MAVEN_OPTS="-Dmaven.repo.local=$PROJECT_CACHE/maven ${MAVEN_OPTS:-}"

# Gradle
export GRADLE_USER_HOME="$PROJECT_CACHE/gradle"

# Flutter / Dart pub cache (overrides the image-baked /opt/flutter/.pub-cache
# which is read-only image-state for shared Flutter SDK files; per-project
# packages flow through here instead)
export PUB_CACHE="$PROJECT_CACHE/pub"

# npm — note the unusual env var name (npm uses lowercase with underscores)
export npm_config_cache="$PROJECT_CACHE/npm"
export NPM_CONFIG_PREFIX="$PROJECT_CACHE/npm/global"

# Yarn (classic and berry both honor this)
export YARN_CACHE_FOLDER="$PROJECT_CACHE/yarn"

# Playwright browsers (order 1726-3mn6): ~681 MB per chromium install, so on
# the persistent cache volume, downloaded once per project, never into the
# RAM checkout or $HOME.
export PLAYWRIGHT_BROWSERS_PATH="$PROJECT_CACHE/ms-playwright"

# pnpm
export PNPM_HOME="$PROJECT_CACHE/pnpm"

# uv (Astral's pip replacement)
export UV_CACHE_DIR="$PROJECT_CACHE/uv"
# Order 2007-uvtl: uv-managed Pythons live on the persistent project cache too.
# A venv's bin/python is a symlink into the install dir; under the default
# ($HOME/.local/share/uv/python, container state) every forge replacement left
# the venvs in $PROJECT_CACHE/venvs pointing at nothing. Interpreters hold no
# secrets, so this dir is safe to keep (2010-r3y5 allowlist).
export UV_PYTHON_INSTALL_DIR="$PROJECT_CACHE/uv-python"

# pip (per-project; pipx tools live in /opt/pipx, image-state)
export PIP_CACHE_DIR="$PROJECT_CACHE/pip"

# Order 1729-kg5q: build scratch goes to the cache volume (disk), not the
# 256M /tmp tmpfs; measured 2026-10-15, TMPDIR was unset in the agent shell.
# /tmp itself stays for the small sockets and files that expect it.
export TMPDIR="$PROJECT_CACHE/tmp"
mkdir -p "$TMPDIR" 2>/dev/null || true

# PATH augmentation for per-project binaries, user home binaries, and system-wide toolchains
export RUSTUP_HOME="/usr/local/rustup"
export DART_ROOT="/opt/dart-sdk"
export FLUTTER_ROOT="/opt/flutter"
export TILLANDSIAS_CHEATSHEETS="/opt/cheatsheets"
export PATH="$NPM_CONFIG_PREFIX/bin:$CARGO_HOME/bin:$GOPATH/bin:$PNPM_HOME:$HOME/.cargo/bin:$HOME/go/bin:/usr/local/cargo/bin:$PROJECT_CACHE/dart/dart-sdk/bin:$PATH"


# ── FIRST_RUN prebuilt dev-tool install (arch-aware) ────────────
# @trace plan/issues/macos-forge-base-build-arch-and-fragility-2026-07-05.md (order 188)
# @trace plan/issues/forge-firstrun-tool-migration-2026-07-04.md (order 180)
#
# Moves the prebuilt cargo dev-tools OUT of container CREATION (the fragile
# hardcoded curl/tar chain in Containerfile.base that (a) baked non-executable
# x86_64 binaries on the aarch64 macOS guest and (b) hung `podman build` / VM
# setup on any stalled fetch) INTO an idempotent, fail-soft, timeout-guarded
# FIRST_RUN install into the persistent CARGO_HOME (order 179 named volume).
# Policy: prebuilt release-asset CDN URLs only — NO GitHub API, NO cargo install
# (source compile), NO cargo binstall (rate-limited API). See
# cheatsheets/build/nix-ci-incremental-release.md.

# Map the running machine arch to the release-asset arch token. Empty = unsupported.
_forge_uname_arch() {
    case "$(uname -m)" in
        x86_64 | amd64) echo "x86_64" ;;
        aarch64 | arm64) echo "aarch64" ;;
        *) echo "" ;;
    esac
}

# install_prebuilt <check_bin> <url>
# Idempotent (skip if $CARGO_HOME/bin/<check_bin> already executable), fail-soft
# (a fetch/extract miss is logged and RETRIED next launch — never fatal), and
# timeout-guarded (--max-time so a stalled fetch can NEVER hang the launch the way
# the CREATION-time chain hung the build). Extracts the archive's binaries into
# $CARGO_HOME/bin. The caller has already substituted the arch into <url>.
install_prebuilt() {
    local check_bin="$1" url="$2"
    local bindir="${CARGO_HOME:-/usr/local/cargo}/bin"
    [ -x "$bindir/$check_bin" ] && return 0
    mkdir -p "$bindir" 2>/dev/null || true
    # Multiple forge lanes for the same project share CARGO_HOME. Keep the
    # executable fast-path above first (a warm launch performs zero network
    # work), then serialize the cold miss per tool so concurrent lane starts
    # cannot fetch the same release asset repeatedly.
    local lock_root="${PROJECT_CACHE:-$HOME/.cache/tillandsias-project}/prebuilt-locks"
    local tool_lock="$lock_root/$check_bin.lock" waited=0
    mkdir -p "$lock_root" 2>/dev/null || true
    if ! mkdir "$tool_lock" 2>/dev/null; then
        # A killed cold installer may leave its empty mkdir lock behind.
        # Reclaim only after a generous bound; ordinary downloads are capped
        # at 120 seconds and must never be mistaken for stale work.
        if [ -d "$tool_lock" ] \
            && [ -n "$(find "$tool_lock" -maxdepth 0 -mmin +30 2>/dev/null)" ]; then
            rm -f "$tool_lock/owner.pid" 2>/dev/null || true
            rmdir "$tool_lock" 2>/dev/null || true
        fi
        while [ -d "$tool_lock" ] && [ "$waited" -lt 420 ]; do
            [ -x "$bindir/$check_bin" ] && return 0
            sleep 1
            waited=$((waited + 1))
        done
        [ -x "$bindir/$check_bin" ] && return 0
        mkdir "$tool_lock" 2>/dev/null || return 0
    fi

    (
        # BASHPID needs bash >= 4 (always true in the Linux image); the $PPID
        # fallback keeps the extracted-function test harness alive on bash 3.2.
        local tmp="" archive lock_owner="${BASHPID:-$(sh -c 'echo "$PPID"')}"
        printf '%s\n' "$lock_owner" >"$tool_lock/owner.pid" 2>/dev/null || true
        # shellcheck disable=SC2329 # invoked indirectly by trap
        _prebuilt_lock_cleanup() {
            [ -n "$tmp" ] && rm -rf "$tmp"
            local _owner
            { _owner="$(<"$tool_lock/owner.pid")"; } 2>/dev/null || _owner=""
            if [ "$_owner" = "$lock_owner" ]; then
                rm -f "$tool_lock/owner.pid" 2>/dev/null || true
                rmdir "$tool_lock" 2>/dev/null || true
            fi
        }
        trap _prebuilt_lock_cleanup EXIT
        trap 'exit 130' HUP INT TERM

        tmp="$(mktemp -d 2>/dev/null)" || return 0
        archive="$tmp/asset"
        if ! curl -fsSL --max-time 120 --retry 2 --retry-delay 3 "$url" -o "$archive" 2>/dev/null; then
            trace_lifecycle "tools" "prebuilt fetch failed (non-fatal, retry next launch): $check_bin"
            return 0
        fi
        case "$url" in
            *.tar.gz | *.tgz) tar -xzf "$archive" -C "$tmp" 2>/dev/null || true ;;
            *.tar.xz) tar -xJf "$archive" -C "$tmp" 2>/dev/null || true ;;
            *.zip) unzip -qo "$archive" -d "$tmp" 2>/dev/null || true ;;
        esac
        # Install every regular executable the archive carries (these are bare binary
        # distributions). basename-placed onto the persistent cache PATH.
        find "$tmp" -type f -perm -u+x ! -name asset 2>/dev/null | while read -r f; do
            install -m 0755 "$f" "$bindir/$(basename "$f")" 2>/dev/null || true
        done
        if [ -x "$bindir/$check_bin" ]; then
            trace_lifecycle "tools" "installed prebuilt $check_bin ($(uname -m))"
        else
            trace_lifecycle "tools" "prebuilt install incomplete (non-fatal, retry next launch): $check_bin"
        fi
        return 0
    )
}

# ensure_dart_sdk: FIRST_RUN, ARCH-AWARE install of the Dart SDK into the order-179
# persistent PROJECT_CACHE. Unlike the cargo dev-tools (single binaries handled by
# install_prebuilt), Dart ships as a FULL SDK that unpacks to a top-level `dart-sdk/`
# directory, so it gets its own helper. Idempotent (skip if the SDK's `dart` binary is
# already executable), fail-soft (a failed fetch is logged and RETRIED next launch —
# NEVER fatal), and timeout-guarded (--max-time so a stalled fetch can NEVER hang the
# launch the way the CREATION-time curl/unzip chain hung the aarch64 macOS VM build,
# where the baked x86_64 SDK was also non-executable). Dart's arch token differs from
# the cargo triple: x86_64 -> x64, aarch64 -> arm64.
# @trace plan/issues/forge-firstrun-tool-migration-2026-07-04.md (order 180 dart sub-slice)
# 1788-qlwq slice 13: the Dart the forge's Flutter bundles (Flutter 3.47.7 ->
# Dart 3.13.5). A Flutter bump moves this too; pinned by the cargo test
# the_forge_dart_pin_is_the_dart_the_flutter_image_bundles.
DART_SDK_VERSION="3.13.5"
ensure_dart_sdk() {
    local arch zarch
    arch="$(_forge_uname_arch)"
    case "$arch" in
        x86_64) zarch="x64" ;;
        aarch64) zarch="arm64" ;;
        *)
            trace_lifecycle "tools" "unsupported arch $(uname -m); skipping dart SDK"
            return 0
            ;;
    esac
    local sdk_bin="$PROJECT_CACHE/dart/dart-sdk/bin/dart"
    # The SDK persists in the project cache, so a pin bump must REPLACE an older
    # one; the SDK's own version file says which it is (1788-qlwq slice 13).
    local sdk_ver
    { sdk_ver="$(<"$PROJECT_CACHE/dart/dart-sdk/version")"; } 2>/dev/null || sdk_ver=""
    if [ -x "$sdk_bin" ] && [ "$sdk_ver" = "$DART_SDK_VERSION" ]; then
        return 0
    fi
    mkdir -p "$PROJECT_CACHE/dart" 2>/dev/null || true
    local tmp archive url
    tmp="$(mktemp -d 2>/dev/null)" || return 0
    archive="$tmp/dart-sdk.zip"
    url="https://storage.googleapis.com/dart-archive/channels/stable/release/${DART_SDK_VERSION}/sdk/dartsdk-linux-${zarch}-release.zip"
    if ! curl -fsSL --max-time 300 "$url" -o "$archive" 2>/dev/null; then
        trace_lifecycle "tools" "dart SDK fetch failed (non-fatal, retry next launch): ${zarch}"
        rm -rf "$tmp"
        return 0
    fi
    # The zip carries a top-level dart-sdk/ dir. Only now, with the new archive
    # in hand, is the old SDK removed: a failed fetch above keeps it working.
    rm -rf "${PROJECT_CACHE:?}/dart/dart-sdk"
    unzip -qo "$archive" -d "$PROJECT_CACHE/dart" 2>/dev/null || true
    if [ -x "$sdk_bin" ]; then
        trace_lifecycle "tools" "installed dart SDK ($(uname -m))"
    else
        trace_lifecycle "tools" "dart SDK install incomplete (non-fatal, retry next launch): ${zarch}"
    fi
    rm -rf "$tmp"
    return 0
}

# ensure_forge_prebuilt_tools: FIRST_RUN, ARCH-AWARE install of the cargo dev-tool
# group into the persistent CARGO_HOME. Idempotent + fail-soft; safe to call every
# launch (installed tools are skipped instantly). Intended to be backgrounded by
# the forge entrypoints so it never blocks the agent launch.
# NOTE: versions are a centralized pinned FLOOR (moved out of Containerfile.base);
# de-hardcoding to `releases/latest` (via the web redirect, NOT the API) is the
# next slice of order 180. This slice's job is the arch-correctness + de-fragiling
# that unblocks the aarch64 macOS guest.
ensure_forge_prebuilt_tools() {
    local arch
    arch="$(_forge_uname_arch)"
    if [ -z "$arch" ]; then
        trace_lifecycle "tools" "unsupported arch $(uname -m); skipping prebuilt dev-tools"
        return 0
    fi
    local gnu="${arch}-unknown-linux-gnu"
    local musl="${arch}-unknown-linux-musl"
    local qi="https://github.com/cargo-bins/cargo-quickinstall/releases/download"
    trace_lifecycle "tools" "ensuring prebuilt cargo dev-tools (arch=${arch}) in ${CARGO_HOME}/bin"

    install_prebuilt cargo-nextest "https://github.com/nextest-rs/nextest/releases/download/cargo-nextest-0.9.137/cargo-nextest-0.9.137-${gnu}.tar.gz"
    install_prebuilt cargo-chef "${qi}/cargo-chef-0.1.77/cargo-chef-0.1.77-${gnu}.tar.gz"
    install_prebuilt cargo-watch "${qi}/cargo-watch-8.5.3/cargo-watch-8.5.3-${gnu}.tar.gz"
    install_prebuilt cargo-audit "${qi}/cargo-audit-0.22.2/cargo-audit-0.22.2-${gnu}.tar.gz"
    install_prebuilt wasm-pack "${qi}/wasm-pack-0.15.0/wasm-pack-0.15.0-${gnu}.tar.gz"
    install_prebuilt typos "${qi}/typos-cli-1.47.2/typos-cli-1.47.2-${gnu}.tar.gz"
    install_prebuilt watchexec "${qi}/watchexec-cli-2.5.1/watchexec-cli-2.5.1-${gnu}.tar.gz"
    install_prebuilt cargo-upgrade "${qi}/cargo-edit-0.13.11/cargo-edit-0.13.11-${musl}.tar.gz"
    install_prebuilt cargo-expand "${qi}/cargo-expand-1.0.122/cargo-expand-1.0.122-${gnu}.tar.gz"
    install_prebuilt cargo-criterion "${qi}/cargo-criterion-1.1.0/cargo-criterion-1.1.0-${gnu}.tar.gz"
    install_prebuilt cargo-wasi "${qi}/cargo-wasi-0.1.28/cargo-wasi-0.1.28-${gnu}.tar.gz"
    install_prebuilt cargo-outdated "${qi}/cargo-outdated-0.19.0/cargo-outdated-0.19.0-${gnu}.tar.gz"
    install_prebuilt trunk "https://github.com/trunk-rs/trunk/releases/download/v0.22.0-beta.1/trunk-${gnu}.tar.gz"
    install_prebuilt cargo-llvm-cov "https://github.com/taiki-e/cargo-llvm-cov/releases/download/v0.8.7/cargo-llvm-cov-${gnu}.tar.gz"
    install_prebuilt cargo-semver-checks "https://github.com/obi1kenobi/cargo-semver-checks/releases/download/v0.48.0/cargo-semver-checks-${gnu}.tar.gz"

    # actionlint / vale / wasmtime — prebuilt, arch-aware (order 180 slice 2). These
    # use DIFFERENT arch tokens than the cargo `-unknown-linux-gnu` triple. Installed
    # onto the persistent cache PATH by install_prebuilt (dart's SDK is a separate
    # sub-slice — it unpacks to /opt/dart-sdk, not a single binary).
    local actionlint_arch vale_arch
    case "$arch" in
        x86_64) actionlint_arch="amd64"; vale_arch="64-bit" ;;
        aarch64) actionlint_arch="arm64"; vale_arch="arm64" ;;
    esac
    install_prebuilt actionlint "https://github.com/rhysd/actionlint/releases/download/v1.7.12/actionlint_1.7.12_linux_${actionlint_arch}.tar.gz"
    install_prebuilt vale "https://github.com/errata-ai/vale/releases/download/v3.14.2/vale_3.14.2_Linux_${vale_arch}.tar.gz"
    install_prebuilt wasmtime "https://github.com/bytecodealliance/wasmtime/releases/download/v45.0.0/wasmtime-v45.0.0-${arch}-linux.tar.xz"

    # Dart ships as a full SDK (unpacks a top-level dart-sdk/ dir), so it has its own
    # arch-aware first-run helper rather than install_prebuilt (single binaries). Runs
    # in this same backgrounded context. @trace order 180 dart sub-slice.
    ensure_dart_sdk

    # ── marksman Markdown LSP (single binary) ────────────────────
    # Unlike cargo dev-tools (archives), marksman is a raw GitHub release asset.
    # Idempotent: skip if already executable. Fail-soft: a failed fetch is logged
    # and retried next launch — never fatal. Uses the GitHub `latest` redirect
    # so the version is de-hardcoded (not pinned in Containerfile).
    # @trace order 180 marksman sub-slice
    local marksman_bin="${CARGO_HOME:-/usr/local/cargo}/bin/marksman"
    if [ ! -x "$marksman_bin" ]; then
        local marksman_arch
        case "$arch" in
            x86_64) marksman_arch="x64" ;;
            aarch64) marksman_arch="arm64" ;;
        esac
        if [ -n "$marksman_arch" ]; then
            if curl -fsSL --max-time 120 --retry 2 --retry-delay 3 \
                "https://github.com/artempyanykh/marksman/releases/latest/download/marksman-linux-${marksman_arch}" \
                -o "$marksman_bin" 2>/dev/null; then
                chmod +x "$marksman_bin" 2>/dev/null || true
                trace_lifecycle "tools" "installed marksman ($arch)"
            else
                trace_lifecycle "tools" "marksman fetch failed (non-fatal, retry next launch)"
            fi
        fi
    fi

    trace_lifecycle "tools" "prebuilt dev-tools ensured (arch=${arch})"
}

# ── Agent harness EVERY_LAUNCH update ──────────────────────────
# ── Harness health probe + last-good rollback (order 284) ───
# The 2026-07-10 outage: upstream published a broken opencode-ai@latest
# mid-night, the EVERY_LAUNCH refresh installed it, and the whole forge
# lane was down until upstream fixed it. @latest is structurally unsafe
# without a survival path, so every update is now probed and a broken
# fresh install rolls back to the last KNOWN-GOOD version recorded in the
# persistent npm cache.
# ── Harness CONTRACT verification (order 439) ───────────────
# Liveness is not enough. An upstream release can start cleanly while having
# renamed or dropped a flag we pass, and `--version` will happily report OK:
#
#   * order 429 found the forge passing `--dangerously-skip-permissions` to
#     opencode — a flag it DOES NOT HAVE. yargs is non-strict, so it was
#     silently swallowed for an unknown length of time while the lane's
#     permissive behaviour actually came from the config overlay.
#   * order 431 is blocked because we would depend on the UNDOCUMENTED
#     OPENCODE_AUTH_CONTENT for keeping credentials off disk; a release that
#     renames it passes a liveness probe while credentials silently revert to
#     auth.json — inside the container built to keep them off disk.
#
# So the probe now asserts the contracts we actually rely on. A harness that
# starts but no longer accepts a flag we pass is broken FOR US, and takes the
# same last-good rollback path as a crashing one (order 284).
#
# Keep these lists in sync with the entrypoints that pass the flags. A flag
# listed here and absent upstream is a LOUD failure by design — that is the
# whole point.

# OpenCode Vault auth (order 431) ─────────────────────────────
# The existing credential producer remains secret/gemini/api-key. Every
# interactive/Web path reaches the scoped CLI launch and mounts an
# opencode-forge AppRole token. This function reads that source and adapts it to
# OPENCODE_AUTH_CONTENT in memory. No credential document is materialized under
# XDG_DATA_HOME.
opencode_auth_file_path() {
    printf '%s/opencode/auth.json\n' "${XDG_DATA_HOME:-$HOME/.local/share}"
}

opencode_remove_stale_auth_file() {
    local auth_file
    auth_file="$(opencode_auth_file_path)"
    if [ -e "$auth_file" ] || [ -L "$auth_file" ]; then
        if ! rm -f -- "$auth_file" 2>/dev/null; then
            trace_lifecycle "credentials" "opencode: refusing launch; stale auth.json could not be removed"
            return 1
        fi
    fi
    if [ -e "$auth_file" ] || [ -L "$auth_file" ]; then
        trace_lifecycle "credentials" "opencode: refusing launch; stale auth.json remains"
        return 1
    fi
    return 0
}

prepare_opencode_vault_auth() {
    opencode_remove_stale_auth_file || return 1

    if [ "${TILLANDSIAS_OPENCODE_AUTH_EXPECTED:-0}" != "1" ]; then
        # Never honor an ambient, non-Vault credential.
        unset OPENCODE_AUTH_CONTENT
        return 0
    fi

    local gemini_key auth_content
    # The marker is launcher-owned, but the surrounding process environment
    # is not a credential source. Always replace any ambient document with the
    # value read through this lane's scoped Vault token.
    unset OPENCODE_AUTH_CONTENT
    if ! gemini_key="$(vault-cli.sh read -field=key secret/gemini/api-key 2>/dev/null)" \
        || [ -z "$gemini_key" ]; then
        trace_lifecycle "credentials" "opencode: Vault credential was expected but could not be read"
        return 1
    fi
    if ! auth_content="$(printf '%s' "$gemini_key" \
        | jq -Rsc '{google:{type:"api",key:.}}' 2>/dev/null)"; then
        unset gemini_key
        trace_lifecycle "credentials" "opencode: could not assemble Vault auth content"
        return 1
    fi
    unset gemini_key

    if ! printf '%s' "$auth_content" \
        | jq -e 'type == "object" and length > 0' >/dev/null 2>&1; then
        trace_lifecycle "credentials" "opencode: Vault auth content is malformed"
        return 1
    fi
    OPENCODE_AUTH_CONTENT="$auth_content"
    export OPENCODE_AUTH_CONTENT
    unset auth_content
    return 0
}

# Probe the undocumented environment contract itself, independent of any real
# credential. The sentinel is generated at runtime, used only in an isolated
# temp state tree, and never printed or committed as fixture data.
opencode_auth_contract_ok() {
    local bin_path="$1" probe_root probe_key probe_content probe_output auth_file
    local probe_status=0
    probe_root="$(mktemp -d /tmp/tillandsias-opencode-auth-probe.XXXXXX)" || return 1
    probe_key="tillandsias-probe-${RANDOM:-0}-$$-$(date +%s%N 2>/dev/null || date +%s)"
    # The key is [A-Za-z0-9-] by construction, so it needs no JSON escaping;
    # this is byte-for-byte what `jq -Rsc '{...:{type:"api",key:.}}'` printed.
    printf -v probe_content '{"tillandsias-contract-probe":{"type":"api","key":"%s"}}' "$probe_key"
    if [ "$probe_status" -eq 0 ]; then
        probe_output="$(
            XDG_DATA_HOME="$probe_root/data" \
            XDG_STATE_HOME="$probe_root/state" \
            OPENCODE_DB=:memory: \
            OPENCODE_AUTH_CONTENT="$probe_content" \
            timeout 30 "$bin_path" auth list 2>&1
        )" || probe_status=1
    fi
    auth_file="$probe_root/data/opencode/auth.json"
    if [ "$probe_status" -eq 0 ] \
        && { [ -e "$auth_file" ] || [ -L "$auth_file" ]; }; then
        probe_status=1
    fi
    case "$probe_output" in
        *tillandsias-contract-probe*) ;;
        *) probe_status=1 ;;
    esac
    # Any LINE matching the ERE, as `grep -Eq` judged it (bash-3.2 =~).
    local line re='(^|[^0-9])1 credentials?([^0-9]|$)' seen=1
    if [ "$probe_status" -eq 0 ]; then
        while IFS= read -r line || [ -n "$line" ]; do
            if [[ $line =~ $re ]]; then seen=0; break; fi
        done <<<"$probe_output"
        [ "$seen" -eq 0 ] || probe_status=1
    fi
    if [ "$probe_status" -eq 0 ] \
        && grep -R -a -F -f <(printf '%s' "$probe_key") \
            "$probe_root" >/dev/null 2>&1; then
        probe_status=1
    fi
    rm -rf -- "$probe_root"
    if [ "$probe_status" -ne 0 ] || [ -e "$probe_root" ]; then
        trace_lifecycle "harness" "opencode AUTH CONTRACT BROKEN — env credential was not parsed cleanly without disk state"
        return 1
    fi
    return 0
}

# Positive assertion that the TUI RENDERER actually initializes (order
# 626-p4xd).
#
# WHY. Every existing gate answers "does the binary start and honour our
# flags?" — `--version`, flag greps, `auth list`. None of them loads the
# renderer, so a build whose TUI cannot initialize passes all of them, gets
# installed, and is RECORDED AS LAST-GOOD; the rollback path then re-validates
# with the same blind probe and can restore-and-certify another broken
# snapshot. The user meets the failure; the gate never does.
#
# POSITIVE ASSERTION, not error-matching. Grepping for an upstream error
# string ("Failed to initialize OpenTUI") rots the moment upstream rewords it.
# We require the renderer to PROVE itself: within the budget it must emit an
# alt-screen switch or a truecolor SGR, and must not have exited nonzero.
#
# Measured on this class of binary (yoga, 2026-08-17): no pty is needed —
# with stdin from /dev/null the renderer still initializes and emits its
# sequences; first CSI at 521-733ms, strict marker at ~2.6s. The ceiling below
# is deliberately far above that because the artifact the curl channel ships
# is a bun single-file executable whose FIRST run pays a cold asset
# extraction, unlike the ELF those timings came from.
#
# The terminal identity is SET here, never inherited (order 2921-xsns): a prompted
# lane has no tty, so podman hands it TERM=xterm and no COLORTERM, opencode
# 1.19.6 then draws in 256 colours, and neither marker appears. A good binary
# was refused and rolled back on every prompted launch with a cold cache.
#
# `--pure` plus the updater guards keep this inside litmus:harness-byte-cheap,
# which pins that a probe may not self-update.
opencode_render_contract_ok() {
    local bin_path="$1" probe_root out waited=0 status=1
    local budget="${TILLANDSIAS_RENDER_PROBE_BUDGET_S:-20}"
    probe_root="$(mktemp -d /tmp/tillandsias-opencode-render-probe.XXXXXX)" || return 1
    out="$probe_root/out"
    : > "$out"
    (
        XDG_DATA_HOME="$probe_root/data" \
        XDG_STATE_HOME="$probe_root/state" \
        XDG_CONFIG_HOME="$probe_root/config" \
        OPENCODE_DB=:memory: \
        TERM=xterm-256color COLORTERM=truecolor \
        DISABLE_AUTOUPDATER=1 DISABLE_UPDATES=1 \
        timeout "$budget" "$bin_path" --pure </dev/null >"$out" 2>&1
    ) &
    local probe_pid=$!
    # Poll for the marker rather than sleeping the full budget: a healthy
    # renderer answers in ~3s and the gate runs three times per launch.
    while [ "$waited" -lt "$((budget * 10))" ]; do
        if grep -qa -e $'\033\[?1049h' -e '38;2;' "$out" 2>/dev/null; then
            status=0
            break
        fi
        kill -0 "$probe_pid" 2>/dev/null || break   # exited before rendering
        sleep 0.1
        waited=$((waited + 1))
    done
    kill "$probe_pid" 2>/dev/null
    wait "$probe_pid" 2>/dev/null
    rm -rf -- "$probe_root"
    if [ "$status" -ne 0 ]; then
        trace_lifecycle "harness" "opencode RENDER CONTRACT BROKEN — no TUI renderer output within ${budget}s (binary starts and honours flags, but its interface never initializes)"
        return 1
    fi
    return 0
}

# Cache the render verdict against the binary's identity, so the three probes
# a launch performs (record-last-good, validate-or-rollback, restore) cost one
# ~3s render instead of three. Keyed on the hash so a reinstall re-probes: the
# whole point is to gate a NEW artifact.
opencode_render_contract_cached() {
    local bin_path="$1" key stamp
    key="$( { sha256sum "$bin_path" 2>/dev/null || shasum -a 256 "$bin_path" 2>/dev/null; } | { read -r _h _ || :; printf '%s' "$_h"; })"  # first field (2728-sj4h)
    [ -n "$key" ] || { opencode_render_contract_ok "$bin_path"; return $?; }
    stamp="${HARNESS_CURL_ROOT:-$HOME/.cache/tillandsias-harness}/opencode/.render-ok.$key"
    [ -f "$stamp" ] && return 0
    if opencode_render_contract_ok "$bin_path"; then
        mkdir -p "$(dirname "$stamp")" 2>/dev/null
        : > "$stamp" 2>/dev/null
        return 0
    fi
    return 1
}

# Positive assertion for the credential actually injected into this lane. The
# isolated probe compares OpenCode's reported count and provider IDs with the
# in-memory JSON, checks both probe and real XDG paths for auth.json, and never
# emits command output or credential values.
opencode_actual_auth_ok() {
    local bin_path="$1" expected_count providers provider
    local probe_root probe_output normalized_output auth_file real_auth_file status=0
    [ "${TILLANDSIAS_OPENCODE_AUTH_EXPECTED:-0}" = "1" ] || return 0
    [ -n "${OPENCODE_AUTH_CONTENT:-}" ] || return 1

    expected_count="$(printf '%s' "$OPENCODE_AUTH_CONTENT" \
        | jq -er 'if type == "object" and length > 0 then length else error("empty") end')" \
        || return 1
    providers="$(printf '%s' "$OPENCODE_AUTH_CONTENT" | jq -er 'keys[]')" || return 1
    probe_root="$(mktemp -d /tmp/tillandsias-opencode-auth-actual.XXXXXX)" || return 1
    probe_output="$(
        XDG_DATA_HOME="$probe_root/data" \
        XDG_STATE_HOME="$probe_root/state" \
        OPENCODE_DB=:memory: \
        timeout 30 "$bin_path" auth list 2>&1
    )" || status=1
    # CSI colour sequences stripped (was `sed 's/ESC\[[0-9;]*[[:alpha:]]//g'`),
    # removed from the right until none is left; case is no longer folded
    # here (was `tr '[:upper:]' '[:lower:]'`): both scans below match under
    # nocasematch instead (2751-de95; bash-3.2 forms only).
    local _csi_re=$'^(.*)\033\\[[0-9;]*[[:alpha:]](.*)$' _nc=1
    normalized_output="$probe_output"
    while [[ $normalized_output =~ $_csi_re ]]; do
        normalized_output="${BASH_REMATCH[1]}${BASH_REMATCH[2]}"
    done
    shopt -q nocasematch && _nc=0
    auth_file="$probe_root/data/opencode/auth.json"
    real_auth_file="$(opencode_auth_file_path)"
    if [ -e "$auth_file" ] || [ -L "$auth_file" ] \
        || [ -e "$real_auth_file" ] || [ -L "$real_auth_file" ]; then
        status=1
    fi
    # Any LINE matching the ERE, as `grep -Eq` judged it (bash-3.2 =~).
    local line re="(^|[^0-9])${expected_count} credentials?([^0-9]|\$)" seen=1
    shopt -s nocasematch
    if [ "$status" -eq 0 ]; then
        while IFS= read -r line || [ -n "$line" ]; do
            if [[ $line =~ $re ]]; then seen=0; break; fi
        done <<<"$normalized_output"
        [ "$seen" -eq 0 ] || status=1
    fi
    if [ "$status" -eq 0 ]; then
        while IFS= read -r provider; do
            # Case-blind substring, as `grep -qiF` judged it (a provider
            # holds no newline).
            if [[ $normalized_output != *"$provider"* ]]; then
                status=1
                break
            fi
        done <<<"$providers"
    fi
    [ "$_nc" -eq 0 ] || shopt -u nocasematch
    rm -rf -- "$probe_root"
    if [ "$status" -ne 0 ] || [ -e "$probe_root" ]; then
        trace_lifecycle "credentials" "opencode: injected Vault credential failed the no-auth.json contract"
        return 1
    fi
    trace_lifecycle "credentials" "opencode: Vault auth content parsed; auth.json absent"
    return 0
}

harness_contract_help_cmd() {
    # Flags live on subcommands, so each harness needs its own help invocation.
    case "$1" in
        opencode) echo "run --help" ;;
        codex)    echo "exec --help" ;;
        *)        echo "" ;;
    esac
}

harness_contract_flags() {
    case "$1" in
        # entrypoint-forge-opencode.sh: `opencode run --auto [--format json]`
        opencode) echo "--auto --format" ;;
        # entrypoint-forge-codex.sh: `codex exec --dangerously-bypass-approvals-and-sandbox [--json --output-last-message]`
        codex)    echo "--json --output-last-message --dangerously-bypass-approvals-and-sandbox" ;;
        *)        echo "" ;;
    esac
}

harness_contract_ok() {
    # $1 = binary name, optional $2 = exact binary path. Returns 0 when every
    # flag we pass still exists, or when no contract is declared for this
    # harness.
    local bin="$1"
    local bin_path="${2:-${NPM_CONFIG_PREFIX:-/usr/local}/bin/$bin}"
    local help_cmd flags help_out missing=""
    help_cmd="$(harness_contract_help_cmd "$bin")"
    flags="$(harness_contract_flags "$bin")"
    [ -n "$help_cmd" ] && [ -n "$flags" ] || return 0

    # shellcheck disable=SC2086
    help_out="$(timeout 30 "$bin_path" $help_cmd 2>&1)" || return 0
    [ -n "$help_out" ] || return 0

    for f in $flags; do
        # A flag holds no newline, so a substring test agrees with grep -qF
        # (2751-de95).
        case "$help_out" in *"$f"*) ;; *) missing="$missing $f" ;; esac
    done
    if [ -n "$missing" ]; then
        trace_lifecycle "harness" "$bin CONTRACT BROKEN — flags we pass are absent upstream:$missing"
        return 1
    fi
    return 0
}

harness_probe() {
    # $1 = binary name. Liveness (--version within a short timeout) AND the
    # contracts we depend on (order 439). Both must hold: a harness that starts
    # but silently ignores our flags is not usable, it just fails invisibly.
    local bin_path="${2:-${NPM_CONFIG_PREFIX:-/usr/local}/bin/$1}"
    [ -x "$bin_path" ] && timeout 30 "$bin_path" --version >/dev/null 2>&1 \
        && harness_contract_ok "$1" "$bin_path" \
        && { [ "$1" != "opencode" ] || {
            opencode_auth_contract_ok "$bin_path" \
                && opencode_render_contract_cached "$bin_path"
        }; }
}

harness_last_good_file() {
    # $1 = binary name → stamp file in the persistent npm prefix.
    echo "${NPM_CONFIG_PREFIX:-$HOME/.cache}/last-good-$1.version"
}

harness_record_last_good() {
    # $1 = binary, $2 = npm package. Probe first; record only working installs.
    local ver
    harness_probe "$1" || return 1
    ver="$(npm ls -g --depth=0 "$2" 2>/dev/null | grep -oE '@[0-9][^ ]*')" || true
    ver="${ver##*$'\n'}"; ver="${ver//@/}"  # last match, no @ (2738-x9yj: tail -1 and tr -d before)
    [ -n "$ver" ] && echo "$ver" > "$(harness_last_good_file "$1")" 2>/dev/null
    return 0
}

# ensure_forge_harnesses: refresh agent harnesses through their declared channels
# at launch. Runs in the background
# so it never blocks the agent launch. Fail-soft: if npm is offline or the proxy
# is unreachable, the baked/cached version is used silently (no hard fail).
# A fresh install that fails the health probe rolls back to the recorded
# last-good version (order 284).
# @trace plan/issues/forge-harness-every-launch-latest-2026-07-04.md (order 181)

ensure_forge_harnesses() {
    # $1 = this lane's harness: claude | opencode | codex | antigravity |
    # copilot | none. copilot is fetched in the foreground by require_copilot
    # (2063-nfag), so its lane refreshes only openspec here.
    # A lane refreshes ONLY its own harness, plus openspec, which every lane
    # uses (2027-e2cf: a claude lane installed agy on every launch). No
    # argument means all, which keeps the old behaviour for direct callers and
    # fixtures; every entrypoint passes its lane.
    local lane="${1:-all}"
    _lane_wants() { [ "$lane" = all ] || [ "$lane" = "$1" ]; }
    # Avoid a concurrent npm join race — only the first process runs npm.
    local npm_lock="$HOME/.cache/tillandsias-project/npm-update.lock"
    # 1971-rikj: the lock records its holder ("<hostname> <pid>"). It lives on
    # the PERSISTENT volume while every forge is a new container, so a forge
    # stopped mid-refresh (no EXIT trap) left it behind and the next launches
    # skipped the refresh SILENTLY for an hour (measured on yoga 2026-11-02).
    # A holder in another container, or a dead pid here, cannot be refreshing:
    # reclaim at once. A lock with no holder file (pre-1971 leak, or a writer
    # that died between mkdir and the write) is reclaimed after a minute.
    local self_host="${HOSTNAME:-}"
    [ -n "$self_host" ] || { self_host="$(</etc/hostname)"; } 2>/dev/null || self_host=""
    if ! mkdir "$npm_lock" 2>/dev/null; then
        local holder="" h_host="" h_pid="" stale=""
        { holder="$(<"$npm_lock/holder")"; } 2>/dev/null || holder=""
        h_host="${holder%% *}"
        h_pid="${holder##* }"
        if [ -z "$holder" ]; then
            [ -n "$(find "$npm_lock" -maxdepth 0 -mmin +1 2>/dev/null)" ] && stale="no holder recorded"
        elif [ "$h_host" != "$self_host" ]; then
            stale="holder was container $h_host"
        elif ! kill -0 "$h_pid" 2>/dev/null; then
            stale="holder pid $h_pid is gone"
        fi
        if [ -n "$stale" ]; then
            trace_lifecycle "harness" "reclaimed npm-update lock ($stale)"
            rm -rf "$npm_lock"
            mkdir "$npm_lock" 2>/dev/null || return 0
        else
            trace_lifecycle "harness" "skipped: refresh in progress (${holder:-holder not yet recorded})"
            return 0
        fi
    fi
    printf '%s %s\n' "$self_host" "${BASHPID:-$$}" > "$npm_lock/holder" 2>/dev/null || true
    # Ensure we clean up the lock on exit (even forked). The path MUST be
    # expanded NOW (double quotes): a single-quoted "$npm_lock" is expanded
    # when the EXIT trap fires, after this function's `local` is out of
    # scope — under set -u the trap then dies unbound and the lock dir
    # LEAKS onto the persistent volume, silently disabling every future
    # harness update (found by scripts/test-harness-rollback.sh, order 284).
    # shellcheck disable=SC2064
    trap "rm -rf '$npm_lock'" EXIT

    local npm_bin
    npm_bin="$(command -v npm 2>/dev/null)"
    if [ -z "$npm_bin" ]; then
        trace_lifecycle "harness" "npm not available; skipping harness update"
        return 0
    fi

    # Keep a diagnostic timestamp, but do not use it as a gate: the launch
    # contract is that every ephemeral forge launch attempts to refresh all
    # harnesses.  Installers are idempotent and cached binaries remain the
    # fail-soft fallback when the proxy is unavailable.
    local update_stamp="$HOME/.cache/tillandsias-project/harness-update-stamp"
    date +%s > "$update_stamp" 2>/dev/null || true

    # The official vendor curl installer is the source of truth for Claude,
    # writing only into the persistent harness-curl cache; a bounded,
    # version-matched currentness record lets a recent warm launch perform
    # zero network work. OpenCode left the curl channel 2026-08-31 (operator
    # ruling; its installer could never populate the curl cache while the
    # npm binary was on PATH) — it is npm on-demand via _require_harness.
    if _lane_wants claude && declare -F curl_install_claude >/dev/null 2>&1; then
        curl_install_claude || trace_lifecycle "harness" "claude curl refresh failed (using cache)"
    fi

    # Update each harness to latest. We use `npm install` (not `npm update`) so
    # a missing or removed package is installed rather than silently skipped.
    # Uses $NPM_CONFIG_PREFIX (persistent cache, set in lib-common.sh).
    # claude-code left this list 2026-07-21 (order 459): curl-managed at
    # every launch by require_claude. opencode left it the same day and
    # left the curl channel too (2026-08-31): _require_harness installs it
    # on demand — do NOT re-add it here (the order-284 npm@latest class).
    # npm-channel harnesses remain here.
    local pkg bin lg
    for pkg in "@fission-ai/openspec" "@openai/codex"; do
        case "$pkg" in
            "@fission-ai/openspec") bin=openspec ;;
            "@openai/codex") bin=codex ;;
        esac
        if [ "$bin" = codex ] && ! _lane_wants codex; then
            continue
        fi
        # 3071-q44e: codex is staged into a new slot, never reinstalled in
        # the live tree a running codex reads (see codex_stage_refresh).
        if [ "$bin" = codex ]; then
            codex_stage_refresh "$npm_bin" || true
            continue
        fi
        # A project that pins its openspec CLI (openspec/cli-version) owns the
        # version: ensure_openspec_pinned installs exactly that pin in the
        # foreground and records it here. Refreshing it to @latest behind the
        # launch's back is the collision that made every forge start dirty
        # (order 1441-myz3).
        if [ "$bin" = openspec ] && [ -s "$(openspec_pin_marker)" ]; then
            trace_lifecycle "harness" "openspec pinned by the project ($(cat "$(openspec_pin_marker)" 2>/dev/null)); not refreshing @latest"
            continue
        fi
        # stdout MUST be muted too: this function is backgrounded by the agent
        # entrypoints and shares the TTY with a live TUI — npm's "added N
        # packages" stdout lands mid-frame and corrupts the agent's display
        # (operator repro 2026-07-12: OpenCode tray lane escape-char spill).
        if ! "$npm_bin" install -g --no-audit --no-fund "$pkg@latest" >/dev/null 2>&1; then
            trace_lifecycle "harness" "npm update failed for $pkg (non-fatal, using cached)"
            continue
        fi
        if harness_record_last_good "$bin" "$pkg"; then
            continue
        fi
        # Fresh @latest is broken (the order-284 class). Roll back to the
        # recorded last-good version when we have one; otherwise leave the
        # broken install in place and trace loudly (the entrypoint's
        # require path surfaces it with the real error).
        { lg="$(<"$(harness_last_good_file "$bin")")"; } 2>/dev/null || lg=""
        if [ -n "$lg" ]; then
            trace_lifecycle "harness" "$pkg@latest FAILED health probe — rolling back to last-good $lg"
            if "$npm_bin" install -g --no-audit --no-fund "$pkg@$lg" >/dev/null 2>&1 && harness_probe "$bin"; then
                trace_lifecycle "harness" "$pkg rollback to $lg OK"
            else
                trace_lifecycle "harness" "$pkg rollback to $lg FAILED (broken install remains)"
            fi
        else
            trace_lifecycle "harness" "$pkg@latest FAILED health probe and no last-good recorded (upstream-broken publish?)"
        fi
    done

    # Antigravity has no npm package; its official installer runs once into
    # the tool cache (1968-2wpe).  require_antigravity is fail-soft here, while the primary
    # antigravity entrypoint still emits an actionable fatal message when no
    # cached binary exists.
    if _lane_wants antigravity && declare -F require_antigravity >/dev/null 2>&1; then
        require_antigravity || trace_lifecycle "harness" "antigravity refresh failed (using cache)"
    fi

    # Order 299 first-run floor: fail-soft is only sound when a cached
    # harness exists to fall back to. On a PRISTINE cache (fresh curl-install,
    # post `podman system reset`) a dead proxy means every install above
    # failed and NOTHING is present — the operator gets a healthy-looking
    # banner and four bare `command not found`s. Detect the zero-harness
    # state, say so loudly on stderr (this function is backgrounded but its
    # stderr reaches the lane terminal), and clear the cadence stamp so the
    # very next launch retries instead of waiting out the 6h window. The
    # update path stays silent as designed: with any cached harness present
    # the floor check passes and this branch is never reached.
    local floor_prefix="${NPM_CONFIG_PREFIX:-/usr/local}" floor_bin any_harness=0
    # Fallback dir override exists for the fixtures in
    # scripts/test-harness-rollback.sh (a dev host's own /usr/local/bin
    # must not satisfy the floor check under test).
    local floor_fallback="${TILLANDSIAS_HARNESS_FALLBACK_DIR:-/usr/local/bin}"
    for floor_bin in opencode claude codex openspec; do
        if [ -x "$floor_prefix/bin/$floor_bin" ] || [ -x "$floor_fallback/$floor_bin" ]; then
            any_harness=1
            break
        fi
    done
    # Curl-managed harnesses (order 459) satisfy the floor from their own
    # persistent cache locations. Default-expanded so fixtures that extract
    # this function alone (test-harness-rollback.sh) stay set -u clean.
    local floor_curl_root="${HARNESS_CURL_ROOT:-$HOME/.cache/tillandsias-project/harness-curl}"
    if [ "$any_harness" = "0" ]; then
        if [ -x "$floor_curl_root/claude/bin/claude" ]; then
            any_harness=1
        fi
    fi
    if [ "$any_harness" = "0" ]; then
        rm -f "$update_stamp" 2>/dev/null || true
        trace_lifecycle "harness" "FIRST-RUN FLOOR: zero harnesses present after install attempt"
        {
            echo ""
            echo "WARNING: no agent harness is installed (opencode/claude/codex/openspec"
            echo "all missing) and the launch-time npm installs failed. This is almost"
            echo "always dead enclave egress — e.g. 'Could not resolve proxy: proxy'."
            echo "Fix egress (or relaunch the forge: installs retry at every launch),"
            echo "or relaunch: every harness install retries at each launch."
            echo ""
        } >&2
        return 0
    fi

    trace_lifecycle "harness" "agent harnesses up to date"
}

# ── Update-check rate-limiting ──────────────────────────────
# Returns 0 (true) if the last check was more than 24 hours ago or never ran.
needs_update_check() {
    local stamp_file="$1"
    if [ ! -f "$stamp_file" ]; then
        return 0
    fi
    local now last_check age
    now="$(date +%s)"
    { last_check="$(<"$stamp_file")"; } 2>/dev/null || last_check=0
    age=$(( now - last_check ))
    # 86400 seconds = 24 hours
    [ "$age" -ge 86400 ]
}

record_update_check() {
    local stamp_file="$1"
    mkdir -p "$(dirname "$stamp_file")" 2>/dev/null || true
    date +%s > "$stamp_file"
}

# ── Find project directory ──────────────────────────────────
# Sets PROJECT_DIR to the first directory found in ~/src/.
# Entrypoints can cd into it after sourcing this library.
find_project_dir() {
    PROJECT_DIR=""
    # @trace spec:cross-platform, spec:wsl-runtime
    # Priority: $TILLANDSIAS_PROJECT match wins. On Linux/podman this loop
    # only ever sees one entry (the freshly-cloned project — tmpfs is
    # wiped per launch). On Windows/WSL the distro fs persists between
    # attaches, so leftover working-tree dirs from prior projects can
    # exist alongside the current one. Without this preference, the for
    # loop picks alphabetically (e.g. test1 wins over visual-chess) and
    # the entrypoint logs/operates on the WRONG project.
    if [ -n "${TILLANDSIAS_PROJECT:-}" ] \
        && [ -d "$HOME/src/${TILLANDSIAS_PROJECT}" ]; then
        PROJECT_DIR="$HOME/src/${TILLANDSIAS_PROJECT}/"
        return 0
    fi
    for dir in "$HOME/src"/*/; do
        [ -d "$dir" ] && PROJECT_DIR="$dir" && break
    done
    # The for-loop's exit code is the last body command's exit code.
    # When the glob matches nothing, [ -d "$dir" ] fails (exit 1) and
    # the function would propagate that to the caller — fatal under set -e.
    return 0
}

# ── Coding agents (installed EVERY_LAUNCH / persistent cache) ──
# @trace spec:default-image, spec:forge-shell-tools
# @trace plan/issues/forge-harness-every-launch-latest-2026-07-04.md (order 181)
# Nothing is baked at image CREATION (order 181): harnesses live in the
# order-179 persistent npm volume and are (re)installed at launch. After
# `podman system reset` that volume is EMPTY, so the install path below is
# the only source — it must be fail-SOFT. These helpers always return 0;
# on failure they leave *_BIN pointing at a non-executable path and trace
# the real npm error (previously discarded to /dev/null, which made every
# post-reset launch die as an unexplained exit 1 under `set -e` because
# the bare `require_*` call propagated the return 1 through the entrypoint).
# Entrypoints whose PRIMARY agent is missing must check `[ -x "$*_BIN" ]`
# themselves and fail with an actionable message (see harness_missing_fatal).
# order 559. npm stages a global install as <parent>/.<name>-<hash> then
# atomically renames it into place. A KILLED install (podman reset mid-launch,
# an OOM, a cancelled forge) leaves that staging dir behind, and the NEXT
# `npm i -g <name>` fails with ENOTEMPTY trying to reuse the name — which
# blocks the harness install and the forge launch that depends on it. Clearing
# the stale STAGING dir (never the installed package) before install makes the
# launch-path install idempotent. Every npm harness routes through
# _require_harness, so calling this there covers all of them.
_clear_stale_npm_staging() {
    local pkg="$1" nm parent base
    nm="$(npm root -g 2>/dev/null)"
    [ -n "$nm" ] || nm="${NPM_CONFIG_PREFIX:-/usr/local}/lib/node_modules"
    [ -d "$nm" ] || return 0
    # dirname handles both unscoped (opencode-ai -> .) and scoped
    # (@openai/codex -> @openai) package names.
    parent="$nm/$(dirname "$pkg")"
    base="$(basename "$pkg")"
    [ -d "$parent" ] || return 0
    # Only npm's atomic-staging dirs match `.<name>-<hash>`. The real package is
    # `<name>` — no leading dot, no `-<hash>` — so it is never removed.
    find "$parent" -maxdepth 1 -type d -name ".${base}-*" -exec rm -rf {} + 2>/dev/null || true
}

# ORDER 2027-e2cf: the version each npm harness is installed at. A harness
# listed here is installed at exactly this version, and a cached copy at any
# other version is replaced. One that is not listed installs @latest, and the
# trace says so: an unpinned client changes under every lane with no commit.
#
# opencode-ai 1.19.4. Cold Linux lanes died with "EPROTO: The TLS handshake
# failed" in 5 of 6 runs from 2026-10-31. Nothing in the proxy or forge network
# path changed between v56.10.30.1 and v56.10.31.1. The forge installed
# @latest, and 1.19.5 was published 2026-10-28T06:17Z. 1.19.4 is the last
# release before that onset. It is the A/B's control and not yet proven
# better; whatever the A/B favours replaces it here, in one reviewed line.
# npm harness pins (2027-e2cf). A package with no pin installs @latest, and
# _require_harness's trace names it as unpinned. opencode left npm: the
# opencode-ai package stopped at 1.19.5 (2026-10-28) while upstream went on to
# 2.x, so it is a release harness now (_require_release_harness below).
harness_pin() {
    case "$1" in
        *) return 1 ;;
    esac
}

# ── Release-tarball harnesses (2027-e2cf) ──
# opencode installs from its upstream GitHub release, at LATEST, on every launch
# like the other harnesses (operator ruling 2026-11-08). npm's opencode-ai
# stopped at 1.19.5 while upstream shipped 2.x. The safety rules:
#   - "latest" is UPSTREAM's releases/latest marker (operator ruling,
#     2026-11-08), held to ONE MAJOR LINE: for opencode, v1. Upstream ships v1
#     and v2 as parallel products and marks v1 latest (1.19.5 today). v2
#     removed OPENCODE_AUTH_CONTENT, stopped reading config.json, renamed config
#     keys and moved serve under /api. So a marked release that is not a full
#     v<major>.y.z (a v2, a prerelease, a draft, another tag family) is REFUSED
#     BEFORE download until the v2 migration row 2042-44v9 closes. The newest
#     full v<major>.y.z in the release list installs instead (2568-m3ym: a fresh
#     forge has no last-good to fall back to);
#   - the downloaded asset must match the release's PUBLISHED sha256 digest. A
#     missing digest or a mismatch FAILS CLOSED: nothing is installed;
#   - a fresh version must pass harness_probe (liveness plus our contracts)
#     before it is recorded last-good. If it fails, the launch rolls back to the
#     last-good version (order 284). With nothing verified, the launch stops
#     in harness_missing_fatal;
#   - a successful check is reused for TILLANDSIAS_HARNESS_RELEASE_TTL seconds
#     (600), because unauthenticated API calls are limited to 60 an hour per
#     address and every forge on a host shares that budget.
# The release asset for this CPU. x86_64 with AVX2 takes the default build; a
# CPU without AVX2 takes -baseline, because a non-baseline Bun binary dies with
# SIGILL there. The forge base is glibc (fedora-minimal), so never -musl.
# TILLANDSIAS_CPUINFO overrides /proc/cpuinfo for the fixture.
harness_release_asset() {
    local bin="$1" arch
    arch="$(uname -m)"
    case "$arch" in
        x86_64)
            # 2063-nfag: copilot ships one x64 build (no -baseline variant).
            # avx2 as a whole word, as `grep -qw` judged it (2751-de95).
            local _ci="" _avx2=1 _w='(^|[^[:alnum:]_])avx2([^[:alnum:]_]|$)'
            { _ci="$(<"${TILLANDSIAS_CPUINFO:-/proc/cpuinfo}")"; } 2>/dev/null || _ci=""
            [[ $_ci =~ $_w ]] && _avx2=0
            if [ "$bin" = copilot ] || [ "$_avx2" -eq 0 ]; then
                echo "$bin-linux-x64.tar.gz"
            else
                echo "$bin-linux-x64-baseline.tar.gz"
            fi
            ;;
        aarch64 | arm64) echo "$bin-linux-arm64.tar.gz" ;;
        *) return 1 ;;
    esac
}

# $1=friendly-name $2=bin $3=owner/repo $4=major line [$5=sums] → echoes the
# binary path to run. The path does not exist when nothing verified is
# available. With $5=sums the release must ALSO ship SHA256SUMS.txt naming the
# same sha256 for the asset (2063-nfag, operator ruling 2026-11-08 for
# copilot); a missing file or a disagreeing line fails closed.
_require_release_harness() {
    local name="$1" bin="$2" repo="$3" major="${4:?_require_release_harness needs a major line}"
    local need_sums="${5:-}"
    local root lg_file lg="" lg_path="" stamp asset json tag ver want dir path tmp got have sums_line
    root="${TILLANDSIAS_HARNESS_RELEASE_DIR:-$HOME/.cache/tillandsias-project/harness-release}/$bin"
    lg_file="$root/last-good"
    stamp="$root/checked"
    mkdir -p "$root" 2>/dev/null || true
    lg="$(cat "$lg_file" 2>/dev/null)" || lg=""
    [ -n "$lg" ] && lg_path="$root/$lg/$bin"
    _rel_fallback() {
        # $1 = why. The last-good version, if it is still there; else no binary.
        if [ -n "$lg_path" ] && [ -x "$lg_path" ]; then
            trace_lifecycle "harness" "$name: $1 — using last-good $lg"
            echo "$lg_path"
        else
            trace_lifecycle "harness" "$name: $1 — and no last-good version is installed"
            echo "$root/none/$bin"
        fi
    }
    # A recent successful check, with its version still installed, does no network.
    if [ -n "$lg_path" ] && [ -x "$lg_path" ] && [ -n "$(find "$stamp" -maxdepth 0 \
        -newermt "-${TILLANDSIAS_HARNESS_RELEASE_TTL:-600} seconds" 2>/dev/null)" ]; then
        trace_lifecycle "install" "$name: available ($lg, checked within ${TILLANDSIAS_HARNESS_RELEASE_TTL:-600}s)"
        echo "$lg_path"
        return 0
    fi
    asset="$(harness_release_asset "$bin")" || { _rel_fallback "no release asset for $(uname -m)"; return 0; }
    # Upstream's own latest marker (operator ruling 2026-11-08).
    json="$(curl -fsSL --max-time 30 -H 'Accept: application/vnd.github+json' \
        "https://api.github.com/repos/$repo/releases/latest" 2>/dev/null)" || json=""
    tag="$(printf '%s' "$json" | jq -r '.tag_name // empty' 2>/dev/null)" || tag=""
    if [ -z "$tag" ]; then
        _rel_fallback "could not resolve the latest $repo release (offline or rate-limited)"
        return 0
    fi
    # Held to the major line BEFORE any download (2042-44v9 owns v2).
    if ! printf '%s' "$json" | jq -e --arg m "$major" '(.draft | not) and (.prerelease | not)
            and (.tag_name | test("^v" + $m + "\\.[0-9]+\\.[0-9]+$"))' >/dev/null 2>&1; then
        trace_lifecycle "harness" "refused:harness-release:$name:marked-latest-not-v$major:$tag (only full v$major.y.z releases install until 2042-44v9; it is not downloaded)"
        # 2568-m3ym: upstream marked v2.4.5 latest, and a fresh forge (no
        # last-good) then had no opencode at all. Take the newest full
        # v<major>.y.z from the release list instead; the digest checks below
        # still apply to it.
        local marked="$tag" list
        list="$(curl -fsSL --max-time 30 -H 'Accept: application/vnd.github+json' \
            "https://api.github.com/repos/$repo/releases?per_page=100" 2>/dev/null)" || list=""
        json="$(printf '%s' "$list" | jq -c --arg m "$major" '[.[]
            | select((.draft | not) and (.prerelease | not)
                and (.tag_name | test("^v" + $m + "\\.[0-9]+\\.[0-9]+$")))]
            | sort_by(.tag_name | ltrimstr("v") | split(".") | map(tonumber)) | last // empty' 2>/dev/null)" || json=""
        tag="$(printf '%s' "$json" | jq -r '.tag_name // empty' 2>/dev/null)" || tag=""
        if [ -z "$tag" ]; then
            _rel_fallback "upstream marks $marked latest, outside the v$major line, and the release list names no full v$major release"
            return 0
        fi
        trace_lifecycle "harness" "$name: upstream marks $marked latest; taking the newest v$major release $tag from the release list (2568-m3ym)"
    fi
    ver="${tag#v}"
    want="$(printf '%s' "$json" | jq -r --arg a "$asset" \
        '.assets[] | select(.name == $a) | .digest // empty' 2>/dev/null | head -n 1)"
    want="${want#sha256:}"
    dir="$root/$ver"
    path="$dir/$bin"
    if [ -x "$path" ]; then
        have="$("$path" --version 2>/dev/null | head -n 1 | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -n 1)"
        if [ "$have" = "$ver" ] && [ "$lg" = "$ver" ]; then
            touch "$stamp" 2>/dev/null || true
            trace_lifecycle "install" "$name: available ($ver, latest)"
            echo "$path"
            return 0
        fi
    fi
    if ! grep -qE '^[0-9a-f]{64}$' <<<"$want"; then
        trace_lifecycle "harness" "refused:harness-release:$name:no-published-digest:$asset@$ver (fail closed: nothing installed)"
        _rel_fallback "latest $ver is unverifiable"
        return 0
    fi
    if [ "$need_sums" = sums ] && ! printf '%s' "$json" | jq -e \
        '.assets | any(.name == "SHA256SUMS.txt")' >/dev/null 2>&1; then
        trace_lifecycle "harness" "refused:harness-release:$name:no-sums-file:$ver (SHA256SUMS.txt is required; fail closed: nothing downloaded)"
        _rel_fallback "latest $ver ships no SHA256SUMS.txt"
        return 0
    fi
    mkdir -p "$dir" 2>/dev/null || true
    tmp="$(mktemp -d "$root/.install.XXXXXX" 2>/dev/null)" || { _rel_fallback "cannot create a staging dir under $root"; return 0; }
    trace_lifecycle "harness" "$name: installing latest $ver from $repo release asset $asset (2027-e2cf)"
    if ! curl -fsSL --max-time 300 --retry 2 --retry-delay 3 \
        "https://github.com/$repo/releases/download/$tag/$asset" -o "$tmp/$asset" 2>"$tmp/curl.err"; then
        trace_lifecycle "harness" "$name download FAILED: $(tail -2 "$tmp/curl.err" 2>/dev/null | tr '\n' ' ' | cut -c1-300)"
        rm -rf "$tmp" 2>/dev/null || true
        _rel_fallback "download of $ver failed"
        return 0
    fi
    got="$(sha256sum "$tmp/$asset" 2>/dev/null | cut -d' ' -f1)"
    if [ "$got" != "$want" ]; then
        trace_lifecycle "harness" "refused:harness-release:$name:digest-mismatch:$asset@$ver:want=$want:got=${got:-none} (fail closed: nothing installed)"
        rm -rf "$tmp" 2>/dev/null || true
        _rel_fallback "latest $ver failed verification"
        return 0
    fi
    if [ "$need_sums" = sums ]; then
        if ! curl -fsSL --max-time 60 "https://github.com/$repo/releases/download/$tag/SHA256SUMS.txt" \
            -o "$tmp/SHA256SUMS.txt" 2>/dev/null; then
            trace_lifecycle "harness" "refused:harness-release:$name:sums-unreadable:$ver (fail closed: nothing installed)"
            rm -rf "$tmp" 2>/dev/null || true
            _rel_fallback "SHA256SUMS.txt for $ver could not be fetched"
            return 0
        fi
        sums_line="$(awk -v a="$asset" '$2 == a || $2 == "*" a { print $1; exit }' "$tmp/SHA256SUMS.txt" 2>/dev/null)"
        if [ "$sums_line" != "$want" ]; then
            trace_lifecycle "harness" "refused:harness-release:$name:sums-mismatch:$asset@$ver:digest=$want:sums=${sums_line:-none} (fail closed: nothing installed)"
            rm -rf "$tmp" 2>/dev/null || true
            _rel_fallback "latest $ver: SHA256SUMS.txt disagrees with the published digest"
            return 0
        fi
    fi
    if ! tar -xzf "$tmp/$asset" -C "$tmp" "$bin" 2>/dev/null || [ ! -x "$tmp/$bin" ]; then
        rm -rf "$tmp" 2>/dev/null || true
        _rel_fallback "the verified $asset holds no executable $bin"
        return 0
    fi
    # Atomic on the cache volume: a sibling sees the old binary or the verified
    # new one, never a partial file.
    mv -f "$tmp/$bin" "$path" && rm -rf "$tmp" 2>/dev/null
    if ! harness_probe "$bin" "$path"; then
        trace_lifecycle "harness" "$name $ver FAILED health probe — rolling back (order 284)"
        _rel_fallback "latest $ver failed its probe"
        return 0
    fi
    printf '%s\n' "$ver" > "$lg_file.tmp" 2>/dev/null && mv -f "$lg_file.tmp" "$lg_file"
    touch "$stamp" 2>/dev/null || true
    # Keep only the new last-good: each version is ~250 MB on the cache volume.
    local old
    for old in "$root"/*/; do
        old="${old%/}"
        [ "${old##*/}" = "$ver" ] || rm -rf "$old" 2>/dev/null || true
    done
    trace_lifecycle "install" "$name: available ($ver, latest, sha256 verified against the release digest${need_sums:+ and SHA256SUMS.txt}, recorded last-good)"
    echo "$path"
}

# _tail_flat <n> <file> — the last <n> lines of <file> on one line, newlines
# as spaces, at most 300 characters: what `tail -n | tr '\n' ' ' | cut -c1-300`
# printed, with one fork instead of three (2728-sj4h). The sentinel keeps the
# trailing newline, so the output keeps tr's trailing space.
_tail_flat() {
    local t
    t="$(tail -n "$1" -- "$2" 2>/dev/null; printf x)"
    t="${t%x}"
    t="${t//$'\n'/ }"
    printf '%s' "${t:0:300}"
}

_require_harness() {
    # $1=friendly-name  $2=npm-package  $3=bin-name  → echoes resolved path
    local name="$1" pkg="$2" bin="$3" path errlog pin spec have
    pin="$(harness_pin "$pkg" 2>/dev/null)" || pin=""
    spec="$pkg@${pin:-latest}"
    path="${NPM_CONFIG_PREFIX:-/usr/local}/bin/$bin"
    [ -x "$path" ] || path="${TILLANDSIAS_HARNESS_FALLBACK_DIR:-/usr/local/bin}/$bin"
    # A cached copy at another version than the pin is not this forge's harness.
    if [ -n "$pin" ] && [ -x "$path" ]; then
        IFS= read -r have < <("$path" --version 2>/dev/null) || true  # first line (2728-sj4h: head before)
        have="${have//[[:space:]]/}"
        if [ "$have" != "$pin" ]; then
            trace_lifecycle "harness" "$name is ${have:-unknown}, pinned $pin (2027-e2cf) — reinstalling the pin"
            path="${NPM_CONFIG_PREFIX:-/usr/local}/bin/$bin.not-the-pin"
        fi
    fi
    # Updater race (2026-07-11 gate incident): a SIBLING container's
    # background ensure_forge_harnesses replaces the shared prefix's bin
    # symlinks non-atomically, so a launch landing in that window sees the
    # harness "missing" and then races a SECOND npm against the same
    # prefix (fails in ~1s with mid-state errors). If the npm-update lock
    # is held, wait for the updater (bounded 90s; a lock is stale only
    # via the 1h reclaim path) and re-check before deciding anything.
    if [ ! -x "$path" ] && [ -d "$HOME/.cache/tillandsias-project/npm-update.lock" ]; then
        trace_lifecycle "harness" "$name not visible while updater lock held — waiting for sibling npm update"
        local waited=0
        while [ -d "$HOME/.cache/tillandsias-project/npm-update.lock" ] && [ "$waited" -lt 90 ]; do
            sleep 2
            waited=$((waited + 2))
            path="${NPM_CONFIG_PREFIX:-/usr/local}/bin/$bin"
            [ -x "$path" ] || path="${TILLANDSIAS_HARNESS_FALLBACK_DIR:-/usr/local/bin}/$bin"
            [ -x "$path" ] && break
        done
        [ -x "$path" ] && trace_lifecycle "harness" "$name appeared after ${waited}s (sibling updater)"
    fi
    if [ ! -x "$path" ]; then
        if [ -n "$pin" ]; then
            trace_lifecycle "harness" "$name: installing pinned $spec (2027-e2cf)"
        else
            trace_lifecycle "harness" "$name missing — install $spec (unpinned: this version can change with no commit; 2027-e2cf)"
        fi
        # order 559: clear any stale npm atomic-staging dir so a killed prior
        # install cannot block this one with ENOTEMPTY.
        _clear_stale_npm_staging "$pkg"
        errlog="$(mktemp /tmp/npm-install-${bin}.XXXXXX 2>/dev/null || echo /tmp/npm-install-$bin.err)"
        if ! npm install -g --no-audit --no-fund "$spec" >"$errlog" 2>&1; then
            trace_lifecycle "harness" "$name install FAILED (non-fatal): $(_tail_flat 3 "$errlog")"
            trace_lifecycle "harness" "$name install log: $errlog"
            echo "$path"
            return 0
        fi
        rm -f "$errlog" 2>/dev/null || true
        path="${NPM_CONFIG_PREFIX:-/usr/local}/bin/$bin"
        # Seed the order-284 rollback point: the first working install of a
        # fresh cache becomes last-good so a later broken @latest can revert.
        harness_record_last_good "$bin" "$pkg" 2>/dev/null || true
    fi
    if [ -x "$path" ]; then
        trace_lifecycle "install" "$name: available ($("$path" --version 2>/dev/null || echo 'unknown'))"
    fi
    echo "$path"
}

# Fatal-with-explanation path for entrypoints whose PRIMARY agent is absent.
# Prints an actionable banner (the exit_pause trap only shows a bare exit
# code) and exits 1 — callers invoke this INSTEAD of letting set -e fire.
harness_missing_fatal() {
    local name="$1" lc="${TILLANDSIAS_LIFECYCLE_LOG:-/tmp/forge-lifecycle.log}" got
    echo "" >&2
    echo "ERROR: the '$name' agent harness is not installed and its launch-time" >&2
    echo "install failed. The install's own lifecycle lines follow (2568-52k2):" >&2
    # The lines go to a file in this container and reach stderr only under
    # TILLANDSIAS_DEBUG, and the container is removed when this exits. So the
    # banner carries them itself, or the real error is lost with the container
    # (yolanda, v56.12.3.1 smoke: zero harness lines anywhere).
    got="$(grep -F '[lifecycle] harness |' "$lc" 2>/dev/null)" || got=""
    if [ -n "$got" ]; then
        # The last 12 lines, each indented two spaces: what `| tail -n 12`
        # then `| sed 's/^/  /'` printed (2748-zf5g; bash-3.2 array loop).
        local -a _hl=()
        local _l _i
        while IFS= read -r _l; do _hl[${#_hl[@]}]="$_l"; done <<<"$got"
        _i=$(( ${#_hl[@]} > 12 ? ${#_hl[@]} - 12 : 0 ))
        while [ "$_i" -lt "${#_hl[@]}" ]; do
            printf '  %s\n' "${_hl[_i]}" >&2
            _i=$((_i + 1))
        done
    else
        echo "  (no 'harness' lifecycle line was recorded in $lc)" >&2
    fi
    echo "Commonly enclave egress/proxy after a substrate reset emptied the" >&2
    echo "persistent harness cache volume." >&2
    echo "Recovery: check network/proxy, then relaunch — the install retries" >&2
    echo "at every launch. A maintenance terminal still works for diagnosis." >&2
    exit 1
}

# ── Curl-installed harnesses (order 459; opencode retired 2026-08-31) ──
# @trace spec:default-image
# Operator directive 2026-07-21: Claude Code comes from its OFFICIAL vendor
# curl installer at CONTAINER LAUNCH — not npm@latest (the order-284
# rollback class: the npm channel repeatedly broke or lagged the real
# releases, which is why order 431 wanted a pin) and not brew (Linux is
# caskless for the siblings; attestation needs a token injection that drifts
# the credential-free spec, order 435). OpenCode ALSO lived here 2026-07-21
# to 2026-08-31, but its vendor installer's check_version() exits 0 on any
# PATH-visible opencode without consulting OPENCODE_INSTALL_DIR — with the
# npm binary first on PATH the curl lane could never populate its cache
# (proven from upstream source; operator ruling: retire) — so opencode is
# npm on-demand via _require_harness. IMAGE BUILD time cannot curl — the
# enclave network/proxy does not exist during `podman build` (the original
# reason these installers "failed in the Containerfile") — so the install
# runs at LAUNCH with ephemerality + idempotency semantics:
#   - the official installer is the refresh source of truth; Claude may skip
#     it for 600s only when the same locally validated version completed a
#     prior official refresh (warm/current restarts reuse instantly);
#   - installs land on the PERSISTENT tool-cache volume
#     ($HOME/.cache/tillandsias-project), surviving container restarts;
#   - offline / proxy-down: fall back to the cached binary silently
#     (fail-soft), fatal only when no cached binary exists either — same
#     posture as the npm channel it replaces.
# Codex/Antigravity stay on npm for now (operator: "maybe later").
HARNESS_CURL_ROOT="$HOME/.cache/tillandsias-project/harness-curl"

claude_probe() {
    # Claude's native launcher checks for and may install updates even for a
    # `--version` health probe. Anthropic documents DISABLE_AUTOUPDATER=1;
    # newer releases additionally support DISABLE_UPDATES=1 as the strict
    # all-update-path guard. Scope both to probes only. The real foreground
    # Claude process inherits neither variable, so its official launch-time
    # updater remains enabled.
    local bin="$1"
    [ -x "$bin" ] \
        && timeout 30 env DISABLE_AUTOUPDATER=1 DISABLE_UPDATES=1 \
            "$bin" --version >/dev/null 2>&1
}

claude_version() {
    local bin="$1" version
    version="$(timeout 30 env DISABLE_AUTOUPDATER=1 DISABLE_UPDATES=1 \
        "$bin" --version 2>/dev/null | head -1)" || version="?"
    printf '%s\n' "${version:-?}"
}

claude_last_good_path() {
    printf '%s/claude/bin/claude\n' "$HARNESS_CURL_ROOT"
}

claude_last_good_version_file() {
    printf '%s/claude/last-good.version\n' "$HARNESS_CURL_ROOT"
}

claude_refresh_record_file() {
    printf '%s/claude/refreshed.version-epoch\n' "$HARNESS_CURL_ROOT"
}

claude_record_refresh_current() {
    local bin="$1" record version now tmp
    claude_probe "$bin" || return 1
    record="$(claude_refresh_record_file)"
    read -r version _ <<<"$(claude_version "$bin")"  # first field (2721-dr8r: awk before)
    now="$(date +%s)"
    [ -n "$version" ] || return 1
    tmp="${record}.tmp.$$"
    printf '%s %s\n' "$version" "$now" >"$tmp" 2>/dev/null \
        && mv -f -- "$tmp" "$record" 2>/dev/null
}

claude_refresh_is_current() {
    # "Current" is deliberately bounded: only a locally validated version
    # that completed the official installer recently may skip install.sh.
    # A foreground Claude launch keeps its own updater enabled; if that changes
    # the version, the version mismatch forces a new official refresh here.
    local bin="$1" record recorded_version recorded_at version now age
    local max_age="${TILLANDSIAS_CLAUDE_REFRESH_MAX_AGE_SECONDS:-600}"
    record="$(claude_refresh_record_file)"
    [ -r "$record" ] && claude_probe "$bin" || return 1
    read -r recorded_version recorded_at <"$record" || return 1
    read -r version _ <<<"$(claude_version "$bin")"  # first field (2721-dr8r: awk before)
    now="$(date +%s)"
    case "$recorded_at:$max_age" in
        *[!0-9:]* | :* | *:) return 1 ;;
    esac
    age=$((now - recorded_at))
    [ "$age" -ge 0 ] && [ "$age" -le "$max_age" ] \
        && [ "$version" = "$recorded_version" ]
}

claude_session_refresh_stamp() {
    # Background ensure + foreground require run in the same container and
    # therefore share /tmp and `$$` (Bash keeps $$ stable in subshells).
    # Sibling forge containers have isolated /tmp, while the persistent lock
    # below coalesces their simultaneous refreshes.
    printf '%s\n' "${TILLANDSIAS_CLAUDE_REFRESH_STAMP:-/tmp/tillandsias-claude-refresh.$$.done}"
}

claude_restore_cached_launcher() {
    local share="$HARNESS_CURL_ROOT/claude/share"
    local launcher="$HOME/.local/bin/claude" version
    mkdir -p "$share" "$HOME/.local/bin" "$HOME/.local/share" 2>/dev/null || true

    # The share path itself is ephemeral in each forge container. Reattach it
    # to the persistent versions/ directory before asking the official
    # installer whether an update is needed; otherwise the installer sees a
    # fresh machine and downloads the complete ~273 MB distribution again.
    if [ -e "$HOME/.local/share/claude" ] && [ ! -L "$HOME/.local/share/claude" ]; then
        rm -rf "$HOME/.local/share/claude" 2>/dev/null || true
    fi
    ln -sfn "$share" "$HOME/.local/share/claude" 2>/dev/null || true

    [ -x "$launcher" ] && return 0
    # No GNU-only -printf: strip the dirname with awk so BSD find (macOS test
    # hosts) produces the same basename list as GNU find in the Linux image.
    version="$(find "$share/versions" -mindepth 1 -maxdepth 1 -type f \
        -perm -u+x 2>/dev/null | awk -F/ '{print $NF}' \
        | LC_ALL=C sort -V)" || true
    version="${version##*$'\n'}"
    [ -n "$version" ] || return 1
    ln -sfn "$HOME/.local/share/claude/versions/$version" "$launcher" 2>/dev/null
    [ -x "$launcher" ]
}

claude_record_curl_last_good() {
    local bin="$1" last_good version_file version recorded resolved tmp
    claude_probe "$bin" || return 1
    last_good="$(claude_last_good_path)"
    version_file="$(claude_last_good_version_file)"
    read -r version _ <<<"$(claude_version "$bin")"  # first field (2721-dr8r: awk before)
    { recorded="$(<"$version_file")"; } 2>/dev/null || recorded=""
    if [ -x "$last_good" ] && [ -n "$version" ] && [ "$version" = "$recorded" ]; then
        return 0
    fi

    mkdir -p "$(dirname "$last_good")" || return 1
    resolved="$(readlink -f "$bin" 2>/dev/null || printf '%s' "$bin")"
    tmp="${last_good}.tmp.$$"
    if install -m 0755 "$resolved" "$tmp" 2>/dev/null \
        && mv -f -- "$tmp" "$last_good" 2>/dev/null; then
        printf '%s\n' "$version" >"$version_file" 2>/dev/null || true
        return 0
    fi
    rm -f -- "$tmp" 2>/dev/null || true
    return 1
}

claude_validate_or_rollback() {
    local candidate="$1" last_good
    CLAUDE_ROLLBACK_USED=0
    if claude_probe "$candidate"; then
        claude_record_curl_last_good "$candidate" >/dev/null 2>&1 || true
        CC_BIN="$candidate"
        return 0
    fi

    last_good="$(claude_last_good_path)"
    if claude_probe "$last_good"; then
        CLAUDE_ROLLBACK_USED=1
        CC_BIN="$last_good"
        trace_lifecycle "harness" "claude refresh FAILED health probe — reusing last-good"
        return 0
    fi
    return 1
}

claude_run_locked_refresh() (
    # Subshell ownership lets the lock cleanup trap cover every return and
    # HUP/INT/TERM path without overwriting the entrypoint's own traps.
    local refresh_lock="$1" result_file="$2" session_stamp="$3"
    # BASHPID needs bash >= 4 (always true in the Linux image); the $PPID
    # fallback keeps the extracted-function test harness alive on bash 3.2.
    local owner_file="$refresh_lock/owner.pid" lock_owner="${BASHPID:-$(sh -c 'echo "$PPID"')}"
    local launcher="$HOME/.local/bin/claude"
    local tmp="" errlog="" refresh_ok=0
    local installer_pid=""
    local install_timeout="${TILLANDSIAS_CLAUDE_INSTALL_TIMEOUT_SECONDS:-600}"
    case "$install_timeout" in
        *[!0-9]* | 0 | "") install_timeout=600 ;;
    esac
    mkdir "$refresh_lock" 2>/dev/null || return 75
    printf '%s\n' "$lock_owner" >"$owner_file" 2>/dev/null || true

    # shellcheck disable=SC2329 # invoked indirectly by trap
    _claude_refresh_cleanup() {
        if [ -n "$installer_pid" ]; then
            kill "$installer_pid" 2>/dev/null || true
            wait "$installer_pid" 2>/dev/null || true
        fi
        [ -n "$tmp" ] && rm -f "$tmp" 2>/dev/null || true
        [ -n "$errlog" ] && rm -f "$errlog" 2>/dev/null || true
        local _owner
        { _owner="$(<"$owner_file")"; } 2>/dev/null || _owner=""
        if [ "$_owner" = "$lock_owner" ]; then
            rm -f "$owner_file" 2>/dev/null || true
            rmdir "$refresh_lock" 2>/dev/null || true
        fi
    }
    trap _claude_refresh_cleanup EXIT
    trap 'exit 130' HUP INT TERM

    # Preserve the current validated binary before the installer is allowed to
    # replace its launcher or versions directory.
    if claude_probe "$launcher"; then
        claude_record_curl_last_good "$launcher" >/dev/null 2>&1 || true
    fi

    tmp="$(mktemp /tmp/claude-install.XXXXXX 2>/dev/null || echo /tmp/claude-install.sh)"
    errlog="$(mktemp /tmp/claude-install-log.XXXXXX 2>/dev/null || echo /tmp/claude-install.err)"
    if curl -fsSL --max-time 60 https://claude.ai/install.sh -o "$tmp" 2>"$errlog"; then
        timeout --kill-after=15 "$install_timeout" bash "$tmp" >>"$errlog" 2>&1 &
        installer_pid=$!
        if wait "$installer_pid"; then
            installer_pid=""
            [ -x "$launcher" ] && refresh_ok=1
        else
            installer_pid=""
        fi
    fi

    if claude_validate_or_rollback "$launcher"; then
        : >"$session_stamp"
        printf '%s\n' "$CC_BIN" >"$result_file"
        if [ "${CLAUDE_ROLLBACK_USED:-0}" -eq 1 ]; then
            trace_lifecycle "harness" "claude refresh rejected — reusing last-good ($(claude_version "$CC_BIN"))"
        elif [ "$refresh_ok" -eq 1 ]; then
            claude_record_refresh_current "$CC_BIN" >/dev/null 2>&1 || true
            trace_lifecycle "harness" "claude curl-install OK ($(claude_version "$CC_BIN"))"
        else
            trace_lifecycle "harness" "claude curl-install unreachable — reusing cached ($(claude_version "$CC_BIN"))"
        fi
        return 0
    fi

    trace_lifecycle "harness" "claude curl-install FAILED, no cached binary: $(_tail_flat 3 "$errlog")"
    return 1
)

curl_install_claude() {
    CC_BIN=""
    local root="$HARNESS_CURL_ROOT/claude" launcher="$HOME/.local/bin/claude"
    local refresh_lock="$root/refresh.lock" session_stamp result_file
    local refresh_status waited=0 stale_reclaimed=0
    local wait_limit="${TILLANDSIAS_CLAUDE_REFRESH_WAIT_SECONDS:-900}"
    case "$wait_limit" in
        *[!0-9]* | 0 | "") wait_limit=900 ;;
    esac
    session_stamp="$(claude_session_refresh_stamp)"
    result_file="$(mktemp /tmp/claude-refresh-result.XXXXXX 2>/dev/null \
        || echo "/tmp/claude-refresh-result.$$")"
    rm -f "$result_file" 2>/dev/null || true
    mkdir -p "$root" "$root/bin" 2>/dev/null || true
    claude_restore_cached_launcher >/dev/null 2>&1 || true

    # A different container may already have completed and validated the same
    # official version moments ago. The bounded version+epoch record makes this
    # warm/current path zero-network across launches, not merely coalesced
    # within one process.
    if claude_refresh_is_current "$launcher" \
        && claude_validate_or_rollback "$launcher"; then
        : >"$session_stamp"
        rm -f "$result_file" 2>/dev/null || true
        trace_lifecycle "harness" "claude refresh current — reusing persistent version ($(claude_version "$CC_BIN"))"
        return 0
    fi

    # The selected entrypoint calls require_claude in the foreground while
    # ensure_forge_harnesses is already refreshing in the background. A
    # successful refresh in this container satisfies both calls.
    if [ -f "$session_stamp" ] && claude_validate_or_rollback "$launcher"; then
        rm -f "$result_file" 2>/dev/null || true
        return 0
    fi

    # Serialize the official installer across both calls and across sibling
    # forge containers sharing the project tool cache.
    if claude_run_locked_refresh "$refresh_lock" "$result_file" "$session_stamp"; then
        IFS= read -r CC_BIN <"$result_file"
        rm -f "$result_file" 2>/dev/null || true
        return 0
    else
        refresh_status=$?
    fi

    if [ "$refresh_status" -ne 75 ]; then
        rm -f "$result_file" 2>/dev/null || true
        return "$refresh_status"
    fi

    if [ -d "$refresh_lock" ] \
        && [ -n "$(find "$refresh_lock" -maxdepth 0 -mmin +30 2>/dev/null)" ]; then
        rm -f "$refresh_lock/owner.pid" 2>/dev/null || true
        if rmdir "$refresh_lock" 2>/dev/null; then
            stale_reclaimed=1
        fi
    fi

    # A warm foreground launch must not wait behind the background refresh,
    # but the live launcher is mutable while that owner runs. Select only the
    # independent last-good snapshot here; never hand the foreground a symlink
    # the owner may replace between this probe and exec. Only a true cold cache
    # with no validated snapshot waits for the bounded owner result.
    if [ "$stale_reclaimed" -eq 0 ]; then
        local active_last_good
        active_last_good="$(claude_last_good_path)"
        if claude_probe "$active_last_good"; then
            CC_BIN="$active_last_good"
            rm -f "$result_file" 2>/dev/null || true
            return 0
        fi
    fi

    while [ -d "$refresh_lock" ] && [ "$waited" -lt "$wait_limit" ]; do
        sleep 1
        waited=$((waited + 1))
    done

    # A sibling completed while we waited. Reattach its persistent version
    # and use it without invoking the installer a second time.
    if [ "$stale_reclaimed" -eq 0 ]; then
        claude_restore_cached_launcher >/dev/null 2>&1 || true
        if claude_validate_or_rollback "$launcher"; then
            : >"$session_stamp"
            rm -f "$result_file" 2>/dev/null || true
            return 0
        fi
    fi

    # The owner failed without leaving a usable candidate. Make one bounded
    # retry as the new owner; the helper still guarantees lock cleanup.
    if claude_run_locked_refresh "$refresh_lock" "$result_file" "$session_stamp"; then
        IFS= read -r CC_BIN <"$result_file"
        rm -f "$result_file" 2>/dev/null || true
        return 0
    else
        refresh_status=$?
    fi
    rm -f "$result_file" 2>/dev/null || true
    return "$refresh_status"
}

require_opencode() {
    # The release tarball is the ONLY channel (2027-e2cf, operator 2026-11-08:
    # latest opencode, off npm). npm's opencode-ai stopped at 1.19.5 while
    # upstream shipped 2.x. This is NOT the vendor curl installer retired on
    # 2026-08-31: that installer's check_version() exited 0 on any opencode
    # visible on PATH, so it never populated its cache. Here we fetch the asset
    # ourselves, check its pinned sha256 and install it atomically into a
    # per-version directory. One writer, so no npm-update lock is involved.
    # 2027-e2cf: opencode is a release harness (pinned version and sha256);
    # npm's opencode-ai stopped at 1.19.5. Its directory goes first on PATH so
    # a bare `opencode` in a shell is the verified pin, not a stale npm copy.
    # Major line 1 (ruling B1): v2 is a separate product with other contracts.
    OC_BIN="$(_require_release_harness opencode opencode anomalyco/opencode 1)"
    if [ -x "$OC_BIN" ]; then
        export PATH="$(dirname "$OC_BIN"):$PATH"
    fi
    return 0
}

# 2063-nfag: GitHub's official copilot CLI (proprietary; the GitHub Copilot
# CLI License, LicenseRef-GitHub-Copilot-CLI, accepted by the operator
# 2026-11-08). Fetched at launch from upstream's releases/latest, never baked
# into an image (the licence allows redistribution only bundled), verified
# against the published digest AND SHA256SUMS.txt, last-good rollback. Only the
# copilot lane calls this, in the foreground; ensure_forge_harnesses never
# fetches it, so no other lane refreshes it.
require_copilot() {
    COPILOT_BIN="$(_require_release_harness copilot copilot github/copilot-cli 1 sums)"
    if [ -x "$COPILOT_BIN" ]; then
        export PATH="$(dirname "$COPILOT_BIN"):$PATH"
    fi
    return 0
}

require_claude() {
    if curl_install_claude && [ -n "${CC_BIN:-}" ] && [ -x "$CC_BIN" ]; then
        return 0
    fi
    CC_BIN="$(_require_harness claude-code "@anthropic-ai/claude-code" claude)"
    return 0
}

require_openspec() {
    OS_BIN="$(_require_harness openspec "@fission-ai/openspec" openspec)"
    return 0
}

# Where the forge remembers the project's pinned openspec version, on the
# persistent per-project cache, so the backgrounded ensure_forge_harnesses —
# which starts before the project is cloned and cannot read the pin — knows to
# leave openspec alone (order 1441-myz3).
openspec_pin_marker() {
    printf '%s\n' "$HOME/.cache/tillandsias-project/openspec-pin"
}

# ensure_openspec_pinned <project_dir> — make the ONE openspec on PATH the
# version the project records in openspec/cli-version (order 1441-myz3).
#
# Before this, the forge held whatever npm published last: ensure_forge_harnesses
# ran `npm install -g @fission-ai/openspec@latest` in the background into the
# same prefix the foreground `openspec init` used, and nothing recorded which
# version generated the committed /opsx sets — so every openspec release first
# appeared as launch dirt. The pin moves only through the coordinator's
# deliberate bump (scripts/lua/openspec-pin.lua bump; skills/meta-orchestration).
#
# One prefix, one writer policy: the pinned version is installed into the same
# global npm prefix every shell rc puts first on PATH (a side prefix would lose
# to it in interactive shells), under the same npm-update lock the background
# refresher holds, and the marker stops that refresher from moving it again.
# Unpinned projects are untouched. Fail-soft: on any failure the launch keeps
# the installed openspec, and openspec_init_if_absent still keeps tracked files
# unwritten.
ensure_openspec_pinned() {
    local dir="${1:-}" pin have lock waited=0
    [ -n "$dir" ] && [ -r "$dir/openspec/cli-version" ] || return 0
    { pin="$(<"$dir/openspec/cli-version")"; } 2>/dev/null || pin=""
    pin="${pin//[$' \t\r\n']/}"  # (2728-sj4h: tr -d before)
    case "$pin" in
        ''|*[!0-9.]*|.*|*.|*..*)
            echo "[entrypoint] WARNING: openspec/cli-version is not a version ('$pin') — keeping the installed openspec" >&2
            return 0 ;;
    esac
    mkdir -p "$HOME/.cache/tillandsias-project" 2>/dev/null || true
    printf '%s\n' "$pin" >"$(openspec_pin_marker)" 2>/dev/null || true
    if [ -n "${OS_BIN:-}" ] && [ -x "$OS_BIN" ]; then
        have="$("$OS_BIN" --version 2>/dev/null)" || true; have="${have##*$'\n'}"  # last line (2738-x9yj)
        if [ "$have" = "$pin" ]; then
            trace_lifecycle "openspec" "pinned $pin already installed"
            return 0
        fi
    fi
    lock="$HOME/.cache/tillandsias-project/npm-update.lock"
    while ! mkdir "$lock" 2>/dev/null; do
        if [ "$waited" -ge 120 ]; then
            trace_lifecycle "openspec" "npm-update lock still held after ${waited}s — installing the pin anyway"
            lock=""
            break
        fi
        sleep 2
        waited=$((waited + 2))
    done
    if npm install -g --no-audit --no-fund "@fission-ai/openspec@$pin" >/dev/null 2>&1; then
        OS_BIN="${NPM_CONFIG_PREFIX:-/usr/local}/bin/openspec"
        have="$("$OS_BIN" --version 2>/dev/null)" || true; have="${have##*$'\n'}"  # last line (2738-x9yj)
    else
        have=""
    fi
    [ -n "$lock" ] && rm -rf "$lock"
    if [ "$have" = "$pin" ]; then
        trace_lifecycle "openspec" "installed pinned $pin"
    else
        echo "[entrypoint] WARNING: could not install openspec $pin (project pin) — /opsx commands run on '${have:-unknown}'" >&2
        trace_lifecycle "openspec" "pinned install of $pin FAILED (have '${have:-none}')"
    fi
    return 0
}

# openspec_init_if_absent <project_dir> [tool] — give a checkout its /opsx
# commands WITHOUT touching tracked files (order 1422-w3p8).
#
# `openspec init --tools <t>` REWRITES <t>'s command/skill set whenever it is
# already on disk, with whatever templates the installed CLI carries — and the
# forge refreshes that CLI to @latest at every launch. So the first launch after
# any openspec release rewrote ~18-22 tracked files and the forge started dirty
# (operator ruling 2026-09-27: that dirt "should not exist"; reverses order
# 540's commit-the-sync decision). Measured in a scratch repo with CLI 1.13.2:
# init for a tool whose set is ABSENT only CREATES files and leaves other tools'
# sets and an existing openspec/ alone; a bare `init` refreshes EVERY configured
# tool. Hence: run init only when there is nothing of that tool's set to
# rewrite. Moving the generated set to a new CLI version is a deliberate
# `openspec update` + commit, never a side effect of launching.
openspec_init_if_absent() {
    local dir="${1:-}" tool="${2:-}" out
    [ -n "$dir" ] && [ -n "${OS_BIN:-}" ] && [ -x "$OS_BIN" ] || return 0
    case "$tool" in
        claude)
            if compgen -G "$dir/.claude/commands/opsx/*.md" >/dev/null \
                || compgen -G "$dir/.claude/skills/openspec-*/SKILL.md" >/dev/null; then
                trace_lifecycle "openspec" "init skipped: claude opsx set present (1422-w3p8)"
                return 0
            fi ;;
        opencode)
            if compgen -G "$dir/.opencode/commands/opsx-*.md" >/dev/null \
                || compgen -G "$dir/.opencode/skills/openspec-*/SKILL.md" >/dev/null; then
                trace_lifecycle "openspec" "init skipped: opencode opsx set present (1422-w3p8)"
                return 0
            fi ;;
        "")
            # bare init refreshes every tool already configured in the tree
            if [ -d "$dir/openspec" ]; then
                trace_lifecycle "openspec" "init skipped: openspec/ present (1422-w3p8)"
                return 0
            fi ;;
    esac
    if ! out=$(cd "$dir" && "$OS_BIN" init ${tool:+--tools "$tool"} </dev/null 2>&1); then
        echo "[entrypoint] WARNING: OpenSpec init failed — /opsx commands may not work" >&2
        echo "[entrypoint] $out" >&2
    fi
    return 0
}

require_codex() {
    # 3071-q44e: the promoted slot first; the shared prefix is the first-run
    # and fallback path.
    local slot_bin
    slot_bin="$(codex_slot_root)/current/bin/codex"
    if [ -x "$slot_bin" ] && codex_code_mode_host_present "$slot_bin"; then
        CX_BIN="$slot_bin"
        trace_lifecycle "install" "codex: available ($("$CX_BIN" --version 2>/dev/null || echo 'unknown'), slot $(basename "$(readlink -f -- "$(codex_slot_root)/current")"))"
        return 0
    fi
    CX_BIN="$(_require_harness codex "@openai/codex" codex)"
    return 0
}

# 3071-q44e: codex is refreshed into slots, never in place. npm replaces a
# package tree even at the same version, and a codex started during that
# rewrite cannot spawn its code-mode host. The refresh installs @latest into a
# NEW slot and points `next` at it once it runs; the next launch, before its
# own refresh starts, points `current` at `next`. A slot is never written once
# `next` names it, and the two before `current` are kept for a codex still
# running from one of them.
codex_slot_root() {
    printf '%s\n' "${PROJECT_CACHE:-$HOME/.cache/tillandsias-project}/npm/codex"
}

codex_promote_staged() {
    local root nxt cur keep d
    root="$(codex_slot_root)"
    nxt="$(readlink -- "$root/next" 2>/dev/null)" || return 0
    [ -n "$nxt" ] && [ -x "$root/$nxt/bin/codex" ] || { rm -f -- "$root/next"; return 0; }
    cur="$(readlink -- "$root/current" 2>/dev/null)" || cur=""
    if [ "$nxt" != "$cur" ]; then
        ln -sfn -- "$nxt" "$root/current.tmp" && mv -fT -- "$root/current.tmp" "$root/current" || return 0
        trace_lifecycle "harness" "codex: switched to staged $nxt (was ${cur:-the shared prefix})"
    fi
    rm -f -- "$root/next"
    # Keep current and the two newest before it.
    keep=0
    for d in $(ls -1dt -- "$root"/slot-* 2>/dev/null); do
        [ "$(basename "$d")" = "$nxt" ] && continue
        keep=$((keep + 1))
        [ "$keep" -le 2 ] || rm -rf -- "$d"
    done
    return 0
}

# codex_stage_refresh <npm-bin> — install @openai/codex@latest into a new slot
# and name it `next` when it runs and carries its code-mode host. Called under
# ensure_forge_harnesses' npm-update lock.
codex_stage_refresh() {
    local npm_bin="$1" root slot cur have want
    root="$(codex_slot_root)"
    mkdir -p -- "$root" || return 1
    cur="$(readlink -f -- "$root/current" 2>/dev/null)" || cur=""
    slot="slot-$(date -u +%Y%m%dt%H%M%Sz)-$$"
    if ! "$npm_bin" install -g --prefix "$root/$slot" --no-audit --no-fund "@openai/codex@latest" >/dev/null 2>&1; then
        rm -rf -- "${root:?}/$slot"
        trace_lifecycle "harness" "npm update failed for @openai/codex (non-fatal, using current)"
        return 1
    fi
    IFS= read -r have < <("$root/$slot/bin/codex" --version 2>/dev/null) || have=""
    if [ -z "$have" ] || ! codex_code_mode_host_present "$root/$slot/bin/codex"; then
        rm -rf -- "${root:?}/$slot"
        trace_lifecycle "harness" "@openai/codex@latest staged slot failed its probe (${have:-no --version}); keeping current"
        return 1
    fi
    if [ -n "$cur" ] && [ -x "$cur/bin/codex" ]; then
        IFS= read -r want < <("$cur/bin/codex" --version 2>/dev/null) || want=""
        if [ "$have" = "$want" ]; then
            rm -rf -- "${root:?}/$slot"
            trace_lifecycle "harness" "codex: current is already $have"
            return 0
        fi
    fi
    ln -sfn -- "$slot" "$root/next.tmp" && mv -fT -- "$root/next.tmp" "$root/next"
    trace_lifecycle "harness" "codex: staged $have as $slot; the next launch switches to it"
}

# codex_code_mode_host_present <codex-bin> — 0 when the @openai/codex install
# that <codex-bin> runs carries its platform package's musl code-mode host,
# which codex runs every shell command through (3071-q44e). npm nests the
# platform package under the package or hoists it beside it; both are looked
# at. A binary outside an npm @openai/codex package cannot be judged and
# answers 0: the run reports its own error.
codex_code_mode_host_present() {
    local real pkg
    real="$(readlink -f -- "$1" 2>/dev/null)" || return 0
    case "$real" in
        */node_modules/@openai/codex/*) pkg="${real%%/node_modules/@openai/codex/*}/node_modules/@openai/codex" ;;
        *) return 0 ;;
    esac
    compgen -G "$pkg/node_modules/@openai/codex-linux-*/vendor/*-unknown-linux-musl/bin/codex-code-mode-host" >/dev/null && return 0
    compgen -G "${pkg%/codex}/codex-linux-*/vendor/*-unknown-linux-musl/bin/codex-code-mode-host" >/dev/null && return 0
    return 1
}

# require_antigravity: install the Antigravity CLI (agy) if absent. Unlike the
# npm harnesses, agy ships via the official installer script — download WITH A
# TIMEOUT then run it (never `curl | bash`), retrying 3x with backoff
# (order 307: one-shot curl was fragile against transient proxy/network
# issues). Shared by the forge entrypoint AND the ephemeral login container
# (`tillandsias --agy-login` failed exit-2 when the login container assumed
# agy was pre-installed — operator repro 2026-07-15).
#
# 1968-2wpe: MEASURED on yoga 2026-11-02, the install went to /usr/local/bin,
# which dies with the --rm container, so every launch downloaded agy again
# (5.7 / 6.2 s). It now lands on the PERSISTENT tool-cache volume
# ($HARNESS_CURL_ROOT/agy/bin), which is put first on PATH; a present binary
# is not re-fetched, and `agy update` runs at most once per
# TILLANDSIAS_AGY_REFRESH_SECS (default one day), stamped beside it.
require_antigravity() {
    local _target_dir="$HARNESS_CURL_ROOT/agy/bin"
    local _stamp="$HARNESS_CURL_ROOT/agy/last-refresh.epoch"
    local _refresh="${TILLANDSIAS_AGY_REFRESH_SECS:-86400}"
    mkdir -p "$_target_dir" 2>/dev/null || true
    case ":$PATH:" in *":$_target_dir:"*) ;; *) export PATH="$_target_dir:$PATH" ;; esac

    if command -v agy >/dev/null 2>&1; then
        local _now _last
        _now="$(date +%s)"
        { _last="$(<"$_stamp")"; } 2>/dev/null || _last=0
        case "$_last" in ''|*[!0-9]*) _last=0 ;; esac
        if [ $(( _now - _last )) -lt "$_refresh" ]; then
            trace_lifecycle "tools" "agy cached (refreshed $(( _now - _last ))s ago, next after ${_refresh}s)"
            return 0
        fi
        trace_lifecycle "tools" "agy refresh (update)"
        agy update >/dev/null 2>&1 || true
        printf '%s\n' "$_now" > "$_stamp" 2>/dev/null || true
        return 0
    fi

    local _agy_installer _agy_url="https://antigravity.google/cli/install.sh"
    local _attempt _max_attempts=3 _delay="${TILLANDSIAS_AGY_RETRY_DELAY_S:-2}" _agy_err
    # 3022-zp9b: the failing step's own stderr (last lines), for the caller's
    # error; AGY_INSTALL_STEP says which step failed: download or installer.
    AGY_INSTALL_ERROR="" AGY_INSTALL_STEP=""

    for _attempt in 1 2 3; do
        trace_lifecycle "tools" "agy install attempt $_attempt/$_max_attempts"
        _agy_installer="$(mktemp 2>/dev/null)"
        _agy_err="$(mktemp 2>/dev/null)" || _agy_err=/dev/null
        if [ -n "$_agy_installer" ] && curl -fsSL --max-time 90 "$_agy_url" -o "$_agy_installer" 2>"$_agy_err"; then
            if bash "$_agy_installer" --dir "$_target_dir" 2>"$_agy_err"; then
                rm -f "$_agy_installer" "$_agy_err" 2>/dev/null || true
                date +%s > "$_stamp" 2>/dev/null || true
                command -v agy >/dev/null 2>&1 && return 0
                [ -x "$_target_dir/agy" ] && return 0
                AGY_INSTALL_STEP=installer
                printf 'the installer exited 0 but left no agy in %s\n' "$_target_dir" > "$_agy_err" 2>/dev/null || true
            else
                AGY_INSTALL_STEP=installer
            fi
        else
            AGY_INSTALL_STEP=download
        fi
        AGY_INSTALL_ERROR="$(tail -n 5 "$_agy_err" 2>/dev/null)"
        [ "$_agy_err" = /dev/null ] || rm -f "$_agy_err" 2>/dev/null || true
        rm -f "$_agy_installer" 2>/dev/null || true
        trace_lifecycle "tools" "agy install attempt $_attempt failed at the $AGY_INSTALL_STEP: ${AGY_INSTALL_ERROR//$'\n'/ | } (retry in ${_delay}s)"
        sleep "$_delay" 2>/dev/null || true
        _delay=$(( _delay * 2 ))
    done

    command -v agy >/dev/null 2>&1 && return 0
    [ -x "$_target_dir/agy" ] && return 0
    return 1
}

# ── On-demand userspace tools (Homebrew, attested formulae only) ──
# @trace spec:default-image
# Plan order 294 (operator-approved 2026-07-11): every command in
# /usr/local/lib/tillandsias/brew-tools-allowlist.txt that is not already
# on PATH gets a shim in a LAST-on-PATH dir. Running the command installs
# it on first use through tillandsias-brew-shim-exec (homebrew-core
# formulae only, Sigstore attestation verification REQUIRED), then execs
# it transparently — distro-style "command-not-found" UX, but it actually
# installs. TILLANDSIAS_BREW_SHIMS=0 disables shim generation;
# TILLANDSIAS_BREW_AUTOINSTALL=0 makes shims print the
# `brew install <formula>` hint instead of installing.
install_brew_shims() {
    local allowlist="/usr/local/lib/tillandsias/brew-tools-allowlist.txt"
    local shim_dir="$HOME/.local/share/tillandsias/brew-shims"
    [ -f "$allowlist" ] || return 0
    [ -x /usr/local/bin/tillandsias-brew-shim-exec ] || return 0
    mkdir -p "$shim_dir" 2>/dev/null || return 0
    local cmd formula
    while read -r cmd formula _; do
        case "$cmd" in \#*|"") continue ;; esac
        [ -n "$formula" ] || continue
        # Real tool already present (image-baked or previously installed):
        # no shim. The shim dir is last on PATH anyway, so this is belt
        # and suspenders against confusing `command -v` output.
        command -v "$cmd" >/dev/null 2>&1 && continue
        [ -e "$shim_dir/$cmd" ] && continue
        printf '#!/bin/bash\nexec /usr/local/bin/tillandsias-brew-shim-exec %q %q "$@"\n' \
            "$cmd" "$formula" > "$shim_dir/$cmd" 2>/dev/null || continue
        chmod +x "$shim_dir/$cmd" 2>/dev/null || true
    done < "$allowlist"
    export PATH="$PATH:$shim_dir"
    trace_lifecycle "tools" "on-demand brew shims ready ($shim_dir)"
}

if [ "${TILLANDSIAS_BREW_SHIMS:-1}" != "0" ]; then
    install_brew_shims || true
fi

# ── Flaky-optional installs, in the background (order 1951-vv5m) ──
# Operator direction 2026-11-01: separate the flaky installs into their own
# family, install them as background processes with longer timeouts, and make
# their first-use shims aware they may still be installing. The audit that
# classified each install: plan/issues/flaky-optional-installs-audit-2026-11-01-yoga.md.
# lib-flaky-installs.sh holds the runner and the shim writer.

# The Python and Node dev tools forge-base used to install at BUILD time, where
# a stalled PyPI read held the whole image build (macuahuitl 2026-11-01).
# Idempotent: a second start with every binary present does nothing.
ensure_forge_dev_tools() {
    export PYTHONUSERBASE="${PYTHONUSERBASE:-$PROJECT_CACHE/pip-user}"
    local need=0 b
    for b in pyright bandit; do [ -x "$PYTHONUSERBASE/bin/$b" ] || need=1; done
    if [ "$need" -eq 1 ]; then
        pip3 install --user --timeout 30 --retries 2 --no-cache-dir \
            pyright==1.1.410 \
            bandit==1.9.2 || return 1
    fi
    need=0
    for b in tsc typescript-language-server prettier eslint markdownlint; do
        [ -x "${NPM_CONFIG_PREFIX:-/usr/local}/bin/$b" ] || need=1
    done
    if [ "$need" -eq 1 ]; then
        npm install -g --no-audit --no-fund \
            typescript@6.0.3 \
            typescript-language-server@5.3.0 \
            prettier@3.8.3 \
            eslint@10.4.1 \
            markdownlint-cli@0.48.0 || return 1
    fi
    return 0
}

# start_flaky_installs — returns at once. Every member runs
# detached under TILLANDSIAS_FLAKY_INSTALL_TIMEOUT_S with a status file; the
# tools a member installs get a first-use shim LAST on PATH that waits or says
# "still installing" instead of command-not-found.
FLAKY_SHIM_DIR="$HOME/.local/share/tillandsias/flaky-shims"
export TILLANDSIAS_FLAKY_LOG="${TILLANDSIAS_FLAKY_LOG:-/tmp/forge-lifecycle.log}"
start_flaky_installs() {
    local t
    [ -r /usr/local/lib/tillandsias/lib-flaky-installs.sh ] || {
        trace_lifecycle "tools" "lib-flaky-installs.sh missing; running the dev-tool installs in the background without status"
        ensure_forge_prebuilt_tools >>/tmp/forge-lifecycle.log 2>&1 &
        return 0
    }
    # shellcheck source=/dev/null
    . /usr/local/lib/tillandsias/lib-flaky-installs.sh
    export PYTHONUSERBASE="${PYTHONUSERBASE:-$PROJECT_CACHE/pip-user}"
    case ":$PATH:" in *":$PYTHONUSERBASE/bin:"*) ;; *) export PATH="$PYTHONUSERBASE/bin:$PATH" ;; esac
    for t in pyright bandit tsc typescript-language-server prettier eslint markdownlint; do
        command -v "$t" >/dev/null 2>&1 || flaky_install_shim "$t" dev-tools "$FLAKY_SHIM_DIR"
    done
    for t in cargo-nextest cargo-chef cargo-watch cargo-audit wasm-pack typos watchexec \
        cargo-upgrade cargo-expand cargo-criterion cargo-wasi cargo-outdated trunk \
        cargo-llvm-cov cargo-semver-checks actionlint vale wasmtime dart marksman; do
        command -v "$t" >/dev/null 2>&1 || flaky_install_shim "$t" prebuilt-tools "$FLAKY_SHIM_DIR"
    done
    case ":$PATH:" in *":$FLAKY_SHIM_DIR:"*) ;; *) export PATH="$PATH:$FLAKY_SHIM_DIR" ;; esac
    flaky_install_start dev-tools ensure_forge_dev_tools
    flaky_install_start prebuilt-tools ensure_forge_prebuilt_tools
    # The OpenSpec pin stays in the FOREGROUND for now: openspec_init_if_absent
    # must run on the pinned CLI (1441-myz3, scripts/lua/test-openspec-pin.lua case
    # 10). Moving it here needs the init chained behind it; see the audit.
    trace_lifecycle "tools" "flaky-optional installs started in the background (status: $(flaky_status_dir))"
    return 0
}

# ── OpenCode config overlay ─────────────────────────────────
# @trace spec:browser-isolation-tray-integration, spec:opencode-web-session-otp, spec:layered-tools-overlay
# The Containerfile bakes a minimal stub at ~/.config/opencode/config.json
# (just `{ "autoupdate": false }`). Replace it with the host-mounted overlay
# so MCPs, instructions, dark theme, and the enclave-local ollama baseURL
# all take effect. Without this step the stub wins and OpenCode reports
# "Model not found" because the provider list is empty. Idempotent.
apply_opencode_config_overlay() {
    local overlay_cfg="/home/forge/.config-overlay/opencode/config.json"
    local overlay_tui="/home/forge/.config-overlay/opencode/tui.json"
    local user_cfg="/home/forge/.config/opencode/config.json"
    local user_tui="/home/forge/.config/opencode/tui.json"
    mkdir -p "$(dirname "$user_cfg")"
    if [ -f "$overlay_cfg" ]; then
        cp -f "$overlay_cfg" "$user_cfg"
        trace_lifecycle "config" "opencode config overlay applied"
    fi
    if [ -f "$overlay_tui" ]; then
        cp -f "$overlay_tui" "$user_tui"
    fi
}

# _apply_mcp_overlay <who> <overlay> <file> — merge the overlay's .mcpServers
# into <file> (jq `*`, recursive), or install the overlay when <file> is absent
# or empty. agent-config-seed.lua's `mcp-merge` does the JSON (2720-b9aj,
# paying forge-helper-shell: three copies of this body forked jq three times
# each); this keeps the presence check, the traces and the write. <who> names
# the traces: "claude", "antigravity", "copilot".
_apply_mcp_overlay() {
    local who="$1" overlay_cfg="$2" user_cfg="$3" rc=0
    [ -f "$overlay_cfg" ] || return 0
    AGENT_SEED_OVERLAY="$overlay_cfg" _agent_seed_write "$user_cfg" mcp-merge || rc=$?
    case "$rc" in
        0) trace_lifecycle "config" "$who MCP overlay applied" ;;
        3) trace_lifecycle "config" "$who MCP overlay invalid; existing config preserved"; return 1 ;;
        2) trace_lifecycle "config" "${4:-$who config} invalid; existing file preserved"; return 1 ;;
        *) return 1 ;;
    esac
}

# ── Claude config overlay ───────────────────────────────────
# @trace spec:forge-environment-discoverability, order:568
# Claude stores credentials, project state, and MCP registration in one file.
# Merge only the forge MCP servers so restoring OAuth state remains lossless.
apply_claude_config_overlay() {
    local overlay_root="${TILLANDSIAS_CONFIG_OVERLAY_ROOT:-/home/forge/.config-overlay}"
    _apply_mcp_overlay claude "$overlay_root/claude/mcp.json" "${CLAUDE_CONFIG_FILE:-$HOME/.claude.json}"
}

# ── Antigravity config overlay ──────────────────────────────
# @trace spec:forge-environment-discoverability, order:1678-62p7
# Antigravity reads MCP configuration from ~/.gemini/config/mcp_config.json.
# Merge the forge MCP servers into the user configuration.
apply_antigravity_config_overlay() {
    local overlay_root="${TILLANDSIAS_CONFIG_OVERLAY_ROOT:-/home/forge/.config-overlay}"
    _apply_mcp_overlay antigravity "$overlay_root/antigravity/mcp_config.json" \
        "${AGY_MCP_CONFIG_FILE:-$HOME/.gemini/config/mcp_config.json}"
}

# 2063-nfag: the copilot lane's MCP servers (forge-plan, project-info,
# host-browser, git-tools), merged into $COPILOT_HOME/mcp-config.json the same
# way as the antigravity overlay. The built-in GitHub MCP server stays off
# (--disable-builtin-mcps in the entrypoint): git goes through the mirror.
apply_copilot_config_overlay() {
    local overlay_root="${TILLANDSIAS_CONFIG_OVERLAY_ROOT:-/home/forge/.config-overlay}"
    _apply_mcp_overlay copilot "$overlay_root/copilot/mcp-config.json" \
        "${COPILOT_HOME:-$HOME/.copilot}/mcp-config.json" "copilot MCP config"
}

# _agent_seed <mode> [args...] — run lua/agent-config-seed.lua (beside this
# file in a checkout, /usr/local/lib/tillandsias/lua/ in the image) on the plan
# binary's helper runner (2719-rjry, paying forge-helper-shell: the seed_*
# functions below forked jq, sed, grep and tail). The file it reads is passed as
# AGENT_SEED_FILE, and only when it is non-empty: absence is decided here.
# Non-zero, with one stderr line naming why, when there is no runner, no
# module, or it failed: a seed that did not happen is NAMED, never silent.
_agent_seed() {
    local run lua="" c
    run="$(command -v tillandsias-plan 2>/dev/null || true)"
    [ -n "$run" ] || run="${FORGE_EXPERTS_BIN_DIR:-$HOME/.local/bin}/tillandsias-plan"
    if [ ! -x "$run" ]; then
        printf 'note:agent-config-seed:no-runner:%s (no tillandsias-plan to run lua/agent-config-seed.lua)\n' "$1" >&2
        return 1
    fi
    for c in "${BASH_SOURCE[0]%/*}/lua/agent-config-seed.lua" /usr/local/lib/tillandsias/lua/agent-config-seed.lua; do
        if [ -r "$c" ]; then lua="$c"; break; fi
    done
    if [ -z "$lua" ]; then
        printf 'note:agent-config-seed:no-module:%s\n' "$1" >&2
        return 1
    fi
    "$run" script run --helper "$lua" -- "$@" 2>/dev/null || {
        printf 'note:agent-config-seed:failed:%s\n' "$1" >&2
        return 1
    }
}

# _agent_seed_write <file> <mode> [args...] — replace <file> (0600, through a
# temp file and mv, as the jq bodies did) with what agent-config-seed.lua
# prints for it. 0 written; 4 nothing to change; 1 failed; 2 the file is not a
# JSON object; 3 the overlay is unusable (pretooluse). Nothing is written
# unless the helper answered.
_agent_seed_write() {
    local cfg="$1" out tmp src=""
    shift
    mkdir -p "$(dirname "$cfg")" || return 1
    [ -s "$cfg" ] && src="$cfg"
    out="$(AGENT_SEED_FILE="$src" _agent_seed "$@")" || return 1
    case "$out" in
        keep) return 4 ;;
        not-object) return 2 ;;
        bad-overlay) return 3 ;;
        '') printf 'note:agent-config-seed:empty:%s\n' "$1" >&2; return 1 ;;
    esac
    tmp="$(mktemp "${cfg}.tmp.XXXXXX")" || return 1
    printf '%s\n' "$out" >"$tmp" || { rm -f "$tmp"; return 1; }
    chmod 600 "$tmp"
    mv -f "$tmp" "$cfg"
}

# Seed first-run state so a FRESH forge's claude never blocks on an
# interactive dialog (2026-08-31, coordinator-minted sessions — THREE
# blockers found across the live rounds, each invisible until the one
# before it was seeded): the theme/onboarding picker, the workspace-trust
# dialog (seeded per-project separately), and the
# --dangerously-skip-permissions consent dialog, which held round 3 until
# the operator came home from dinner and pressed allow. Idempotent and
# additive:
# only absent keys are seeded, so a config restored from the provider
# vault document keeps whatever the operator chose there.
seed_claude_first_run_defaults() {
    local user_cfg="${CLAUDE_CONFIG_FILE:-$HOME/.claude.json}"
    _agent_seed_write "$user_cfg" first-run || return 1
    trace_lifecycle "config" "claude first-run defaults seeded (onboarding, theme)"
}

# @trace spec:default-image, order:1437-y2wu
# Pre-accept the "Bypass Permissions mode" dialog. Operator directive
# 2026-09-27, verbatim: "we want to skip that bypass permissions
# confirmation, and pre-accept it ... for all projects, for all harnesses."
# This SUPERSEDES the bypass half of the 2026-08-31 "prompt once, then vault
# it" directive (claude-approvals-vault.sh keeps that job for workspace
# trust, theme and onboarding, which remain valid one-time prompts): a fresh
# image, a fresh container, or a Vault wipe must never show the dialog, and
# pre-acceptance has to come from a launch-time SEED — not from a value only
# a previous session's watcher happened to harvest into Vault.
#
# Two consent records, because it is unverified which one the installed
# Claude Code actually reads (open question 5, plan/issues/
# operator-directives-reset-survivors-and-harness-bypass-2026-09-27.md): the
# seed writes BOTH.
#   - bypassPermissionsModeAccepted: true in ~/.claude.json (the same
#     document claude-approvals-vault.sh restores/harvests)
#   - skipDangerousModePermissionPrompt: true in ~/.claude/settings.json
#     (measured on the operator's own host as the key that suppresses the
#     dialog there)
#
# FORGE-GATED, exactly like --dangerously-skip-permissions itself (the forge
# is the sandbox that makes the bypass acceptable — cap-drop=ALL, no-new-
# privileges, enclave-only egress, credential quarantine; a non-forge
# invocation keeps Claude's stock permission posture and this function
# writes nothing at all, touching neither file).
#
# Idempotent and additive, like seed_claude_first_run_defaults above: only an
# ABSENT key is seeded, so an existing explicit value (including an explicit
# `false` a config already carries) is never overwritten, and a config
# restored from Vault afterward cannot revoke what this seed wrote (vault
# restore's `$v * .` gives the live config priority — see
# claude-approvals-vault.sh::restore_approvals).
seed_claude_bypass_consent() {
    [ "${TILLANDSIAS_HOST_KIND:-}" = "forge" ] || return 0

    local user_cfg="${CLAUDE_CONFIG_FILE:-$HOME/.claude.json}"
    local settings_cfg="${CLAUDE_SETTINGS_FILE:-$HOME/.claude/settings.json}"

    # PRESENCE (has()), never truthiness: an existing explicit `false` is
    # kept, exactly the overwrite the additive contract forbids (`bypass`).
    _agent_seed_write "$user_cfg" bypass bypassPermissionsModeAccepted || return 1
    _agent_seed_write "$settings_cfg" bypass skipDangerousModePermissionPrompt || return 1

    trace_lifecycle "config" "claude bypass-permissions consent seeded (forge)"
}

# seed_claude_pretooluse_hook — order 1443-we89, THE TEMPORARY BRIDGE. Merge the
# image's PreToolUse (matcher Bash) entry, which runs
# /usr/local/lib/tillandsias/bash-policy-hook (1750-a4re: the image ships the
# decider and the hook fails closed without it), into ~/.claude/settings.json, so every Claude session
# in a forge on ANY project has its Bash commands checked (operator ruling 1,
# 2026-09-27: "Commit the hook to the project"; the forge overlay carries it
# for projects that are not Tillandsias). Additive: every other setting and
# hook is kept, and the entry is added once (idempotent). Forge-only.
# TILLANDSIAS_PRETOOLUSE_HOOK=off disables the classifier without editing this.
seed_claude_pretooluse_hook() {
    [ "${TILLANDSIAS_HOST_KIND:-}" = "forge" ] || return 0
    local overlay_root="${TILLANDSIAS_CONFIG_OVERLAY_ROOT:-/home/forge/.config-overlay}"
    local overlay_cfg="$overlay_root/claude/settings.json"
    local settings_cfg="${CLAUDE_SETTINGS_FILE:-$HOME/.claude/settings.json}"
    local rc=0
    [ -f "$overlay_cfg" ] || return 0
    # Kept when the overlay's own hook command is already there. 1750-a4re:
    # the pre-1750 entry running the bare `tillandsias-plan policy
    # classify-bash --hook` (a settings.json restored from the approvals vault
    # still carries it, and it exits 127 in a forge with no binary on PATH) is
    # dropped before the overlay's is appended (`pretooluse`).
    AGENT_SEED_OVERLAY="$overlay_cfg" _agent_seed_write "$settings_cfg" pretooluse || rc=$?
    case "$rc" in
        0) ;;
        4) return 0 ;;
        2) trace_lifecycle "config" "claude settings.json is not a JSON object; PreToolUse hook NOT seeded"; return 1 ;;
        3) trace_lifecycle "config" "claude PreToolUse overlay invalid; hook NOT seeded"; return 1 ;;
        *) return 1 ;;
    esac
    trace_lifecycle "config" "claude PreToolUse Bash bridge seeded (forge)"
}

# seed_claude_sessionstart_hook — order 3074-nr74. Merge the image's
# SessionStart entry (tillandsias-plan policy session-start --hook, which adds
# the project's plan/resume.md first section, or nothing) into
# ~/.claude/settings.json, the same additive, idempotent way as the PreToolUse
# bridge above. Forge-only.
seed_claude_sessionstart_hook() {
    [ "${TILLANDSIAS_HOST_KIND:-}" = "forge" ] || return 0
    local overlay_root="${TILLANDSIAS_CONFIG_OVERLAY_ROOT:-/home/forge/.config-overlay}"
    local overlay_cfg="$overlay_root/claude/settings.json"
    local settings_cfg="${CLAUDE_SETTINGS_FILE:-$HOME/.claude/settings.json}"
    local rc=0
    [ -f "$overlay_cfg" ] || return 0
    AGENT_SEED_OVERLAY="$overlay_cfg" _agent_seed_write "$settings_cfg" sessionstart || rc=$?
    case "$rc" in
        0) ;;
        4) return 0 ;;
        2) trace_lifecycle "config" "claude settings.json is not a JSON object; SessionStart hook NOT seeded"; return 1 ;;
        3) trace_lifecycle "config" "claude SessionStart overlay invalid; hook NOT seeded"; return 1 ;;
        *) return 1 ;;
    esac
    trace_lifecycle "config" "claude SessionStart resume hook seeded (forge)"
}

# @trace order:2017-wtbr
# Sub-agent worktrees start from the session's HEAD, not the remote default.
# Claude Code's default worktree.baseRef ("fresh") branches from origin/HEAD,
# which in a forge clone names the mirror's default branch (usually main), so
# a sub-agent's isolated worktree started there instead of on the branch the
# session works on. "head" is the documented setting for exactly this
# (code.claude.com/docs/en/worktrees, "Choose the base branch"); it changes
# nothing else. An explicit worktree.baseRef already in settings is kept.
seed_claude_worktree_base_head() {
    [ "${TILLANDSIAS_HOST_KIND:-}" = "forge" ] || return 0
    local settings_cfg="${CLAUDE_SETTINGS_FILE:-$HOME/.claude/settings.json}"
    local rc=0
    _agent_seed_write "$settings_cfg" worktree-base || rc=$?
    case "$rc" in
        0) ;;
        4) return 0 ;;
        2) trace_lifecycle "config" "claude settings.json is not a JSON object; worktree.baseRef NOT seeded"; return 1 ;;
        *) return 1 ;;
    esac
    trace_lifecycle "config" "claude worktree.baseRef=head seeded (forge)"
}

# Pre-trust the forge project folder (2026-08-31, minted-session blocker #2:
# after the theme picker was seeded away, claude's workspace-trust dialog —
# "Yes, I trust this folder / Enter to confirm" — blocked the prompt next).
# Inside a forge the folder is a fresh clone from OUR OWN mirror into an
# isolated container; the trust question is answered by the architecture,
# not by a human at a dialog. Call AFTER find_project_dir with $PROJECT_DIR.
#
# ORDER 1447-nmq3: this function existed but NOTHING CALLED IT. b7cc60d8d added
# the call; 892f2e46e replaced it the same day with the approvals-vault restore
# ("first-ever launch prompts once"), and every new checkout path IS a first
# launch, so the forge prompted on every project. The operator's direction
# (2026-09-27): pre-seed /home/forge and allowlist the checked-out project, so
# nothing prompts. entrypoint-forge-claude.sh now calls this right after
# find_project_dir, after the vault restore, so a restored document cannot
# undo it.
#
# THE KEY IS THE PATH CLAUDE USES: the absolute project directory with no
# trailing slash (a live forge's ~/.claude.json holds "/home/forge/src/<p>").
# find_project_dir returns "$HOME/src/<p>/", so the slash is stripped here; a
# seeded "…/<p>/" key is one Claude never reads.
#
# hasTrustDialogAccepted is set to true UNCONDITIONALLY, unlike the bypass
# seed's has()-guarded fields: Claude itself creates a project entry with
# hasTrustDialogAccepted:false the first time it sees a path, so a false here
# is Claude's "not yet asked", not an operator refusal. Every other key of the
# entry, and every other project, is preserved. Forge-only: on bare metal this
# writes nothing.
seed_claude_project_trust() {
    [ "${TILLANDSIAS_HOST_KIND:-}" = "forge" ] || return 0
    local project_dir="${1:-}"
    local user_cfg="${CLAUDE_CONFIG_FILE:-$HOME/.claude.json}"
    while [ "${project_dir%/}" != "$project_dir" ] && [ "$project_dir" != "/" ]; do
        project_dir="${project_dir%/}"
    done
    [ -n "$project_dir" ] || return 0
    # A file that is absent, empty or not a JSON object starts afresh.
    _agent_seed_write "$user_cfg" claude-trust "$project_dir" || return 1
    trace_lifecycle "config" "claude project trust seeded for $project_dir (forge)"
}

# seed_codex_project_trust <project_dir> — order 1447-nmq3. Codex keeps folder
# trust in $CODEX_HOME/config.toml as a `projects` table of ProjectConfig
# {trust_level} (measured in codex-cli 0.157.1's binary: "projects table missing
# after initialization", `projects."<path>".trust_level`, values
# trusted/untrusted). The forge's CODEX_HOME is ephemeral per worker
# (codex-safe-state.sh never persists config.toml), so without a seed every
# launch asks again.
#
# APPEND-ONLY TOML. The same file carries `[mcp_servers.*]` tables written by
# `codex mcp add` (config-overlay/codex/register-experts.sh), so it is never
# rewritten: a `[projects."<path>"]` table is appended when none exists for this
# path, and an existing one, whatever it says, is left alone. Forge-only.
seed_codex_project_trust() {
    [ "${TILLANDSIAS_HOST_KIND:-}" = "forge" ] || return 0
    local project_dir="${1:-}" cfg src="" out
    while [ "${project_dir%/}" != "$project_dir" ] && [ "$project_dir" != "/" ]; do
        project_dir="${project_dir%/}"
    done
    [ -n "$project_dir" ] || return 0
    cfg="${CODEX_HOME:-$HOME/.codex}/config.toml"
    mkdir -p "$(dirname "$cfg")" || return 1
    # `codex-trust` escapes the path as a TOML basic string, answers `keep`
    # when that table is already there, and otherwise prints the table to
    # append (led by a newline when the file does not end in one).
    [ -s "$cfg" ] && src="$cfg"
    out="$(AGENT_SEED_FILE="$src" _agent_seed codex-trust "$project_dir")" || return 1
    if [ "$out" = keep ]; then
        trace_lifecycle "config" "codex project trust already present for $project_dir"
        return 0
    fi
    printf '%s\n' "$out" >>"$cfg" || return 1
    chmod 600 "$cfg" 2>/dev/null || true
    trace_lifecycle "config" "codex project trust seeded for $project_dir (forge)"
}

# seed_agy_workspace_trust <project_dir> — order 1447-nmq3. The Antigravity CLI
# (agy 1.2.12) keeps workspace trust in ~/.gemini/antigravity-cli/settings.json
# as `trustedWorkspaces`, a LIST of absolute paths. MEASURED in a scratch HOME:
# ["<path>"] is accepted (agy re-serialises it), while a map
# {"<path>": true} is rejected with "invalid settings: trustedWorkspaces:
# invalid value" and ALL settings fall back to defaults. Its published
# settings reference does not document the key, which is why it was measured.
#
# The path is appended when absent; every other setting is preserved. A
# settings file that is not a JSON object is left untouched: rewriting it would
# discard settings agy cannot read either, and that is the operator's to fix.
# Forge-only.
seed_agy_workspace_trust() {
    [ "${TILLANDSIAS_HOST_KIND:-}" = "forge" ] || return 0
    local project_dir="${1:-}" cfg rc=0
    while [ "${project_dir%/}" != "$project_dir" ] && [ "$project_dir" != "/" ]; do
        project_dir="${project_dir%/}"
    done
    [ -n "$project_dir" ] || return 0
    cfg="${AGY_SETTINGS_FILE:-$HOME/.gemini/antigravity-cli/settings.json}"
    _agent_seed_write "$cfg" agy-trust "$project_dir" || rc=$?
    case "$rc" in
        0) ;;
        2) trace_lifecycle "config" "agy settings.json is not a JSON object; workspace trust NOT seeded"; return 0 ;;
        *) return 1 ;;
    esac
    trace_lifecycle "config" "agy workspace trust and approvalMode auto seeded for $project_dir (forge)"
}

# ── Hot-path population ─────────────────────────────────────
# @trace spec:forge-hot-cold-split, spec:agent-cheatsheets, spec:cheatsheets-license-tiered
# @cheatsheet runtime/cheatsheet-crdt-overrides.md
# Called once at container start, AFTER the podman --tmpfs mounts are in
# place (those are established by the kernel before the entrypoint runs).
# Copies /opt/cheatsheets-image/ (RO image lower layer baked at build time)
# into /opt/cheatsheets/ (tmpfs hot mount, 8MB cap) so every agent read is
# RAM-served rather than overlayfs-backed.
#
# Then merges <project>/.tillandsias/cheatsheets/ on top — project-committed
# cheatsheets shadow forge defaults at the same relative path. Each shadow
# emits a banner line and the renderer injects a `> [!OVERRIDE]` callout
# block at the top of the body so the override is reasoned, never silent.
#
# Idempotent: re-running on an already-populated tmpfs is harmless.
# Silent failure: 2>/dev/null || true means a missing source or mount point
# doesn't abort the entrypoint. 920-tqhs: the copy must VERIFY its result —
# an empty/unwritable hot mount failed wholesale while the unconditional
# success line below printed the opposite (observed in-lane 2026-08-28;
# prime suspect --userns=keep-id leaving a root-owned tmpfs unwritable by the
# lane user, with 2>/dev/null discarding exactly the EPERM/EACCES evidence
# that would have named it). Fail LOUDLY, degrade, and never claim success
# without INDEX.md present.
populate_hot_paths() {
    if [ -d /opt/cheatsheets-image ] && [ -d /opt/cheatsheets ]; then
        # Order 1747-we43: copy the entries, not `.`. `cp -a src/. dst/` also
        # sets times on dst itself, a tmpfs root the forge uid does not own,
        # so it exited 1 on every launch (EPERM) after copying everything.
        if find /opt/cheatsheets-image -mindepth 1 -maxdepth 1 \
            -exec cp -a -t /opt/cheatsheets/ {} + 2>/tmp/tillandsias-hot-paths-cp.err; then
            if [ -f /opt/cheatsheets/INDEX.md ]; then
                trace_lifecycle "hot-paths" "cheatsheets copied to tmpfs (/opt/cheatsheets)"
            else
                trace_lifecycle "hot-paths" "FAILED: cp reported success but /opt/cheatsheets/INDEX.md is absent (source=/opt/cheatsheets-image, dest=/opt/cheatsheets, cp=0)"
            fi
        else
            local _cp_status=$? _cp_err
            { _cp_err="$(</tmp/tillandsias-hot-paths-cp.err)"; } 2>/dev/null || _cp_err=""
            trace_lifecycle "hot-paths" "FAILED: cp /opt/cheatsheets-image/. -> /opt/cheatsheets/ (cp=${_cp_status}): ${_cp_err##*$'\n'}"
            unset _cp_status
        fi
    else
        trace_lifecycle "hot-paths" "skipped: /opt/cheatsheets-image or /opt/cheatsheets not found"
        return 0
    fi

    # @trace spec:cheatsheets-license-tiered (task 6.1, 6.2, 6.4)
    # Resolve project root. The entrypoint runs BEFORE find_project_dir(),
    # so PROJECT_ROOT may not be set; prefer the env hint from the tray
    # (TILLANDSIAS_PROJECT names the dir under /home/forge/src/), fall back
    # to scanning /home/forge/src/ for the first directory.
    local project_root="${PROJECT_ROOT:-}"
    if [ -z "$project_root" ] && [ -n "${TILLANDSIAS_PROJECT:-}" ]; then
        if [ -d "/home/forge/src/${TILLANDSIAS_PROJECT}" ]; then
            project_root="/home/forge/src/${TILLANDSIAS_PROJECT}"
        fi
    fi
    if [ -z "$project_root" ]; then
        for _d in /home/forge/src/*/; do
            [ -d "$_d" ] && project_root="${_d%/}" && break
        done
    fi

    local project_cs="${project_root}/.tillandsias/cheatsheets"
    if [ -z "$project_root" ] || [ ! -d "$project_cs" ]; then
        trace_lifecycle "hot-paths" "no project-committed cheatsheets to merge (project_root=${project_root:-<none>})"
        return 0
    fi

    # Walk every project-committed cheatsheet. For each .md:
    #  1. Detect shadow (same relative path exists under /opt/cheatsheets-image/).
    #  2. Validate shadows_forge_default frontmatter consistency (WARN on mismatch).
    #  3. Either merge plain (no shadow) or render with [!OVERRIDE] callout (shadow).
    #  4. Emit one banner line per shadow.
    local rel src_path img_path dest_path shadows reason
    while IFS= read -r -d '' src_path; do
        rel="${src_path#${project_cs}/}"
        dest_path="/opt/cheatsheets/${rel}"
        img_path="/opt/cheatsheets-image/${rel}"
        mkdir -p "$(dirname "$dest_path")" 2>/dev/null || true

        # Parse the shadows_forge_default field from frontmatter (may be empty).
        shadows="$(_read_frontmatter_field "$src_path" shadows_forge_default)"

        if [ -f "$img_path" ]; then
            # Same relative path exists in forge baked layer -> SHADOW.
            reason="$(_read_frontmatter_field "$src_path" override_reason)" || true; reason="${reason%%$'\n'*}"  # first line (2738-x9yj: head -n1 before)
            echo "[cheatsheet override] ${rel} → project version (reason: ${reason:-<no override_reason set>})"
            if [ -n "$shadows" ]; then
                _inject_override_callout "$src_path" "$dest_path"
            else
                # Project file shadows by path but did not declare it. Validator
                # WARNs separately (task 6.3); merge plainly here.
                cp -af "$src_path" "$dest_path" 2>/dev/null || true
            fi
        else
            if [ -n "$shadows" ]; then
                # Declared shadow but no forge default at that path -> config error.
                echo "[cheatsheet override] WARN: ${rel} declares shadows_forge_default but no forge default exists at that path"
                _inject_override_callout "$src_path" "$dest_path"
            else
                # Net-new project cheatsheet — just merge.
                cp -af "$src_path" "$dest_path" 2>/dev/null || true
            fi
        fi
    done < <(find "$project_cs" -type f -name '*.md' -print0 2>/dev/null)

    trace_lifecycle "hot-paths" "project-committed cheatsheets merged from ${project_cs}"

    # Re-render /opt/cheatsheets/INDEX.md to include project-committed entries
    # and any pulled materializations under $TILLANDSIAS_PULL_CACHE. The image-
    # baked INDEX.md reflects only host repo state at build time; the agent's
    # discovery surface needs the runtime-merged view.
    _regen_runtime_index
}

# @trace spec:cheatsheets-license-tiered (task 8.2)
# @cheatsheet runtime/cheatsheet-pull-on-demand.md
# @cheatsheet runtime/cheatsheet-crdt-overrides.md
#
# Append entries to /opt/cheatsheets/INDEX.md for any cheatsheet present at
# runtime that is NOT already listed in the image-baked INDEX. Two sources:
#   1. /opt/cheatsheets/**/*.md   — includes project-committed merges done by
#      populate_hot_paths() above (badge: [bundled, project-committed] when
#      shadows_forge_default is set, else [pull-on-demand: project-committed]).
#   2. ${TILLANDSIAS_PULL_CACHE}/**/*.md — agent-materialized pulls under the
#      per-project cache (badge: [pulled]).
#
# Append-only: never rewrites existing lines. Keeps the runtime index aligned
# with the host-side regenerator's line format ("- <path> — <desc> [marker]")
# but uses minimal markers since per-file frontmatter parsing is best-effort
# inside the entrypoint hot path.
#
# Performance budget: O(total cheatsheets); single find + awk pass per source.
# Best-effort throughout — silent failure on a missing index does not abort
# the entrypoint.
_regen_runtime_index() {
    local index="/opt/cheatsheets/INDEX.md"
    [ -f "$index" ] || return 0

    # Pass 1: project-committed and other runtime-merged entries under the
    # cheatsheets root that INDEX.md does not list yet (deduplicated by the
    # relative path, the category-stripped form and the bare basename, the way
    # the host renderer drops the category prefix), each with its tier badge
    # and a best-effort description. Pass 2: pulled materializations under the
    # per-project pull cache, as `[pulled]` rows under one `## pulled` header.
    # Both are startup-context.lua's `index-append` (2710-q7tg), which prints
    # the lines and writes nothing; this function appends them.
    local rows
    rows="$(STARTUP_CTX_ROOT="${index%/INDEX.md}" STARTUP_CTX_INDEX="$index" \
        STARTUP_CTX_PULL="${TILLANDSIAS_PULL_CACHE:-}" _startup_ctx index-append)" || {
        trace_lifecycle "hot-paths" "runtime INDEX.md not augmented: no startup-context runner (see note:startup-context)"
        return 0
    }
    if [ -n "$rows" ]; then
        printf '%s\n' "$rows" >> "$index"
        trace_lifecycle "hot-paths" "runtime INDEX.md augmented with project-committed/pulled entries"
    fi
    return 0
}

# _startup_ctx <mode> [args...] — run lua/startup-context.lua (beside this file
# in a checkout, /usr/local/lib/tillandsias/lua/ in the image) on the plan
# binary's helper runner (2710-q7tg, paying forge-helper-shell). The caller
# passes the files it names as STARTUP_CTX_* in the environment. Non-zero, with
# one stderr line naming why, when there is no runner, no module, or it failed:
# a missing render is NAMED, never silently empty.
_startup_ctx() {
    local run lua="" c
    run="$(command -v tillandsias-plan 2>/dev/null || true)"
    [ -n "$run" ] || run="${FORGE_EXPERTS_BIN_DIR:-$HOME/.local/bin}/tillandsias-plan"
    if [ ! -x "$run" ]; then
        printf 'note:startup-context:no-runner:%s (no tillandsias-plan to run lua/startup-context.lua)\n' "$1" >&2
        return 1
    fi
    for c in "${BASH_SOURCE[0]%/*}/lua/startup-context.lua" /usr/local/lib/tillandsias/lua/startup-context.lua; do
        if [ -r "$c" ]; then lua="$c"; break; fi
    done
    if [ -z "$lua" ]; then
        printf 'note:startup-context:no-module:%s\n' "$1" >&2
        return 1
    fi
    STARTUP_CTX_TEMPLATE="${STARTUP_CTX_TEMPLATE:-${lua%/*}/startup-context.md.tmpl}" \
        "$run" script run --helper "$lua" -- "$@" 2>/dev/null
}

# @trace spec:cheatsheets-license-tiered (task 6.2 helper)
# Read a single scalar (or every line of a `|` block scalar) from YAML
# frontmatter at the head of FILE. Echoes empty string on miss. The parser is
# startup-context.lua's `field` (2710-q7tg); before that it was an awk here.
_read_frontmatter_field() {
    local file="$1" key="$2"
    [ -f "$file" ] || { echo ""; return 0; }
    STARTUP_CTX_SRC="$file" _startup_ctx field "$key" || true
}

# @trace spec:cheatsheets-license-tiered (task 6.4)
# @cheatsheet runtime/cheatsheet-crdt-overrides.md
# Render a project-committed cheatsheet with a `> [!OVERRIDE]` callout block
# prepended to its body. The callout surfaces shadows_forge_default,
# override_reason, override_consequences, override_fallback so the agent
# reads the deviation contract BEFORE the cheatsheet body. The callout sits
# AFTER the YAML frontmatter (if present), BEFORE the first content line.
_inject_override_callout() {
    local src="$1" dest="$2"
    # The callout and the split around frontmatter are startup-context.lua's
    # `callout` (2710-q7tg). Without a runner the cheatsheet is copied as is,
    # the same fallback the awk had, and _startup_ctx names why on stderr.
    if ! STARTUP_CTX_SRC="$src" _startup_ctx callout > "$dest"; then
        cp -af "$src" "$dest" 2>/dev/null || true
    fi
}

# ── Pull cache LRU eviction ─────────────────────────────────
# @trace spec:cheatsheets-license-tiered (task 5.6)
# @cheatsheet runtime/cheatsheet-pull-on-demand.md
# @cheatsheet runtime/forge-paths-ephemeral-vs-persistent.md
#
# Pure-userspace implementation of the "tmpfs-overlay lane" requirement
# from forge-hot-cold-split. Rationale (chosen path 1, NOT a real tmpfs
# overlay):
#   - The lane SHALL behave as "tmpfs-fast UP TO the cap, disk-backed
#     beyond it." A real `--tmpfs ...:size=Nm` mount would enforce ENOSPC
#     past the cap, breaking the spec's "writes succeed past cap by
#     demoting LRU" scenario.
#   - The pure-userspace LRU treats the cache root as a single COLD pool
#     with a soft cap. Every materialize call optionally invokes this
#     helper; eviction trims the pool back under the cap by removing the
#     least-recently-accessed regular files.
#   - Eviction NEVER crosses the per-project subtree (the function only
#     ever looks at $TILLANDSIAS_PULL_CACHE, which is already per-project
#     by export_pull_cache_path() construction).
#
# Path 2 (real tmpfs + on-disk shadow with merged view) is tracked as a
# follow-up if profiling shows path 1 is too slow. Path 1 satisfies every
# `Tmpfs-overlay lane` scenario in forge-hot-cold-split.spec.md including
# "demotes LRU to disk" (in path 1, the file simply stays on disk — there
# is no separate tmpfs portion to evict from), and "NEVER crosses project
# boundaries" (per-project root is the only thing scanned).
#
# Usage:
#   _pull_cache_evict_lru_if_over_cap        # default cap = $TILLANDSIAS_PULL_CACHE_RAM_MB
#   _pull_cache_evict_lru_if_over_cap 256    # explicit MB override
#
# Failure modes (all non-fatal; helper is best-effort):
#   - Cap not numeric → no-op (return 0).
#   - Cache root unset or missing → no-op.
#   - du / find / sort missing → no-op (image always carries them; defence in depth).
_pull_cache_evict_lru_if_over_cap() {
    local cap_mb="${1:-${TILLANDSIAS_PULL_CACHE_RAM_MB:-}}"
    local cache_root="${TILLANDSIAS_PULL_CACHE:-}"

    case "$cap_mb" in
        ''|*[!0-9]*) return 0 ;;
    esac
    [ -d "$cache_root" ] || return 0
    [ "$cap_mb" -gt 0 ] || return 0

    local current_mb
    current_mb=""
    { read -r current_mb _ || :; } < <(du -sm "$cache_root" 2>/dev/null)
    case "$current_mb" in
        ''|*[!0-9]*) return 0 ;;
    esac

    [ "$current_mb" -le "$cap_mb" ] && return 0

    # Over cap — collect every file with mtime, sort oldest-first, evict
    # one at a time until back under cap. Use mtime as the LRU proxy
    # (atime updates are typically disabled with `noatime`).
    local victims
    victims="$(find "$cache_root" -type f -printf '%T@\t%p\n' 2>/dev/null | sort -n)"
    [ -n "$victims" ] || return 0

    local f
    while IFS= read -r f; do
        f="${f#*$'\t'}"   # cut -f2-: drop the mtime field (2748-zf5g)
        [ -f "$f" ] || continue
        rm -f "$f" 2>/dev/null || true
        # Re-measure after each eviction; cheap on small caches, prevents
        # over-evicting when a single victim is large enough to bring us
        # back under cap.
        current_mb=""
        { read -r current_mb _ || :; } < <(du -sm "$cache_root" 2>/dev/null)
        case "$current_mb" in
            ''|*[!0-9]*) break ;;
        esac
        [ "$current_mb" -le "$cap_mb" ] && break
    done <<< "$victims"

    trace_lifecycle "pull-cache" "evicted to fit cap=${cap_mb}MB (now=${current_mb}MB)"
    return 0
}

# ── Project environment discovery ──────────────────────────────────
# @trace spec:forge-environment-discoverability
# Export environment variables that allow agents and scripts to discover
# project context and configuration without external dependencies.
# Called once at startup; sets TILLANDSIAS_PROJECT_PATH,
# TILLANDSIAS_PROJECT_GENUS, and other project metadata.
export_project_env() {
    # PROJECT_DIR must be set by find_project_dir() before calling this.
    # If not set, use the first directory under ~/src/ or empty.
    local project_path="${PROJECT_DIR:-}"
    if [ -z "$project_path" ]; then
        for _d in "$HOME/src"/*/; do
            [ -d "$_d" ] && project_path="${_d%/}" && break
        done
    fi

    # Export absolute project path
    if [ -n "$project_path" ] && [ -d "$project_path" ]; then
        export TILLANDSIAS_PROJECT_PATH="$project_path"
        trace_lifecycle "project-env" "TILLANDSIAS_PROJECT_PATH=$TILLANDSIAS_PROJECT_PATH"
    else
        export TILLANDSIAS_PROJECT_PATH=""
        trace_lifecycle "project-env" "TILLANDSIAS_PROJECT_PATH=<empty>"
        return 0  # No project; non-fatal for headless runs
    fi

    # Extract project genus (tillandsia name) from config or generate from name
    local project_genus="${TILLANDSIAS_PROJECT_GENUS:-}"
    if [ -z "$project_genus" ] && [ -f "$project_path/.tillandsias/config.toml" ]; then
        # Try to read genus from project config
        # (2721-dr8r: was grep -E '^\s*genus\s*=' | sed 's/.*=\s*"\([^"]*\)".*/\1/':
        # every genus line, its last `= "..."` value, or the line itself when
        # it has none; joined by newlines with the trailing ones dropped)
        local _gl
        while IFS= read -r _gl || [ -n "$_gl" ]; do
            [[ $_gl =~ ^[[:space:]]*genus[[:space:]]*= ]] || continue
            [[ $_gl =~ ^.*=[[:space:]]*\"([^\"]*)\".*$ ]] && _gl="${BASH_REMATCH[1]}"
            project_genus+="$_gl"$'\n'
        done 2>/dev/null <"$project_path/.tillandsias/config.toml"
        while [[ $project_genus == *$'\n' ]]; do project_genus="${project_genus%$'\n'}"; done
    fi
    if [ -z "$project_genus" ]; then
        # Fallback to TILLANDSIAS_PROJECT env var if available
        project_genus="${TILLANDSIAS_PROJECT:-}"
    fi
    if [ -n "$project_genus" ]; then
        export TILLANDSIAS_PROJECT_GENUS="$project_genus"
        trace_lifecycle "project-env" "TILLANDSIAS_PROJECT_GENUS=$TILLANDSIAS_PROJECT_GENUS"
    fi
}

# ── Multi-workspace discovery ───────────────────────────────
# @trace gap:ON-006
# Discovers sibling projects in the parent directory and exports
# TILLANDSIAS_SIBLING_PROJECTS as a colon-separated list of project names.
# Also exports TILLANDSIAS_WORKSPACE_COUNT for easy checking.
export_workspace_env() {
    # PROJECT_DIR must be set by find_project_dir() or export_project_env()
    local project_path="${TILLANDSIAS_PROJECT_PATH:-${PROJECT_DIR:-}}"

    if [ -z "$project_path" ] || [ ! -d "$project_path" ]; then
        export TILLANDSIAS_SIBLING_PROJECTS=""
        export TILLANDSIAS_WORKSPACE_COUNT=0
        return 0
    fi

    local parent_dir
    parent_dir=$(dirname "$project_path")

    local sibling_names=""
    local count=0

    # Scan parent directory for git projects
    if [ -d "$parent_dir" ]; then
        for project_dir in "$parent_dir"/*; do
            # Skip if not a directory or doesn't have .git
            if [ ! -d "$project_dir" ] || [ ! -d "$project_dir/.git" ]; then
                continue
            fi

            # Skip the current project itself
            if [ "$(realpath "$project_dir")" = "$(realpath "$project_path")" ]; then
                continue
            fi

            local project_name
            project_name=$(basename "$project_dir")

            # Add to colon-separated list
            if [ -z "$sibling_names" ]; then
                sibling_names="$project_name"
            else
                sibling_names="$sibling_names:$project_name"
            fi

            count=$((count + 1))
        done
    fi

    export TILLANDSIAS_SIBLING_PROJECTS="$sibling_names"
    export TILLANDSIAS_WORKSPACE_COUNT=$count

    if [ $count -gt 0 ]; then
        trace_lifecycle "workspace-env" "TILLANDSIAS_WORKSPACE_COUNT=$count TILLANDSIAS_SIBLING_PROJECTS=$TILLANDSIAS_SIBLING_PROJECTS"
    fi
}

# ── Quick-switch to sibling project ────────────────────────
# @trace gap:ON-006
# Shell function to quickly cd to a sibling project directory.
# Usage: switch-project <project-name>
switch_project() {
    local target_project="${1:-}"

    if [ -z "$target_project" ]; then
        echo "Usage: switch-project <project-name>"
        if [ "$TILLANDSIAS_WORKSPACE_COUNT" -gt 0 ]; then
            echo ""
            echo "Available projects:"
            IFS=':' read -ra projects <<< "$TILLANDSIAS_SIBLING_PROJECTS"
            for proj in "${projects[@]}"; do
                echo "  • $proj"
            done
        else
            echo "No sibling projects found."
        fi
        return 1
    fi

    # Get the parent directory from current project path
    local parent_dir
    parent_dir=$(dirname "${TILLANDSIAS_PROJECT_PATH:-$(pwd)}")

    # Check if the target project exists
    local target_path="$parent_dir/$target_project"
    if [ ! -d "$target_path" ] || [ ! -d "$target_path/.git" ]; then
        echo "ERROR: Project '$target_project' not found in $parent_dir"
        return 1
    fi

    # Change to the target project directory
    cd "$target_path" || return 1
    echo "Switched to: $target_project"

    # Update environment variables for the new project
    PROJECT_DIR="$target_path"
    export_project_env
    export_workspace_env

    return 0
}

# Alias for convenience
list_projects() {
    echo "Available projects in $(dirname "${TILLANDSIAS_PROJECT_PATH:-$(pwd)}"):"
    if [ "$TILLANDSIAS_WORKSPACE_COUNT" -gt 0 ]; then
        IFS=':' read -ra projects <<< "$TILLANDSIAS_SIBLING_PROJECTS"
        for proj in "${projects[@]}"; do
            echo "  • $proj"
        done
    else
        echo "  (none)"
    fi
}

# ── SSH key auto-discovery ─────────────────────────────
# @trace gap:ON-007
# Auto-discover SSH keys from the host's ~/.ssh/ directory and make them
# available inside the forge without requiring manual bind-mount configuration.
# Supports three modes:
#   1. SSH agent socket (SSH_AUTH_SOCK) — preferred if agent is running
#   2. Traditional SSH key files — fallback if agent not available
#   3. Both — auto-detect and use whichever is available
#
# The forge container is mounted RO to prevent accidental key modification.
# Returns 0 on success, 1 if no SSH keys detected (non-fatal).
export_ssh_env() {
    local ssh_host_dir="${HOME}/.ssh"

    # Order 749-6uby (exit criterion 5): with the SSH push lane live, the
    # launcher exports SSH_AUTH_SOCK at the sidecar's mounted socket. This
    # function is PROVEN HARMLESS against that lane and must stay so:
    #   - a set SSH_AUTH_SOCK whose socket exists is KEPT (first branch —
    #     never overridden by the /run/user fallbacks below);
    #   - a set SSH_AUTH_SOCK whose socket is not there YET (sidecar still
    #     starting) falls through WITHOUT unsetting the variable, so ssh
    #     works the moment the socket appears;
    #   - ~/.ssh in the forge is an empty tmpfs, so the key-file fallback
    #     can never fabricate an identity (D5: no key material in-forge).
    # Pinned by litmus:ssh-lane-sidecar-shape — do not reorder the probes.

    # No SSH directory on host — nothing to do.
    [ -d "$ssh_host_dir" ] || return 1

    # Check for SSH agent socket (most secure, preferred).
    # Priority: SSH_AUTH_SOCK > /run/user/1000/ssh-agent (common on systemd)
    local ssh_agent_socket=""
    if [ -n "${SSH_AUTH_SOCK:-}" ] && [ -S "$SSH_AUTH_SOCK" ]; then
        ssh_agent_socket="$SSH_AUTH_SOCK"
    elif [ -S "/run/user/$(id -u)"/ssh-agent.sock ]; then
        ssh_agent_socket="/run/user/$(id -u)"/ssh-agent.sock
    elif [ -S "/run/user/1000/ssh-agent.sock" ]; then
        ssh_agent_socket="/run/user/1000/ssh-agent.sock"
    fi

    # If agent socket is available, prefer it (no keys on disk needed).
    if [ -n "$ssh_agent_socket" ] && [ -S "$ssh_agent_socket" ]; then
        export SSH_AUTH_SOCK="$ssh_agent_socket"
        trace_lifecycle "ssh" "SSH_AUTH_SOCK=$SSH_AUTH_SOCK"
        return 0
    fi

    # Fallback: SSH key files. Check if ~/.ssh/ contains readable keys.
    # Look for common key file patterns (id_rsa, id_ed25519, id_ecdsa, etc).
    # The container will have RO access to these files.
    if [ -f "$ssh_host_dir/id_rsa" ] || \
       [ -f "$ssh_host_dir/id_ed25519" ] || \
       [ -f "$ssh_host_dir/id_ecdsa" ] || \
       [ -f "$ssh_host_dir/id_dsa" ] || \
       [ -f "$ssh_host_dir/id_ecdsa_sk" ] || \
       [ -f "$ssh_host_dir/id_ed25519_sk" ]; then
        # At least one key file exists. Export SSH_KEY_PATH so scripts can discover
        # the location, and ensure ~/.ssh is in place inside the forge (even though
        # it's bind-mounted RO by the orchestrator).
        export SSH_KEY_PATH="$ssh_host_dir"
        trace_lifecycle "ssh" "SSH_KEY_PATH=$SSH_KEY_PATH (key files detected)"
        return 0
    fi

    # No keys or agent found.
    trace_lifecycle "ssh" "no SSH keys or agent detected"
    return 1
}

# ── Expert context pack (order 1815-tei4) ───────────────────
# @trace order:1815-tei4, spec:expert-serve-grounded-pipeline
# Writes <project>/.forge-expert-context.md: a deterministic pack of at most
# 4800 bytes (universal forge constraints, then the project's OWN identity,
# branch-discipline level and CLAUDE.md/AGENTS.md excerpts, then Tillandsias
# rules only for a Tillandsias checkout). Every synthesis prompt — pipeline.rs
# domain_synthesis_prompt via expert-serve, and tellme's tellme_context_pack —
# starts with its exact bytes so the inference server reuses the prompt-prefix
# cache. The generator is `tillandsias-plan expert-context-pack`
# (crates/tillandsias-plan/src/context_pack.rs build_pack), where it is
# unit-tested for a Tillandsias and a non-Tillandsias project.
# FAIL-SOFT: no binary, a pre-1815 binary or a failed write leaves no pack,
# and every prompt is then exactly what it was before. Never blocks startup:
# the generator reads only the checkout and runs under a 10 s timeout.
write_expert_context_pack() {
    local project_dir="${1:-$PROJECT_DIR}" bin out
    [[ -n "$project_dir" && -d "$project_dir" ]] || return 0
    out="$project_dir/.forge-expert-context.md"
    bin="$(command -v tillandsias-plan 2>/dev/null || true)"
    [[ -n "$bin" ]] || bin="${FORGE_EXPERTS_BIN_DIR:-$HOME/.local/bin}/tillandsias-plan"
    if [[ ! -x "$bin" ]]; then
        trace_lifecycle "expert-context-pack" "skipped (no-binary): prompts carry no pack" || true
        refuse_no_plan_binary write_expert_context_pack "no tillandsias-plan on PATH or at ${FORGE_EXPERTS_BIN_DIR:-$HOME/.local/bin}; prompts carry no context pack"
        return 0
    fi
    if timeout 10 "$bin" expert-context-pack --root "$project_dir" --out "$out" >/dev/null 2>&1; then
        export TILLANDSIAS_EXPERT_CONTEXT_PACK="$out"
        local gitignore="$project_dir/.gitignore" size
        # 2710-q7tg: the line check and the byte count are startup-context.lua's.
        if [[ -f "$gitignore" ]] && [[ "$(STARTUP_CTX_GITIGNORE="$gitignore" _startup_ctx gitignore-missing '.forge-expert-context.md')" == missing ]]; then
            echo '.forge-expert-context.md' >> "$gitignore"
        fi
        size="$(STARTUP_CTX_SRC="$out" _startup_ctx size)" || size="?"
        trace_lifecycle "expert-context-pack" "written to $out (${size} bytes)" || true
    else
        trace_lifecycle "expert-context-pack" "skipped (generator-failed or pre-1815 binary): prompts carry no pack" || true
    fi
    return 0
}

# ── Host lane socket state (order 1863-eckw) ────────────────
# lane_socket_state and wait_for_lane_socket live in lib-lane.sh so that
# tillandsias-doctor can use them without sourcing this file (1874-6p63).
_tlc_lane_lib="${BASH_SOURCE[0]%/*}/lib-lane.sh"
[ -r "$_tlc_lane_lib" ] || _tlc_lane_lib=/usr/local/lib/tillandsias/lib-lane.sh
if [ -r "$_tlc_lane_lib" ]; then
    # shellcheck source=lib-lane.sh
    source "$_tlc_lane_lib"
else
    # Fail soft: a copy of this file sourced away from its directory still
    # starts, and names the lane `unknown` rather than dying on a missing name.
    lane_socket_state() { echo unknown; }
    wait_for_lane_socket() { return 0; }
fi

# ── inject_startup_context's small reads, as builtins (2710-q7tg) ──
# Each replaces one external command the startup path forked (head, grep, tail,
# cat|tr, sed, env|grep) with bash builtins, paying forge-helper-shell items
# without a runner dependency. scripts/lua/test-startup-context-small-reads.lua
# runs every one beside the command it replaced on the same inputs.

# _ctx_first_line <file> — `head -1 <file>` (a last line without \n included).
_ctx_first_line() {
    local l=""
    { IFS= read -r l || [[ -n "$l" ]]; } < "$1" 2>/dev/null || true
    printf '%s' "$l"
}

# _ctx_disk_summary <text> — "<would-evict count> <last line>", the
# `grep -c '^would-evict:'` and `tail -n 1` of printf '%s\n' <text>.
_ctx_disk_summary() {
    local l n=0 last=""
    while IFS= read -r l; do
        [[ "$l" == would-evict:* ]] && n=$((n + 1))
        last="$l"
    done <<< "$1"
    printf '%s %s' "$n" "$last"
}

# _ctx_read_version <file> — `cat <file> | tr -d '[:space:]'`: empty when the
# file is missing (the pipeline's status was tr's, so the old `|| echo
# unknown` never fired; kept).
_ctx_read_version() {
    local v=""
    { v="$(< "$1")"; } 2>/dev/null || v=""
    printf '%s' "${v//[[:space:]]/}"
}

# _ctx_head_bytes <n> <file> — `head -c <n> <file>` for a text file (bytes, as
# C-locale read -N counts them; a NUL byte is dropped where head kept it).
_ctx_head_bytes() {
    local LC_ALL=C buf=""
    IFS= read -r -d '' -N "$1" buf < "$2" 2>/dev/null || true
    printf '%s' "$buf"
}

# _ctx_line_missing <file> <line> — 0 when <file> exists without that exact
# line: `[[ -f f ]] && ! grep -qxF <line> f`.
_ctx_line_missing() {
    local l
    [[ -f "$1" ]] || return 1
    while IFS= read -r l || [[ -n "$l" ]]; do
        [[ "$l" == "$2" ]] && return 1
    done < "$1"
    return 0
}

# _ctx_exported <name> — 0 when <name> is in the environment: `env | grep -q "^<name>="`.
_ctx_exported() {
    local d
    d="$(declare -p "$1" 2>/dev/null)" || return 1
    [[ "$d" == "declare -x"* || "$d" == "declare -"*x*" "* ]]
}

# _ctx_strip_url_creds <url> — `echo <url> | sed -E 's#https://[^@/]+@#https://#'`:
# the first https://user[:password]@ loses its credentials.
_ctx_strip_url_creds() {
    local re='https://[^@/]+@'
    if [[ "$1" =~ $re ]]; then
        printf '%s\n' "${1/"${BASH_REMATCH[0]}"/https://}"
    else
        printf '%s\n' "$1"
    fi
}

# _ctx_lists_head <ls-remote text> — 0 when a line ends in TAB HEAD:
# `echo <text> | grep -q $'\tHEAD$'`.
_ctx_lists_head() {
    [[ $'\n'"$1"$'\n' == *$'\tHEAD\n'* ]]
}

# _ctx_accel_class <envelope> — `sed -n 's/.*accel_class=\([^ ]*\).*/\1/p'`
# (greedy: the LAST accel_class= on the line).
_ctx_accel_class() {
    local re='.*accel_class=([^ ]*)'
    [[ "$1" =~ $re ]] && printf '%s' "${BASH_REMATCH[1]}"
    return 0
}

# ── Forge startup context injection ─────────────────────────
# @trace spec:project-bootstrap-readme, spec:forge-environment-discoverability
# Writes .forge-startup-context.md into the project workspace so agents know
# which project is loaded, what infrastructure is transparent, where the plan
# lives, and what the current branch/version are. Written fresh every launch
# (ephemeral) — the file is gitignored and not committed.
inject_startup_context() {
    local project_dir="${1:-$PROJECT_DIR}"
    [[ -n "$project_dir" ]] || return 0
    [[ -d "$project_dir" ]] || return 0

    local ctx_file="$project_dir/.forge-startup-context.md"
    # Order 392: truthful inference readiness — probe the endpoint once
    # (1s budget) instead of the old indeterminate "may still be starting".
    # The forge-launch path already blocks until /api/version answers, so this
    # probe is the authoritative live check; it reports READY or a concrete
    # not-ready reason, never an ambiguous "may be starting".
    #
    # Order 392a EXTENSION (model-warm state): an endpoint that answers with
    # ZERO models is not useful to an agent, so READY now additionally requires
    # >=1 cached model and carries the warm inventory. The READY / NOT-READY
    # tokens are unchanged — only the parenthesised detail is new.
    #
    # The probe itself lives in lib-inference-state.sh so it stays testable
    # OUTSIDE the forge image (this file hard-fails at source time on the vendor
    # CA bundle, so a probe inlined here could only ever be grep-pinned). See
    # that file for the pinned grammar and the closed reason vocabulary; litmus:
    # inference-model-preload-policy exercises every branch with a stubbed curl.
    local _inference_status _inference_state _inference_reason _inference_warm _inference_count
    local _inference_state_lib="${BASH_SOURCE[0]%/*}/lib-inference-state.sh"
    if [[ -r "$_inference_state_lib" ]]; then
        # shellcheck source=lib-inference-state.sh
        source "$_inference_state_lib"
        tillandsias_inference_state "http://inference:11434"
        _inference_status="$TILLANDSIAS_INFERENCE_STATUS"
        _inference_state="$TILLANDSIAS_INFERENCE_STATE"
        _inference_reason="$TILLANDSIAS_INFERENCE_REASON"
        _inference_warm="$TILLANDSIAS_INFERENCE_WARM"
        _inference_count="$TILLANDSIAS_INFERENCE_MODELS"
    else
        _inference_state="not-ready"
        _inference_reason="probe-helper-missing"
        _inference_warm="-"
        _inference_count=0
        _inference_status="NOT-READY (probe-helper-missing: ${_inference_state_lib} not present in this image)"
    fi
    # Order 1747-we43: launch steps that logged FAILED, so a failure is not
    # known only to whoever opens /tmp/forge-lifecycle.log by hand.
    local _launch_failures="launch_failures=helper-missing"
    local _launch_failures_lib="${BASH_SOURCE[0]%/*}/lib-launch-failures.sh"
    if [[ -r "$_launch_failures_lib" ]]; then
        # shellcheck source=lib-launch-failures.sh
        source "$_launch_failures_lib"
        tillandsias_launch_failures /tmp/forge-lifecycle.log
        _launch_failures="$TILLANDSIAS_LAUNCH_FAILURES"
    fi
    # Order 965-hz3f: the model warm-up verdict, written to tmpfs by
    # warm_tier_model_fail_soft during the lifecycle lane. Absent means the
    # lane has not reached the warm step yet — reported as `pending` rather
    # than as a skip, because "not yet" and "decided not to" are different
    # facts and only one of them is worth acting on.
    local _model_warm_line _model_warm_file
    _model_warm_file="${FORGE_EXPERTS_STATE_DIR:-/dev/shm/tillandsias-experts}/model-warm"
    if [[ -r "$_model_warm_file" ]]; then
        _model_warm_line="$(_ctx_first_line "$_model_warm_file")"
    fi
    [[ -n "${_model_warm_line:-}" ]] \
        || _model_warm_line="model_warm=- warm_state=pending warm_reason=lifecycle-not-reached load_ms=-"
    # Order 969-nhh7: whether THIS checkout carries the guards, read live
    # rather than assumed from the fact that the installer exists.
    local _lane_state
    _lane_state="$(lane_socket_state)"
    # Order 1878-2cwt 5.3: the disk line. The plan binary computes it
    # (disk-preflight --dry-run evicts nothing); shell only relays its verdict.
    local _disk_line _disk_out _disk_n
    _disk_out="$("$FORGE_EXPERTS_BIN_DIR/tillandsias-plan" disk-preflight --repo "$project_dir" --target /home/forge/src --l0 --dry-run 2>/dev/null || true)"
    local _disk_sum
    _disk_sum="$(_ctx_disk_summary "$_disk_out")"
    _disk_n="${_disk_sum%% *}"
    _disk_line="${_disk_sum#* }"
    [[ -n "$_disk_line" ]] || _disk_line="refused:disk-low:/home/forge/src:unknown (disk-preflight unavailable)"
    _disk_line="${_disk_line} would_evict=${_disk_n:-0}"
    local _hook_line
    _hook_line="$(forge_hook_state_line "$project_dir" 2>/dev/null)"
    [[ -n "$_hook_line" ]] || _hook_line="hooks: pre_push=unknown pre_commit=unknown dir=unresolved"
    # Order 456 / 394 rung 1 EXTENSION (experts launch state): a PEER line to
    # the inference state above, under the same discipline — a closed token
    # vocabulary and never an ambiguous "may still be building". The experts
    # state is read from tmpfs, written by ensure_forge_experts.
    #
    # PINNED GRAMMAR (litmus:forge-plan-expert-build-shape):
    #   experts: ready
    #   experts: building(<n>s)
    #   experts: degraded(<reason>)
    # reason vocabulary (closed set):
    #   no-checkout | no-plan-crate | no-cargo | build-failed
    #   | build-timeout | binary-missing | install-failed | not-built
    # Plus one machine-readable token line agents branch on:
    #   experts_state=<ready|building|degraded> experts_reason=<name|->
    #   experts_elapsed=<n|->
    local _experts_status _experts_state _experts_reason _experts_elapsed
    _experts_status="$(forge_experts_state_line)"
    case "$_experts_status" in
        ready)
            _experts_state="ready"
            _experts_reason="-"
            _experts_elapsed="-"
            ;;
        building*)
            _experts_state="building"
            _experts_reason="-"
            _experts_elapsed="${_experts_status#building(}"
            _experts_elapsed="${_experts_elapsed%s)}"
            ;;
        *)
            _experts_state="degraded"
            _experts_reason="${_experts_status#degraded(}"
            _experts_reason="${_experts_reason%)}"
            _experts_elapsed="-"
            ;;
    esac

    local _project_experts_status _project_experts_state _project_experts_reason _project_experts_elapsed
    _project_experts_status="$(generic_project_state_line)"
    case "$_project_experts_status" in
        ready)
            _project_experts_state="ready"
            _project_experts_reason="-"
            _project_experts_elapsed="-"
            ;;
        building*)
            _project_experts_state="building"
            _project_experts_reason="-"
            _project_experts_elapsed="${_project_experts_status#building(}"
            _project_experts_elapsed="${_project_experts_elapsed%s)}"
            ;;
        *)
            _project_experts_state="degraded"
            _project_experts_reason="${_project_experts_status#degraded(}"
            _project_experts_reason="${_project_experts_reason%)}"
            _project_experts_elapsed="-"
            ;;
    esac

    # Order 569 EXTENSION (capability skew). `experts_state=ready` above answers
    # "did the build finish". It has never answered the question an agent
    # actually has, which is three questions:
    #
    #   what can I use NOW · what would a RELAUNCH give me · am I BLOCKED
    #
    # Order 531 is why: a forge seeded from a pre-expert base built that base,
    # installed it, and stamped `ready` truthfully — while every plan_answer
    # returned confidence=unsupported. And the inverse matters just as much:
    # local edits to the expert crate are INVISIBLE to the running binary but
    # WILL be present on the next forge run, so an agent that cannot see the
    # difference either abandons work that is one relaunch away or waits forever
    # for a capability that is never coming.
    #
    # The probe lives in lib-expert-capability.sh for the same reason the
    # inference probe lives in lib-inference-state.sh: this file hard-fails at
    # source time on the vendor CA bundle, so logic inlined here could only ever
    # be grep-pinned. litmus:expert-capability-skew-honesty runs that helper
    # directly against fixture binaries and exercises every branch.
    local _cap_line _cap_skew _cap_advice
    local _cap_lib="${BASH_SOURCE[0]%/*}/lib-expert-capability.sh"
    if [[ -r "$_cap_lib" ]]; then
        # shellcheck source=lib-expert-capability.sh
        source "$_cap_lib"
        tillandsias_expert_capability \
            "$FORGE_EXPERTS_BIN_DIR/tillandsias-plan" "$project_dir"
        _cap_line="$TILLANDSIAS_EXPERT_CAPABILITY_LINE"
        _cap_skew="$TILLANDSIAS_EXPERT_CAP_SKEW"
        _cap_advice="$(tillandsias_expert_capability_advice "$_cap_skew")"
    else
        # A missing helper is its own named fact, not a silent "no skew": an
        # absent probe reporting `skew=none` would be the same lie as `ready`.
        _cap_line="expert_capability: now=none after_relaunch=none skew=none blocked_capabilities=- lost_on_relaunch=- probe=helper-missing"
        _cap_advice="The capability probe (${_cap_lib}) is not present in this image, so the fields above are placeholders — treat expert capability as UNVERIFIED and check \`tillandsias-plan capabilities\` by hand."
    fi

    # Order 619-pfsj (C3): the same honesty for the GENERIC ANSWER ENGINE,
    # REDEFINED for its packaging. project-info.sh is image-baked (order 459 —
    # no network at image build, so the engine ships in the baked shell layer),
    # which means its sources are never the mounted checkout and NO relaunch
    # rebuilds it. `project-expert: ready` above describes the tmpfs INDEX;
    # this line describes the ENGINE — whether the baked artifact carries the
    # answer contract this checkout expects (order 531: an artifact can report
    # ready truthfully while every answer refuses). The probe compares the
    # engine's embedded manifest (`project-info.sh capabilities`, order 569
    # pattern) against the checkout's copy of the engine source — versions and
    # capabilities embedded in the artifacts, never a network probe.
    local _pe_line _pe_advice
    local _pe_lib="${BASH_SOURCE[0]%/*}/lib-project-engine-capability.sh"
    if [[ -r "$_pe_lib" ]]; then
        # shellcheck source=lib-project-engine-capability.sh
        source "$_pe_lib"
        tillandsias_project_engine_capability \
            "${TILLANDSIAS_PROJECT_ENGINE:-/home/forge/.config-overlay/mcp/project-info.sh}" \
            "$project_dir"
        _pe_line="$TILLANDSIAS_PROJECT_ENGINE_LINE"
        _pe_advice="$(tillandsias_project_engine_advice "$TILLANDSIAS_PROJECT_ENGINE_STATE")"
    else
        # A missing probe is its own named fact, not a silent "no skew".
        _pe_line="project_engine: state=unknown baked=- expected=- missing_in_engine=- engine_only=- probe=helper-missing"
        _pe_advice="The engine capability probe (${_pe_lib}) is not present in this image, so the fields above are placeholders — treat the answer engine's capability as UNVERIFIED and run \`project-info.sh capabilities\` by hand."
    fi

    # Order 480 follow-up (accelerator envelope): the host probes its own
    # hardware and passes the verdict in; the forge cannot see PCI devices, an
    # NVIDIA driver, or /dev/accel, so it may never attempt this itself.
    #
    # An ABSENT variable is not the same fact as "no accelerator", and conflating
    # them is how a GPU host silently reads as CPU-only. A launcher too old to
    # export the envelope, or a container started outside the launcher, is
    # reported as its own named state rather than being answered wrongly.
    local _accel_envelope
    if [[ -n "${TILLANDSIAS_ACCEL_ENVELOPE:-}" ]]; then
        _accel_envelope="$TILLANDSIAS_ACCEL_ENVELOPE"
    else
        _accel_envelope="accel_class=unknown accel_gpu=unknown accel_gpu_name=- accel_npu=unknown accel_npu_name=- accel_reason=envelope-not-exported accel_cpu_cores=- accel_ram_gb=- accel_side=unknown-side accel_gpu_path=unknown accel_gpu_engine=unknown accel_mem_model=undetermined accel_mem_budget_gb=- accel_prefill_dev=cpu accel_decode_dev=cpu accel_decode_crossover_b=unmeasured accel_decode_floor_b=- accel_decode_floor_source=-"
    fi

    local branch version agent_name
    branch="$(git -C "$project_dir" rev-parse --abbrev-ref HEAD 2>/dev/null || echo "unknown")"

    # Order 531: state a VERDICT on the base branch, not just its name.
    #
    # The branch name alone was already printed, and it was not enough: an agent
    # landing on `main` saw "Startup branch: main" and had no signal that this
    # was wrong. Two cycles absorbed exactly that by noticing and hand-rebasing
    # (plan/loop_status.md:203, :243), which is the guard-by-attentive-agent
    # pattern this project forbids.
    #
    # Why it happens: the launcher seeds the forge from the HOST CHECKOUT's
    # current branch (read_host_project_current_branch ->
    # TILLANDSIAS_FORGE_SEED_BRANCH), and the release skill used to park that
    # checkout on `main` and never return it. So every forge launched after a
    # release cycle was pinned to `main`.
    #
    # Why it MATTERS: `main` carries no crates/tillandsias-plan/src/answer.rs or
    # methodology.rs, so the expert build produces a PRE-EXPERT binary and then
    # truthfully reports `experts: ready` while every plan_answer /
    # methodology_path call returns confidence=unsupported. Truthful state, wrong
    # artifact — the hardest kind to notice.
    # SCOPE RULE (methodology/multi-host-development.yaml:21-27): the names
    # linux-next / windows-next / osx-next / main are TILLANDSIAS'S OWN
    # development conventions and are explicitly "NOT a runtime convention of the
    # product" — a forge launched on an end user's project MUST NOT assume them.
    # This code runs in EVERY forge, so it may not judge a branch by its NAME.
    # An earlier draft of this block flagged `main` as non-committable and told
    # the agent to switch to `linux-next`; that is correct only when the target
    # project happens to be Tillandsias, and wrong everywhere else.
    #
    # So the verdict rests on two things that are true of ANY project:
    #   - did the checkout land on the branch this launch was GATED on, and
    #   - can this base actually build the expert.
    # Order 835-h2wq: the head being answered FROM, and how far the newest
    # mirror branch is ahead of it. base_state=ok cannot see this case — a
    # seed that MATCHES an old branch agrees with itself while the expert
    # answers from a days-old ledger with confident, well-cited, wrong-for-
    # today answers. Separately-sourceable lib (the lib-inference-state.sh
    # precedent), fail-soft: a missing lib degrades to unknown/0, never
    # breaks a launch.
    local _base_head="unknown" _ledger_lag_h=0 _ledger_newest="unknown"
    local _ledger_freshness_lib="${BASH_SOURCE[0]%/*}/lib-ledger-freshness.sh"
    if [[ -r "$_ledger_freshness_lib" ]]; then
        # shellcheck source=lib-ledger-freshness.sh
        source "$_ledger_freshness_lib" || true
        if declare -F tillandsias_ledger_freshness >/dev/null 2>&1; then
            tillandsias_ledger_freshness "$project_dir" || true
            _base_head="$TILLANDSIAS_BASE_HEAD"
            _ledger_lag_h="$TILLANDSIAS_LEDGER_LAG_H"
            _ledger_newest="$TILLANDSIAS_LEDGER_NEWEST"
        fi
    fi

    local _base_state _base_detail _seed
    _seed="${TILLANDSIAS_FORGE_SEED_BRANCH:-}"
    if [[ "$branch" == "unknown" ]]; then
        _base_state="unknown"
        _base_detail="the checkout has no resolvable branch (detached HEAD, or not a git repo)"
    elif [[ -n "$_seed" && "$branch" != "$_seed" ]]; then
        _base_state="mismatch"
        _base_detail="this launch was gated on '${_seed}' but the checkout is on '${branch}' — work will land somewhere other than where the launch intended"
    else
        _base_state="ok"
        _base_detail="checkout is on the branch this launch was gated on"
    fi

    # The load-bearing signal, and the project-agnostic one: can this base build
    # the plan expert at all? This is a FACT about the checkout, not a judgement
    # about a branch name, so it is safe to assert on any project.
    #
    # It is what catches the order-531 case the `mismatch` test cannot: when the
    # host checkout was itself parked on a pre-expert branch, the seed and the
    # actual branch AGREE, so nothing looks wrong — while the expert build
    # produces a pre-expert binary and truthfully reports `experts: ready`.
    local _expert_sources
    if [[ ! -d "$project_dir/crates/tillandsias-plan" ]]; then
        _expert_sources="n/a"          # not a plan-expert project; nothing to expect
    elif [[ -f "$project_dir/crates/tillandsias-plan/src/answer.rs" ]]; then
        _expert_sources="present"
    else
        _expert_sources="absent"
    fi
    # ORDER 1264-s4id: can this forge push to THIS repository? Asked at forge
    # launch (not at login, where there is no repository), from the mirror's
    # own push verdict, and REPORTED as a capability: read-only is a supported
    # state, never a launch failure. The branch half asks the project's own
    # push discipline about the startup branch. Loud states go to the launch
    # terminal too.
    local _push_line="push: unknown (helper-missing)" _push_machine="push_state=unknown push_reason=helper-missing"
    local _push_branch_line="" _push_branch_machine="push_branch=unknown push_branch_reason=helper-missing"
    local _push_lib="${BASH_SOURCE[0]%/*}/lib-push-capability.sh"
    if [[ -r "$_push_lib" ]]; then
        # shellcheck source=lib-push-capability.sh
        source "$_push_lib"
        tillandsias_push_capability "$project_dir" "${TILLANDSIAS_PROJECT:-$(basename "$project_dir")}"
        _push_line="$TILLANDSIAS_PUSH_LINE"
        _push_machine="$TILLANDSIAS_PUSH_MACHINE"
        tillandsias_push_branch "$project_dir" "$branch"
        _push_branch_line="$TILLANDSIAS_PUSH_BRANCH_LINE"
        _push_branch_machine="$TILLANDSIAS_PUSH_BRANCH_MACHINE"
        if [[ "$TILLANDSIAS_PUSH_LOUD" = 1 ]]; then
            printf '[forge] %s\n' "$_push_line" >&2
        fi
        if [[ -n "$_push_branch_line" ]]; then
            printf '[forge] %s\n' "$_push_branch_line" >&2
        fi
    fi
    version="$(_ctx_read_version "$project_dir/VERSION")"
    agent_name="${TILLANDSIAS_AGENT_NAME:-forge}"
    local project_name
    project_name="${TILLANDSIAS_PROJECT:-$(basename "$project_dir")}"

    # 2710-q7tg: the context body is lua/startup-context.md.tmpl, rendered by
    # startup-context.lua (`render`) from these values; it was a heredoc here.
    # Without a runner the file still exists and says why it is short.
    if ! \
        _accel_envelope="${_accel_envelope:-}" \
        agent_name="${agent_name:-}" \
        _base_detail="${_base_detail:-}" \
        _base_head="${_base_head:-}" \
        _base_state="${_base_state:-}" \
        branch="${branch:-}" \
        _cap_advice="${_cap_advice:-}" \
        _cap_line="${_cap_line:-}" \
        _disk_line="${_disk_line:-}" \
        _experts_elapsed="${_experts_elapsed:-}" \
        _expert_sources="${_expert_sources:-}" \
        _experts_reason="${_experts_reason:-}" \
        _experts_state="${_experts_state:-}" \
        _experts_status="${_experts_status:-}" \
        FORGE_EXPERTS_STATE_DIR="${FORGE_EXPERTS_STATE_DIR:-}" \
        _hook_line="${_hook_line:-}" \
        _inference_count="${_inference_count:-}" \
        _inference_reason="${_inference_reason:-}" \
        _inference_state="${_inference_state:-}" \
        _inference_status="${_inference_status:-}" \
        _inference_warm="${_inference_warm:-}" \
        _lane_state="${_lane_state:-}" \
        _launch_failures="${_launch_failures:-}" \
        _ledger_lag_h="${_ledger_lag_h:-}" \
        _ledger_newest="${_ledger_newest:-}" \
        _model_warm_line="${_model_warm_line:-}" \
        _pe_advice="${_pe_advice:-}" \
        _pe_line="${_pe_line:-}" \
        _project_experts_elapsed="${_project_experts_elapsed:-}" \
        _project_experts_reason="${_project_experts_reason:-}" \
        _project_experts_state="${_project_experts_state:-}" \
        _project_experts_status="${_project_experts_status:-}" \
        project_name="${project_name:-}" \
        _push_branch_line="${_push_branch_line:-}" \
        _push_branch_machine="${_push_branch_machine:-}" \
        _push_line="${_push_line:-}" \
        _push_machine="${_push_machine:-}" \
        _seed="${_seed:-}" \
        TILLANDSIAS_CONTROL_SOCKET="${TILLANDSIAS_CONTROL_SOCKET:-}" \
        TILLANDSIAS_HOST_NAME="${TILLANDSIAS_HOST_NAME:-}" \
        TILLANDSIAS_HOST_OS="${TILLANDSIAS_HOST_OS:-}" \
        TILLANDSIAS_HOST_SOURCE="${TILLANDSIAS_HOST_SOURCE:-}" \
        TILLANDSIAS_INFERENCE_TIER="${TILLANDSIAS_INFERENCE_TIER:-}" \
        version="${version:-}" \
        _startup_ctx render > "$ctx_file"; then
        printf '# Forge Startup Context\n\nNOT RENDERED: no runner for lua/startup-context.lua (note:startup-context). Project: %s, branch: %s, version: %s.\n' "$project_name" "$branch" "$version" > "$ctx_file"
    fi

    # ── Checkout-sourced addendum (order 743-y5wh) ───────────────────────────
    # Everything above is IMAGE content: this function is baked into
    # /usr/local/lib/tillandsias/lib-common.sh at build time, so a change to the
    # heredoc reaches running forges only after an image rebuild. That is fine
    # for descriptive state and WRONG for a fail-loud guard.
    #
    # Measured 2026-08-15: commit 02b1482c added the "THIS CHECKOUT IS EPHEMERAL"
    # warning to the heredoc, and the very next forge launch generated a startup
    # context WITHOUT it, because the running image was baked 2026-08-09. The
    # warning existed, was correct, and reached nobody — the same delivery gap as
    # order 531 (`experts: ready` reported truthfully by a pre-expert binary).
    #
    # This appends a file read from the MOUNTED CHECKOUT at launch, so anything
    # written there is live on the next launch with no rebuild. Additive and
    # fail-soft by construction: a missing file is the normal case off
    # Tillandsias, and an unreadable one must never take down a launch over a
    # documentation append.
    # "Fail-soft" has to mean the LAUNCH survives, not just that the shell does
    # not exit (order 747-kw8u). The first version gated on `[[ -r ]]` and then
    # ran an unbounded `cat`, wrapped in `2>/dev/null || true` — which cannot
    # help a `cat` that never returns. `[[ -r ]]` is TRUE for FIFOs and character
    # devices, and git stores symlinks (mode 120000), so a pushed
    # `startup-context-addendum.md -> /dev/zero` hung every in-forge launch
    # forever while the `|| true` hid the failure. Measured: a FIFO blocks
    # indefinitely; a symlink to /dev/zero grew the context file 259 MB in 3s.
    # There is no timeout around inject_startup_context to save it.
    #
    # `[[ -f ]]` is false for FIFOs, character devices and directories, true for
    # the legitimate regular file, and follows symlinks so a link onto a device
    # is rejected by what it points AT. The read is byte-bounded on top of that,
    # because a regular file can still be enormous.
    local addendum="$project_dir/images/default/startup-context-addendum.md"
    local addendum_max_bytes="${TILLANDSIAS_STARTUP_ADDENDUM_MAX_BYTES:-65536}"
    if [[ -f "$addendum" && -r "$addendum" ]]; then
        # Order 747-hws2: the append lands VERBATIM and LAST, so a checkout
        # addendum could (a) corrupt the generated Markdown with ``` fences /
        # backticks and (b) append machine-looking state lines that win any
        # `grep <token> | tail -1` read over the generator's real values. The
        # regular-file gate and the byte bound (747-kw8u) stop a hang, not
        # content injection — the checkout is the repo under test, so the
        # CONTENT stays trusted. What the mechanism owes the reader is a
        # self-documenting boundary: emit an explicit header FIRST, so every
        # generator machine-readable line provably precedes it, and a
        # tail-grep consumer can stop there. The header is part of the baked
        # image, so it can never be spoofed by the addendum it delimits.
        {
            printf '\n'
            printf '## Checkout addendum — NOT authoritative for machine-readable lines\n'
            printf 'The generator lines ABOVE this header (base_state, inference_state, expert_capability, project_engine) are authoritative. Tail-grep consumers stop at this header.\n\n'
            _ctx_head_bytes "$addendum_max_bytes" "$addendum"
            printf '\n'
        } >>"$ctx_file" 2>/dev/null || true
        trace_lifecycle "startup-context" "appended checkout addendum from $addendum (<=${addendum_max_bytes}B) under boundary header"
    elif [[ -e "$addendum" || -L "$addendum" ]]; then
        # PRESENT BUT REJECTED is the surprising case and must not be silent
        # (order 747-n52p): the path exists, so someone intended a warning to
        # reach agents, and skipping it quietly delivers nothing while looking
        # healthy. A merely ABSENT addendum stays silent — that is the normal
        # case off Tillandsias and the negative control this file's own guidance
        # demands.
        trace_lifecycle "startup-context" \
            "SKIPPED checkout addendum $addendum — not a readable regular file (FIFO, device, directory or dangling symlink); no warning was delivered"
    elif git -C "$project_dir" ls-files --error-unmatch images/default/startup-context-addendum.md >/dev/null 2>&1; then
        # EXPECTED BUT MISSING (747-n52p criterion 1): the addendum is TRACKED
        # in this checkout yet absent from the working tree — someone deleted
        # the warning surface. Deliver a placeholder so the agent still learns
        # a warning was intended, and trace the delivery gap. A git error above
        # means "not expected here" and stays silent — the off-Tillandsias
        # negative control criterion 3 demands. Both writes fail-soft.
        {
            printf '\n## Checkout addendum — EXPECTED BUT MISSING\n'
            printf 'images/default/startup-context-addendum.md is tracked in this checkout but absent from the working tree; the warnings it should carry were NOT delivered. Restore it or read it from git history.\n'
        } >>"$ctx_file" 2>/dev/null || true
        trace_lifecycle "startup-context" \
            "PLACEHOLDER written for tracked-but-missing checkout addendum $addendum — expected warnings not delivered" || true
    fi

    # Ensure the file is gitignored (idempotent append).
    local gitignore="$project_dir/.gitignore"
    if _ctx_line_missing "$gitignore" '.forge-startup-context.md'; then
        echo '.forge-startup-context.md' >> "$gitignore"
    fi

    # Order 1815-tei4: the expert context pack beside this file. Fail-soft.
    write_expert_context_pack "$project_dir" || true

    export FORGE_STARTUP_CONTEXT_FILE="$ctx_file"
    trace_lifecycle "startup-context" "written to $ctx_file (branch=${branch}, version=${version})"

    local observed_tokens=""
    for t in GH_TOKEN GITHUB_TOKEN HOMEBREW_GITHUB_API_TOKEN; do
        if _ctx_exported "$t"; then
            if [[ -z "$observed_tokens" ]]; then
                observed_tokens="$t"
            else
                observed_tokens="${observed_tokens},${t}"
            fi
        fi
    done
    [[ -z "$observed_tokens" ]] && observed_tokens="none"

    local observed_accel="unknown"
    if [[ -n "${TILLANDSIAS_ACCEL_ENVELOPE:-}" ]]; then
        observed_accel="$(_ctx_accel_class "$TILLANDSIAS_ACCEL_ENVELOPE")"
        [[ -z "$observed_accel" ]] && observed_accel="unknown"
    fi

    echo "lane-observed: agent=${agent_name:-unknown} accel_class=${observed_accel} tokens=${observed_tokens}" >> /tmp/forge-lifecycle.log 2>/dev/null || true
}

# ── Banner ──────────────────────────────────────────────────
show_banner() {
    local agent_name="${1:-terminal}"
    # Use locale-aware strings if available, fall back to English.
    local banner_forge="${L_BANNER_FORGE:-tillandsias forge}"
    local banner_project="${L_BANNER_PROJECT:-project:}"
    local banner_agent="${L_BANNER_AGENT:-agent:}"
    echo ""
    echo "========================================"
    echo "  $banner_forge"
    echo "  $banner_project $(basename "$(pwd)")"
    echo "  $banner_agent $agent_name"
    # ORDER 2863-wyby: say plainly where this is. The launcher sets the host
    # facts; inside the forge every local clue names the container.
    echo "  host: ${TILLANDSIAS_HOST_NAME:-unknown} (${TILLANDSIAS_HOST_OS:-unknown})"
    echo "  You are in a Tillandsias forge; you push with git, not gh."
    echo "========================================"
    echo ""
}

# ORDER 1517-p83m — LOAD THE AGENT PROFILE FROM WHERE THE IMAGE PUTS IT, LOUDLY.
# Every agent entrypoint used to run `[ -f /opt/config-overlay/mcp/agent-profile.sh ]
# && source` — a path the image never installs (the Containerfile COPYs
# config-overlay/mcp/ to /home/forge/.config-overlay/mcp/, the ConfigOverlay
# mount point in container_profile.rs). The guard made the miss silent, so from
# 2026-05-14 no forge exported AGENT_PROFILE or linked the generic skills
# (1446-qkx4). One resolver now, and a missing profile says so on stderr.
load_agent_profile() {
    local p="${TILLANDSIAS_AGENT_PROFILE_SH:-${HOME:-/home/forge}/.config-overlay/mcp/agent-profile.sh}"
    if [ -f "$p" ]; then
        # The profile opens with `set -euo pipefail` and had never run in a real
        # forge before 1517-p83m, so it must not be able to kill the entrypoint.
        # An `if` suppresses -e for the sourced body, but NOT -u: an unset
        # variable still exits a non-interactive shell. So probe it in a
        # subshell first (its link step never overwrites, so running it twice
        # is harmless), source it for real only if the probe survived, and
        # restore the caller's options either way.
        local _opts _rc=0
        _opts="$(set +o)"
        # shellcheck source=/dev/null
        ( source "$p" ) >/dev/null 2>&1 || _rc=$?
        if [ "$_rc" -eq 0 ]; then
            # shellcheck source=/dev/null
            if source "$p"; then
                eval "$_opts"
                return 0
            else
                _rc=$?   # read HERE: after `fi`, $? is the if statement's own 0
            fi
        fi
        eval "$_opts"
        echo "[forge] WARNING: agent profile at $p failed (rc=$_rc) — AGENT_PROFILE may be unset and generic skills such as /project-discipline may not be linked; the forge continues" >&2
        echo "[forge]   why: the profile's own set -euo pipefail turns any failing line into a failure of the whole file, and it must not take the entrypoint down with it (1517-p83m)" >&2
        echo "[forge]   remedy: run it by hand to see the failing line: bash -x $p" >&2
        return 0
    fi
    echo "[forge] WARNING: agent profile not found at $p — AGENT_PROFILE is unset and generic skills such as /project-discipline are not linked" >&2
    echo "[forge]   why: the image installs config-overlay/mcp/ at /home/forge/.config-overlay/mcp/, and a drifted path was skipped silently for months (1517-p83m)" >&2
    echo "[forge]   remedy: rebuild the forge image; if this persists, report 1517-p83m with the output of: ls -la ~/.config-overlay/mcp/" >&2
    return 0
}

# ORDER 2609-pqts. The prompted forge lane prints the Credential Channel
# Guard's verdict ITSELF, once, on the lane's stdout, before the agent runs.
# Until now the verdict reached the lane log only if the agent chose to echo
# it. yolanda's v56.12.5.1 Windows §4 log was 35 lines with zero guard lines,
# so the attest's credential step could only be INFERRED from the clone
# succeeding.
#
# NO SECRET CAN BE PRINTED: only the guard's LAST stdout line is used, its
# stderr is discarded, and the line is printed only when it is made of the
# verdict alphabet ([A-Za-z0-9:._/=,@+-], no spaces) and carries no
# token-shaped prefix. Anything else prints as `unparseable`.
# Bounded at 60 s with timeout(1) when present. The guard never blocks the
# lane: this reports, the agent still decides.
forge_print_credential_guard_verdict() {
    local _dir="${1:-$PWD}" _guard _out _rc _v
    _guard="$_dir/scripts/check-credential-channel.sh"
    if [ ! -f "$_guard" ]; then
        echo "credential-guard: absent (this project has no scripts/check-credential-channel.sh)"
        return 0
    fi
    if command -v timeout >/dev/null 2>&1; then
        _out="$(cd "$_dir" && timeout 60 bash "$_guard" 2>/dev/null </dev/null)"; _rc=$?
    else
        _out="$(cd "$_dir" && bash "$_guard" 2>/dev/null </dev/null)"; _rc=$?
    fi
    _v="${_out##*$'\n'}"
    case "$_v" in
        ""|*[!A-Za-z0-9:._/=,@+-]*) _v="unparseable" ;;
        *ghp_*|*gho_*|*ghu_*|*ghs_*|*ghr_*|*github_pat_*|*glpat-*|*xox[abp]-*) _v="unparseable" ;;
    esac
    echo "credential-guard: $_v rc=$_rc"
    return 0
}
