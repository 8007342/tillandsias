#!/usr/bin/env bash
# =============================================================================
# with-tillandsias-builder.sh — Transparent toolbox re-exec for Silverblue
#
# Detects whether this host is Fedora Silverblue (immutable). If so, checks
# whether the current process is already inside the `tillandsias-builder`
# toolbox. If not, creates the toolbox (idempotent), initializes it with
# required build tools (idempotent), and re-execs the calling command inside
# the toolbox — all transparently.
#
# Source this at the very top of any build/CI entry point that needs
# Rust/gcc/ruby etc:
#
#   source "$(dirname "$0")/scripts/with-tillandsias-builder.sh"
#
# Or run standalone:
#
#   scripts/with-tillandsias-builder.sh ./build.sh --check
#
# Non-Silverblue hosts (Workstation, macOS, Windows) pass through with zero
# overhead.
#
# Environment:
#   TILLANDSIAS_SKIP_TOOLBOX=1  — force skip, run bare on host
# =============================================================================

# `source` runs in the CALLER's shell, so these options would otherwise rewrite
# the sourcer's error handling permanently — the 731-pc5r leak: local-ci.sh
# deliberately omits -e (run-every-check, report-at-end design), and this line
# silently re-armed errexit there, killing the suite at its own advisory step on
# the happy path. The helper body still runs under its own strict options; the
# RETURN trap hands a sourcer back exactly the option state it entered with
# (every guard's `return` and the end-of-file return all pass through it; the
# re-exec paths replace the process, where caller options are moot).
# Capture must NOT use a $(...) subshell: command substitution clears errexit
# (shopt inherit_errexit is off), so `$(set +o)` records -e as absent even when
# the caller had it. Read $- and [[ -o pipefail ]] in the current shell, and
# restore by REMOVING only what the caller lacked — the helper only ever adds.
if [[ "${BASH_SOURCE[0]}" != "$0" ]]; then
    _TB_CALLER_FLAGS="$-"
    _TB_CALLER_PIPEFAIL=0
    [[ -o pipefail ]] && _TB_CALLER_PIPEFAIL=1
    # Idempotent; invoked EXPLICITLY at every sourced return site below (the
    # two terminal paths are `exec`, where caller options are moot). NOT a
    # RETURN trap: `trap - RETURN` issued inside the running handler does not
    # reliably clear across sourced-file boundaries — observed 2026-08-16: the
    # trap re-fired at the NEXT sourced file's return in build.sh (line 39,
    # with-wsl2-builder.sh) with the handler already unset, an instant
    # command-not-found under the caller's errexit.
    _tb_restore_caller_opts() {
        [[ -n "${_TB_CALLER_FLAGS:-}" ]] || return 0
        [[ "$_TB_CALLER_FLAGS" == *e* ]] || set +e
        [[ "$_TB_CALLER_FLAGS" == *u* ]] || set +u
        [[ "$_TB_CALLER_PIPEFAIL" == 1 ]] || set +o pipefail
        unset _TB_CALLER_FLAGS _TB_CALLER_PIPEFAIL
        return 0
    }
fi
set -euo pipefail

SELF="${BASH_SOURCE[0]}"
TOOLBOX_NAME="${TILLANDSIAS_BUILDER_TOOLBOX:-tillandsias-builder}"
MARKER_FILE="$HOME/.cache/tillandsias/builder-toolbox-initialized"

# Direct invocation (`scripts/with-tillandsias-builder.sh <cmd> [args...]`)
# runs <cmd> in the build environment; sourced invocation re-execs the calling
# script inside the toolbox. Every skip-guard below must therefore run the
# command for the direct case instead of silently returning — a bare
# `return 0 || exit 0` turns a direct call into a no-op that lies with exit 0.
_TB_DIRECT=0
[[ "${BASH_SOURCE[0]}" == "$0" ]] && _TB_DIRECT=1

# ── Guard: skip if already inside the builder toolbox ─────────────────────
if [[ -n "${TOOLBOX_PATH:-}" ]]; then
    [[ "$_TB_DIRECT" == 1 && $# -gt 0 ]] && exec "$@"
    ! declare -F _tb_restore_caller_opts >/dev/null || _tb_restore_caller_opts
    return 0 2>/dev/null || exit 0
fi

# ── Guard: skip inside any OCI/container runtime ──────────────────────────
if [[ "${container:-}" == "oci" ]] || [[ "${container:-}" == "podman" ]]; then
    [[ "$_TB_DIRECT" == 1 && $# -gt 0 ]] && exec "$@"
    ! declare -F _tb_restore_caller_opts >/dev/null || _tb_restore_caller_opts
    return 0 2>/dev/null || exit 0
fi

# ── Guard: explicit skip ─────────────────────────────────────────────────
if [[ "${TILLANDSIAS_SKIP_TOOLBOX:-}" == "1" ]]; then
    [[ "$_TB_DIRECT" == 1 && $# -gt 0 ]] && exec "$@"
    ! declare -F _tb_restore_caller_opts >/dev/null || _tb_restore_caller_opts
    return 0 2>/dev/null || exit 0
fi

# ── Guard: only trigger on Silverblue / rpm-ostree hosts ──────────────────
if [[ ! -f /etc/os-release ]]; then
    [[ "$_TB_DIRECT" == 1 && $# -gt 0 ]] && exec "$@"
    ! declare -F _tb_restore_caller_opts >/dev/null || _tb_restore_caller_opts
    return 0 2>/dev/null || exit 0
fi

# ── Gate on CAPABILITY, not on OS IDENTITY (operator direction 2026-08-26) ──
#
# This used to read: `VARIANT_ID != silverblue && ! command -v rpm-ostree` ->
# skip. That is an IDENTITY test, and it excluded the one host in the fleet that
# most needed the toolbox — macuahuitl, mutable Fedora 44, which has `toolbox`
# installed and rootless podman working but is not Silverblue and has no
# rpm-ostree. So the coordinator built bare on the host while every immutable
# sibling built inside a container.
#
# MEASURED CONSEQUENCE, 2026-08-26: that host accumulated 12 GB of a dead agent
# session in tmpfs and 60 GB across 13 abandoned worktrees, wedged its own
# tooling against a tmpfs quota, and needed an operator with a terminal to
# recover. Silverblue siblings reported no comparable accumulation. That is a
# correlation with a mechanism behind it, not proof — see the caveat below.
#
# WHAT CHANGES: a host that CAN run a toolbox now does, regardless of what
# /etc/os-release calls it.
#
# WHAT DELIBERATELY DOES NOT CHANGE, because widening a gate is where this kind
# of edit goes wrong:
#   - A host with NO toolbox still passes straight through, exactly as before.
#     It must, or every plain container and CI runner that reached this line
#     harmlessly would start failing.
#   - On an ostree host a missing toolbox is still a hard ERROR, because there
#     it means a broken install rather than a different kind of machine.
#   - Every earlier skip-guard is untouched: already-inside-toolbox,
#     container=oci/podman, and TILLANDSIAS_SKIP_TOOLBOX=1 all still win. The
#     last of those is the escape hatch if this misbehaves on a host mid-cycle.
#
# THE CAVEAT WORTH KEEPING: .claude/worktrees is created by the Claude Code
# harness, not by this build system, so the 60 GB half of that accumulation may
# follow the WORKLOAD rather than the host variant. This change addresses the
# build-state half, which is the half it can actually reach.
VARIANT_ID="$(grep -oP '^VARIANT_ID=\K.*' /etc/os-release 2>/dev/null || true)"
_TB_OSTREE=0
if [[ "$VARIANT_ID" == "silverblue" ]] || command -v rpm-ostree &>/dev/null; then
    _TB_OSTREE=1
fi

# ── NO SILENT FALLBACK TO A HOST-NATIVE BUILD (operator ruling 2026-08-26) ──
#
# The operator owns every development host and guarantees the invariant: EVERY
# Linux builder has podman and toolbox. Given that, a fallback to building on
# the host is not resilience — it is the failure mode this milestone exists to
# kill. A host-native build that "worked" is indistinguishable from a
# containerised one until something diverges, and then the divergence is
# attributed to the code rather than to the environment it was never built in.
#
# THE RULE: entering the toolbox ALWAYS succeeds, or this FAILS HARD AND
# IMMEDIATELY. On a healthy Silverblue fleet the failure branch never runs; if
# it does, something is wrong that a silent fallback would hide.
#
# THIS REPLACES a pass-through I wrote an hour earlier, on the reasoning that
# "a host that cannot containerise should still be able to compile". That is
# exactly backwards under an owned fleet: the machine that cannot containerise
# is the one whose build you should trust least, and letting it proceed
# converts an environment fault into a silent behavioural difference.
#
# macOS and Windows are the sanctioned exceptions. macOS is handled ABOVE by the
# /etc/os-release guard — it has its own build path (build-macos-tray.sh).
#
# ORDER 922-curm — WINDOWS WAS NOT, AND THIS COMMENT USED TO CLAIM IT WAS.
# The claim was "macOS and Windows ... are handled ABOVE by the /etc/os-release
# guard". Half true: that guard fires where the file is ABSENT, which on Windows
# is only the Git Bash side. `./build.sh --check` there does not stop at Git
# Bash — it re-execs into the tillandsias-build WSL2 distro, and INSIDE that
# distro /etc/os-release exists (Fedora 44 Container Image), so the guard the
# comment pointed at never runs. Measured on yolanda 2026-08-28 while closing
# 889-8tcb: /etc/os-release present, `container` unset, /run/.containerenv
# absent, toolbox absent — the distro is indistinguishable from a bare Fedora
# builder to every guard this script had, and the FATAL below killed EVERY
# Windows gate before a single check ran.
#
# So detect WSL natively instead of asserting an exception that was not there.
# /proc/version carries the marker on every WSL2 kernel (measured in this
# distro: "6.18.33.2-microsoft-standard-WSL2"), it is a property of the KERNEL
# rather than of the asker — the distinction 889-8tcb paid for when a
# capability probe answered differently on each side of the same boundary — and
# it needs no cooperation from the distro's userland, which is a container
# image that ships neither `hostname` (890-t9pu) nor systemd-detect-virt.
#
# THIS DELIBERATELY DOES NOT WIDEN THE RULING. The refusal below is what an
# owned Linux fleet gets, and a bare-metal Linux builder without toolbox still
# fails exactly as hard — pinned by the negative control in
# scripts/lua/test-toolbox-refusal-wsl-exception.lua, not by review. What changes is
# only that a WSL2 distro stops being mistaken for one: it is not a host
# escaping its container, it is the container the Windows lane sanctions, and
# scripts/with-wsl2-builder.sh is the thing that put us inside it.
if grep -qi microsoft /proc/version 2>/dev/null; then
    [[ "$_TB_DIRECT" == 1 && $# -gt 0 ]] && exec "$@"
    ! declare -F _tb_restore_caller_opts >/dev/null || _tb_restore_caller_opts
    return 0 2>/dev/null || exit 0
fi

# Reaching here means Linux, not under WSL.
if ! command -v toolbox &>/dev/null; then
    echo "[tillandsias-builder] FATAL: 'toolbox' is not installed on this Linux host." >&2
    echo "[tillandsias-builder] Every Linux builder in this fleet is required to have it;" >&2
    echo "[tillandsias-builder] there is deliberately NO host-native fallback, because a" >&2
    echo "[tillandsias-builder] build that silently escapes its container is worse than no" >&2
    echo "[tillandsias-builder] build at all." >&2
    echo "[tillandsias-builder] Install it:" >&2
    echo "    rpm-ostree install toolbox      # immutable hosts" >&2
    echo "    sudo dnf install toolbox        # mutable hosts" >&2
    echo "[tillandsias-builder] To override for a one-off, set TILLANDSIAS_SKIP_TOOLBOX=1" >&2
    echo "[tillandsias-builder] — deliberately explicit, never automatic." >&2
    exit 1
fi

# toolbox(1) is a thin wrapper over podman. Without podman it cannot create or
# enter anything, so this is the same fault one layer down and gets the same
# treatment: fail, do not degrade.
if ! command -v podman &>/dev/null; then
    echo "[tillandsias-builder] FATAL: 'toolbox' is present but podman is not." >&2
    echo "[tillandsias-builder] toolbox is a wrapper over podman and cannot work without it." >&2
    echo "[tillandsias-builder] No host-native fallback by design (see above)." >&2
    exit 1
fi

# ── Neutralize enclave-only proxy env for host podman operations ─────────
# tillandsias --init writes an enclave-only proxy (http://proxy:3128) into
# ~/.config/containers/containers.conf [engine] env; podman injects those vars
# into its own image pulls and every container it launches. That hostname only
# resolves inside enclave pod networks, so on the host it poisons the
# `toolbox create` image pull and dnf/rustup/cargo inside the builder toolbox
# (plan/issues/podman-proxy-reset-chicken-and-egg-2026-07-08.md). An empty
# value set in the spawning environment overrides [engine] env — the same
# pattern as BUILD_PROXY_NEUTRALIZE_VARS in tillandsias-headless. A proxy var
# the operator really set stays untouched. The loop lived here by hand since
# order 116; it is now the SHARED neutralizer (order 653-zzkb) so the next
# call site cannot re-diverge from this one.
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/podman-neutralize-proxy.sh"

# ── Helper: exact-match the CONTAINER NAME column (list output is columned,
#    so a whole-line grep -x can never match) ──────────────────────────────
_toolbox_exists() {
    # @trace order:1843-dex5 — ask podman first. `toolbox list` can fail
    # transiently (its stderr is discarded here), and a false "absent" sends
    # the caller into `toolbox create`, which then dies "container
    # tillandsias-builder already exists" (land queue, macuahuitl 2026-10-23,
    # #612 evicted with the builder up 43 h).
    podman container exists "$TOOLBOX_NAME" 2>/dev/null && return 0
    toolbox list --containers 2>/dev/null | awk 'NR > 1 { print $2 }' | grep -qxF "$TOOLBOX_NAME"
}

# ── Helper: full build toolchain initialized inside the toolbox ──────────
# Gates the (idempotent) init block on the ACTUAL tool set ./build.sh needs
# (gcc, pkg-config, ruby, rustup + the musl targets), not merely on rustup.
# A toolbox with only rustup present but missing gcc/pkg-config must re-run
# init so `./build.sh --check` does not fail with "Missing host build tools".
_toolbox_initialized() {
    toolbox run --container "$TOOLBOX_NAME" \
        bash -c 'command -v gcc && command -v musl-gcc && command -v pkg-config && command -v ruby && command -v rustup && command -v jq && command -v yq && command -v rg && command -v openssl && command -v x86_64-w64-mingw32-gcc && command -v podman && command -v nix && command -v node && command -v systemd-run && command -v getfattr && command -v dbus-daemon && command -v script && rustup target list --installed 2>/dev/null | grep -qxF x86_64-unknown-linux-musl && rustup target list --installed 2>/dev/null | grep -qxF x86_64-pc-windows-gnu' \
        &>/dev/null 2>&1
}

# ── Helper: host-escape shims for tools the toolbox cannot carry (934-7jd4) ─
# podman and nix are HOST facilities: rootless podman needs the host's user
# namespace and storage, and nix serves the host-shared chroot store in $HOME.
# Neither exists inside the toolbox image, and their absence was silent — the
# ci-full lane on this host lost its litmus phase (require_podman red) and its
# nix guest-binary lane (blocked:nix-toolbox:image-pull-failed) for three days
# after the capability-gate change routed builds through the toolbox, while
# every interactive probe on the host answered fine (the 2/2-inside vs
# 0/4-outside matrix on packet 934-7jd4).
#
# flatpak-spawn --host is the escape: it forwards stdio, the cwd and the exit
# code EXACTLY (verified on macuahuitl 2026-08-29: `bash -c "exit 7"` -> 7;
# pwd inside == pwd outside; $HOME is the same mount). What it does NOT
# forward is the environment, so the shim re-exports the project's control
# namespaces explicitly — the same boundary lesson the re-exec below already
# records for toolbox run.
# ORDER 2262-iyyu: shims are installed during init, and init runs only when a TOOL is
# missing, so an edit to the shim below never reached an initialised toolbox. The
# stamp is the digest of the shim text last installed in THIS toolbox; a different
# or absent one re-installs the shims alone, never the dnf init. It is written
# only after every install succeeded.
SHIM_STAMP="$HOME/.cache/tillandsias/host-escape-shim.$TOOLBOX_NAME.stamp"
_host_escape_shim_digest() {
    local d
    d="$(sed -n "/<<'SHIM'\$/,/^SHIM\$/p" "${BASH_SOURCE[0]}" | sha256sum)" || return 1
    printf '%s' "${d%% *}"
}
_ensure_host_escape_shims() {
    local want
    want="$(_host_escape_shim_digest)" || return 0
    [[ "$(cat "$SHIM_STAMP" 2>/dev/null)" == "$want" ]] && return 0
    echo "[tillandsias-builder] Installing the host-escape shims in '$TOOLBOX_NAME' (new or changed)..."
    if _install_host_escape_shims; then
        printf '%s\n' "$want" > "$SHIM_STAMP"
    else
        echo "  [shims] warn: the host-escape shims could not be installed; the previous ones stay and the next run tries again" >&2
    fi
    return 0
}
_install_host_escape_shims() {
    local shim_src="$HOME/.cache/tillandsias/host-escape-shim.sh"
    mkdir -p "$(dirname "$shim_src")"
    cat > "$shim_src" <<'SHIM'
#!/usr/bin/env bash
# Host-escape shim (934-7jd4): TOOL_NAME does not exist in this toolbox; run
# the HOST's binary via flatpak-spawn, which forwards stdio/cwd/exit code
# exactly. Env does not cross by default — forward the control namespaces.
# ORDER 2227-shu8: flatpak-spawn (glib) refuses a non-UTF-8 --env value with
# "Invalid byte sequence in conversion input", naming neither the variable nor
# this shim, and TOOL_NAME never runs. Forwarding is best-effort, so such a
# value is SKIPPED, by name, on stderr. In C.UTF-8, `.` does not match an
# invalid byte, so ^.*$ fails exactly on a non-UTF-8 value.
_is_utf8() { local LC_ALL=C.UTF-8; [[ $1 =~ ^.*$ ]]; }
_fs_args=()
for _v in $(compgen -e); do
    case "$_v" in
        TILLANDSIAS_*|LITMUS_*|FORGE_*|NIX_*|CONTAINER_HOST|DOCKER_HOST)
            if _is_utf8 "${!_v}"; then
                _fs_args+=("--env=$_v=${!_v}")
            else
                echo "note:host-escape-shim:TOOL_NAME:skipped-non-utf8-env:$_v — flatpak-spawn refuses a value that is not UTF-8; $_v is not forwarded to the host TOOL_NAME (2227-shu8)" >&2
            fi ;;
    esac
done
exec flatpak-spawn --host "${_fs_args[@]}" TOOL_NAME "$@"
SHIM
    local tool rc=0
    for tool in podman nix; do
        sed "s/TOOL_NAME/$tool/g" "$shim_src" > "$shim_src.$tool"
        toolbox run --container "$TOOLBOX_NAME" \
            sudo install -m 0755 "$shim_src.$tool" "/usr/local/bin/$tool" || rc=1
        rm -f "$shim_src.$tool"
    done
    rm -f "$shim_src"
    return "$rc"
}

# ── Helper: cargo-nextest for the gate (order 2243-urcy) ──────────────────
# The gate's test runner when present (build.sh prints a `test-runner:` line).
# A PINNED prebuilt release asset verified by sha256, never `cargo install` (a
# compile) or binstall (the rate-limited GitHub API); Fedora does not package
# it. ~/.cargo/bin is the toolbox's $HOME, shared with the host, so the extract
# lands where rustup's tools do. It is NOT part of _toolbox_initialized: a
# failed download must never make every wrapper call re-run the whole dnf init.
# Instead an absent binary is ensured here, at most once a day after a failure
# (the stamp), and the gate then says test-runner:cargo-test:nextest-absent and
# runs cargo test exactly as before.
#
# ORDER 2262-iyyu: "present" is not "the pin". An early return on any executable meant a
# pin bump never reached a host that had one. NEXTEST_STAMP holds the sha of the
# asset WE installed: a copy we installed follows the pin. An unstamped copy is
# adopted when it answers the pinned version, and otherwise left alone and named:
# ~/.cargo/bin is the user's, and it may be their own. A failed refresh keeps the
# working copy. The failure stamp names the sha, so a new pin is tried at once.
NEXTEST_STAMP="$HOME/.cache/tillandsias/cargo-nextest.installed"
NEXTEST_FAIL_STAMP="$HOME/.cache/tillandsias/cargo-nextest-ensure-failed"
_ensure_nextest() {
    local _nx_ver _nx_arch _nx_sha _nx_tgz _nx_got _nx_bin _nx_tmp _nx_has
    _nx_bin="$HOME/.cargo/bin/cargo-nextest"
    _nx_ver=0.9.152
    case "$(uname -m)" in
        x86_64)  _nx_arch=x86_64;  _nx_sha=d039b43c3e0958441b6ad0a39c8884d018b3d2e8fb9928f209074b1100b5e17a ;;
        aarch64) _nx_arch=aarch64; _nx_sha=ca1f81a5b86533eb45ab97e0064aa88e925e53aab9a698ca6331a7cad1f85f07 ;;
        *)       return 0 ;;
    esac
    if [[ -x "$_nx_bin" ]]; then
        _nx_has="$(cat "$NEXTEST_STAMP" 2>/dev/null)" || _nx_has=""
        [[ "$_nx_has" == "$_nx_sha" ]] && return 0
        if [[ -z "$_nx_has" ]]; then
            _nx_has="$("$_nx_bin" --version 2>/dev/null)" || _nx_has=""
            if [[ "$_nx_has" == "cargo-nextest $_nx_ver"* ]]; then
                mkdir -p "${NEXTEST_STAMP%/*}" && printf '%s\n' "$_nx_sha" > "$NEXTEST_STAMP"
            else
                _nx_has="${_nx_has%%$'\n'*}"
                echo "  [nextest] note: $_nx_bin was not installed by this wrapper (${_nx_has:-no version}; the pin is $_nx_ver); left as it is — remove it to get the pin" >&2
            fi
            return 0
        fi
    fi
    if [[ -n "$(find "$NEXTEST_FAIL_STAMP" -mmin -1440 2>/dev/null)" ]] \
       && [[ "$(cat "$NEXTEST_FAIL_STAMP" 2>/dev/null)" == "$_nx_sha" ]]; then
        return 0
    fi
    _nx_tgz="$HOME/.cache/tillandsias/cargo-nextest-$_nx_ver-$_nx_arch.tar.gz"
    mkdir -p "${_nx_tgz%/*}" "$HOME/.cargo/bin"
    if [[ ! -f "$_nx_tgz" ]]; then
        curl --proto '=https' --tlsv1.2 -fsSL -o "$_nx_tgz.part" \
            "https://github.com/nextest-rs/nextest/releases/download/cargo-nextest-$_nx_ver/cargo-nextest-$_nx_ver-$_nx_arch-unknown-linux-gnu.tar.gz" \
            && mv -f "$_nx_tgz.part" "$_nx_tgz"
    fi
    _nx_got="$(sha256sum "$_nx_tgz" 2>/dev/null)" || _nx_got=""
    _nx_tmp="$_nx_bin.new-$$"
    if [[ "${_nx_got%% *}" == "$_nx_sha" ]] \
       && tar -xzOf "$_nx_tgz" cargo-nextest > "$_nx_tmp" && chmod 0755 "$_nx_tmp" && mv -f "$_nx_tmp" "$_nx_bin"; then
        printf '%s\n' "$_nx_sha" > "$NEXTEST_STAMP"
        rm -f "$NEXTEST_FAIL_STAMP"
        echo "  [nextest] cargo-nextest $_nx_ver installed (sha256 verified)"
    else
        rm -f "$_nx_tgz" "$_nx_tgz.part" "$_nx_tmp"
        printf '%s\n' "$_nx_sha" > "$NEXTEST_FAIL_STAMP" 2>/dev/null || true
        if [[ -x "$_nx_bin" ]]; then
            echo "  [nextest] refused: cargo-nextest $_nx_ver asset sha256 mismatch or download failed; the copy already installed stays" >&2
        else
            echo "  [nextest] refused: cargo-nextest $_nx_ver asset sha256 mismatch or download failed; the gate will run cargo test (test-runner:cargo-test:nextest-absent)" >&2
        fi
    fi
    return 0
}

# ── Ensure toolbox exists and is initialized ──────────────────────────────
if ! _toolbox_exists; then
    echo "[tillandsias-builder] Creating '$TOOLBOX_NAME' toolbox (first run)..."
    # --assumeyes: a pristine host has no fedora-toolbox image cached, and a
    # non-interactive `toolbox create` refuses to download it without consent.
    toolbox create --assumeyes --container "$TOOLBOX_NAME"
fi

if ! _toolbox_initialized; then
    echo "[tillandsias-builder] Initializing '$TOOLBOX_NAME' with build tools..."

    # musl-gcc: the rustup musl TARGET alone is not enough — the musl-static
    # portable launcher pulls `ring`, whose cc-rs build script needs a musl C
    # cross-compiler. A toolbox without it fails `--install` at ring with
    # "failed to find tool x86_64-linux-musl-gcc" (yoga, 2026-08-23). The
    # _toolbox_initialized probe above requires it so pre-existing toolboxes
    # re-run this init and pick it up.
    # mingw64-gcc + the x86_64-pc-windows-gnu rustup target: what
    # scripts/lua/check-cross-target-build.lua (656-spux, 958-w4kq) needs to lint the
    # workspace for a NON-HOST target. Without them that gate prints
    # `skip:cross-target:...` and every host keeps compiling only for itself,
    # which is the blind spot the packet exists to close — a cfg-gated defect is
    # invisible from the host most likely to introduce it, and the gate's first
    # run found exactly such a break sitting on trunk.
    #
    # THE COST IS SMALLER THAN IT LOOKS, and I got this wrong once. 115 MiB
    # installed reads as a lot until it is set against the 2.8 GB /usr and 1.9 GB
    # rustup this toolbox already carries — roughly 2% of an environment whose
    # entire purpose is compiling. The RECURRING cost is 0.3s per gate run
    # (profiled), not the ~37s I first recorded: that figure was the one-off
    # first build of every dependency for the new target, not steady state.
    #
    # attr (getfattr): litmus:forge-is-the-last-oomd-candidate reads the
    # user.oomd_avoid xattr; the gate runs inside this toolbox (2093-am6t).
    # jq/yq/ripgrep/openssl: the toolbox-first dispatch pattern
    # (methodology multi_host_development.toolbox_first_scripts) is only valid
    # for tools the toolbox HAS, and it had none of these — so the ~50 scripts
    # that call bare `jq`/`rg`/`openssl` could not be converted (799-tb7q).
    # openssl-devel above is the headers, not the CLI; the CLI ships in the base
    # image today, but naming it here makes that a guarantee rather than an
    # accident. Fedora's `yq` is mikefarah v4, whose `yq . <file>` is the syntax
    # the finalization YAML-validation step names.
    # util-linux-script (3068-2vf7): script(1), the pty the exit-pause fixtures
    # need. A Silverblue host has it only in linuxbrew, which the toolbox does
    # not mount, so relay-preflight's fixture loop (run in here) answered
    # could-not-run:exit-pause-host-hold:no-script for a fixture that was 6/6
    # on the host (lenovinha and yoga, 2026-12-23).
    toolbox run --container "$TOOLBOX_NAME" \
        sudo dnf install -y \
            gcc musl-gcc pkg-config file cmake make \
            openssl-devel systemd-devel \
            ruby perl-FindBin \
            procps-ng findutils diffutils \
            jq yq ripgrep openssl \
            attr dbus-daemon util-linux-script \
            nodejs systemd \
            mingw64-gcc \
        2>&1 | while IFS= read -r line; do printf '  [dnf] %s\n' "$line"; done

    RUSTUP_INIT="$HOME/.cache/tillandsias/rustup-init.sh"
    mkdir -p "$(dirname "$RUSTUP_INIT")"
    if [[ ! -f "$RUSTUP_INIT" ]]; then
        curl --proto '=https' --tlsv1.2 -sSf \
            https://sh.rustup.rs -o "$RUSTUP_INIT"
        chmod +x "$RUSTUP_INIT"
    fi

    toolbox run --container "$TOOLBOX_NAME" \
        bash "$RUSTUP_INIT" -y 2>&1 | while IFS= read -r line; do printf '  [rustup] %s\n' "$line"; done

    toolbox run --container "$TOOLBOX_NAME" \
        bash -l -c "rustup target add x86_64-unknown-linux-musl aarch64-unknown-linux-musl x86_64-pc-windows-gnu" \
        2>&1 | while IFS= read -r line; do printf '  [rustup] %s\n' "$line"; done

    rm -f "$SHIM_STAMP"   # a (re)initialised toolbox has none of them
    _ensure_host_escape_shims

    toolbox run --container "$TOOLBOX_NAME" \
        bash -c "mkdir -p '$(dirname "$MARKER_FILE")' && touch '$MARKER_FILE'"

    echo "[tillandsias-builder] Initialization complete."
fi
_ensure_host_escape_shims
_ensure_nextest

# ── Re-exec inside the toolbox ────────────────────────────────────────────
# At this point we are on the host (not in toolbox). Re-exec the current
# command inside the toolbox.

# Escape arguments for safe insertion into bash -c string
ARGS_QUOTED=""
for arg in "$@"; do
    ARGS_QUOTED="$ARGS_QUOTED$(printf '%q ' "$arg")"
done
PWD_QUOTED="$(printf '%q' "$(pwd)")"

# `toolbox run` does NOT forward the caller's environment, so every
# TILLANDSIAS_* control flag silently died at this boundary: on Silverblue,
# TILLANDSIAS_FORCE_CHECK=1 could not bypass the gate memo (caught by
# test-gate-stamp-memoization case 12 on yoga, 2026-08-23) and
# TILLANDSIAS_SKIP_VERSION_BUMP=1 could not stop the version bump. Re-export
# the whole namespace inside the toolbox. TILLANDSIAS_SKIP_TOOLBOX is
# exported AFTER this string in both exec lines, so the recursion guard
# always wins over anything forwarded here.
# ORDER 891-5shq: ONE implementation, shared with the WSL dispatch. The loop
# that stood here was copied to the WSL boundary and the two then had to be
# kept in step by hand; sharing removes the possibility rather than detecting
# the drift.
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib-env-forward.sh"

# ── ORDER 1141-vf9w: TERMINATION MUST CROSS THIS BOUNDARY TOO ──────────────
#
# This file used to `exec toolbox run ...`, which replaces the wrapper — so
# there was no host-side process left to signal, and `toolbox run` is only a
# thin client of `podman exec`. The container-side build.sh is parented by
# CONMON, not by the client, so killing the host side reaps the client and
# leaves the gate RUNNING in the same checkout.
#
# MEASURED ON YOGA 2026-09-13, a real gate mid-run:
#     3171292 ppid 1200     toolbox run --container tillandsias-builder
#     3171549 ppid 3171292  podman ... exec ...
#     3171571 ppid 3171568  bash .../build.sh --check   <- conmon, NOT the client
#     3185549 ppid 3171571  bash .../build.sh --check
# SIGTERM to 3171290+3171292 reaped the host side; 3171571 stayed ALIVE with a
# live child still writing a test transcript. SIGTERM to the STRAY did nothing
# 8s later; SIGKILL to it and its child reaped it. pirria saw one still running
# 12 minutes after its launcher was "stopped", with
# test-archiver-ruby-could-not-run.lua as its live child, concurrent with a
# second gate — which is how a gate refuses on this host and passes on the
# relaunch with nothing changed (1132-r4mt arm 4's race). The same defect is
# the env-forwarding lesson one axis over: that boundary did not carry FLAGS
# inward, this one did not carry TERMINATION inward.
#
# A MARKER, NOT A PID WALK. The far side is reachable here only because a
# toolbox shares the host PID namespace (verified on yoga: `ps` inside reports
# pid 1 as the host's systemd). Even so, matching on a COMMAND LINE would kill
# a legitimate concurrent gate, since a stray and a healthy gate run the same
# argv. Every process of THIS dispatch carries a unique token in its
# environment instead, forwarded by the TILLANDSIAS_ namespace above, so the
# kill set is exactly this dispatch's tree and can never be another's.
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib-dispatch-reap.sh"
TILLANDSIAS_WRAPPER_MARK="$(tillandsias_dispatch_token)"
export TILLANDSIAS_WRAPPER_MARK

# The reap itself lives in lib-dispatch-reap.sh, NOT here: scripts/
# with-wsl2-builder.sh dispatches the same way and has the same defect, and
# 891-5shq's fourth criterion is that a second boundary must not be able to
# reimplement a fix this one already made.
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib-dispatch-reap.sh"

# Run the dispatch as a CHILD and wait, so a signal has something to arrive at.
# `wait` interrupted by a trap returns 128+signo, and this file runs under the
# caller's `set -e`, so the wait is guarded with `|| rc=$?` — a bare one would
# exit the shell the instant the trap fired, BEFORE the reap had run, which is
# a wrapper that forwards correctly and still orphans the gate.
# ACT ON THE REAPER'S VERDICT, do not merely call it.
#
# This trap used to be `tillandsias_reap_marked "$TOKEN"; exit 143`, which
# DISCARDED the return value and exited 143 either way — so a reaper that
# could not reap produced a wrapper reporting a clean cancellation over a
# survivor still holding the checkout. Fixing the reaper to return an honest
# verdict does nothing while its caller throws the verdict away; the silent
# success simply moves up one layer, which is the same defect wearing the
# caller's name.
#
# Caught on darwin, where /proc does not exist and the scan finds nothing: the
# reaper answered "success, killed nothing". lib-dispatch-reap.sh's own header
# had already stated the requirement — a no-op that SAYS SO, never a silent
# success — and the code four lines on returned 0. Both halves are being
# corrected; this is the caller half.
#
# The exit stays 143 because that is what a terminated wrapper IS. What changes
# is that a failure to propagate is SAID, on stderr, naming the token so the
# survivor can be found by hand.
_tb_on_signal() {
    local rc=0
    tillandsias_reap_marked "$TILLANDSIAS_WRAPPER_MARK" || rc=$?
    if [ "$rc" -ne 0 ]; then
        echo "[tillandsias-builder] refused:dispatch-reap-incomplete: could not confirm the container-side tree was reaped (rc=$rc)." >&2
        echo "  A CANCELLED GATE MAY STILL BE RUNNING in this checkout, holding the same tree." >&2
        echo "  Find it:  ps -eo pid,ppid,etime,cmd | grep 'build.sh --check'" >&2
        echo "  Its processes carry TILLANDSIAS_WRAPPER_MARK=$TILLANDSIAS_WRAPPER_MARK" >&2
        echo "  SIGTERM has been measured inert on a survivor; SIGKILL the pid and its children." >&2
    fi
    exit 143
}

_tb_dispatch() {
    local rc=0
    toolbox run --container "$TOOLBOX_NAME" bash -l -c "$1" &
    _TB_CHILD=$!
    trap '_tb_on_signal' TERM INT HUP
    wait "$_TB_CHILD" || rc=$?
    trap - TERM INT HUP
    # An exit nobody asked for still propagates verbatim.
    exit "$rc"
}

# ORDER 2704-4iuv: LITMUS_* crosses too. yoga set LITMUS_DECIDE_NO_CACHE=1 for
# run-litmus-test.sh through this wrapper and litmus-decide still answered
# cache=hit: the toolbox boundary carried only TILLANDSIAS_*, while the
# host-escape shim above and the skill both promise LITMUS_* as well.
ENV_FORWARD="$(tillandsias_env_forward_prefix)$(tillandsias_env_forward_prefix LITMUS_)"

# ORDER 1141-vf9w — ASK ABOUT COMPETING GATES HERE, ON THE HOST, BEFORE THE
# DISPATCH. This is the only place on a Silverblue host where the question can
# be answered: build.sh re-execs into the toolbox before its own fast refusals,
# and from inside, a host-side wrapper's environ is unreadable — `[ -r ]`
# answers true and the read is denied. Run there, the detector saw no wrapper
# for any token and reported every gate as a competing gate. Advisory that was
# noise; refusing it would have made every Linux gate refuse itself.
#
# Best-effort by construction: this must never be the reason a build does not
# start.
_tb_self_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [ -x "$_tb_self_dir/check-no-competing-gate.sh" ]; then
    # ASSERT HOST-SIDE AND HAND OVER OUR OWN PID. $$ here is the host-side shell
    # that minted TILLANDSIAS_WRAPPER_MARK above and is about to dispatch, so
    # it is exactly the process whose readability decides whether the check can
    # see the class of process its verdict depends on. The check verifies our
    # environ is readable AND carries that token; if it cannot read us it says
    # `blind` rather than reporting a clean tree.
    # READ THE VERDICT (1150-q462). Until now this was `|| true`: the four-code
    # grammar 1141-vf9w built existed only in the fixture and in a printed line,
    # and a CALLER-CONTRACT bug was indistinguishable from an unsupported
    # substrate — two conditions wanting opposite responses.
    #
    # 2 and 3 are ENUMERATED SEPARATELY and there is NO default that proceeds.
    # A `case` whose `*)` falls through to success is how "fix your call site"
    # becomes "this host cannot answer" and gets written off, which is the
    # collapse 1140-i6ct exists to prevent one check over.
    #
    # STILL BEST-EFFORT: none of these branches stops the build. The detector is
    # advisory, and the promotion to refusing is a separate change with its own
    # evidence (1141-vf9w) — the first reader of these codes must not also be the
    # first thing that can stop a gate.
    # set -e-SAFE CAPTURE (2026-09-13, found by the v56.9.13.1 cut). This file
    # runs under `set -euo pipefail`, and `_cg_out="$(cmd)"` with cmd exiting
    # non-zero EXITS THE SHELL at the assignment: the `_cg_rc=$?` that used to
    # follow never ran, the four-code case below never printed, and every
    # dispatch that reached this line while a gate was running in the checkout
    # (the detector's rc 1) died silently with rc 1 — after the toolbox had
    # been created and initialised, before the command was dispatched. The
    # toolbox property fixture was red inside --ci-full for that reason and
    # green everywhere a gate was not running; the consumer fixture drove this
    # block under `set +e` and could not see it. `cmd || rc=$?` is the only
    # capture that survives errexit.
    _cg_rc=0
    _cg_out="$(bash "$_tb_self_dir/check-no-competing-gate.sh" --host-side "$$" 2>&1)" || _cg_rc=$?
    case "$_cg_rc" in
        0)  [ -n "$_cg_out" ] && printf '%s\n' "$_cg_out" ;;
        1)  printf '%s\n' "$_cg_out"
            echo "[tillandsias-builder] a competing gate is holding this checkout; this run may be raced (1141-vf9w)" >&2
            ;;
        2)  # A CALL SITE BUG, not a substrate limit. Loud, and named as ours.
            printf '%s\n' "$_cg_out" >&2
            echo "[tillandsias-builder] refused:competing-gate:caller-contract — THIS wrapper called the detector wrongly (1150-q462)." >&2
            echo "  Not a property of this host: the assertion or the token export at this call site is wrong." >&2
            ;;
        3)  # This host cannot answer. Say so once; do not read it as clean.
            printf '%s\n' "$_cg_out" >&2
            echo "[tillandsias-builder] the competing-gate question could not be asked here; this is NOT a clean-room verdict (965-sxec)" >&2
            ;;
        *)  # NO SILENT DEFAULT. An unrecognised code is a grammar change nobody
            # taught this caller, and proceeding quietly is how the grammar rots.
            printf '%s\n' "$_cg_out" >&2
            echo "[tillandsias-builder] unrecognised competing-gate exit $_cg_rc — the detector's grammar changed and this caller was not updated (1150-q462)" >&2
            ;;
    esac
fi

echo "[tillandsias-builder] Re-execing inside '$TOOLBOX_NAME' toolbox..."

if [[ "$_TB_DIRECT" == 1 ]]; then
    # Direct execution: `scripts/with-tillandsias-builder.sh <cmd> [args...]`
    # runs <cmd> itself inside the toolbox. (The previous BASH_SOURCE walk
    # could only ever find this file, fell back to build.sh, and re-ran it
    # with the command line as bogus arguments.)
    if [[ $# -eq 0 ]]; then
        echo "usage: $SELF <command> [args...]" >&2
        exit 2
    fi
    _tb_dispatch "${ENV_FORWARD}export TILLANDSIAS_SKIP_TOOLBOX=1 ; cd $PWD_QUOTED && exec $ARGS_QUOTED"
fi

# Sourced from a build script: when `source`d, $0 and $@ are the calling
# script and its original arguments — re-exec that script inside the toolbox.
SCRIPT="$0"
if [[ "$SCRIPT" != /* ]]; then
    SCRIPT="$(pwd)/$SCRIPT"
fi
_tb_dispatch "${ENV_FORWARD}export TILLANDSIAS_SKIP_TOOLBOX=1 ; cd $PWD_QUOTED && exec bash $(printf '%q' "$SCRIPT") $ARGS_QUOTED"
