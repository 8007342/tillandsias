#!/usr/bin/env bash
# =============================================================================
# Tillandsias — Development Build Script
#
# Single entry point for the entire dev lifecycle. Runs builds directly on the
# host workstation.
#
# @tombstone superseded:linux-native-portable-executable
# Tauri WebKit wrapper and AppImage bundling removed 2026-05-05.
# Replaced with native headless launcher and future platform-native tray wrappers.
# Kept through release 0.1.271 (three releases) for traceability.
#
# Usage:
#   ./build.sh                      # Debug build (musl binary)
#   ./build.sh --release            # Release build (musl binary, optimized)
#   ./build.sh --test               # Run tests
#   ./build.sh --check              # Type-check only
#   ./build.sh --clean              # Clean before building
#   ./build.sh --install            # Build + install binary to ~/.local/bin/
#   ./build.sh --remove             # Remove installed binary and symlink
#   ./build.sh --wipe               # Remove target/, caches, temp files
#   ./build.sh --clean --release    # Flags combine
# =============================================================================

set -euo pipefail
export TILLANDSIAS_NO_SINGLETON=1
# ORDER 1844-92bz — cargo's CARGO_INCREMENTAL does not cross into the builder
# toolbox (only TILLANDSIAS_* and a few others are forwarded), so a caller that
# needs non-incremental builds says so through this name. The land queue sets
# 0: its gates on macuahuitl (2026-10-23) left tillandsias-plan's incremental
# cache holding codegen units from two sessions, and four candidates failed to
# link ("undefined hidden symbol … .llvm.<hash>") on trees that link cleanly.
if [ -n "${TILLANDSIAS_CARGO_INCREMENTAL:-}" ]; then
    export CARGO_INCREMENTAL="$TILLANDSIAS_CARGO_INCREMENTAL"
fi

# ORDER 936-kdev. A SIGTERM used to kill this script SILENTLY: two ci-full
# runs died rc=143 with every check green, and even naming the phase that was
# live took forensic log reading — the sender is still unidentified. This
# trap converts the event into one loud line (phase, pid, UTC), then
# re-raises with default disposition so rc stays 143 and process-group
# semantics are untouched. It is attribution, not protection.
trap '{
    echo "[build] SIGTERM received (pid $$) during phase: ${_PHASE_NAME:-<pre-phase>} at $(date -u +%Y-%m-%dT%H:%M:%SZ) — exiting 143 (936-kdev)" >&2
    trap - TERM
    kill -TERM $$
}' TERM

# ORDER 2224-gdir — NO INHERITED REPO LOCATION. Git exports GIT_DIR (and in
# some hooks GIT_WORK_TREE / GIT_INDEX_FILE) to every hook; a hook-launched
# build.sh handed it to every guard and fixture, and a fixture's
# `git -C <scratch> ...` then followed it to the REAL repo:
# test-check-credential-channel (now Lua, 2794-3bsv) rewrote this checkout's origin and set
# credential.helper=manager (calmecacpilli 2026-11-22). build.sh names its
# checkout with -C "$SCRIPT_DIR", and a hook runs from the repo root, so git
# rediscovers the same repository without them.
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_PREFIX

# On Fedora Silverblue (immutable), transparently re-exec inside the
# tillandsias-builder toolbox where Rust/gcc/ruby/etc are available.
# Non-Silverblue hosts skip with zero overhead.
_BUILDER_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$_BUILDER_DIR/scripts/with-tillandsias-builder.sh"

# On Windows (Git Bash / MSYS), transparently re-exec inside the dedicated
# tillandsias-build WSL2 distro — the WSL2 sibling of the toolbox re-exec
# above (operator directive 2026-07-15). Non-Windows hosts skip with zero
# overhead. PLEASE REVIEW: linux — shared-scope hook added from the
# windows lane.
source "$_BUILDER_DIR/scripts/with-wsl2-builder.sh"

# When TILLANDSIAS_BUILD_LANE=container is set, route nix invocations through
# the tillandsias-builder container (images/builder/Containerfile — the one
# lineage; distro nix): /nix on a named volume so a relaunch lands warm, the
# per-host cache chroot store mounted at /host-store, and a post-build
# populate + pin (openspec/changes/nix-cache-build-lane/design.md, 790-6n2k).
# The wrapper injects per-host substituter flags when nix-cache-service.sh
# answers; a cache that is down degrades to cold, never to failure. When
# unset, byte-identical current behaviour (873-b1nx exit criterion 3).
source "$_BUILDER_DIR/scripts/with-nix-builder.sh"

unset _BUILDER_DIR

# @trace spec:linux-native-portable-executable, spec:dev-build, spec:build-script-architecture, spec:windows-cross-build

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# 1925-ided: PIN THE VALIDATOR SURFACE TO THE GATING CHECKOUT for every phase.
# With a shared CARGO_TARGET_DIR (1807-shtg) the fixtures' scratch repos live
# under ANOTHER checkout's target/plan-scratch, and the plan binary's cwd walk
# resolved that checkout as its surface root. When it sat behind this tree the
# hook refused every fixture push "resolved plan binary is STALE"
# (claims-fleet-visible 9/22 in the v56.10.30.1 cut). A caller's value wins.
export TILLANDSIAS_SURFACE_ROOT="${TILLANDSIAS_SURFACE_ROOT:-$SCRIPT_DIR}"

# ── MEMORY-DERIVED CARGO_BUILD_JOBS CEILING (order 1047-h88p, arm 1) ─────────
#
# THE CAP MUST BE APPLIED INSIDE THE SCRIPT, not exported by the caller, and
# that is not a style choice. esmeraldinha measured that CARGO_BUILD_JOBS does
# NOT cross the wsl.exe boundary: scripts/with-wsl2-builder.sh forwards only
# `compgen -v | grep '^TILLANDSIAS_'`, so `CARGO_BUILD_JOBS=2 wsl.exe …` arrives
# UNSET in the distro (with WSLENV=CARGO_BUILD_JOBS it arrives as [2]). A cap
# passed as a bare environment variable is therefore honoured on Linux and inert
# on the Windows dispatch — silently, which is the worse half.
#
# WHY A CAP AT ALL. Measured on lenovinha 2026-09-05, one host, one observation
# per cell: `./build.sh --check` completes at jobs 4 and 2, but a LAND — the
# same gate plus the push and the pre-push ledger check — was OOM-killed at 4
# AND at 2, and completed at 1. 13.5 GB total, 16 cores, so an uncapped gate
# runs up to 16 rustc writers. A killed land is indistinguishable from a refused
# one at a glance (nothing pushed, commit intact and rebased), which is what
# makes this a correctness setting on a small-memory host rather than desktop
# comfort — I nearly debugged my own change over one.
#
# ONLY WHERE MEASURED. This caps hosts BELOW 16 GB and leaves everything else
# exactly as it is today. macuahuitl at 62 GB is untouched by construction. The
# 16-32 GB band is UNMEASURED and deliberately gets no cap: inventing a ceiling
# for a tier nobody has seen fail would be folklore, and the status quo there is
# uncapped. If a mid-tier host starts dying, that is a measurement to add, not a
# number to guess now.
#
# IT ONLY EVER LOWERS. An operator-set CARGO_BUILD_JOBS is honoured verbatim —
# the cap defers to an explicit choice rather than overriding it, so a host that
# knows better keeps its setting and this stays a floor-protection default.
#
# NOT ESMERALDINHA'S HALF. The IO-derived cap for the test and fixture phases is
# measured on the floor tier and is a separate arm; this one is memory only.
_tillandsias_memory_job_ceiling() {
    local mem_kb mem_gb
    mem_kb="$(awk '/^MemTotal:/ {print $2; exit}' /proc/meminfo 2>/dev/null || true)"
    [[ "$mem_kb" =~ ^[0-9]+$ ]] || return 0   # unreadable: no cap, never a guess
    mem_gb=$(( mem_kb / 1048576 ))
    if (( mem_gb < 16 )); then
        printf '1\n'
    fi
}
# NO FORWARDING IS NEEDED, and that is why the cap is computed here rather than
# mirrored into a TILLANDSIAS_ variable for with-wsl2-builder.sh to carry. The
# gate RE-EXECS into the tillandsias-build distro and runs THIS script again
# inside it, so this block evaluates on whichever side is actually going to run
# cargo, against that side's own /proc/meminfo. A forwarded value would also
# have been the wrong number: esmeraldinha measured the distro seeing 7942 MB
# where the host has more, because WSL2 defaults to half of physical, so the
# memory that matters for the jobs a distro-side cargo spawns is the distro's.
# Closing the gap by construction beats carrying a value across a boundary that
# is documented to drop it.
if [[ -z "${CARGO_BUILD_JOBS:-}" ]]; then
    _tillandsias_job_cap="$(_tillandsias_memory_job_ceiling)"
    if [[ -n "$_tillandsias_job_cap" ]]; then
        export CARGO_BUILD_JOBS="$_tillandsias_job_cap"
    fi
    unset _tillandsias_job_cap
fi

# Prefer a rustup-managed toolchain when present so optional targets such as
# x86_64-unknown-linux-musl are visible to host-native builds.
if [[ -d "$HOME/.cargo/bin" ]]; then
    export PATH="$HOME/.cargo/bin:$PATH"
fi

# ORDER 1804-sccl — EVERY rustc UNIT THE GATE COMPILES GOES THROUGH sccache
# WHEN ONE RESOLVES. Each worktree under target/work/<name> has its own
# target/, so every new worktree recompiles the ~280 registry units from
# nothing. sccache keys a unit by its inputs, flags and compiler, so the
# second worktree at the same toolchain gets them from the local cache.
# Measured on macuahuitl 2026-10-20 (20 cores, cache on the NVMe RAID0):
# cargo build --release -p tillandsias-plan in a fresh target dir, no
# wrapper 68 s; with the cache warm the numbers are in row 1804-sccl.
# Workspace crates in the dev/test profile are incremental and sccache
# passes them straight through (not cacheable), so a gate's own crates are
# untouched: this buys back the dependency build, nothing else.
# Opt out with TILLANDSIAS_NO_SCCACHE=1; an explicit RUSTC_WRAPPER wins.
# The cache dir is a fixed, bind-mountable path so the operator can put it
# on the fast build root without any env change (1805-relo).
# ORDER 1916-dvlp — TWO REGIMES. sccache refuses an incremental unit
# ("incremental compilation is prohibited"), so the wrapper and a dev
# incremental loop exclude each other. CARGO_INCREMENTAL=1 (or
# TILLANDSIAS_CARGO_INCREMENTAL=1) is the DEV regime: no wrapper, and the
# default debug build reads headless's runtime assets from this checkout
# (assets-from-source, 1916-embd) so an asset edit costs no rustc work. The
# gate regime (CARGO_INCREMENTAL=0 or unset) keeps the wrapper and embeds.
# Pinned by scripts/lua/test-build-sccache-regimes.lua.
# ORDER 1916-dvlp. Linux dev builds keep debuginfo in the object files
# (split-debuginfo=unpacked) instead of copying it into every linked binary.
# Linux only: on darwin "unpacked" piled up 1.2M loose .o files (104 GB) and
# stalled every CoreFoundation test process; darwin sets its own value. An
# explicit CARGO_PROFILE_DEV_SPLIT_DEBUGINFO wins.
if [[ "$(uname -s)" == "Linux" ]]; then
    export CARGO_PROFILE_DEV_SPLIT_DEBUGINFO="${CARGO_PROFILE_DEV_SPLIT_DEBUGINFO:-unpacked}"
elif [[ "$(uname -s)" == "Darwin" ]]; then
    # ORDER 1924-dobj. darwin keeps its default "unpacked": every build leaves
    # its .o files in target/debug/deps for the debug map, and cargo never
    # collects the stale ones. "packed" stops that but runs dsymutil on every
    # link: one edit then one headless test measured 135 s packed vs 39 s
    # unpacked (2026-10-29), so the edit loop keeps unpacked and every build
    # prunes the objects no linked binary can read (~0.1 s steady state).
    _deps_dir="${CARGO_TARGET_DIR:-$SCRIPT_DIR/target}/debug/deps"
    # Lua since 2106-scrt (scratch.* reaches a CARGO_TARGET_DIR outside the
    # repo). With no runnable plan binary yet the prune waits for a later build.
    _prune_bin="$(cd "$SCRIPT_DIR" && . scripts/plan-binary-probe.sh 2>/dev/null && resolve_plan_binary 2>/dev/null)" || _prune_bin=""
    if [[ -n "$_prune_bin" ]]; then
        (cd "$SCRIPT_DIR" && "$_prune_bin" script run scripts/lua/prune-darwin-stale-objects.lua "$_deps_dir") >&2 || true
    else
        echo "skipped:darwin-stale-objects:no runnable plan binary yet" >&2
    fi
    # Hold a SHARED lock for the rest of this run, so another build.sh's
    # prune skips while this one's cargo writes into the target. fd 7 stays
    # open in this shell and every cargo it spawns; the lock goes with it.
    mkdir -p "$_deps_dir/../.."
    exec 7>>"$_deps_dir/../../.tillandsias-prune.lock"
    perl -MFcntl=:flock -e 'open(my $fh, ">>&=", 7) or exit 2; flock($fh, LOCK_SH) or exit 1' \
        || echo "warn:darwin-prune-lock:could not take the shared build lock" >&2
    # Backstop above the prune: refuse a deps dir that still grew past the
    # bound rather than run every test 3-16 s slow. One clean darwin build
    # is ~13-16k entries; 1.24M stalled each CoreFoundation process 3 s
    # (measured 2026-10-29). The bound is ~7x a clean build.
    _deps_bound=100000
    if [[ -d "$_deps_dir" ]]; then
        _deps_count="$(ls -f "$_deps_dir" | wc -l | tr -d ' ')"
        if (( _deps_count > _deps_bound )); then
            echo "refused:darwin-deps-bloat:entries=$_deps_count bound=$_deps_bound dir=$_deps_dir" >&2
            echo "  why: past ~1M entries every test process that touches CoreFoundation stalls 3-16 s (1924-dobj)" >&2
            echo "  remedy: cargo clean (a rebuildable cache; ~7 min to rebuild the tests), then re-run" >&2
            exit 1
        fi
    fi
fi
# BEGIN-SCCACHE
_sccache_bin=""
TILLANDSIAS_DEV_BUILD_FEATURES=""
if [[ "${CARGO_INCREMENTAL:-}" == "1" ]]; then
    TILLANDSIAS_DEV_BUILD_FEATURES="--features tillandsias-headless/assets-from-source"
fi
# The dev regime's linker (1916-dvlp). Linking was 3.9 of 5.7 s of a warm
# one-line headless edit on pirria (-Z time-passes, 2026-10-29), and lld cut
# the edit from ~6.2 s to ~2.5 s. mold first, then ld.lld, only when one
# resolves; nothing is installed. Set for the HOST target only
# (CARGO_TARGET_<HOST>_RUSTFLAGS), so the musl and Windows rustflags in
# .cargo/config.toml are untouched; an explicit RUSTFLAGS wins over target
# rustflags in cargo, so it is left alone. Gate and release never see this.
TILLANDSIAS_DEV_LINKER=""
if [[ "${CARGO_INCREMENTAL:-}" == "1" ]]; then
    _dev_linker_why=""
    if [[ -n "${RUSTFLAGS:-}" ]]; then
        _dev_linker_why="RUSTFLAGS is set, and cargo would ignore target rustflags beside it"
    elif command -v mold >/dev/null 2>&1; then
        TILLANDSIAS_DEV_LINKER=mold
    elif command -v ld.lld >/dev/null 2>&1; then
        TILLANDSIAS_DEV_LINKER=lld
    else
        _dev_linker_why="neither mold nor ld.lld on PATH"
    fi
    _dev_host="$(rustc -vV 2>/dev/null | sed -n 's/^host: //p')"
    if [[ -n "$TILLANDSIAS_DEV_LINKER" && "$_dev_host" != *-linux-* ]]; then
        _dev_linker_why="host ${_dev_host:-unknown} is not Linux"
        TILLANDSIAS_DEV_LINKER=""
    fi
    if [[ -n "$TILLANDSIAS_DEV_LINKER" ]]; then
        _dev_var="CARGO_TARGET_$(tr 'a-z.-' 'A-Z__' <<<"$_dev_host")_RUSTFLAGS"
        export "$_dev_var=${!_dev_var:+${!_dev_var} }-C link-arg=-fuse-ld=$TILLANDSIAS_DEV_LINKER"
        echo "linker: $TILLANDSIAS_DEV_LINKER (dev regime; $_dev_var)" >&2
        unset _dev_var
    else
        echo "linker: default ($_dev_linker_why)" >&2
    fi
    unset _dev_linker_why _dev_host
fi
if [[ "${CARGO_INCREMENTAL:-}" == "1" ]]; then
    : # the dev regime: the off line below says why
elif [[ -z "${TILLANDSIAS_NO_SCCACHE:-}" && -z "${RUSTC_WRAPPER:-}" ]]; then
    _sccache_bin="$(command -v sccache 2>/dev/null || true)"
fi
if [[ -n "$_sccache_bin" ]]; then
    export TILLANDSIAS_SCCACHE_BIN="$_sccache_bin"
    export RUSTC_WRAPPER="$SCRIPT_DIR/scripts/sccache-wrapper.sh"
    export SCCACHE_DIR="${SCCACHE_DIR:-$HOME/.cache/tillandsias/sccache}"
    export SCCACHE_CACHE_SIZE="${SCCACHE_CACHE_SIZE:-20G}"
    echo "sccache: on wrapper=$_sccache_bin dir=$SCCACHE_DIR size=$SCCACHE_CACHE_SIZE" >&2
else
    _sccache_why="no sccache on PATH; install one into ~/.cargo/bin"
    [[ -n "${TILLANDSIAS_NO_SCCACHE:-}" ]] && _sccache_why="TILLANDSIAS_NO_SCCACHE set"
    [[ -n "${RUSTC_WRAPPER:-}" ]] && _sccache_why="RUSTC_WRAPPER already set to $RUSTC_WRAPPER"
    [[ "${CARGO_INCREMENTAL:-}" == "1" ]] && _sccache_why="CARGO_INCREMENTAL=1: the dev regime; sccache refuses incremental units (1916-dvlp)"
    echo "sccache: off ($_sccache_why)" >&2
    unset _sccache_why
fi
unset _sccache_bin
# END-SCCACHE

# ORDER 1803-pcap — THE GATE'S PLAN-CACHE SNAPSHOTS LIVE UNDER target/. The
# plan binary keys its folded-ledger snapshot by the index's absolute path,
# and every fixture builds a scratch repo at a fresh path, so a gate's worth
# of fixtures wrote dozens of 2-23 MB snapshots into ~/.cache/tillandsias/
# plan-cache that nothing evicted: 328 GB there on macuahuitl, 2026-10-19.
# The binary now bounds that directory; the gate additionally keeps its
# scratch snapshots inside target/, which is disposable, on the fast build
# root where one exists, and never shared with the operator's own cache.
# An explicit TILLANDSIAS_PLAN_CACHE_DIR wins.
export TILLANDSIAS_PLAN_CACHE_DIR="${TILLANDSIAS_PLAN_CACHE_DIR:-$SCRIPT_DIR/target/plan-cache}"

# PODMAN MODE IS THE CALLER'S TO DECLARE — the gate does not guess it.
#
# Order 797-r6tc. What used to be here inferred remote podman mode from a FILE
# EXISTING: if ${XDG_RUNTIME_DIR}/podman/podman.sock was a socket, build.sh
# exported TILLANDSIAS_PODMAN_REMOTE_URL. That socket is present on any host
# with podman.socket enabled, which is the ordinary Fedora state, so the
# inference fired unconditionally and ONLY inside the gate.
#
# Sourcing common.sh with that variable set takes its remote branch, which does
# three things beyond choosing a URL: it generates a wrapper, puts the wrapper
# directory FIRST on PATH, and pins TILLANDSIAS_PODMAN_BIN to it. That pin wins
# over PATH in resolve_podman_bin() (crates/tillandsias-podman/src/lib.rs), and
# it is exported, so it outlives this process into every litmus child. Litmus
# tests declaring `backend: fake` inject their podman by PATH; an inherited pin
# silently overrode it and they exercised real podman against a fake-podman
# contract. Measured on macuahuitl 2026-08-17, same commit, same 302-test set:
# 302/302 pass from a bare `scripts/run-litmus-test.sh --phase pre-build
# --size quick`, 295/302 through `./build.sh --ci-full`. A gate that tests a
# different substrate than every other caller is not a stricter gate, it is a
# gate whose subject is unknown.
#
# PROVENANCE: the export arrived in 4650c8f9f (2026-05-14, "checkpoint(codex):
# split quiet quit and repeat modes"), incidental to that change, with no
# rationale and no packet. WHO ACTUALLY WANTS REMOTE MODE, checked before
# removing it: exactly one caller, and it sets the variable itself —
# packaging/systemd/user/tillandsias.service, whose ExecStart is
# `tillandsias --headless` and whose lane require_headless_service_account()
# hard-requires a unix:// URL for. That lane is unaffected by this deletion
# because it never routed through build.sh. No macOS or Windows/WSL2 lane sets
# it (order 309's WSL2 delegation design is filed but unimplemented).
#
# So the rule is 793-a62g's, one level up: the podman wrapper is CONFIGURATION,
# never inference. A caller that wants the gate to reach podman through a
# socket exports TILLANDSIAS_PODMAN_REMOTE_URL (or CONTAINER_HOST) and says so;
# common.sh honours it exactly as before. Absent that, the gate uses podman as
# the operating system provides it — the same podman a bare litmus run uses, so
# the two agree about what they tested.
#
# Pinned by litmus:gate-podman-mode-is-configuration-not-inference.

source "$SCRIPT_DIR/scripts/common.sh"

# Build/test DURATION telemetry (packet 682-emvg). Best-effort side-channel:
# times the pre-push gate so a cycle can see where its wall-clock goes. A timing
# failure must NEVER change build.sh's exit code or output, so the source and its
# no-op fallback are both `|| true`-guarded.
. "$SCRIPT_DIR/scripts/timing-log.sh" 2>/dev/null || true
command -v timing_emit >/dev/null 2>&1 || { timing_now_ms() { echo 0; }; timing_emit() { return 0; }; }
# ── ORDER 765-xpct: THE CHANGE-CLASS GATE SELECTOR ───────────────────────────
#
# Runs a guard only when the change could have affected what it checks. The
# operator approved BOTH LIGHT AND SCOPED on 2026-09-20, recorded verbatim on
# 765-xpct (yoga at 302118c56, macuahuitl independently) — scope reduction is
# the symmetric twin of bar_raise_governance and the loop must not self-enact
# it. That approval is ONE of six criteria; the rest are the fail-closed paths
# in scripts/change-class.sh and its 20/20 fixture.
#
# BEST-EFFORT SOURCE, AND THE FALLBACK RUNS EVERYTHING. If the library is
# missing or unreadable the stub below answers FULL to every question, so a tree
# without it gates exactly as it did before this order. That is the only safe
# direction: the cost of guessing wrong here is a check that did not run.
. "$SCRIPT_DIR/scripts/change-class.sh" 2>/dev/null || true
command -v change_class_tier >/dev/null 2>&1 || {
    change_class_tier() { echo FULL; }
    change_class_set()  { return 1; }
    change_class_record_full_run() { :; }
}

# THE KEEP-UNCONDITIONAL SET IS DATA, ONE ENTRY PER LINE, EACH NAMING THE
# INCIDENT IT WOULD HAVE CAUGHT. Removing an entry is then a reviewable diff
# with a citation to argue against, not an edit to a regex nobody reads.
# A guard named here runs on every gate whatever the change class, forever,
# until someone deletes its line and says why in the same commit.
_CLASS_KEEP_UNCONDITIONAL='
gate-stamp-verify            599-4wzr  a stale stamp vouched for a tree nobody built
release-preflight            599-4wzr  the release gate is the only tier that runs pre-build litmus
version-bump-isolation       dd8fd63f  a version bump rode in with unrelated code
plan-schema-divergence       440       the status vocabulary and the schema disagreed silently
added-fragments-parse        668-2xeh  an unreadable fragment reached trunk through the plan lane
script-exec-bits             668-2xeh  a checker shipped non-executable and was never invoked
guard-activation-audit       440       a guard shipped ORPHANED, invoked by nothing, and passed
salvage-net-roundtrip        1315-4a7j a salvage-only push was classified as the work lane and the
                                       874-w2gc deletion refusal became a warning, refusal text intact
'

_CLASS_SKIPPED=0        # how many guards this run did NOT run. A run that
                        # skipped anything is NOT a FULL run and must never
                        # record one — otherwise a chain of scoped runs keeps
                        # renewing its own licence to be scoped, forever.
_CLASS_SET_MEMO=""      # computed once per run; empty until first asked
# ORDER 2175-ctin: what the feature-gated cargo test step (tray,listen-vsock,
# headless bin tests) can READ, in the class selector's grammar (STEP_INPUTS:
# classes + path: globs). With a daily full proof (2174-dail) the step is
# skipped when no change touches any of these. GENERATED from the Rust sources
# by scripts/lua/scan-cargo-test-repo-roots.lua --list (headless + its path-dep
# closure), and gate step 954 runs that scanner's --check so a new embedded or
# read path cannot be missed here. Every uncertainty in the scan WIDENS this.
_CARGO_FEATURE_TEST_INPUTS="rust path:Cargo.toml path:scripts/lua/testdata/param-set/vectors.json path:scripts/lua/testdata/router-ab-verdict/bootstrap.json path:scripts/lua/testdata/router-tunings/** path:Cargo.lock path:rust-toolchain.toml path:.cargo/** path:.claude/CLAUDE.md path:.claude/CLAUDE.md/** path:.codex path:.codex/** path:.config path:.config/** path:.gemini/GEMINI.md path:.gemini/GEMINI.md/** path:.tillandsias path:.tillandsias/** path:assets path:assets/** path:cloud path:cloud/** path:docs/cheatsheets/github-credential-tools.md path:images path:images/** path:lib/chart.umd.js path:lib/chart.umd.js/** path:lib/highlight.min.css path:lib/highlight.min.css/** path:lib/highlight.min.js path:lib/highlight.min.js/** path:licences/acknowledgements/adefossez-htdemucs.yaml path:licences/acknowledgements/cc-by-4-0--google-deepmind-representations4d.yaml path:licences/acknowledgements/corridor-key-licence-2-0--nikopueringer-corridorkey2-0.yaml path:licences/acknowledgements/mit--ruicheng-moge-2-vitb-normal.yaml path:licences/acknowledgements/nvidia-open-model-license--nvidia-c-radiov4-so400m.yaml path:locales path:locales/** path:observatorium path:observatorium/** path:openspec/changes/studio-asset-pipeline/contract/examples/gatekeeper-v3.character-frames.json path:openspec/groundtruth/local-experts/floor-calibration-qwen3-embedding.jsonl path:openspec/groundtruth/local-experts/floor-calibration-qwen3-embedding-0.6b-n52.jsonl path:openspec/groundtruth/local-experts/floor-calibration-qwen3-embedding-4b.jsonl path:research path:research/** path:scripts/build-image.sh path:scripts/build-macos-tray.sh path:scripts/check-credential-channel.sh path:scripts/credential-keyring-probes.sh path:scripts/forge-swap/50-tillandsias-swap.rules path:scripts/forge-swap/swap.conf path:scripts/forge-swap/tillandsias-swap path:scripts/forge-swap/tillandsias-swap-gc.service path:scripts/forge-swap/tillandsias-swap-gc.timer path:scripts/forge-swap/tillandsias-swap@.service path:scripts/generate-repo-key.sh path:scripts/manage-cache.sh path:scripts/nix-cache-service.sh path:scripts/provider-limit-relay.sh path:scripts/run-observatorium.sh path:scripts/lua/check-lane-param-sets.lua path:scripts/lua/check-model-licence-register.lua path:scripts/lua/test-cloudflare-login.lua path:lib/lua/common/*.lua path:scripts/lua/test-cloudflare-oauth-core.lua path:scripts/lua/test-cloudflare-token-rotation.lua path:scripts/test-support/podman-mock.sh path:scripts/test-support/secret-tool-fake.sh path:skills path:skills/** path:tests/fixtures/recipe-basic/Recipefile path:tests/fixtures/recipe-basic/Recipefile/** path:tests/fixtures/recipe-basic/manifest.toml path:tests/fixtures/recipe-basic/manifest.toml/** path:tools path:tools/**"
# ORDER 2440-8893: what the two clippy passes COMPILE IN, in the selector's grammar, GENERATED by
# scripts/lua/scan-cargo-test-repo-roots.lua --list --workspace --compile-only (include*! targets, build.rs
# reads). Run-time reads are not clippy's input; step 954 --checks this list (a gap refuses).
_CARGO_CLIPPY_INPUTS="rust path:Cargo.toml path:scripts/lua/testdata/param-set/vectors.json path:scripts/lua/testdata/router-ab-verdict/bootstrap.json path:scripts/lua/testdata/router-tunings/** path:Cargo.lock path:rust-toolchain.toml path:.cargo/** path:assets path:assets/** path:cheatsheets/runtime/forge-constraints.md path:cloud/coordinator/test/fixtures/client-ops.json path:images path:images/** path:licences/acknowledgements/adefossez-htdemucs.yaml path:licences/acknowledgements/cc-by-4-0--google-deepmind-representations4d.yaml path:licences/acknowledgements/corridor-key-licence-2-0--nikopueringer-corridorkey2-0.yaml path:licences/acknowledgements/mit--ruicheng-moge-2-vitb-normal.yaml path:licences/acknowledgements/nvidia-open-model-license--nvidia-c-radiov4-so400m.yaml path:locales path:locales/** path:openspec/changes/studio-asset-pipeline/contract/examples/gatekeeper-v3.character-frames.json path:openspec/groundtruth/local-experts/floor-calibration-qwen3-embedding.jsonl path:openspec/groundtruth/local-experts/floor-calibration-qwen3-embedding-0.6b-n52.jsonl path:openspec/groundtruth/local-experts/floor-calibration-qwen3-embedding-4b.jsonl path:plan/fleet/services.yaml path:research path:research/** path:scripts/build-and-install-windows-local.ps1 path:scripts/build-image.sh path:scripts/clear-vault-host-credentials.ps1 path:scripts/lua/fleet-activity.lua path:scripts/forge-swap/50-tillandsias-swap.rules path:scripts/forge-swap/swap.conf path:scripts/forge-swap/tillandsias-swap path:scripts/forge-swap/tillandsias-swap-gc.service path:scripts/forge-swap/tillandsias-swap-gc.timer path:scripts/forge-swap/tillandsias-swap@.service path:scripts/install-macos.sh path:scripts/install-windows.ps1 path:scripts/lua/check-model-licence-register.lua path:scripts/manage-cache.sh path:scripts/run-observatorium.sh path:skills path:skills/** path:tests/fixtures/recipe-basic/Recipefile path:tests/fixtures/recipe-basic/Recipefile/** path:tests/fixtures/recipe-basic/manifest.toml path:tests/fixtures/recipe-basic/manifest.toml/** path:tools/trace-viewer/index.html"

_class_set_once() {
    [ -n "$_CLASS_SET_MEMO" ] && return 0
    _CLASS_SET_MEMO="$(change_class_set 2>/dev/null)" || _CLASS_SET_MEMO="(unavailable)"
    [ -n "$_CLASS_SET_MEMO" ] || _CLASS_SET_MEMO="(unavailable)"
    return 0
}

# _class_may_skip <guard> <declared-classes...> — build.sh owns the DATA, the
# library owns the RULE (change_class_may_skip), so the rule is reachable from
# scripts/lua/test-change-class.lua and the matrix stays where a reader of the gate
# will find it.
_class_may_skip() {
    local guard="$1"; shift
    _class_set_once
    change_class_may_skip "$guard" "$_CLASS_KEEP_UNCONDITIONAL" "$@"
}

# _class_skip_line <guard> <declared-classes...> — the POSITIVE statement of what
# did not run and why. Never a silent omission: a green that does not say what it
# skipped is read as full coverage, which is the failure this row exists to stop.
_class_skip_line() {
    local guard="$1"; shift
    _CLASS_SKIPPED=$((_CLASS_SKIPPED + 1))
    local base; base="$(git -C "$SCRIPT_DIR" merge-base HEAD "origin/${TILLANDSIAS_TRUNK_BRANCH:-linux-next}" 2>/dev/null | cut -c1-9)"
    _info "skip:class-selector:$guard — declared-inputs=$(printf '%s,' "$@" | sed 's/,$//') changed-classes=$(printf '%s' "$_CLASS_SET_MEMO" | tr '\n' ',' | sed 's/,$//') base=${base:-unknown} last-full=$(change_class_full_run_age_s)s-ago"
}

# 765-uti9 quick win (velocity audit F2/F10): anchor for the build-preamble
# record — everything between here and the --check timer (git hooks, podman
# registries, dev-proxy ensure, sidecar staging) was invisible to timing:,
# hiding the post-VERSION-bump sidecar rebuild that can dwarf the timed block.
_PREAMBLE_T0="$(timing_now_ms)"

# Get the actual user's home directory (works with sudo)
if [[ -n "${SUDO_USER:-}" ]]; then
    ACTUAL_HOME="$(getent passwd "$SUDO_USER" | cut -d: -f6)"
else
    ACTUAL_HOME="$HOME"
fi

INSTALL_DIR="$ACTUAL_HOME/.local/bin"
INSTALL_BIN="$INSTALL_DIR/tillandsias"
CACHE_DIR="$ACTUAL_HOME/.cache/tillandsias"

# NOTE: no unconditional `require_podman` gate here. Sourcing common.sh
# above already primed the Podman wrapper selection/generation (needed on
# immutable hosts where the default runtime dir is read-only); that setup
# is independent of whether Podman is actually reachable right now. Most
# flags below (--check, --test, plain debug builds, --install alone,
# --clean/--wipe/--remove) never touch Podman at all — every Podman call in
# this script already degrades gracefully (warn + continue) except the
# explicit guard before --init, and --ci/--ci-full/--release already
# self-guard via scripts/local-ci.sh's own require_podman calls at the
# specific points that need it. A blanket gate here would hard-block those
# Podman-independent flags on any host with a stopped/misconfigured Podman
# daemon for no reason. See
# plan/issues/build-sh-unconditional-podman-gate-2026-07-07.md.

# Colors
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
CYAN='\033[0;36m'
NC='\033[0m'

_info()  { [[ "${FLAG_GRAPHS:-false}" == true ]] || echo -e "${GREEN}[build]${NC} $*"; }
_warn()  { [[ "${FLAG_GRAPHS:-false}" == true ]] || echo -e "${YELLOW}[build]${NC} $*"; }
# ORDER 2289-bxzm: a refusing caller says _error right after its _run, so the script that
# exited 1 is named ONCE, on its own line, as red-script:<path> (an advisory caller warns
# instead and prints nothing). The land queue re-runs that one step to judge a red train.
_RED_SCRIPT=""
_error() {
    if [ -n "$_RED_SCRIPT" ]; then echo "red-script:$_RED_SCRIPT" >&2; _RED_SCRIPT=""; fi
    echo -e "${RED}[build]${NC} $*" >&2
}
# ORDER 1515-iwb3 (1247-amcu): a refusal says the rule that refused and what
# clears it, in the fleet's why/remedy shape.
_afford() { printf '  why: %s\n  remedy: %s\n' "$1" "$2" >&2; }
# ── ORDER 2253-iher: --keep-going — NAME EVERY RED STEP, NOT ONLY THE FIRST ──
# Opt-in (`--check --keep-going`, or `--gate-steps <root> --keep-going`); the
# default gate stays fail-fast so a red PR still fails in seconds. The bundle
# gate and the daily full run use it: a train's culprit search keys on the
# FAILING STEP, so the gate must name every one (bundle-landing design, phase 1).
#   - a gate-steps.d step that refuses is recorded and the scheduler (serial,
#     pool or lanes) carries on: _gs_one returns 0 after recording;
#   - an inline section's `exit <nonzero>` in the gate's own process is
#     recorded against the current _step name and execution continues after it;
#   - a PREREQUISITE phase (a build or the type-check: nothing after it means
#     anything) stays fatal, and is named as such;
#   - at the end: `red-steps:<n>` and one `red-step:<name>:rc=<n>` line each,
#     exit 1, and NO gate stamp is written.
# LIMIT, stated rather than hidden: build.sh runs under `set -e`, so a bare
# command failing outside an if/||/&& still aborts the gate; that abort is
# fatal in either mode (the EXIT trap names the phase in the timing record).
FLAG_KEEP_GOING="${FLAG_KEEP_GOING:-false}"
_KG_FILE=""
_KG_PID=$$
_KG_FATAL_RE="${TILLANDSIAS_GATE_KEEP_GOING_FATAL:-^(Building |Running clippy|target/debug/tillandsias is absent)}"
_kg_note() { # <name> <rc> — append one red; safe from pool/lane subshells
    [ -n "$_KG_FILE" ] || return 1
    printf 'red-step:%s:rc=%s\n' "$1" "$2" >> "$_KG_FILE"
}
_kg_summary() { # prints the reds; rc 0 when there were none
    [ -n "$_KG_FILE" ] && [ -s "$_KG_FILE" ] || return 0
    echo "red-steps:$(grep -c . "$_KG_FILE") (keep-going: every refusal below ran to its end)"
    cat "$_KG_FILE"
    return 1
}
_kg_arm() {
    [ "$FLAG_KEEP_GOING" = true ] || return 0
    _KG_FILE="$(mktemp "${TMPDIR:-/tmp}/gate-keep-going.XXXXXX")" || { _error "keep-going: no scratch file"; builtin exit 1; }
    # bash 3.2 (darwin's /bin/bash) has no BASHPID: an exec'd sh's parent IS
    # this shell (macbookair 2026-11-23). Inline, never in a helper function:
    # called as $(helper) it would name the command substitution's pid.
    _KG_PID="${BASHPID:-$(exec sh -c 'echo "$PPID"')}"
    echo "keep-going:armed (prerequisites stay fatal: $_KG_FATAL_RE)"
    exit() {
        local _rc="${1:-$?}"
        local _me="${BASHPID:-$(exec sh -c 'echo "$PPID"')}"
        if [ "$_rc" = 0 ] || [ "$_me" != "$_KG_PID" ] || [ -z "$_KG_FILE" ]; then builtin exit "$_rc"; fi
        if [[ "${_PHASE_NAME:-}" =~ $_KG_FATAL_RE ]]; then
            _kg_note "${_PHASE_NAME}" "$_rc (prerequisite: fatal)"
            _kg_summary
            builtin exit "$_rc"
        fi
        _kg_note "${_PHASE_NAME:-unnamed}" "$_rc"
        _error "keep-going: recorded red step '${_PHASE_NAME:-unnamed}' (rc=$_rc); continuing"
        return 0
    }
}
# ── Per-phase timing (order 758-jw6v) ────────────────────────────────────────
#
# WHY THIS EXISTS. `./build.sh --check` is the largest fixed cost in a
# meta-orchestration cycle — ~130s, run three or four times per cycle — and
# until now the only way to find out WHERE that went was to pipe the gate's
# output through a timestamper and diff the gaps. I did that, attributed a 58s
# gap to trace-coverage.sh, fixed trace-coverage.sh from 455s to 20s, and the
# gate moved 146s -> 130s. The win was real; the attribution was wrong by a
# factor of three, and wrong in the direction that would have justified more
# work on the thing already fixed.
#
# A number nobody can see is a number nobody checks. So the gate now measures
# itself: every `_step` closes the previous phase, and the end of the run
# prints the total plus any phase that took longer than the threshold.
#
# QUIET BY DEFAULT, because 45 phases of timing on every commit is the kind of
# noise that gets a signal ignored (734-sjb3). Only phases over
# TILLANDSIAS_GATE_SLOW_MS (default 5s) are named; TILLANDSIAS_GATE_PROFILE=1
# prints all of them.
_PHASE_NAME=""
_PHASE_T0=""
_PHASE_LOG=""
# Order 785-ibu9. `_PHASE_T0` measures BANNER TO BANNER, which is the phase's
# wall clock but NOT necessarily the named step's own cost: any work between a
# step's command and the next banner lands on the previous step's record. That
# inflated a real reading (783-xyk5 was filed on a step number that bundled
# work the guard did not do), so the emitted telemetry now carries the step's
# OWN measured work — the time spent inside `_run`, accumulated here — and
# falls back to the span only for phases that run no `_run` at all. The
# fallback is labelled in the record's `phase` field rather than silently
# mixed in, because an unattributable number that looks attributable is the
# defect this packet closes.
_PHASE_WORK_MS=0
_PHASE_RAN_WORK=0
# date '+%s%3N' is GNU-only. BSD/macOS date SUCCEEDS while passing %3N
# through literally ("<secs>3N"), so an exit-code guard never fires and the
# phase arithmetic explodes ("value too great for base" — first hit: macOS
# 2026-08-16, 766-class dialect skew). Validate digits; degrade to whole
# seconds — the report only names phases over TILLANDSIAS_GATE_SLOW_MS
# (default 5s), so second granularity keeps every consumer meaningful.
_now_ms() {
    local t
    t="$(date +%s%3N 2>/dev/null || true)" # gnu-date: ok (digit-validated below; degrades to seconds)
    case "$t" in
        ''|*[!0-9]*)
            t="$(date +%s 2>/dev/null || true)"
            case "$t" in
                ''|*[!0-9]*) t=0 ;;
                *) t=$((t * 1000)) ;;
            esac
            ;;
    esac
    printf '%s' "$t"
}

# ORDER 839-veey: the CPU time (user + sys, ms) of every child this shell has waited for, into
# _CPU_NOW, or -1 when it cannot be read. `times` is a builtin that reports THIS shell's
# children, so it must run in this shell: inside $(...) it would report the subshell's (zero).
# Hence a file, under the gitignored target/ (never /tmp: 2408-rkvd).
_cpu_children_now() {
    local f="${_PHASE_CPU_FILE:-$SCRIPT_DIR/target/.gate-phase-cpu}"
    _CPU_NOW=-1
    # 2633-t43m: defined before ANY return. With no target/ (a fresh worktree) the
    # `times` write fails and the early return below used to leave _PSI_NOW unset,
    # so the phase start died under set -u ("_PSI_NOW: unbound variable") and
    # ./build.sh --gate-steps . --gate-step N never reached its step.
    _PSI_NOW=-1
    { times >"$f"; } 2>/dev/null || return 0
    _CPU_NOW="$(awk 'NR == 2 { s = 0
            for (i = 1; i <= 2; i++) { t = $i; m = t; sub(/m.*/, "", m); sec = t; sub(/^[0-9]+m/, "", sec); sub(/s$/, "", sec); s += m * 60000 + sec * 1000 }
            printf "%d", s }' "$f" 2>/dev/null)" || _CPU_NOW=-1
    [[ "$_CPU_NOW" =~ ^[0-9]+$ ]] || _CPU_NOW=-1
    # ORDER 2421-mmbq: CPU time cannot tell contention from work it does not see (a podman
    # container runs under conmon, outside this shell's children). The kernel's CPU
    # pressure counter can: "some total" is the microseconds at least one task waited for
    # a CPU. Read with the builtin, no subshell; -1 where there is no PSI (macOS, msys).
    _PSI_NOW=-1
    local _k _a _b _c _t
    if [[ -r "${_PHASE_PSI_FILE:-/proc/pressure/cpu}" ]]; then
        while read -r _k _a _b _c _t; do
            if [[ "$_k" == some && "$_t" == total=* ]]; then _PSI_NOW=$(( ${_t#total=} / 1000 )); break; fi
        done < "${_PHASE_PSI_FILE:-/proc/pressure/cpu}"
    fi
}

_phase_close() {
    [[ -n "$_PHASE_NAME" ]] || return 0
    local now elapsed work cpu
    now="$(_now_ms)"
    elapsed=$(( now - _PHASE_T0 ))
    [[ "$elapsed" -ge 0 ]] || elapsed=0
    work="$_PHASE_WORK_MS"
    [[ "$work" -ge 0 ]] || work=0
    # span<TAB>work<TAB>name<TAB>cpu — `work` is -1 when the phase measured no `_run`,
    # so a consumer can tell "measured zero work" from "nothing to measure". `cpu` (839-veey)
    # is the CPU its children used, -1 when it could not be read.
    [[ "$_PHASE_RAN_WORK" == 1 ]] || work=-1
    _cpu_children_now
    cpu=-1
    if [[ "${_PHASE_CPU0:--1}" -ge 0 && "$_CPU_NOW" -ge 0 ]]; then
        cpu=$(( _CPU_NOW - _PHASE_CPU0 ))
        [[ "$cpu" -ge 0 ]] || cpu=-1
    fi
    # `psi` (2421-mmbq): the CPU-pressure stall during the phase, ms; -1 without PSI.
    local psi=-1
    if [[ "${_PHASE_PSI0:--1}" -ge 0 && "$_PSI_NOW" -ge 0 ]]; then
        psi=$(( _PSI_NOW - _PHASE_PSI0 ))
        [[ "$psi" -ge 0 ]] || psi=-1
    fi
    _PHASE_LOG="${_PHASE_LOG}${elapsed}	${work}	${_PHASE_NAME}	${cpu}	${psi}
"
    _PHASE_NAME=""
}

# ORDER 1305-udgs. Run one guard under a deadline and leave NOTHING behind.
#
# `timeout N cmd` kills cmd; it does not reliably reach cmd's CHILDREN, and
# `setsid timeout ...` does not fix it either — measured here 2026-09-20: a door
# run left NINE survivors including the `timeout` processes themselves, and
# setsid's exit propagation also broke the 124 detection, so two timed-out guards
# were reported as REFUSALS rather than skips.
#
# So: put the guard in its own session (setsid + background makes pid == pgid),
# poll it, and on expiry signal THE GROUP — TERM, then KILL for anything that
# traps. Returns 124 on expiry, matching timeout's convention, so the caller is
# unchanged. A door that returns quickly while leaving background work behind is
# a door whose next run collides with its own last one.
# ORDER 1384-bqhy: the door's one call into the binary's classifier. Prints
# ok|skip|could-not-run|timed-out|cannot-start|no-space|refused, or nothing when
# no binary can answer (the caller books that as could-not-run, never a pass).
_pf_classify() {  # $1 = rc, $2 = captured output file
    [ -n "${_pf_plan_bin:-}" ] || return 0
    "$_pf_plan_bin" script classify --rc "$1" --file "$2" 2>/dev/null || true
}

# ORDER 1600-nn5b. THE DOOR SWEEPS WHAT A KILLED GUARD LEFT REGISTERED. A fixture
# that `git worktree add`s registers the worktree in THIS checkout's .git, and
# when the door's KILL lands while bash waits on a long step, no trap of the
# fixture's can run (MEASURED 2026-10-11 on darwin: after deadline-killed
# preflights, `git worktree list` held closure-guards.*/wt and
# scorable-quoting.*/wt under $TMPDIR, five and two times). So every guard runs
# with its OWN TMPDIR, and afterwards the door removes ONLY the worktrees whose
# registered path lies under that directory (never by name pattern), prints
# each as `swept:worktree:<path>` into <outfile>.swept, and deletes the dir.
#
# ORDER 1753-p925. NO PROCESS SUBSTITUTION HERE. The worktree listing is read
# from a FILE that a plain foreground `git … >file` wrote, never from
# `< <(git …)`. In darwin's /bin/bash 3.2 a process substitution is an async
# child, its SIGCHLD is reaped with malloc inside the signal handler, and the
# late sweep below ran one per guard root: at a 260-guard roster the handler
# landed inside a realloc every run and bash aborted on heap corruption
# ("BUG IN CLIENT OF LIBMALLOC: memory corruption of free block"), exit 133
# AFTER the verdict line. $5 = a listing file a caller already wrote (the late
# sweep writes it once for all roots); without it this writes its own.
_pf_worktree_list() {  # $1 = file to write
    git -C "$SCRIPT_DIR" worktree list --porcelain > "$1" 2>/dev/null || : > "$1"
}
_pf_sweep_under() {  # $1 = resolved root, $2 = root as given, $3 = file to append to, $4 = tag, $5 = listing (optional)
    local _k _v _list="${5:-}" _own=""
    if [ -z "$_list" ]; then
        _list="$3.wtlist"; _own=1
        _pf_worktree_list "$_list"
    fi
    while read -r _k _v; do
        [ "$_k" = worktree ] || continue
        case "$_v" in
            "$1"/*|"$2"/*)
                # -f -f: a guard KILLed inside `git worktree add` leaves the
                # worktree LOCKED ("initializing"), which one --force refuses.
                if git -C "$SCRIPT_DIR" worktree remove -f -f "$_v" >/dev/null 2>&1; then
                    echo "$4:$_v" >> "$3"
                else
                    echo "$4-failed:$_v" >> "$3"
                fi ;;
        esac
    done < "$_list"
    [ -z "$_own" ] || rm -f "$_list"
}
_pf_sweep_guard_tmp() {  # $1 = the guard's TMPDIR, $2 = outfile
    local _gt="$1" _real
    [ -n "$_gt" ] && [ -d "$_gt" ] || return 0
    _real="$(cd "$_gt" 2>/dev/null && pwd -P)" || _real=""
    if [ -n "$_real" ]; then
        _pf_sweep_under "$_real" "$_gt" "$2.swept" "swept:worktree"
        # Recorded for the LATE sweep: without setsid (darwin) a KILLed
        # guard's children outlive it and can register a worktree AFTER this.
        echo "$_real" >> "$(dirname "$2")/guard-tmp-roots"
    fi
    rm -rf "$_gt"
}
# ORDER 1618-baia. A KILLed guard's per-run FIXTURE SCRATCH. The third safe kind
# of scratch (1611-imnj, the coordinator's ruling) is
# .tillandsias/fixture-scratch/<guard>.<pid>, for fixtures whose Lua subject
# reads through repo-confined fs. Its guard's EXIT trap removes it, and a KILL
# runs no trap. The door knows both names: the guard's file stem, and the pid
# it started (the guard's own $$, since the subshell execs it). Recorded like a
# worktree sweep, as `swept:fixture-scratch:<path>` in <outfile>.swept.
_pf_sweep_fixture_scratch() {  # $1 = guard path, $2 = its pid, $3 = outfile
    local _n _d
    _n="$(basename "$1")"; _n="${_n%.sh}"; _n="${_n%.lua}"
    _d="$SCRIPT_DIR/.tillandsias/fixture-scratch/$_n.$2"
    [ -n "$_n" ] && [ -n "$2" ] && [ -d "$_d" ] || return 0
    if rm -rf "$_d"; then
        echo "swept:fixture-scratch:$_d" >> "$3.swept"
    else
        echo "swept:fixture-scratch-failed:$_d" >> "$3.swept"
    fi
}
# ORDER 2604-yg5s. A KILLed guard's LUA FIXTURE-KIT SCRATCH. The kit's root is
# target/plan-scratch (lib/lua/common/fixture.lua, 2106-scrt), which none of the
# sweeps above reach. Measured 2026-12-05: a deadline KILL left a fixture's git
# worktree REGISTERED in the checkout's .git, and the root held 876 leftover
# leaves. The scratch door records the guard tag the launcher exports beside each
# top-level leaf (<root>/.guard-tags/<leaf>), so this sweeps EXACTLY the leaves
# whose record names the killed guard's tag. That attribution is by name, never
# by age, so a sibling guard's leaves cannot be touched. It unregisters any
# worktree under such a leaf first, then removes the leaf and its record.
# Recorded as swept:kit-worktree:<path> and swept:kit-scratch:<path>.
_pf_sweep_kit_scratch() {  # $1 = guard tag, $2 = outfile
    local _root _rec _tag _leaf _k _wt
    _root="$(cd "$SCRIPT_DIR/target/plan-scratch" 2>/dev/null && pwd -P)" || return 0
    [ -n "$1" ] && [ -d "$_root/.guard-tags" ] || return 0
    for _rec in "$_root/.guard-tags"/*; do
        [ -f "$_rec" ] || continue
        _tag=""; read -r _tag < "$_rec" || true
        [ "$_tag" = "$1" ] || continue
        _leaf="$_root/${_rec##*/}"
        # 1753-p925: listed into a file, never `< <(git …)`
        git -C "$SCRIPT_DIR" worktree list --porcelain > "$2.kitwt" 2>/dev/null || : > "$2.kitwt"
        while read -r _k _wt; do
            [ "$_k" = worktree ] || continue
            case "$_wt" in
                "$_leaf"/*|"$_leaf")
                    # -f -f: a guard KILLed inside `git worktree add` leaves it locked
                    if git -C "$SCRIPT_DIR" worktree remove -f -f "$_wt" >/dev/null 2>&1; then
                        echo "swept:kit-worktree:$_wt" >> "$2.swept"
                    else
                        echo "swept:kit-worktree-failed:$_wt" >> "$2.swept"
                    fi ;;
            esac
        done < "$2.kitwt"
        rm -f "$2.kitwt"
        if [ ! -e "$_leaf" ] || rm -rf "$_leaf"; then
            echo "swept:kit-scratch:$_leaf" >> "$2.swept"
            rm -f "$_rec"
        else
            echo "swept:kit-scratch-failed:$_leaf" >> "$2.swept"
        fi
    done
}
# ORDER 1630-dwab. A KILLed guard's DECLARED IN-CHECKOUT ARTIFACTS. A writer
# that must keep its copies beside the scripts it copies is declared in
# scripts/portability/checkout-writers.txt (1611-imnj), and its declaration may
# name what it leaves: `<writer> artifacts=<basename-glob> <reason>`. Its traps
# remove them, and a KILL runs no trap. The guard the door killed is that
# writer, or names the writer's path in its own source (the lc-numeric signal
# .lua runs scripts/lua/test-awk-float-lc-numeric.lua). Only UNTRACKED files whose
# basename matches are removed, each by its literal path, never a glob rm, so
# a tracked file can never go. Recorded as `swept:declared-artifact:<path>`.
_pf_sweep_declared_artifacts() {  # $1 = guard path (roster-relative), $2 = outfile
    local _decl="$SCRIPT_DIR/scripts/portability/checkout-writers.txt" _w _a _rest _f _g
    local -a _globs=()
    [ -f "$_decl" ] && [ -f "$SCRIPT_DIR/$1" ] || return 0
    while read -r _w _a _rest; do
        case "$_w" in ''|'#'*) continue ;; esac
        case "$_a" in artifacts=?*) ;; *) continue ;; esac
        if [ "$_w" = "$1" ] || grep -qF "$_w" "$SCRIPT_DIR/$1" 2>/dev/null; then
            _globs+=("${_a#artifacts=}")
        fi
    done < "$_decl"
    [ "${#_globs[@]}" -gt 0 ] || return 0
    # 1753-p925: listed into a file, never `< <(git …)` (see _pf_sweep_under)
    git -C "$SCRIPT_DIR" ls-files --others --exclude-standard > "$2.untracked" 2>/dev/null || : > "$2.untracked"
    while IFS= read -r _f; do
        [ -n "$_f" ] || continue
        for _g in "${_globs[@]}"; do
            # an unquoted case pattern matches as a glob and is never expanded
            case "${_f##*/}" in
                $_g)
                    if rm -f "$SCRIPT_DIR/$_f"; then
                        echo "swept:declared-artifact:$SCRIPT_DIR/$_f" >> "$2.swept"
                    else
                        echo "swept:declared-artifact-failed:$SCRIPT_DIR/$_f" >> "$2.swept"
                    fi
                    break ;;
            esac
        done
    done < "$2.untracked"
    rm -f "$2.untracked"
}
# ORDER 1650-fb7z. A STALE INDEX LOCK. Three preflights on yolanda (2026-10-12)
# each left a 0-byte .git/index.lock with no git alive, and the next git add /
# git switch refused on it. A git that gets SIGTERM removes its own lock (its
# signal handlers clean lockfiles up), so the door's TERM is not what strands
# one. A SIGKILL to git while it holds the lock is: proc.run's timeout_ms
# SIGKILLs the command's process group (tillandsias-exec), and the Lua guard
# around it then ends on its own, so the door never killed anything. And a
# guard's git in a group of its own outlives the door's group KILL. MEASURED in
# tillandsias-build (git 2.55.0): porcelain `git diff` holds index.lock for its
# whole index refresh, and GIT_OPTIONAL_LOCKS=0 does NOT stop it (the lock was
# seen in 91 of 183 polls with it set, 90 of 182 without). It does stop
# `git status` writing the refreshed index (git's documented meaning), so
# _pf_run_guard sets it to narrow the window. This sweep closes it, after a
# killed guard and once more from the preflight's EXIT trap (_pf_sweep_late).
#
# The lock is removed only when it is NEWER than the start mark (a lock
# older than the guard is not the door's to touch) AND no live process holds it
# (git keeps the lock's fd open from create to rename). The holder check reads
# the door's own process table (/proc, else lsof), and Windows git.exe through
# tasklist where that is reachable (MSYS, or a WSL guest with interop: the
# Windows side of a /mnt/c checkout is invisible to the guest's /proc). When a
# holder cannot be ruled out the lock is KEPT, and named, never removed.
_pf_index_lock_held() {  # $1 = absolute lock path, $2 = scratch prefix; 0 = held or unknown, 1 = proven free
    local _pat _hit _e _pid _c _tl
    if [ -d /proc/self/fd ] && command -v find >/dev/null 2>&1; then
        _pat="$(printf '%s' "$1" | sed 's/[][*?\\]/\\&/g')"
        _hit="$(find /proc/[0-9]*/fd -lname "$_pat" -print -quit 2>"$2.lockscan")"
        if [ -n "$_hit" ]; then rm -f "$2.lockscan"; return 0; fi
        # an fd table this door may not read is a holder it cannot rule out,
        # when the process is a git
        while IFS= read -r _e; do
            case "$_e" in *"/proc/"[0-9]*"/fd"*) ;; *) continue ;; esac
            _pid="${_e#*/proc/}"; _pid="${_pid%%/*}"
            case "$_pid" in ''|*[!0-9]*) continue ;; esac
            _c="$(cat "/proc/$_pid/comm" 2>/dev/null)" || _c=""
            # a git daemon (a mirror container's, whose fds a toolbox in
            # another user namespace cannot readlink) serves bare repositories
            # and never holds a worktree index.lock (1900-tm9v)
            case "$_c" in git-daemon|git-upload-pa*|git-receive-pa*) continue ;; esac
            case "$(tr '\0' ' ' < "/proc/$_pid/cmdline" 2>/dev/null)" in "git daemon "*) continue ;; esac
            case "$_c" in git*) rm -f "$2.lockscan"; return 0 ;; esac
        done < "$2.lockscan"
        rm -f "$2.lockscan"
    elif command -v lsof >/dev/null 2>&1; then
        _hit="$(lsof -t -- "$1" 2>/dev/null)" || _hit=""
        [ -z "$_hit" ] || return 0
    else
        return 0
    fi
    if command -v tasklist.exe >/dev/null 2>&1; then
        _tl="$(MSYS_NO_PATHCONV=1 tasklist.exe /FI "IMAGENAME eq git.exe" /NH 2>/dev/null)" || return 0
        case "$_tl" in *[Gg][Ii][Tt].[Ee][Xx][Ee]*) return 0 ;; esac
    fi
    return 1
}
_pf_sweep_index_lock() {  # $1 = start mark, $2 = outfile, $3 = tag (default index-lock)
    local _gd _l _t="${3:-index-lock}"
    [ -n "$1" ] && [ -f "$1" ] || return 0
    if [ -d "$SCRIPT_DIR/.git" ]; then
        _gd="$SCRIPT_DIR/.git"
    else
        _gd="$(git -C "$SCRIPT_DIR" rev-parse --absolute-git-dir 2>/dev/null)" || return 0
    fi
    # 1683-tgyc: `find -newer`, not `[ -nt ]`. bash 3.2 (macOS /bin/bash)
    # compares -nt in whole seconds, so a lock made in the run's first second
    # read as "not newer" and was never swept on a Mac. find compares the
    # full timestamp on BSD and GNU alike.
    [ -e "$_gd/index.lock" ] && [ -n "$(find "$_gd/index.lock" -newer "$1" 2>/dev/null)" ] || return 0
    _l="$(cd "$_gd" 2>/dev/null && pwd -P)/index.lock"
    if _pf_index_lock_held "$_l" "$2"; then
        echo "kept:$_t:$_l — a live process holds it, or none could be ruled out" >> "$2.swept"
    elif rm -f "$_l"; then
        echo "swept:$_t:$_l" >> "$2.swept"
    else
        echo "swept:$_t-failed:$_l" >> "$2.swept"
    fi
}
# The late sweep, from the preflight's EXIT trap: the recorded roots only.
_pf_sweep_late() {  # $1 = the preflight run dir
    local _r
    [ -n "$1" ] && [ -d "$1" ] || return 0
    if [ -s "$1/guard-tmp-roots" ]; then
        # 1753-p925: ONE listing for every root, read from a file.
        _pf_worktree_list "$1/late.wtlist"
        while read -r _r; do
            [ -n "$_r" ] && _pf_sweep_under "$_r" "$_r" "$1/late.swept" "swept:worktree-late" "$1/late.wtlist"
        done < "$1/guard-tmp-roots"
    fi
    # ORDER 1650-fb7z: a guard the door never killed can still leave the lock.
    # proc.run's timeout_ms SIGKILLs the command's group (tillandsias-exec), and
    # a git killed so runs no lockfile cleanup, while the Lua guard around it
    # ends on its own. So the lock is also swept once here, dated against the
    # run's start mark.
    _pf_sweep_index_lock "$1/start" "$1/late" index-lock-late
    [ ! -s "$1/late.swept" ] || cat "$1/late.swept"
}

# ORDER 1614-5x7m. THE DOOR'S CLOCK, read without a fork, because it is read
# on every poll: perl's Time::HiRes costs 24 ms a read under -b. Sets _PF_NOW in
# microseconds and _PF_CLOCK to name the method. bash 5's EPOCHREALTIME gives
# wall-us; darwin's /bin/bash is 3.2, which has only $SECONDS (wall-s, scaled
# so one comparison serves both). The version test keeps an EXPORTED
# EPOCHREALTIME, a constant to bash 3.2, from freezing the clock.
_pf_now() {
    if [ "${BASH_VERSINFO[0]:-0}" -ge 5 ] && [ -n "${EPOCHREALTIME:-}" ]; then
        _PF_CLOCK=wall-us; _PF_NOW=${EPOCHREALTIME//[!0-9]/}
    else
        _PF_CLOCK=wall-s; _PF_NOW=$(( SECONDS * 1000000 ))
    fi
}

# ORDER 1616-njfd. THE FRONT DOOR'S BUDGET, PER REGIME, from measurement. The
# old budget was one constant: 150 s, the floor host's 140 s plus ten
# (1305-udgs). Darwin cannot meet it, with the 1614-5x7m wall-clock door in
# place. MEASURED standalone on an M5 MacBook Air, 2026-10-11:
# 179 s plain and 376 s under taskpolicy -b. The coordinator approved about
# 10% over each: darwin 200 s, darwin background QoS 415 s, everything else
# unchanged at 150 s. TILLANDSIAS_PREFLIGHT_BUDGET_S still wins. Background QoS
# is read from the scheduler: under `taskpolicy -b` a process's priority reads
# 4, against 31 plain (measured). One ps per preflight, no pipe. Sets
# _PF_BUDGET (seconds) and _PF_BUDGET_REGIME (override|darwin-background|darwin|floor).
#
# ORDER 1636-6k6k (coordinator ruling 2026-10-12): AND THE PUSH-DECIDER
# DEADLINE, per regime, in this one place. Sets _PF_DECIDER_DEADLINE (seconds),
# the per-guard deadline for check-* deciders; fixtures keep the door's 5 s.
# MEASURED on darwin-background (the distribution is in the 1636-6k6k row,
# 7a990a936; the no-raise rule's re-measurement): the door's own launcher, no
# deadline, taskpolicy -b, 250 guards. The 91 check-* deciders: p50 2 s, p90
# 9 s, p95 15 s, and 13 of them were deadline-skipped at 5 s, so the gate
# refused trees the door had passed (#371 on check-sigpipe-verdict-pipelines-
# added). That distribution was taken on bare trunk, an EMPTY diff, so it read
# the diff-scoped deciders as free. Re-measured alone on four landed PRs' real
# diffs (#369 #370 #371 #374, 1-10 files): only sigpipe-verdict-added scaled
# (1-70 s, one fork per line of each touched file; now one awk pass, 2-8 s),
# and the nine deciders this deadline is for then cost at most 18 s, constant
# across diffs (script-exec-bits 16-18 s, skills-single-source 14 s). So the
# decider deadline is 20 s, and this regime's budget moves 415 -> 450 s. Four
# take 40-173 s whatever the diff (fragment-keys-are-read,
# mo-full-attestations, added-test-is-referenced, append-vs-origin-fold) and
# stay deadline-skipped, named. Plain darwin and the floor are unchanged at
# 5 s until measured.
_pf_budget() {
    local _pri
    _PF_DECIDER_DEADLINE=5
    if [ -n "${TILLANDSIAS_PREFLIGHT_BUDGET_S:-}" ]; then
        _PF_BUDGET="$TILLANDSIAS_PREFLIGHT_BUDGET_S"; _PF_BUDGET_REGIME=override
        return 0
    fi
    case "$(uname -s 2>/dev/null)" in
        Darwin)
            _pri="$(ps -o pri= -p "$$" 2>/dev/null)"; _pri="${_pri// /}"
            if [ -n "$_pri" ] && [ "$_pri" -le 4 ] 2>/dev/null; then
                _PF_BUDGET=450; _PF_BUDGET_REGIME=darwin-background; _PF_DECIDER_DEADLINE=20
            else
                _PF_BUDGET=200; _PF_BUDGET_REGIME=darwin
            fi ;;
        *)
            _PF_BUDGET=150; _PF_BUDGET_REGIME=floor ;;
    esac
}

# ORDER 2272-cuxh. WHERE THE DOOR WAS WHEN ITS BUDGET RAN OUT, and how far past
# it ran. The time is the budget itself, so the reporter's POSITION is what is
# kept: the first roster guard it was still on. Sets _PF_REACHED once.
_pf_note_budget() {  # $1 = elapsed s, $2 = roster position, $3 = guard
    [ -z "${_PF_REACHED:-}" ] || return 0
    [ "$1" -lt "$_PF_BUDGET" ] || _PF_REACHED="$2:${3##*/}"
}
# tail = seconds past the budget (0 inside it). A budget crossed after the last
# guard was reported (the sweep) reads after-roster, never "never".
_pf_tail_fields() {  # $1 = wall s; prints the two summary fields
    local _t=$(( $1 - _PF_BUDGET ))
    if [ "$_t" -le 0 ]; then
        printf 'budget-reached-at=never tail=0s'
    else
        printf 'budget-reached-at=%s tail=%ss' "${_PF_REACHED:-after-roster}" "$_t"
    fi
}

# ORDER 2275-fcpy. THE BENCH. A mid-tier host ran 39 guards to their 5 s deadline
# on every door and threw the answer away: ~52 s of a 149 s door (lenovinha, six
# idle doors, 2026-11-23). A guard that outlived its deadline on TWO doors in a
# row, with the same content, is not started here; it is NAMED with the bound
# and its date, counted benched=, and counted as unanswered (partial:, never
# ok:), as the deadline skip it replaces was. Retried when its own file changes,
# after 24 h, under a longer deadline, or with --full. A guard that finishes is
# forgotten, so a fast host benches nothing.
# ADVISORY ONLY: no file, a corrupt one, another host's, an unwritable one: every
# guard starts, and nothing here can refuse. One file per host, beside the common
# .git, so a fresh worktree starts warm. TILLANDSIAS_PREFLIGHT_BENCH=off disables.
# Line: path TAB args|- TAB blob TAB times-over TAB bound-s TAB epoch
# WHO THIS HOST IS. `uname -n` inside a toolbox is "toolbx" on every host
# (macuahuitl, 2026-11-24: one record name for all of them). The machine id is
# the host's own; hashed, since it is an identifier. The locus (uname -n) stays
# as the second half: a toolbox door and a bare one time differently. A container
# that cannot name its host has no bench.
_pf_bench_host() {
    local _f _id="" _root="${TILLANDSIAS_PREFLIGHT_BENCH_HOSTROOT:-}"
    for _f in "$_root/run/host/etc/machine-id" "$_root/etc/machine-id"; do
        [ -r "$_f" ] && read -r _id < "$_f" && [ -n "$_id" ] && break
        _id=""
    done
    # An image's own machine-id is not the host's: inside a container only the
    # bind at /run/host, or a toolbox's link to it, counts.
    if [ -e "$_root/run/.containerenv" ] && [ ! -r "$_root/run/host/etc/machine-id" ]; then return 1; fi
    if [ -n "$_id" ]; then
        _id="$(printf '%s' "$_id" | git hash-object --stdin 2>/dev/null)" || return 1
        _id="${_id:0:12}"
    else
        _id="name"
    fi
    printf '%s.%s' "$_id" "$(uname -n)"
}
# HOW CONTENDED THE DOOR WAS. Measured on lenovinha (16 cores, 2026-11-24): 8, 16
# and 32 busy loops gave 10, 33 and 47 guards the 40-skip idle door does not skip;
# cpu pressure read 2, 29, 91 % against 0-1 idle, so pressure alone cannot see the
# first. FOREIGN is the cpu other processes used, as a percent of the machine:
# busy time from /proc/stat less this shell's own and its reaped children's.
_pf_bench_sample() {  # prints: busy-jiffies total-jiffies own-jiffies cpu-some-us wall-s; nothing where unreadable
    local _b _t _o _p
    read -r _b _t <<< "$(awk '/^cpu /{b=$2+$3+$4+$7+$8+$9; printf "%.0f %.0f", b, b+$5+$6; exit}' /proc/stat 2>/dev/null)"
    _o="$(sed 's/^.*) //' "/proc/$$/stat" 2>/dev/null | awk '{print $12+$13+$14+$15}')"
    _p="$(sed -n 's/^some .*total=//p' /proc/pressure/cpu 2>/dev/null)"
    [ -n "$_b" ] && [ -n "$_t" ] && [ -n "$_o" ] && [ -n "$_p" ] || return 1
    printf '%s %s %s %s %s' "$_b" "$_t" "$_o" "$_p" "$SECONDS"
}
# $1 = sample at start, $2 = at the end: "<cpu-some %> <foreign %>", integers.
_pf_bench_contention() {
    awk -v a="$1" -v z="$2" 'BEGIN {
        if (split(a, s, " ") != 5 || split(z, e, " ") != 5) exit 1
        w = e[5] - s[5]; t = e[2] - s[2]; if (w <= 0 || t <= 0) exit 1
        f = (e[1] - s[1]) - (e[3] - s[3]); if (f < 0) f = 0
        printf "%d %d", 100 * (e[4] - s[4]) / (w * 1000000), 100 * f / t }' /dev/null
}
# $1 = cpu-some %, $2 = foreign %: 0 only where an "over" means the guard is slow.
_pf_bench_quiet() {
    case "$1$2" in ''|*[!0-9]*) return 1 ;; esac
    [ "$1" -le "$_PF_BENCH_MAX_SOME" ] && [ "$2" -le "$_PF_BENCH_MAX_FOREIGN" ]
}
# Where /proc answers nothing (darwin): the 1-minute load when the door STARTED,
# in percent of the cores. Coarse, and unmeasured against a loaded Mac; its four
# quiet doors started at 1.39-1.49. LC_ALL=C: under fr_CH sysctl prints "{ 3,62 ...".
_pf_bench_start_load() {
    local _l _n
    _l="$(LC_ALL=C sysctl -n vm.loadavg 2>/dev/null)" && _n="$(sysctl -n hw.ncpu 2>/dev/null)" || return 1
    LC_ALL=C awk -v l="$_l" -v n="$_n" 'BEGIN { split(l, a, " "); if (a[2] !~ /^[0-9.]+$/ || n + 0 <= 0) exit 1; printf "%d", 100 * a[2] / n }' /dev/null
}
_PF_BENCH_MAX_START_LOAD=20
_PF_BENCH_MAX_SOME=3
_PF_BENCH_MAX_FOREIGN=15
_pf_bench_path() {
    local _c _h
    _h="$(_pf_bench_host)" || return 1
    if [ -n "${TILLANDSIAS_PREFLIGHT_BENCH_FILE:-}" ]; then printf '%s' "$TILLANDSIAS_PREFLIGHT_BENCH_FILE"; return 0; fi
    _c="$(git -C "$SCRIPT_DIR" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" || return 1
    [ -n "$_c" ] && [ "${_c##*/}" = .git ] || return 1
    printf '%s/.cache/metrics/preflight-bench.%s.tsv' "${_c%/.git}" "$_h"
}
# $1 = work dir (roster in $1/roster; writes $1/blobs): path TAB blob, existing files only
_pf_bench_blobs() {
    cut -f1 "$1/roster" | sort -u | while IFS= read -r _f; do
        [ ! -f "$SCRIPT_DIR/$_f" ] || printf '%s\n' "$_f"
    done > "$1/blob-paths"
    ( cd "$SCRIPT_DIR" && git hash-object --no-filters --stdin-paths ) < "$1/blob-paths" > "$1/blob-ids" 2>/dev/null || return 1
    paste "$1/blob-paths" "$1/blob-ids" > "$1/blobs"
}
# $1 = work dir, $2 = bench file, $3 = door deadline, $4 = decider deadline, $5 = now.
# Writes $1/<roster index>.benched ("<bound> <epoch>") for each guard not to start.
_pf_bench_load() {
    [ -r "$2" ] && [ -s "$1/blobs" ] || return 0
    awk -F'\t' -v dir="$1" -v dl="$3" -v ddl="$4" -v now="$5" -v host="$(_pf_bench_host)" -v bf="$2" '
        FILENAME == dir "/blobs" { blob[$1] = $2; next }
        FILENAME == bf {
            if (FNR == 1) { good = ($0 == "# preflight-bench v2 " host); next }
            if (!good || NF != 6 || $4 !~ /^[0-9]+$/ || $5 !~ /^[0-9]+$/ || $6 !~ /^[0-9]+$/) next
            if ($4 + 0 >= 2 && $6 + 0 <= now + 0 && now - $6 < 86400 && blob[$1] == $3) { b[$1 "\t" $2] = $5; t[$1 "\t" $2] = $6 }
            next
        }
        { i++; k = $1 "\t" (NF > 1 ? $2 : "-")
          d = ($1 ~ /^scripts\/(lua\/)?check-/) ? ddl : dl
          if ((k in b) && d + 0 <= b[k] + 0) { f = dir "/" i ".benched"; print b[k], t[k] > f; close(f) } }
    ' "$1/blobs" "$2" "$1/roster" 2>/dev/null || { rm -f "$1"/*.benched; return 0; }
}
# $1 = work dir ($1/outcomes: path TAB args|- TAB over|done TAB deadline), $2 = bench file, $3 = now,
# $4 = 1 when the door was quiet. A contended or unmeasured door records no "over";
# a finish is still a finish.
_pf_bench_save() {
    local _tmp
    [ -s "$1/outcomes" ] && [ -s "$1/blobs" ] || return 0
    mkdir -p "${2%/*}" 2>/dev/null || return 0
    _tmp="$2.$$.tmp"
    [ -r "$2" ] && cp "$2" "$1/bench.old" 2>/dev/null || : > "$1/bench.old"
    awk -F'\t' -v OFS='\t' -v dir="$1" -v now="$3" -v host="$(_pf_bench_host)" -v quiet="$4" '
        FILENAME == dir "/blobs" { blob[$1] = $2; next }
        FILENAME == dir "/bench.old" {
            if (FNR == 1) { good = ($0 == "# preflight-bench v2 " host); next }
            if (!good || NF != 6 || $4 !~ /^[0-9]+$/ || $5 !~ /^[0-9]+$/ || $6 !~ /^[0-9]+$/) next
            if ($6 + 0 > now + 0 || now - $6 > 604800) next
            k = $1 "\t" $2; h[k] = $3; n[k] = $4; b[k] = $5; t[k] = $6; next
        }
        { k = $1 "\t" $2
          if ($3 == "done") { delete h[k]; next }
          if (quiet != 1 || $3 != "over" || blob[$1] == "") next
          if (!(k in h) || h[k] != blob[$1]) n[k] = 0
          h[k] = blob[$1]; n[k]++; b[k] = $4; t[k] = now }
        END { print "# preflight-bench v2 " host; for (k in h) print k, h[k], n[k], b[k], t[k] }
    ' "$1/blobs" "$1/bench.old" "$1/outcomes" > "$_tmp" 2>/dev/null && mv "$_tmp" "$2" 2>/dev/null || rm -f "$_tmp" 2>/dev/null
    return 0
}

_pf_run_guard() {  # $1 = path, $2 = deadline seconds (0 = none), $3 = outfile, $4 = args
    local _p="$1" _d="$2" _out="$3" _pid _tick
    # ORDER 1499-m9fj: THE GATE'S ARGUMENTS, WORD FOR WORD. A guard run without
    # the mode the gate gives it is a different guard: check-mcp-live-build with
    # no argument checks HOST state and refused a tree the gate passes (it runs
    # it as `fixture`). The roster carries them as literal words.
    local -a _a=()
    [ -z "${4:-}" ] || read -r -a _a <<< "$4"
    # ORDER 1384-bqhy: a .lua guard runs through `tillandsias-plan script run`,
    # the one runner, never `bash`; every other guard is unchanged.
    local -a _runner=(bash "$_p")
    # ORDER 1570-mxcg: and it is told which binary runs it (the same contract as
    # _run_lua_decider), for a decider that must ask the fold.
    case "$_p" in *.lua) _runner=(env "TILLANDSIAS_SCRIPT_RUNNER_BIN=${_pf_plan_bin:-tillandsias-plan}"
                                  "${_pf_plan_bin:-tillandsias-plan}" script run "$_p") ;; esac
    # POLL IN TENTHS, NOT SECONDS. A one-second poll puts a ONE-SECOND FLOOR
    # under every guard, including the 54 that finish in under 250ms: measured
    # here, that floor alone took the run from 148s to 196s — the deadline
    # machinery costing more than the guards it bounds. `sleep 0.1` is not POSIX,
    # so it is probed once and falls back to whole seconds where it is refused.
    # ORDER 1352-vmbc. PROBE FOR setsid, the way the `sleep 0.1` line above
    # probes for a non-POSIX feature, and for the same reason: this function
    # must not assume a util-linux tool exists.
    #
    # MEASURED on macOS 2026-09-22, before this probe: `setsid` is absent, the
    # exec below died in every guard, and `./build.sh --preflight` reported
    # `refused:preflight:ran=0 skipped=3 failed=108`. Not "some deciders red" —
    # NONE launched, and 108 identical launch failures are indistinguishable
    # from 108 real refusals to anyone reading the summary.
    #
    # THE TREE ALREADY KNEW: scripts/lua/test-dispatch-reap.lua probes
    # `command -v setsid` and emits a named skip under 1141-vf9w ("NOT the same
    # as passing"). One caller asked and one did not.
    #
    # WITHOUT setsid THE GUARD STILL RUNS, deliberately degraded rather than
    # skipped: the deadline, the poll and the 124 convention are unchanged, and
    # only the process-GROUP signalling is lost. The kill lines below already
    # fall back from `-$_pid` to `$_pid`, so a guard that leaves background
    # children can outlive its deadline on such a host — which is exactly what
    # setsid buys and why the summary SAYS the isolation was absent instead of
    # letting a degraded run read as an isolated one.
    if [ -z "${_PF_SETSID_PROBED:-}" ]; then
        _PF_SETSID_PROBED=1
        if command -v setsid >/dev/null 2>&1; then _PF_SETSID=setsid; else _PF_SETSID=""; fi
    fi

    # ORDER 1614-5x7m: THE DEADLINE AND THE GRACE ARE WALL CLOCK, NOT A COUNT OF
    # POLLS. The poll stays at a tenth; what changed is that `d` ticks of it no
    # longer mean `d` seconds. MEASURED on darwin under taskpolicy -b
    # (2026-10-11): 50 ticks of `sleep 0.1` took 12.8 s (5.5 s plain), because
    # background QoS coalesces timers. Every guard reaching the 5 s deadline
    # ran ~13 s, and the front door took 466-567 s against its 150 s budget.
    # $SECONDS is read without a fork (whole seconds on bash 3.2); see _pf_now.
    if sleep 0.1 2>/dev/null; then _tick=0.1; else _tick=1; fi
    local _t0 _g0
    local _gtmp _rc=0
    _gtmp="$(mktemp -d "${TMPDIR:-/tmp}/pf-guard.XXXXXX" 2>/dev/null)" || _gtmp=""
    rm -f "$_out.swept"
    # ORDER 1650-fb7z: the guard's start mark, against which a lock it may
    # leave is dated (_pf_sweep_index_lock)
    : > "$_out.start" 2>/dev/null || true
    # ORDER 2604-yg5s: the guard tag. The Lua scratch door records it beside every
    # top-level leaf the guard (or a child it spawns) creates, as
    # <root>/.guard-tags/<leaf>, so _pf_sweep_kit_scratch can sweep a KILLed
    # guard's leaves by name. <stem>.<pid>, where pid is THIS subshell: it is $!
    # below and the pid exec keeps. `sh -c 'echo $PPID'` reads it on bash 3.2,
    # which has no BASHPID.
    local _gstem="${_p##*/}"; _gstem="${_gstem%.sh}"; _gstem="${_gstem%.lua}"
    if [ -n "$_PF_SETSID" ]; then
        ( { [ -z "$_gtmp" ] || export TMPDIR="$_gtmp"; }; export GIT_OPTIONAL_LOCKS=0; export TILLANDSIAS_GUARD_TAG="$_gstem.$(sh -c 'echo "$PPID"')"; cd "$SCRIPT_DIR" && exec setsid "${_runner[@]}" ${_a[@]+"${_a[@]}"} ) >"$_out" 2>&1 </dev/null &
    else
        ( { [ -z "$_gtmp" ] || export TMPDIR="$_gtmp"; }; export GIT_OPTIONAL_LOCKS=0; export TILLANDSIAS_GUARD_TAG="$_gstem.$(sh -c 'echo "$PPID"')"; cd "$SCRIPT_DIR" && exec "${_runner[@]}" ${_a[@]+"${_a[@]}"} ) >"$_out" 2>&1 </dev/null &
    fi
    _pid=$!
    _pf_now; _t0=$_PF_NOW
    while kill -0 "$_pid" 2>/dev/null; do
        if [ "$_d" -gt 0 ]; then
            _pf_now
            [ $(( _PF_NOW - _t0 )) -lt $(( _d * 1000000 )) ] || break
        fi
        sleep "$_tick"
    done
    if kill -0 "$_pid" 2>/dev/null; then
        kill -TERM "-$_pid" 2>/dev/null || kill -TERM "$_pid" 2>/dev/null
        # ORDER 1496-w25b: POLL THE GRACE, do not sleep it. An unconditional
        # `sleep 1` charged every deadline-skipped guard a full second even
        # when its group died on TERM at once, and with 11-14 guards reaching
        # the deadline that was 11-14 s of the front door's 150 s budget spent
        # waiting on processes that were already gone. Same 1 s ceiling, by the
        # wall clock (1614-5x7m). On the whole-second clock the deadline breaks
        # on the first poll after a second boundary, so TERM goes out just after
        # one and "the next boundary" is a second away, give or take one poll.
        _pf_now; _g0=$_PF_NOW
        while kill -0 "$_pid" 2>/dev/null; do
            _pf_now
            [ $(( _PF_NOW - _g0 )) -lt 1000000 ] || break
            sleep "$_tick"
        done
        kill -KILL "-$_pid" 2>/dev/null || kill -KILL "$_pid" 2>/dev/null
        wait "$_pid" 2>/dev/null
        _pf_sweep_fixture_scratch "$_p" "$_pid" "$_out"
        _pf_sweep_kit_scratch "$_gstem.$_pid" "$_out"
        _pf_sweep_declared_artifacts "$_p" "$_out"
        _pf_sweep_index_lock "$_out.start" "$_out"
        rm -f "$_out.start"
        _pf_sweep_guard_tmp "$_gtmp" "$_out"
        return 124
    fi
    wait "$_pid" || _rc=$?
    rm -f "$_out.start"
    _pf_sweep_guard_tmp "$_gtmp" "$_out"
    return "$_rc"
}

# ORDER 1499-m9fj. WHETHER THE DOOR RUNS A GUARD, decided in ONE place, because
# two passes ask it: the launcher (which must never start a guard the door does
# not run: a gate-only fixture leaves a marker) and the reporter (which prints
# the verdict). Prints what the door says about the guard; returns 0 = run it,
# 10 = declared skip, 11 = could not run, 12 = run it ALONE (serial, below).
_pf_predecide() {  # $1 = roster path, $2 = label
    local _p="$1" _l="$2" _b="${1##*/}" _pre _kind _why _bin _go _reason
    _pre="$(_preflight_preconditions | awk -F'|' -v s="$_b" '$1 == s { print $2 "|" $3; exit }')"
    if [ -n "$_pre" ]; then
        _kind="${_pre%%|*}"; _why="${_pre#*|}"
        if [ "$_kind" != "policy-binary" ]; then
            echo "skip:preflight:$_l:$_kind — $_why"
            return 10
        fi
        _bin=""
        if [ -f "$SCRIPT_DIR/scripts/plan-binary-probe.sh" ]; then
            _bin="$( . "$SCRIPT_DIR/scripts/plan-binary-probe.sh" 2>/dev/null
                     resolve_target_binary tillandsias-policy debug "$SCRIPT_DIR" 2>/dev/null || true )"
        fi
        if [ -z "$_bin" ]; then
            echo "skip:preflight:$_l:$_kind — $_why"
            return 10
        fi
    fi
    if [ ! -f "$SCRIPT_DIR/$_p" ]; then
        echo "could-not-run:preflight:$_l:absent — the file is not in this checkout, so nothing was learned about the tree"
        return 11
    fi
    # ORDER 1496-w25b (coordinator ruling 2026-09-29): A GUARD MAY DECLARE
    # ITSELF GATE-ONLY in its own header, `# preflight: gate-only — <reason>`,
    # when running it at all costs more than the door's deadline (it drives
    # the litmus runner, folds the ledger, builds, spawns). Such a guard
    # reached the deadline on every run, answered nothing here and cost ~5 s
    # each time. The declaration keeps scan-not-curate (the author says it,
    # in the guard, as STEP_SECOND_REGIME does) and feeds the SAME
    # declared-skip category as the table above, with the same line shape.
    # Three limits, each enforced here: the REASON is required (a bare
    # declaration runs anyway); only fixtures (scripts/test-* and, spelled
    # `-- preflight: gate-only — <reason>`, scripts/lua/test-*: 2607-9ffc, a
    # port whose `--` copy was dead here and leaked podman state) may declare,
    # because a check-* is a push decider the door exists to run; and the
    # full gate still runs every declared guard.
    # (`gate-only-decider`, 1518-8p5k below, is a different token: excluded here.)
    _go="$(sed -En '1,40{/^(#|--) preflight: gate-only-decider/d;s/^(#|--) preflight: gate-only[[:space:]]*//p;}' "$SCRIPT_DIR/$_p" | head -n 1)"
    if [ -n "$(sed -En '1,40{/^(#|--) preflight: gate-only-decider/d;/^(#|--) preflight: gate-only/p;}' "$SCRIPT_DIR/$_p" | head -n 1)" ]; then
        _reason="$(printf '%s' "$_go" | sed -e 's/^—[[:space:]]*//' -e 's/^-[[:space:]]*//')"
        case "$_p" in
            scripts/test-*|scripts/lua/test-*)
                if [ -n "$_reason" ]; then
                    echo "skip:preflight:$_l:gate-only — $_reason"
                    return 10
                fi
                echo "note:preflight:$_l:gate-only-without-a-reason — a declaration must name its cost; running it (1496-w25b)"
                ;;
            *)
                echo "note:preflight:$_l:gate-only-ignored — a push decider cannot be gate-only at the door; running it (1496-w25b)"
                ;;
        esac
    fi
    # ORDER 1518-8p5k (coordinator ruling 2026-09-30): A GATE-INLINE DECIDER
    # WHOSE FLOOR IS A HOST PROPERTY MAY SAY SO, under its own token, so the
    # door NAMES it instead of deadline-skipping it in silence. Measured: one
    # live-synthesis case in check-groundtruth-regime-invariance costs ~4 s on
    # lenovinha (0.1 s without inference), and capping synthesis would blind the
    # decider to the rendering flips it exists for. Distinct from `gate-only`
    # above, which a check-* may not use: this token is honoured only for a
    # check-* that NO pre-push hook runs (the push lane keeps every decider it
    # has), only with a reason, and the full gate still runs it. ORDER 2672-nn9p
    # (coordinator ruling 2026-12-07): a PORTED decider, scripts/lua/check-*,
    # declares it under `--`; the same hook and reason rules apply.
    if [ -n "$(sed -En '1,40{/^(#|--) preflight: gate-only-decider/p;}' "$SCRIPT_DIR/$_p" | head -n 1)" ]; then
        _reason="$(sed -En '1,40{s/^(#|--) preflight: gate-only-decider[[:space:]]*//p;}' "$SCRIPT_DIR/$_p" | head -n 1 | sed -e 's/^—[[:space:]]*//' -e 's/^-[[:space:]]*//')"
        case "$_p" in
            scripts/check-*|scripts/lua/check-*)
                if grep -qF "${_p##*/}" "$SCRIPT_DIR"/scripts/hooks/* 2>/dev/null; then
                    echo "note:preflight:$_l:gate-only-decider-ignored — a pre-push hook runs it, so the door must too; running it (1518-8p5k)"
                elif [ -n "$_reason" ]; then
                    echo "skip:preflight:$_l:gate-only — $_reason"
                    return 10
                else
                    echo "note:preflight:$_l:gate-only-decider-without-a-reason — a declaration must name its cost; running it (1518-8p5k)"
                fi
                ;;
        esac
    fi
    # ORDER 1499-m9fj (coordinator ruling 2026-09-29): A GUARD THAT WRITES
    # SHARED STATE RUNS ALONE. The door runs guards concurrently, and a guard
    # that writes a fixed path another guard reads or writes (a fixed /tmp log,
    # the checkout's own sources, a binary in target/) can make its neighbour
    # PASS falsely, which no refusal count would show. Such a guard says so in
    # its own header, `# preflight: serial — <reason>`, the same scan-not-curate
    # shape as gate-only; the launcher then waits for every running guard,
    # runs it with nothing beside it, and only then launches the next. The
    # reason is required: a bare declaration runs concurrently, with a note.
    # ORDER 1630-dwab: a .lua guard comments with `--`, so `-- preflight:
    # serial` is the same declaration. Matched only as `#` before this, which
    # left a Lua guard no way to run alone: the lc-numeric signal fixture
    # (step 455) wrote the same checkout paths as step 450 concurrently.
    if [ -n "$(sed -n '1,40{/^# preflight: serial/p;/^-- preflight: serial/p;}' "$SCRIPT_DIR/$_p" | head -n 1)" ]; then
        _reason="$(sed -n '1,40{s/^# preflight: serial[[:space:]]*//p;s/^-- preflight: serial[[:space:]]*//p;}' "$SCRIPT_DIR/$_p" | head -n 1 | sed -e 's/^—[[:space:]]*//' -e 's/^-[[:space:]]*//')"
        if [ -n "$_reason" ]; then
            return 12
        fi
        echo "note:preflight:$_l:serial-without-a-reason — a declaration must name the shared state; running it concurrently (1499-m9fj)"
    fi
    # ORDER 1631-6w8z: A GUARD WHOSE ANSWER COSTS MORE THAN THE PER-GUARD
    # DEADLINE, AND THAT THE DOOR MUST STILL ASK, says `own-deadline — <reason>`
    # (`#` or `--`). Measured on darwin under taskpolicy -b: cargo fmt --check
    # takes 5 s and a touched crate's clippy 11-55 s, against 5 s. The door runs
    # it in _pf_long_lane, beside the roster, deadlined against the door's
    # whole budget, so it neither waits behind the roster nor extends it. A kill
    # is still a deadline skip. The reason is required, as for serial.
    if [ -n "$(sed -n '1,40{/^# preflight: own-deadline/p;/^-- preflight: own-deadline/p;}' "$SCRIPT_DIR/$_p" | head -n 1)" ]; then
        _reason="$(sed -n '1,40{s/^# preflight: own-deadline[[:space:]]*//p;s/^-- preflight: own-deadline[[:space:]]*//p;}' "$SCRIPT_DIR/$_p" | head -n 1 | sed -e 's/^—[[:space:]]*//' -e 's/^-[[:space:]]*//')"
        if [ -n "$_reason" ]; then
            return 13
        fi
        echo "note:preflight:$_l:own-deadline-without-a-reason — a declaration must name its cost; running it under the per-guard deadline (1631-6w8z)"
    fi
    return 0
}

# ORDER 1631-6w8z. THE LONG LANE: every guard that predecides 13 (own-deadline),
# each started at once in the background, beside the roster. Its deadline is
# what is left of the door's budget when it starts (_pf_budget), so the door
# ends no later than its budget on this guard's account;
# TILLANDSIAS_PREFLIGHT_LANE_TIMEOUT overrides it, and --full (deadline 0)
# lifts it. It writes the same `<rc> <elapsed>` file the launcher writes, at
# the guard's roster index, so the reporter reads it like any other.
_pf_long_lane() {  # $1 = work dir, $2 = 0 for no deadline; roster on stdin
    local _dir="$1" _nolimit="$2" _i=0 _line _p _args _pd _dl
    while IFS= read -r _line; do
        [ -n "$_line" ] || continue
        _i=$((_i + 1))
        _p="${_line%%$'\t'*}"; _args=""
        [ "$_p" = "$_line" ] || _args="${_line#*$'\t'}"
        _pd=0
        _pf_predecide "$_p" "x" >/dev/null 2>&1 || _pd=$?
        [ "$_pd" -eq 13 ] || continue
        if [ "$_nolimit" = 0 ]; then
            _dl=0
        elif [ -n "${TILLANDSIAS_PREFLIGHT_LANE_TIMEOUT:-}" ]; then
            _dl="$TILLANDSIAS_PREFLIGHT_LANE_TIMEOUT"
        else
            _pf_budget
            _dl=$(( _PF_BUDGET - (SECONDS - ${_pf_wall0:-$SECONDS}) ))
            [ "$_dl" -ge 1 ] || _dl=1
        fi
        echo "$_dl" > "$_dir/$_i.lane-deadline"
        (
            _t=$SECONDS
            _r=0
            _pf_run_guard "$_p" "$_dl" "$_dir/$_i.out" "$_args" || _r=$?
            echo "$_r $(( SECONDS - _t ))" > "$_dir/$_i.rc.tmp" && mv "$_dir/$_i.rc.tmp" "$_dir/$_i.rc"
        ) </dev/null &
    done
    wait
}

# ORDER 1499-m9fj (coordinator ruling 2026-09-29). BOUNDED CONCURRENCY. 191
# independent guards at up to 5 s each, one after another, measured 226 s on
# yoga against a 150 s budget. The launcher starts them JOBS at a time; each
# keeps its OWN deadline (measured per guard, in _pf_run_guard, from its own
# start), its own session and group kill, stdin from /dev/null, and its own
# output file. It writes `<rc> <elapsed>` when the guard ends, via a rename so
# the reporter never reads half a line. JOBS is a fraction of the cores
# (max(2, cores/4); coordinator ruling 2026-09-29: past the budget the thing to
# minimise is deadline SKIPS, not seconds; nproc/2 cost bash-dialect its
# deadline on yoga) so a 4-core floor host is not overcommitted into deadline
# skips; TILLANDSIAS_PREFLIGHT_JOBS overrides, and 1 is the old serial door.
# ORDER 1636-6k6k: WHICH DEADLINE A GUARD GETS. A check-* push decider (the
# guards a door exists to run) gets the regime's decider deadline
# (_PF_DECIDER_DEADLINE, from _pf_budget); every other guard the door's own.
# Sets _PF_GDL, without a fork: the launcher asks once per guard.
_pf_guard_deadline() {  # $1 = roster path, $2 = the door's deadline, $3 = the decider deadline
    case "$1" in
        scripts/check-*|scripts/lua/check-*) _PF_GDL="$3" ;;
        *) _PF_GDL="$2" ;;
    esac
}

_pf_launcher() {  # $1 = work dir, $2 = deadline, $3 = jobs, $4 = decider deadline (default $2); roster on stdin
    local _dir="$1" _dl="$2" _jobs="$3" _ddl="${4:-$2}" _i=0 _line _p _args _pids="" _pid _live _n _pd _cap _t _r
    while IFS= read -r _line; do
        [ -n "$_line" ] || continue
        _i=$((_i + 1))
        _p="${_line%%$'\t'*}"; _args=""
        [ "$_p" = "$_line" ] || _args="${_line#*$'\t'}"
        _pd=0
        _pf_predecide "$_p" "x" >/dev/null 2>&1 || _pd=$?
        case $_pd in
            0) _cap="$_jobs" ;;
            12) _cap=1 ;;   # serial: drain EVERY running guard first
            13) continue ;; # own-deadline: _pf_long_lane runs it (1631-6w8z)
            *) echo "not-launched 0" > "$_dir/$_i.rc"; continue ;;
        esac
        # 2275-fcpy: benched on this host; the reporter names and counts it.
        if [ -f "$_dir/$_i.benched" ]; then echo "benched 0" > "$_dir/$_i.rc"; continue; fi
        while :; do
            _live=""; _n=0
            for _pid in $_pids; do
                if kill -0 "$_pid" 2>/dev/null; then _live="$_live $_pid"; _n=$((_n + 1)); fi
            done
            _pids="$_live"
            [ "$_n" -ge "$_cap" ] || break
            sleep 0.1 2>/dev/null || sleep 1
        done
        _pf_guard_deadline "$_p" "$_dl" "$_ddl"
        if [ "$_pd" -eq 12 ]; then
            # ALONE: run in the foreground, so nothing launches until it ends.
            _t=$SECONDS
            _r=0
            _pf_run_guard "$_p" "$_PF_GDL" "$_dir/$_i.out" "$_args" </dev/null || _r=$?
            echo "$_r $(( SECONDS - _t ))" > "$_dir/$_i.rc.tmp" && mv "$_dir/$_i.rc.tmp" "$_dir/$_i.rc"
            continue
        fi
        (
            _t=$SECONDS
            # `|| _r=$?`, never a bare call then `$?`: this runs under set -e,
            # and a guard that refuses would end the subshell before it wrote rc.
            _r=0
            _pf_run_guard "$_p" "$_PF_GDL" "$_dir/$_i.out" "$_args" || _r=$?
            echo "$_r $(( SECONDS - _t ))" > "$_dir/$_i.rc.tmp" && mv "$_dir/$_i.rc.tmp" "$_dir/$_i.rc"
        ) </dev/null &
        _pids="$_pids $!"
    done
    wait
}

# ORDER 1305-udgs. THE THREE ROSTERS a guard must be wired into to refuse a push.
#
# ENUMERATED, NEVER CURATED. A list assembled from what has bitten people is not
# the set of guards that exist: esme's 1303 litmus was refused on 2026-09-20 by
# check-litmus-expression-pinning-added (634-39ik), absent from every list any
# host assembled that day, including an eighteen-entry one written an hour before.
#
# READ AS LITERALS, and that is not a style choice. 1063-nraf: "a binding
# assembled from a variable is invisible to every name-based scan", which is why
# gate-steps.d spells STEP_SCRIPT literally. A first draft of this row drove the
# fast tier from a list variable and 1009-gccx's own fixture refused it — the
# tier's bindings had become invisible to exactly the scans the fleet relies on.
# So every roster here is scanned for literal paths, and the tier keeps its
# literal `_run bash .../check-X.sh` invocations.
#
# THE SCRIPTS DIRECTORY IS NOT A ROSTER, it is a drawer: 138 check-*.sh of which
# a dozen refuse a clean tree for reasons about the loop, the release or the
# substrate (check-cycle-flow-log-fresh reports the LOOP's staleness;
# check-installer-channel the RELEASE's state).
_preflight_roster() {
    # ORDER 1753-p925 TEST SEAM: a file of roster lines replaces the roster, so
    # scripts/lua/test-preflight-door-many-guards.lua can run the real door over N
    # trivial guards. Never set outside that fixture.
    if [ -n "${TILLANDSIAS_PREFLIGHT_ROSTER_FILE:-}" ]; then
        cat "$TILLANDSIAS_PREFLIGHT_ROSTER_FILE"
        return
    fi
    # 1. the fast-refusal tier's own literal invocations
    awk '/# .. FAST REFUSALS \(order 1009-gccx\)/,/_info "Fast refusals passed"/' "$SCRIPT_DIR/build.sh" \
        | grep -ohE 'scripts/check-[a-z0-9-]+\.sh'
    # 2. the gate's steps (data, not code — 1072-b7eq)
    grep -hE '^STEP_(SCRIPT|LUA)=' "$SCRIPT_DIR"/scripts/gate-steps.d/*.step 2>/dev/null \
        | sed -E 's/^STEP_(SCRIPT|LUA)="//; s/"$//'
    # 3. the pre-push lane's own checks
    grep -ohE 'scripts/check-[a-z0-9-]+\.sh' "$SCRIPT_DIR"/scripts/hooks/*.sh 2>/dev/null
    # 4. every decider the gate runs INLINE (1499-m9fj): the literal
    #    `_run bash "$SCRIPT_DIR/scripts/check-X.sh"` lines anywhere in this
    #    file. Sources 1-3 missed 48 of them, so a push the gate refuses could
    #    pass the door.
    #    Each carries the ARGUMENTS the gate passes, as `path<TAB>words`: the
    #    words after the closing quote up to the first redirect, pipe, `;`, `)`
    #    or line continuation. A guard with a mode is run in that mode.
    grep -oE '_run bash "\$SCRIPT_DIR/scripts/check-[a-z0-9-]+\.sh"[^;|&>)\\]*' "$SCRIPT_DIR/build.sh" \
        | sed -E 's#^_run bash "\$SCRIPT_DIR/(scripts/check-[a-z0-9-]+\.sh)"#\1\t#; s/[[:space:]]+[0-9]*$//; s/\t[[:space:]]+/\t/; s/\t$//'
    # 5. every gate-inline LUA decider (1384-ddua): the literal
    #    `_run_lua_decider "scripts/lua/check-X.lua"` calls, run at the door
    #    through `script run` by _pf_run_guard's .lua runner.
    grep -oE '_run_lua_decider "scripts/lua/check-[a-z0-9-]+\.lua"' "$SCRIPT_DIR/build.sh" \
        | sed -E 's#^_run_lua_decider "(scripts/lua/check-[a-z0-9-]+\.lua)"#\1#'
    # 6. the gate's INLINE CARGO refusals (1631-6w8z): `cargo fmt --check
    #    --all` and the -D warnings clippy lines are cargo commands, not
    #    scripts, so sources 1-5 cannot see them, and #340 (clippy) and #359
    #    (fmt) each lost a full gate run after a door that passed them. One
    #    guard asks both, in two modes; it declares own-deadline (see
    #    _pf_long_lane), because neither fits the per-guard deadline.
    printf '%s\t%s\n' scripts/lua/check-rust-lints.lua fmt scripts/lua/check-rust-lints.lua clippy
}

# Guards that cannot simply be run here, each with the reason the verdict prints.
# A guard is NEVER silently dropped: it is run, or it is named.
_preflight_preconditions() {
    cat <<'PRECONDS'
check-no-python-scripts.lua|policy-binary|compiles before it resolves (its first command is `cargo build -p tillandsias-policy`); runs only when that binary already exists
check-no-competing-gate.sh|gate-context|answers about a RUNNING gate's dispatch, not about the tree; it has no subject outside one
check-tracked-files-unwritten.lua|gate-context|compares against a snapshot the gate takes at its own start; outside a gate there is nothing to compare
check-test-baseline.lua|gate-context|judges the transcript of the cargo test the gate itself runs (--from <transcript>); outside a gate there is no run to judge (2763-gz9t)
PRECONDS
}

_step()  {
    _phase_close
    _PHASE_NAME="$*"
    _PHASE_T0="$(_now_ms)"
    _PHASE_WORK_MS=0
    _PHASE_RAN_WORK=0
    _cpu_children_now
    _PHASE_CPU0="$_CPU_NOW"
    _PHASE_PSI0="$_PSI_NOW"
    [[ "${FLAG_GRAPHS:-false}" == true ]] || echo -e "${CYAN}[build]${NC} $*"
}

# Print the gate's own cost. Called once, at the end of --check.
_phase_report() {
    _phase_close
    [[ -n "$_PHASE_LOG" ]] || return 0
    local total slow_ms
    slow_ms="${TILLANDSIAS_GATE_SLOW_MS:-5000}"
    total="$(printf '%s' "$_PHASE_LOG" | awk -F'\t' '{s+=$1} END {printf "%d", s}')"
    # 785-ibu9: the report is a WALL-CLOCK view, so it keeps ranking on span —
    # but when a phase's span materially exceeds the work measured inside it,
    # the difference is time the named step did not spend, and printing it is
    # how the unattributed gap stops hiding inside a step's number.
    # 2421-mmbq: the marks say only what each number shows. off-cpu = wall clock not spent
    # in this step own processes (839-veey A/B: idle phases whose work ran in containers
    # read that way, so it is not "the host was busy"). contended = the kernel CPU-pressure
    # stall was a material share of the wall clock, which IS the host being busy.
    local lim=-1
    [[ "${TILLANDSIAS_GATE_PROFILE:-0}" == "1" ]] || lim="$slow_ms"
    if printf '%s' "$_PHASE_LOG" | awk -F'\t' '$5 == "" || $5 < 0 { f = 1 } END { exit !f }'; then
        _info "no CPU-pressure counter (/proc/pressure/cpu) on this host: phases are not marked contended, only off-cpu"
    fi
    printf '%s' "$_PHASE_LOG" | sort -rn | awk -F'\t' -v lim="$lim" \
        '$1 > lim { gap = ($2 >= 0 && $1 - $2 > 250) ? sprintf("   (+%.1fs unattributed)", ($1-$2)/1000) : ""
                    cpu = ($4 != "" && $4 >= 0) ? sprintf("   cpu %.1fs", $4/1000) : ""
                    off = ($4 != "" && $4 >= 0 && $1 - $4 > 1000 && $1 >= 2 * $4) ? sprintf("   (off-cpu %.1fs: not in this step own processes: waiting, contention, or work in containers/daemons it does not count. 2421-mmbq)", ($1-$4)/1000) : ""
                    hot = ($5 != "" && $5 >= 0 && $5 > 1000 && 4 * $5 >= $1) ? sprintf("   (contended: %.1fs of CPU-pressure stall)", $5/1000) : ""
                    printf "  %6.1fs  %s%s%s%s%s\n", $1/1000, $3, cpu, gap, off, hot }' >&2
    _info "Gate phases totalled $(( total / 1000 ))s (set TILLANDSIAS_GATE_PROFILE=1 for every phase)"
}

# 765-dfry: flush every closed phase into the 682-emvg timing side-channel, in
# ONE spawn (per-record emission costs ~15ms x ~45 phases per gate — the
# audit's empty-suite-floor lesson applied to the telemetry itself). Step name
# is a stable slug of the phase description, prefixed `step:` so consumers can
# select the family; per-phase exit is 0 by definition (phase records carry
# WHERE the time went; the gate's verdict lives on the build-check record).
# Best-effort like every 682-emvg emission: never alters output or exit codes,
# and never double-emits (the log is consumed on flush).
_phase_emit_timing() {
    _phase_close
    [[ -n "$_PHASE_LOG" ]] || return 0
    # ORDER 2804-rvnj: the records go through `tillandsias-plan metrics-emit
    # timing-batch` (the bytes cycle-metrics.sh --emit-timing-batch wrote). A
    # build before any plan binary exists names the skip instead of a silent gap.
    local _pe_bin
    _pe_bin="$(cd "$SCRIPT_DIR" && . scripts/plan-binary-probe.sh 2>/dev/null && resolve_plan_binary 2>/dev/null)" || _pe_bin=""
    case "$_pe_bin" in ./*) _pe_bin="$SCRIPT_DIR/${_pe_bin#./}" ;; esac
    if [[ -z "$_pe_bin" ]]; then
        printf 'timing: %s phase record(s) skipped: no plan binary yet\n' "$(printf '%s' "$_PHASE_LOG" | grep -c .)" >&2
        _PHASE_LOG=""
        return 0
    fi
    {
        printf '%s' "$_PHASE_LOG" | awk -F'\t' \
            -v host="${TILLANDSIAS_HOST_ID:-$(hostname 2>/dev/null || echo unknown)}" '
            NF >= 3 {
                name = tolower($3)
                gsub(/[^a-z0-9]+/, "-", name)
                gsub(/^-+|-+$/, "", name)
                if (length(name) > 64) name = substr(name, 1, 64)
                if (name == "") next
                # 785-ibu9: prefer the step OWN WORK (measured inside _run) over
                # the banner-to-banner span. `phase` carries the provenance so a
                # reader never has to guess which one a number is: `build` means
                # attributable to the named step, `build-span` means the phase
                # ran no measurable command and the number is wall clock between
                # banners. Same `step:` family either way, so the finest-grain
                # slowest= preference keeps seeing every phase.
                if ($2 >= 0) { dur = $2; prov = "build" } else { dur = $1; prov = "build-span" }
                # 1915-gtph: column 12 carries the wall clock (span) as wall_ms.
                printf "step:%s\t%s\t%s\t0\t%s\t\t\t\t\t\t\t%s\n", name, prov, dur, host, $1
            }' | "$_pe_bin" metrics-emit --root "$SCRIPT_DIR" timing-batch
    } 2>/dev/null || true
    # Consume on flush: combined dispatches (--ci-full --install) flush once
    # per stage, so a later flush emits only the phases closed since this one.
    _PHASE_LOG=""
    return 0
}

# ORDER 1915-gtph: mint ONE id for this gate run and export it, so the
# build-check total row, every phase row flushed above and every timing row a
# child writes carry the same "run_id" (scripts/cycle-metrics.sh writes it).
# Without it ~400 phase rows per gate could be tied to their total only by a
# flush timestamp, and their host field differs from the total's in a toolbox.
_gate_run_id_begin() {
    TILLANDSIAS_TIMING_RUN_ID="gate-$(_now_ms)-$$"
    export TILLANDSIAS_TIMING_RUN_ID
}

# ORDER 1966-ubsw: this gate's PRIVATE metrics fallback. Its children that
# fall back (no checkout) write here, not the host's shared /tmp file, so a
# host process writing /tmp (the operator's tray, an agent's out-of-tree call)
# can no longer land in the file the step loop checks for leaks and evict
# whichever step is running (#831 2026-11-01, #840 2026-11-02). Only this
# gate's descendants know the path, so a record in it is this gate's. A gate
# that inherits one (a fixture driving a nested gate) keeps it.
_gate_fallback_begin() {
    [ -n "${TILLANDSIAS_METRICS_FALLBACK_DIR:-}" ] && return 0
    TILLANDSIAS_METRICS_FALLBACK_DIR="$SCRIPT_DIR/target/gate-fallback/${TILLANDSIAS_TIMING_RUN_ID:-gate-$(_now_ms)-$$}"
    mkdir -p "$TILLANDSIAS_METRICS_FALLBACK_DIR" 2>/dev/null || true
    export TILLANDSIAS_METRICS_FALLBACK_DIR
}

# ---------------------------------------------------------------------------
# Flag parsing
# ---------------------------------------------------------------------------
FLAG_RELEASE=false
FLAG_TEST=false
FLAG_CHECK=false
# ORDER 1305-udgs — the fast-refusal front door: runs the tree-only guards and
# exits, and NEVER compiles.
FLAG_PREFLIGHT=false
FLAG_FLOOR=false
FLAG_PREFLIGHT_FULL=false
# ORDER 1916-tsel — the warm-forge fast loop; see scripts/gate-changed.sh.
FLAG_CHANGED=false
CHANGED_BASE=""
FLAG_INTAKE=false
# ORDER 1384-bqhy — run ONLY the gate-steps.d loop over <root> (whose
# scripts/gate-steps.d it reads). The fixture's way into the real loop over a
# scratch tree; --check calls the same function over the checkout.
GATE_STEPS_ROOT=""
# ORDER 2250-44uy round 4 — with --gate-steps, run ONLY the step whose file is
# <NNN>-*.step, over the INTACT tree (fleet-run; a fixture that reads
# scripts/gate-steps.d/ must see every step). Without it nothing changes.
GATE_STEP_ONLY=""
FLAG_CLEAN=false
FLAG_INSTALL=false
FLAG_REMOVE=false
FLAG_WIPE=false
FLAG_INIT=false
FLAG_CI=false
FLAG_CI_FULL=false
FLAG_GRAPHS=false
FLAG_STRICT_ALL=false
FLAG_SPEC=false
CI_FILTER_SPEC_LIST=""
CI_STRICT_SPEC_LIST=""
CI_IGNORE_SPEC_LIST=""
CI_SPEC_LIST=""
CI_ARG_LIST=()

while [[ $# -gt 0 ]]; do
    case "$1" in
        --release)        FLAG_RELEASE=true ;;
        --test)           FLAG_TEST=true ;;
        --check)          FLAG_CHECK=true ;;
        --keep-going)     FLAG_KEEP_GOING=true ;;  # ORDER 2253-iher
        --preflight)      FLAG_PREFLIGHT=true ;;
        --floor)          FLAG_FLOOR=true ;;
        --changed)
            FLAG_CHANGED=true
            if [[ -n "${2:-}" && "${2:0:1}" != "-" ]]; then
                CHANGED_BASE="$2"
                shift 2
            else
                shift
            fi
            continue
            ;;
        --gate-steps)
            GATE_STEPS_ROOT="${2:-}"
            [ -n "$GATE_STEPS_ROOT" ] || { echo "error: --gate-steps needs a root directory" >&2; exit 2; }
            shift 2
            continue
            ;;
        --gate-step)
            GATE_STEP_ONLY="${2:-}"
            [[ "$GATE_STEP_ONLY" =~ ^[0-9]+$ ]] || { echo "error: --gate-step needs a step number" >&2; exit 2; }
            shift 2
            continue
            ;;
        # The same enumeration with NO per-guard deadline, for a host that wants
        # the whole set before a large land. A deadline-skipped guard still runs
        # in the gate, which is its home, so nothing is lost by the default.
        --full)           FLAG_PREFLIGHT_FULL=true ;;
        --intake)         FLAG_INTAKE=true ;;
        --clean)          FLAG_CLEAN=true ;;
        --install)        FLAG_INSTALL=true ;;
        --remove)         FLAG_REMOVE=true ;;
        --wipe)           FLAG_WIPE=true ;;
        --init)           FLAG_INIT=true ;;
        --ci)             FLAG_CI=true ;;
        --ci-full)        FLAG_CI_FULL=true ;;
        --graphs)         FLAG_GRAPHS=true ;;
        --strict-all)     FLAG_STRICT_ALL=true ;;
        --observatorium)
            FLAG_OBSERVATORIUM=true
            if [[ -n "${2:-}" && "${2:0:1}" != "-" ]]; then
                OBSERVATORIUM_PROJECT="${2}"
                shift 2
            else
                OBSERVATORIUM_PROJECT="."
                shift
            fi
            continue
            ;;
        --spec)
            FLAG_SPEC=true
            if [[ -n "${2:-}" && "${2:0:1}" != "-" ]]; then
                CI_SPEC_LIST="${2}"
                shift 2
            else
                CI_SPEC_LIST=""
                shift
            fi
            continue
            ;;
        --spec=*)
            FLAG_SPEC=true
            CI_SPEC_LIST="${1#*=}"
            shift
            continue
            ;;
        --filter)
            if [[ -n "${2:-}" && "${2:0:1}" != "-" ]]; then
                CI_FILTER_SPEC_LIST="${2}"
                shift 2
            else
                CI_FILTER_SPEC_LIST=""
                shift
            fi
            continue
            ;;
        --filter=*)
            CI_FILTER_SPEC_LIST="${1#*=}"
            shift
            continue
            ;;
        --strict)
            if [[ -n "${2:-}" && "${2:0:1}" != "-" ]]; then
                CI_STRICT_SPEC_LIST="${2}"
                shift 2
            else
                CI_STRICT_SPEC_LIST=""
                shift
            fi
            continue
            ;;
        --strict=*)
            CI_STRICT_SPEC_LIST="${1#*=}"
            shift
            continue
            ;;
        --ignore)
            if [[ -n "${2:-}" && "${2:0:1}" != "-" ]]; then
                CI_IGNORE_SPEC_LIST="${2}"
                shift 2
            else
                CI_IGNORE_SPEC_LIST=""
                shift
            fi
            continue
            ;;
        --ignore=*)
            CI_IGNORE_SPEC_LIST="${1#*=}"
            shift
            continue
            ;;
        --help|-h)
            cat <<'EOF'
Tillandsias Development Build Script

Usage: ./build.sh [flags]

Build flags:
  (none)            Debug build (cargo build --workspace)
  --release         Release build (native launcher, optimized)
  --test            Run test suite (cargo test --workspace --no-fail-fast,
                    plus the tray/listen-vsock feature pass)
  --check           Type-check only (cargo check --workspace)
  --changed [base] --intake
                    Bundle INTAKE gate (2248-zcqh): the diff-scoped checks a work
                    ref passes to join a bundle; whole-tree and declared-slow
                    fixtures are deferred (named on a deferred: line); a change
                    that cannot be scoped prints heavy:<reason> and exits 10
                    (the member goes to the bundle HEAVY) instead of running
                    the full --check.
  --changed [base]  Warm-forge loop: run ONLY the cargo tests and gate fixtures
                    whose declared inputs intersect `git diff base` (default:
                    merge-base with origin/linux-next). A guard file or an
                    unmapped path runs the full --check. Not a land gate.
  --clean           Clean build artifacts before building
  --ci              Run local CI/CD validation (quick: spec binding, drift, version, fmt, clippy, tests)
  --ci-full         Run phased CI/CD validation (pre-build gate, post-build smoke, runtime residual litmus)
  --graphs          Prefer graph-summary output for ci-full runs
  --strict-all      Run CI phases in strict mode across the full active spec set
  --spec SPEC       Convenience shorthand for a scoped spec ladder (fills filter+strict when omitted)
  --filter SPECLIST  Limit litmus execution to colon/comma-separated spec IDs
  --strict SPECLIST  Fail fast on the selected specs (or the filtered specs if omitted)
  --ignore SPECLIST  Exclude colon/comma-separated spec IDs from strict-all frontier scans

Install flags:
  --install         Build release + install binary to ~/.local/bin/
  --check --install Install ONLY after a green --check, building the exact tree
                    the check stamped (order 1237-f9dy); a red check installs nothing

Maintenance flags:
  --wipe            Remove target/, ~/.cache/tillandsias/, temp files
  --init            Build all container images with versioned tags (runs on host)
  --help            Show this message

Flags combine: ./build.sh --clean --release --install

Rust builds run directly on the host workstation. No Toolbox or Nix build layer
is used by this script.
EOF
            exit 0
            ;;
        *) _error "Unknown flag: $1 (try --help)"; exit 1 ;;
    esac
    shift
done

# ORDER 1237-f9dy — `--check --install` INSTALLS ONLY AFTER A GREEN CHECK.
#
# A host builds several times a day but routinely runs only --check, which
# installs nothing, and --ci-full --install installs only when the WHOLE release
# gate passes. Measured 2026-10-15: yoga's launcher one release behind, and
# macuahuitl's at v56.9.27.3, 18 days old. The install block also sits ABOVE
# the check block, so `--check --install` used to install first and verify
# after. Now the pair defers: the install flag is held back, the check runs as a
# check-only dispatch, and only its green completion (after the gate stamp is
# written) starts `--install` on the stamped tree. A red check exits before
# that point, so it installs nothing; a bare --check is untouched.
DEFER_INSTALL_UNTIL_CHECK=false
if [[ "$FLAG_CHECK" == true && "$FLAG_INSTALL" == true && "$FLAG_CI" == false \
    && "$FLAG_CI_FULL" == false && "$FLAG_RELEASE" == false && "$FLAG_TEST" == false ]]; then
    DEFER_INSTALL_UNTIL_CHECK=true
    FLAG_INSTALL=false
fi

# ORDER 1592-idmu — THE DIFF BASE IS FROZEN AT GATE START.
#
# The diff-scoped guards (`check-*-added.sh` and their kin) default their base
# to origin/linux-next, which is ONE ref shared by every worktree of the
# checkout. Measured on tlatoanis-macbook-air 2026-10-11: a fetch in the main
# checkout mid-gate moved it past a fix trunk had made to a file the gated tree
# still carried in its old form. `git diff <live ref>` then read the old line as
# this change ADDING it, and check-sigpipe-verdict-pipelines-added refused a
# gate whose 3069 tests were green.
#
# So the base is captured ONCE: the merge-base of HEAD and origin/linux-next,
# as a SHA no fetch can move, exported for every guard and gate step this run
# starts. Each guard reads its own override first, then this, then the live ref,
# so a guard run by hand behaves as before.
#
# AN INHERITED BASE IS KEPT ONLY IF IT IS AN ANCESTOR OF HEAD. A caller that
# froze it (the pre-push hook, a land queue) is honoured, but an env var
# exported for one purpose can ride into a later unit: a base frozen for
# another branch is not this tree's base, and diffing against it would judge
# that branch's changes as this one's. That is refused by name, never silently
# re-frozen, so the leak is seen where it happened.
#
# THE BASE NAMES ITS CHECKOUT. TILLANDSIAS_GATE_DIFF_BASE_ROOT is the toplevel
# it was frozen for. A gate's fixtures build their own repos and run this
# script or the pre-push hook inside them; there the inherited SHA belongs to
# another repository and does not apply, so that repo freezes its own and the
# note says so. Measured in --preflight: two pre-push fixtures refused until the
# base carried its root.
# BEGIN-GATE-DIFF-BASE
_freeze_gate_diff_base() {
    local _gdb="${TILLANDSIAS_GATE_DIFF_BASE:-}" _top=""
    _top="$(git -C "$SCRIPT_DIR" rev-parse --show-toplevel 2>/dev/null)" || _top=""
    if [ -n "$_gdb" ] && [ -n "${TILLANDSIAS_GATE_DIFF_BASE_ROOT:-}" ] && [ "$TILLANDSIAS_GATE_DIFF_BASE_ROOT" != "$_top" ]; then
        echo "note:gate-diff-base:other-checkout:$TILLANDSIAS_GATE_DIFF_BASE_ROOT (the inherited base was frozen there, not for $_top; freezing this checkout's own)" >&2
        _gdb=""; unset TILLANDSIAS_GATE_DIFF_BASE TILLANDSIAS_GATE_DIFF_BASE_ROOT
    fi
    if [ -n "$_gdb" ]; then
        if git -C "$SCRIPT_DIR" merge-base --is-ancestor "$_gdb" HEAD 2>/dev/null; then
            echo "note:gate-diff-base:inherited:$_gdb (an ancestor of HEAD, kept from the caller; 1592-idmu)" >&2
            return 0
        fi
        echo "refused:gate-diff-base:inherited-not-ancestor:$_gdb"
        echo "  why: TILLANDSIAS_GATE_DIFF_BASE came from the environment and is not an ancestor of HEAD, so it is some other tree's base; every diff-scoped guard would judge that tree's changes as this one's (1592-idmu)" >&2
        echo "  remedy: unset TILLANDSIAS_GATE_DIFF_BASE and re-run; this gate then freezes its own base" >&2
        return 1
    fi
    _gdb="$(git -C "$SCRIPT_DIR" merge-base HEAD origin/linux-next 2>/dev/null)" || _gdb=""
    if [ -n "$_gdb" ]; then
        export TILLANDSIAS_GATE_DIFF_BASE="$_gdb" TILLANDSIAS_GATE_DIFF_BASE_ROOT="$_top"
        echo "note:gate-diff-base:frozen:$_gdb (merge-base of HEAD and origin/linux-next, frozen here at gate start; 1592-idmu)" >&2
    fi
}
# END-GATE-DIFF-BASE
# --preflight fetches first, so it freezes after its own fetch.
if [[ "$FLAG_PREFLIGHT" != true ]]; then _freeze_gate_diff_base || exit 1; fi

# ORDER 1807-shtg — ONE SHARED, LOCKED CARGO_TARGET_DIR FOR ALL WORKTREES, so
# sccache (key includes the absolute target dir) hits across them. Takes the
# flock and touches the tree when another checkout built last; see
# scripts/shared-target.sh for the hazard it guards (1590-j20f, 1599-egzz).
# BEGIN-SHARED-TARGET
if [[ "$FLAG_PREFLIGHT" != true ]]; then
    # shellcheck source=scripts/shared-target.sh
    source "$SCRIPT_DIR/scripts/shared-target.sh" && shared_target_enter "$SCRIPT_DIR" || exit 1
fi
# END-SHARED-TARGET

# ORDER 1599-egzz — EVERY GATE TOUCHES THE GATING CHECKOUT'S TRACKED FILES.
#
# With one CARGO_TARGET_DIR shared by several worktrees, cargo judges a path
# package fresh by MTIME ALONE, against package-relative dep-info paths, and
# records nothing about which checkout built the output. Measured on
# tlatoanis-macbook-air: `cargo test` in worktree B printed worktree A's code,
# with no rebuild, because B's differing file was older than A's last build. A
# green gate can be another checkout's code.
#
# So before any cargo runs, the gate bumps the mtime of EVERY tracked file in
# this checkout. Every workspace unit that reads one rebuilds here, from this
# checkout's bytes; registry dependencies stay cached. Every tracked file, not
# crates/**: tillandsias-headless's build script embeds whole images/ trees,
# and a crates-plus-include_str! list missed 439 of them (yoga, 2026-10-11).
# Measured cost on yoga: +59 s when one checkout gates twice in a row; +10-18 s
# on top of the ~180 s a switch between checkouts already costs. The gate's
# memo is a content digest, unchanged by a touch.
#
# ALWAYS, NOT ON A MARKER. Touching only when a marker in the target names
# another checkout was considered and rejected: agent worktrees run bare cargo
# and would never write the marker, which is exactly the exposure.
# --preflight never builds and is not touched; a plain dev build is not a gate.
# BEGIN-GATE-TOUCH
#
# ORDER 2162-bpqz (build speed): TOUCH ONLY WHAT DIFFERS FROM THE LAST GATED
# TREE, WHEN THAT IS PROVABLY THE TREE THE TARGET HOLDS. Touching every file
# made cargo recompile all 28 workspace crates on every gate, a PR touching no
# Rust included (macuahuitl #1237: 69 Compiling lines, ~105 s of build for 22 s
# of tests). A green gate now records the tree it built
# (<target>/.gate-tree-snapshot: the checkout, then "<blob> <path>" per tracked
# file, dirty files by their working-tree content). The next gate touches ONLY
# the paths whose blob changed, and only when all of these hold:
#   - the snapshot names THIS checkout (another checkout's build bakes its own
#     CARGO_MANIFEST_DIR; that is shared-target.sh's full touch);
#   - nothing under the target's .fingerprint dirs is newer than the snapshot,
#     so no cargo built here since it was written: a bare `cargo` in the main
#     checkout (which shares this target) or a gate that went red falls back;
#   - the snapshot is readable and well-formed.
# Otherwise every tracked file is touched, exactly as before.
_gate_tree_snapshot() { # -> "<checkout>" then "<blob> <path>" lines, sorted
    printf 'checkout %s\n' "$SCRIPT_DIR"
    {
        git -C "$SCRIPT_DIR" ls-files -s --full-name -- ":/" | awk '{ sub(/^[0-9]+ /, ""); sub(/ [0-9]+\t/, " "); print }'
        # dirty tracked files are built from their working-tree bytes
        git -C "$SCRIPT_DIR" diff --name-only 2>/dev/null | while IFS= read -r _p; do
            [ -f "$SCRIPT_DIR/$_p" ] && printf '%s %s\n' "$(git -C "$SCRIPT_DIR" hash-object -- "$SCRIPT_DIR/$_p")" "$_p"
        done
    } | awk '{ p = substr($0, index($0, " ") + 1); b[p] = $1 } END { for (p in b) print b[p] " " p }' | LC_ALL=C sort
}
_touch_gating_checkout() {
    local _t0="$SECONDS" _snap _tgt _prev _now _n
    _tgt="${CARGO_TARGET_DIR:-$SCRIPT_DIR/target}"
    _snap="$_tgt/.gate-tree-snapshot"
    _now="$(_gate_tree_snapshot)"
    if [ -s "$_snap" ] && [ "$(head -n 1 "$_snap")" = "checkout $SCRIPT_DIR" ] \
       && [ -z "$(find "$_tgt" -maxdepth 4 -path '*/.fingerprint/*' -newer "$_snap" -print -quit 2>/dev/null)" ]; then
        _prev="$(tail -n +2 "$_snap")"
        _n=0
        while IFS= read -r _p; do
            [ -n "$_p" ] || continue
            touch -c "$SCRIPT_DIR/$_p" 2>/dev/null && _n=$((_n + 1))
        done < <(LC_ALL=C comm -13 <(printf '%s\n' "$_prev") <(printf '%s\n' "$_now" | tail -n +2) | cut -d' ' -f2-)
        echo "note:gate-touch:precise:$_n path(s) differ from the last gated tree of $SCRIPT_DIR; only they were touched in $(( SECONDS - _t0 ))s (2162-bpqz)" >&2
    else
        xargs -0 touch -c < <(git -C "$SCRIPT_DIR" ls-files -z --full-name -- ":/") 2>/dev/null || true
        echo "note:gate-touch:tracked files of $SCRIPT_DIR touched in $(( SECONDS - _t0 ))s, so cargo rebuilds this checkout's units (1599-egzz; no current snapshot of this checkout's last gated tree, 2162-bpqz)" >&2
    fi
}
# Called by _write_gate_stamp, i.e. only after a GREEN gate.
_record_gate_tree_snapshot() {
    local _tgt="${CARGO_TARGET_DIR:-$SCRIPT_DIR/target}"
    [ -d "$_tgt" ] || return 0
    _gate_tree_snapshot > "$_tgt/.gate-tree-snapshot.tmp" 2>/dev/null \
        && mv -f "$_tgt/.gate-tree-snapshot.tmp" "$_tgt/.gate-tree-snapshot" 2>/dev/null || true
}
if [[ "$FLAG_CHECK$FLAG_TEST$FLAG_CI$FLAG_CI_FULL$FLAG_RELEASE$FLAG_INSTALL" == *true* ]]; then
    (cd "$SCRIPT_DIR" && _touch_gating_checkout)
fi
# END-GATE-TOUCH

# ORDER 1916-tsel — `--changed [base]`: the warm-forge fast loop. It runs here,
# after the toolbox, sccache and diff-base preamble and WITHOUT the gate touch
# above (that touch is what makes every --check rebuild cold), and exits.
# scripts/gate-changed.sh derives each fixture's and crate's inputs from the
# tree and runs only those intersecting the diff; exit 10 means it could not
# scope the change (a guard file, an unmapped path), so the full --check runs.
if [[ "$FLAG_INTAKE" == true && "$FLAG_CHANGED" != true ]]; then
    echo "refused:intake:without-changed" >&2
    _afford "--intake scopes the --changed loop; alone it names no diff to judge (2248-zcqh)" \
        "./build.sh --changed <base> --intake"
    exit 2
fi
if [[ "$FLAG_CHANGED" == true ]]; then
    if [[ -n "$CHANGED_BASE" ]]; then
        _chg_base="$(git -C "$SCRIPT_DIR" rev-parse --verify -q "$CHANGED_BASE^{commit}")" || {
            echo "refused:changed:bad-base:$CHANGED_BASE" >&2
            _afford "the base does not resolve to a commit, so there is no diff to select checks from" \
                "name a commit or ref, e.g. ./build.sh --changed origin/linux-next"
            exit 2; }
        export TILLANDSIAS_GATE_DIFF_BASE="$_chg_base"
    fi
    _chg_rc=0
    _chg_intake=()
    [[ "$FLAG_INTAKE" == true ]] && _chg_intake=(--intake)
    bash "$SCRIPT_DIR/scripts/gate-changed.sh" --run ${_chg_intake[@]+"${_chg_intake[@]}"} ${TILLANDSIAS_GATE_DIFF_BASE:+"$TILLANDSIAS_GATE_DIFF_BASE"} || _chg_rc=$?
    # 2248-zcqh: at intake an unscopable change is HEAVY, never a full gate.
    if [[ "$FLAG_INTAKE" == true ]]; then
        exit "$_chg_rc"
    fi
    if [[ "$_chg_rc" -eq 10 ]]; then
        echo "note:changed:full — the change could not be scoped (line above names why); running the full ./build.sh --check" >&2
        exec bash "$SCRIPT_DIR/build.sh" --check
    fi
    exit "$_chg_rc"
fi

# ORDER 1802-fbld — BUILD PLACEMENT REPORT. One line saying whether target/ is
# on the host's fast build root (TILLANDSIAS_FAST_BUILD_ROOT, default
# /srv/fastbuild), warning with the bind-mount remedy when the root is mounted
# and target/ is not. Informational only: no path changes, never refuses. The
# logic is scripts/lua/build-root-placement.lua; a host with no plan binary
# that runs `script run` prints nothing rather than guess.
# BEGIN-BUILD-ROOT-PLACEMENT
_report_build_root() {
    local _br_bin=""
    _br_bin="$(cd "$SCRIPT_DIR" && . scripts/plan-binary-probe.sh 2>/dev/null && resolve_plan_binary 2>/dev/null)" || _br_bin=""
    case "$_br_bin" in ./*) _br_bin="$SCRIPT_DIR/${_br_bin#./}" ;; esac
    [ -n "$_br_bin" ] || return 0
    grep -qx script <<<"$("$_br_bin" capabilities 2>/dev/null)" || return 0
    local _br_out _br_line
    _br_out="$(cd "$SCRIPT_DIR" && TILLANDSIAS_TIMING_LOG=/dev/null "$_br_bin" script run scripts/lua/build-root-placement.lua -- 2>&1)" || true
    while IFS= read -r _br_line; do
        # the runner requires an ok: prefix on the verdict line; the report does not carry it
        echo "${_br_line#ok:}"
    done <<<"$_br_out"
}
if [[ "$FLAG_PREFLIGHT" != true ]]; then _report_build_root; fi
# END-BUILD-ROOT-PLACEMENT

# ORDER 2130-fl0r — `./build.sh --floor`: the required local check before a
# work/* push (operator 2026-11-20: it replaces the worker-side --preflight
# requirement; the landing queue runs the full preflight and gate on arrival).
# fmt, Lua parse, and the packet's own litmus, under two minutes, no build.
# Dispatched before ALL setup, like --preflight: a check has no side effects.
if [[ "$FLAG_FLOOR" == true ]]; then
    git -C "$SCRIPT_DIR" fetch -q origin linux-next 2>/dev/null || true
    _fl_bin="$(cd "$SCRIPT_DIR" && . scripts/plan-binary-probe.sh 2>/dev/null && resolve_plan_binary 2>/dev/null)" || _fl_bin=""
    if [[ -z "$_fl_bin" ]]; then
        echo "could-not-run:floor:no-plan-binary — cargo build --release -p tillandsias-plan" >&2
        exit 2
    fi
    # A native Windows plan binary resolves a bare `bash` to WSL's bash.exe;
    # hand it this shell, in a spelling it can execute.
    _fl_bash="$BASH"; command -v cygpath >/dev/null 2>&1 && _fl_bash="$(cygpath -w "$BASH")"
    cd "$SCRIPT_DIR" && TILLANDSIAS_FLOOR_BASH="$_fl_bash" TILLANDSIAS_PLAN_BIN="$_fl_bin" \
        exec "$_fl_bin" script run scripts/lua/build-floor.lua
fi

# ORDER 1305-udgs — `./build.sh --preflight`: every guard that can refuse a push,
# before the SHA, in seconds.
#
# WHY. Four consecutive refusals on one row's ref in one evening on pirria
# (656-spux, 714-4r6w, 851-cduu, 721-nyev), each decidable in about a second,
# each paid for with a full gate — 33 minutes on a floor host. The deciders were
# always runnable; what did not exist was one command that ran them all.
#
# IT NEVER BUILDS, and the dispatch is before ALL setup: placed after it, this
# door took 51s and STARTED THE DEV PROXY CONTAINER and staged the router
# sidecar. A front door with side effects is not a front door.
if [[ "$FLAG_PREFLIGHT" == true ]]; then
    # The `-added` family scopes itself against origin/linux-next; without a
    # fetch it scans nothing and prints a green that means nothing.
    # ORDER 2176-dort: a REPLACED roster (TILLANDSIAS_PREFLIGHT_ROSTER_FILE, the
    # 300-guard fixture's seam) runs none of that family, so it skips the fetch:
    # the fetch writes .git/FETCH_HEAD and the remote refs, which kept the
    # fixture off the gate pool. The real roster always fetches.
    # ORDER 2239-rmun: a host that cannot reach the remote stops HERE, named,
    # before minutes of guards whose result can never be pushed (the user's
    # direction 2026-11-22: stop work, do not retry). Off in CI (no host login
    # to judge) and under a replaced roster (the fixture's seam), and by
    # TILLANDSIAS_SKIP_REMOTE_PROBE=1. Never runs gh auth login/refresh.
    if [ -z "${TILLANDSIAS_PREFLIGHT_ROSTER_FILE:-}" ] && [ -z "${CI:-}" ] && [ -z "${GITHUB_ACTIONS:-}" ] \
       && [ "${TILLANDSIAS_SKIP_REMOTE_PROBE:-0}" != 1 ]; then
        _rr_bin="$(. "$SCRIPT_DIR/scripts/plan-binary-probe.sh" && resolve_plan_binary 2>/dev/null || true)"
        if [ -n "$_rr_bin" ]; then
            _rr_rc=0; ( cd "$SCRIPT_DIR" && . scripts/plan-binary-probe.sh && . scripts/remote-probe-judge.sh && remote_probe_judge "$_rr_bin" ) || _rr_rc=$?
            if [ "$_rr_rc" -ne 0 ] && [ "$_rr_rc" -ne 10 ]; then echo "could-not-run:remote-probe:judge-error:rc=$_rr_rc — the remote was not judged (2256-tt3v)" >&2; fi
            if [ "$_rr_rc" -eq 10 ]; then
                echo "refused:preflight:remote-unreachable"
                echo "  why: this host cannot reach the remote, so nothing this gate vouches for can be pushed (2239-rmun)" >&2
                echo "  remedy: a human restores this host's access (see the probe's remedy above); until then SUSPEND work here — no retries, no backoff" >&2
                exit 1
            fi
        else
            echo "note:preflight:remote-probe:no-plan-binary — the remote-reachable probe needs the plan binary; not judged (2239-rmun)" >&2
        fi
    fi
    [ -n "${TILLANDSIAS_PREFLIGHT_ROSTER_FILE:-}" ] || git -C "$SCRIPT_DIR" fetch -q origin 2>/dev/null || true
    _freeze_gate_diff_base || exit 1

    # ORDER 1247-9pr8 — A STALE PLAN BINARY IS ONE CAUSE, SO SAY IT ONCE. Measured
    # on yolanda 2026-09-28 (1462-trch): with a plan binary older than the tree,
    # this door refused bsd-count-shapes, json-query-jq-parity, lua-determinism
    # and plan-hash-time-verbs. Four refusals, four unrelated-looking names, and
    # no mention of the binary. All four went green once the binary was rebuilt.
    # The binary answers its own currency in ~0.3s, so ask it once, up front,
    # and refuse by name instead of running guards that would only echo it.
    # Only a definite `stale:` answer refuses. With no binary, or one too old to
    # answer, the door behaves as before: the guards skip or answer for
    # themselves.
    # BEGIN-STALE-PLAN-BINARY-CHECK
    _pf_plan_bin="$(cd "$SCRIPT_DIR" && . scripts/plan-binary-probe.sh 2>/dev/null && resolve_plan_binary 2>/dev/null)" || _pf_plan_bin=""
    # ORDER 1635-ma2f: AN ABSOLUTE PATH, because every guard is handed this as
    # TILLANDSIAS_SCRIPT_RUNNER_BIN (1570-mxcg). resolve_plan_binary answers
    # ./target/release/tillandsias-plan, relative to $SCRIPT_DIR, when
    # CARGO_TARGET_DIR is unset; a guard that runs it from another directory
    # cannot find it. The 1630-dwab serial fixture's nested launcher cds into
    # its scratch root, so its .lua writer never started and every Linux
    # preflight refused (darwin deadline-skipped the fixture, so it never ran
    # there). _run_lua_decider normalises ./ the same way.
    case "$_pf_plan_bin" in
        ""|/*|[A-Za-z]:*) ;;
        *) _pf_plan_bin="$SCRIPT_DIR/${_pf_plan_bin#./}" ;;
    esac
    # ORDER 2279-jbsd (coordinator ruling 2026-11-23): NO BINARY, NO DOOR. Every
    # guard that does not plainly pass is classified by this binary, so without
    # it the door judges none of them and still ended partial:, rc 0. Measured on
    # macbookair: 217 of 335 could-not-run:no-classifier, refused=0, rc 0, with
    # two refusing guards planted. 3 is could-not-run: the land queue evicts on 1
    # only. Deadline skips keep 1353-ryhq's partial: and exit 0.
    if [ -z "$_pf_plan_bin" ]; then
        echo "could-not-run:preflight:no-classifier — no runnable tillandsias-plan resolves in this checkout, so no guard's answer could be judged and none was started; remedy: cargo build --release -p tillandsias-plan, then re-run ./build.sh --preflight" >&2
        exit 3
    fi
    if [ -n "$_pf_plan_bin" ]; then
        _pf_vs="$(cd "$SCRIPT_DIR" && "$_pf_plan_bin" validator-surface-hash --check 2>&1)" || true
        # ORDER 2186-x5kv — A STALE BINARY IS REBUILT ONCE, THEN RE-ASKED. Every
        # host hit this refusal several times on 2026-11-21 (yoga's step 885
        # read it as a content red); the remedy was always the same incremental
        # build, seconds when warm. build.sh already runs inside the builder
        # toolbox on Silverblue, so this cargo is the toolbox's. Only a binary
        # still stale after the rebuild (or a failed build) refuses. The
        # --ci-full twin is _ci_full_plan_bins_current (1925-77h4).
        case "$_pf_vs" in
            *stale:validator-surface*)
                echo "stale:preflight:plan-binary — $_pf_plan_bin; rebuilding once: cargo build --release -p tillandsias-plan" >&2
                # TILLANDSIAS_PREFLIGHT_CARGO is the fixture's seam (2186-x5kv):
                # build.sh puts ~/.cargo/bin first on PATH, so a planted cargo
                # on PATH would never be the one run.
                if (cd "$SCRIPT_DIR" && "${TILLANDSIAS_PREFLIGHT_CARGO:-cargo}" build --release -p tillandsias-plan) >&2; then
                    _pf_vs="$(cd "$SCRIPT_DIR" && "$_pf_plan_bin" validator-surface-hash --check 2>&1)" || true
                    case "$_pf_vs" in *stale:validator-surface*) ;; *) echo "ok:preflight:plan-binary-rebuilt:$_pf_plan_bin" >&2 ;; esac
                fi ;;
        esac
        case "$_pf_vs" in
            *stale:validator-surface*)
                echo "refused:preflight:stale-plan-binary — $_pf_plan_bin was built from a different validator surface than this checkout (${_pf_vs##*stale:validator-surface })" >&2
                echo "  WHY: the guards below resolve this binary, so each would refuse for this one cause under its own name." >&2
                echo "  REMEDY: the door already ran cargo build --release -p tillandsias-plan once and the binary is still stale (or the build failed): rebuild or remove the named copy (it may lie outside \${CARGO_TARGET_DIR:-target}), then re-run ./build.sh --preflight." >&2
                echo "  No guard was run. A stale binary says nothing about the tree." >&2
                exit 1 ;;
        esac
    fi
    # ORDER 2281-k3sn (coordinator ruling 2026-11-23): A BINARY THAT CANNOT
    # CLASSIFY IS NO BINARY. One question, answered from the text and not the rc
    # (a guard that exits 1 saying could-not-run), so neither a mute binary nor
    # one that echoes the rc passes. Never mtime, never a version string.
    _pf_ask="$(mktemp)" || { echo "could-not-run:preflight:no-scratch — mktemp failed, so the classifier could not be asked; remedy: free space in \${TMPDIR:-/tmp}, then re-run ./build.sh --preflight" >&2; exit 3; }
    echo "could-not-run:preflight-classifier-probe" > "$_pf_ask"
    _pf_word="$(cd "$SCRIPT_DIR" && _pf_classify 1 "$_pf_ask")" || _pf_word=""
    rm -f "$_pf_ask"
    if [ "$_pf_word" != could-not-run ]; then
        echo "could-not-run:preflight:no-classifier — $_pf_plan_bin cannot classify a guard's result (asked a known one, it answered '${_pf_word%%$'\n'*}'), so none was started; remedy: cargo build --release -p tillandsias-plan, then re-run ./build.sh --preflight" >&2
        exit 3
    fi
    # END-STALE-PLAN-BINARY-CHECK

    # ORDER 1237-f9dy — ADVISORY ONLY: is the installed launcher older than the
    # newest release tag this checkout knows? Nothing pulls a new release onto a
    # host (macuahuitl ran v56.9.27.3 on 2026-10-15, 18 days old). Local tags
    # only, no network; this line never refuses and never changes the verdict.
    _pf_launcher="$(command -v tillandsias 2>/dev/null)" || _pf_launcher=""
    if [ -n "$_pf_launcher" ]; then
        _pf_installed="$("$_pf_launcher" --version 2>/dev/null)" || _pf_installed=""
        _pf_installed="v${_pf_installed##* v}"
        case "$_pf_installed" in v[0-9]*.[0-9]*.[0-9]*.[0-9]*) ;; *) _pf_installed="v" ;; esac
        _pf_newest="$(git -C "$SCRIPT_DIR" tag --list 'v[0-9]*.[0-9]*.[0-9]*.[0-9]*' --sort=-v:refname 2>/dev/null)" || _pf_newest=""
        _pf_newest="${_pf_newest%%$'\n'*}"
        if [ "$_pf_installed" != "v" ] && [ -n "$_pf_newest" ] && [ "$_pf_installed" != "$_pf_newest" ]; then
            _pf_lower="$(printf '%s\n%s\n' "$_pf_installed" "$_pf_newest" | sort -V)" || _pf_lower=""
            if [ "${_pf_lower%%$'\n'*}" = "$_pf_installed" ]; then
                echo "advisory:preflight:launcher-older-than-release installed=$_pf_installed newest=$_pf_newest ($_pf_launcher) — not a refusal; update from the release, or ./build.sh --check --install" >&2
            fi
        fi
    fi

    # 5s, SET FROM THE DISTRIBUTION AND NOT CHOSEN. Measured over all 105 roster
    # entries on pirria: 94 finish under 5s for 55.3s of work, and the next costs
    # are 6.6, 9.1, 14.6, 16.8, 22.1, three at a 25s cap, 89 and 316 seconds — a
    # different population (fixtures that build, spawn or poll), not a tail.
    # A SKIPPED GUARD STILL COSTS ITS DEADLINE, so wall time is not monotonic in
    # the deadline; raising it past the knee buys few guards for many seconds.
    # 2s was considered and declined: it skips a third of the roster, and a door
    # that skips a third teaches that skips are normal.
    # STANDING NO-RAISE RULE from the day this lands; re-measure the distribution
    # before either number moves, and never in the same cycle as the refusal that
    # made someone want to.
    # ORDER 1636-6k6k: the check-* decider deadline is the regime's
    # (_pf_budget), re-measured as this rule asks; an explicit
    # TILLANDSIAS_PREFLIGHT_TIMEOUT still sets every guard's, and --full lifts both.
    _pf_budget
    if [[ "$FLAG_PREFLIGHT_FULL" == true ]]; then
        _pf_deadline=0            # `timeout 0` means no limit
        _pf_ddeadline=0
    elif [ -n "${TILLANDSIAS_PREFLIGHT_TIMEOUT:-}" ]; then
        _pf_deadline="$TILLANDSIAS_PREFLIGHT_TIMEOUT"
        _pf_ddeadline="$TILLANDSIAS_PREFLIGHT_TIMEOUT"
    else
        _pf_deadline=5
        _pf_ddeadline="$_PF_DECIDER_DEADLINE"
    fi

    _pf_dir="$(mktemp -d "${TMPDIR:-/tmp}/preflight.XXXXXX")" || _pf_dir=""
    # ORDER 1650-fb7z: the run's start mark, for the late index-lock sweep
    [ -z "$_pf_dir" ] || : > "$_pf_dir/start"
    if [ -z "$_pf_dir" ]; then
        echo "could-not-run:preflight:no-tmp — the door cannot buffer guard output; nothing was run" >&2
        exit 1
    fi
    _pf_jobs="${TILLANDSIAS_PREFLIGHT_JOBS:-}"
    if [ -z "$_pf_jobs" ]; then
        _pf_cores="$(nproc 2>/dev/null || getconf _NPROCESSORS_ONLN 2>/dev/null || echo 2)"
        _pf_jobs=$(( _pf_cores / 4 ))
        [ "$_pf_jobs" -ge 2 ] || _pf_jobs=2
    fi
    _pf_roster="$(_preflight_roster | sort -u)"
    _pf_wall0=$SECONDS
    _PF_REACHED=""  # 2272-cuxh: never an outer door's
    _pf_load0=""
    _pf_sample0="$(_pf_bench_sample)" || { _pf_sample0=""; _pf_load0="$(_pf_bench_start_load)" || _pf_load0=""; }
    # 2275-fcpy: the bench, off under --full and an overridden deadline, where
    # "finished" and "over" mean something else.
    _pf_bench_n=0; _pf_bench_names=""; _pf_bench_file=""
    if [[ "$FLAG_PREFLIGHT_FULL" != true ]] && [ "${TILLANDSIAS_PREFLIGHT_BENCH:-on}" != off ] \
       && [ -z "${TILLANDSIAS_PREFLIGHT_TIMEOUT:-}" ]; then
        _pf_bench_file="$(_pf_bench_path)" || _pf_bench_file=""
    fi
    if [ -n "$_pf_bench_file" ]; then
        printf '%s\n' "$_pf_roster" | grep . > "$_pf_dir/roster" || true
        if _pf_bench_blobs "$_pf_dir"; then
            _pf_bench_load "$_pf_dir" "$_pf_bench_file" "$_pf_deadline" "$_pf_ddeadline" "$(date +%s)" || true
        else
            _pf_bench_file=""
        fi
    fi
    # 1631-6w8z: the long lane starts FIRST, so its guards get the most budget.
    _pf_lane_limit=1
    [[ "$FLAG_PREFLIGHT_FULL" != true ]] || _pf_lane_limit=0
    printf '%s\n' "$_pf_roster" | _pf_long_lane "$_pf_dir" "$_pf_lane_limit" &
    _pf_lane_pid=$!
    printf '%s\n' "$_pf_roster" | _pf_launcher "$_pf_dir" "$_pf_deadline" "$_pf_jobs" "$_pf_ddeadline" &
    _pf_launcher_pid=$!
    trap 'kill "$_pf_launcher_pid" "$_pf_lane_pid" 2>/dev/null || true; wait "$_pf_launcher_pid" "$_pf_lane_pid" 2>/dev/null || true; _pf_sweep_late "$_pf_dir"; rm -rf "$_pf_dir"' EXIT
    # ORDER 1353-ryhq — FIVE CATEGORIES, NOT TWO. `skipped` conflated a guard
    # that DECLARED its own skip with a guard the runner never got an answer
    # from, and the summary then vouched for both with `ok:`. Measured on
    # yolanda-windows 2026-09-22: ok:preflight:ran=68 skipped=31 wall=241s,
    # exit 0 — and TWENTY of those 31 were guards cut off by the 5s deadline,
    # each missing it by one or two seconds. A Windows author reading `ok:` and
    # a zero exit reasonably concluded the guards had passed. About a third of
    # the door had not run.
    #
    #   _pf_ran         executed and gave a verdict
    #   _pf_declskip    RAN and declined, naming its own reason (skip:not-darwin,
    #                   or a precondition this door states) — the guard's own
    #                   considered statement, and not a gap (965-sxec)
    #   _pf_deadline_n  started and was CUT OFF — not run; the gate runs it later
    #   _pf_cantrun     the runner could not start it at all (no setsid, no disk,
    #                   file absent). Nothing was learned about the tree.
    #   _pf_failed      RAN and refused the tree
    #
    # The distinction that matters to a reader is the middle three: only
    # _pf_declskip is a guard saying something. The other two are the door
    # failing to obtain an answer, and a summary that hides them behind `ok:`
    # is this row own defect.
    _pf_ran=0; _pf_declskip=0; _pf_deadline_n=0; _pf_cantrun=0; _pf_failed=0
    _pf_total=0

    _pf_i=0
    while IFS= read -r _pf_line; do
        [ -n "$_pf_line" ] || continue
        _pf_i=$((_pf_i + 1))
        _pf_path="${_pf_line%%$'\t'*}"; _pf_args=""
        [ "$_pf_path" = "$_pf_line" ] || _pf_args="${_pf_line#*$'\t'}"
        _pf_base="${_pf_path##*/}"
        # One script can be a roster entry twice, in two modes (check and
        # source), so a guard with arguments is NAMED with them.
        _pf_label="${_pf_base%.sh}${_pf_args:+[$_pf_args]}"
        _pf_total=$((_pf_total + 1))

        _pf_pd=0
        _pf_predecide "$_pf_path" "$_pf_label" || _pf_pd=$?
        _pf_owner="$_pf_launcher_pid"
        # the deadline this guard is run under (1636-6k6k); a lane guard's own
        # replaces it below (1631-6w8z)
        _pf_guard_deadline "$_pf_path" "$_pf_deadline" "$_pf_ddeadline"
        _pf_gdl="$_PF_GDL"
        case $_pf_pd in
            12) echo "note:preflight:$_pf_label:serial — declares shared state; run with no other guard beside it" ;;
            13) _pf_owner="$_pf_lane_pid" ;;
            10) _pf_declskip=$((_pf_declskip + 1)); continue ;;
            11) _pf_cantrun=$((_pf_cantrun + 1)); continue ;;
        esac

        # OUTPUT TO A FILE, NEVER A COMMAND SUBSTITUTION. `out="$(timeout N cmd)"`
        # reads the pipe until EOF, and EOF does not arrive while the guard's
        # CHILDREN still hold stdout — so timeout kills the guard on schedule and
        # the substitution keeps waiting. MEASURED at a 5s deadline:
        # test-token-instrument was reported `deadline:296s` and
        # test-memo-hit-observability `deadline:73s`, with a 467s wall against a
        # ~110s projection. The deadline bounded nothing for exactly the guards it
        # exists to bound, and it was visible only because the skip line carries
        # the MEASURED cost rather than the configured one.
        #
        # ITS OWN PROCESS GROUP, AND KILL THE GROUP (_pf_run_guard, run by the
        # launcher). MEASURED here 2026-09-20: after a door run, `pgrep -f` found
        # SEVEN orphans from two killed fixtures still polling. NOT `timeout
        # --foreground`: that is exactly the mode in which timeout does NOT
        # signal the group.
        #
        # 1499-m9fj: the guard is already running (or done) under the launcher;
        # this pass only WAITS for it, in roster order, so the verdict prints in
        # the same order whatever finished first. The elapsed figure is the
        # guard's own, measured from its own start.
        _pf_tmp="$_pf_dir/$_pf_i.out"
        while [ ! -f "$_pf_dir/$_pf_i.rc" ]; do
            if ! kill -0 "$_pf_owner" 2>/dev/null && [ ! -f "$_pf_dir/$_pf_i.rc" ]; then
                echo "not-launched 0" > "$_pf_dir/$_pf_i.rc"
                break
            fi
            sleep 0.1 2>/dev/null || sleep 1
        done
        _pf_note_budget $(( SECONDS - _pf_wall0 )) "$_pf_total" "$_pf_path"
        read -r _pf_rc _pf_el < "$_pf_dir/$_pf_i.rc"
        if [ "$_pf_pd" -eq 13 ] && [ -f "$_pf_dir/$_pf_i.lane-deadline" ]; then
            read -r _pf_gdl < "$_pf_dir/$_pf_i.lane-deadline"
            # 2250-44uy: a lane deadline of 0 is "no limit" (--full), not "0 s".
            if [ "$_pf_gdl" = 0 ]; then
                echo "note:preflight:$_pf_label:own-deadline — ran beside the roster for ${_pf_el}s, with no deadline (--full) (1631-6w8z)"
            else
                echo "note:preflight:$_pf_label:own-deadline — ran beside the roster for ${_pf_el}s, deadlined at ${_pf_gdl}s of the door's budget (1631-6w8z)"
            fi
        fi
        if [ "$_pf_rc" = "benched" ]; then
            read -r _pf_bb _pf_bt < "$_pf_dir/$_pf_i.benched"
            echo "skip:preflight:$_pf_label:benched:over-${_pf_bb}s — outlived its ${_pf_bb}s deadline on two doors in a row on this host, last $(( ( $(date +%s) - _pf_bt ) / 3600 ))h ago (epoch $_pf_bt); not started, retried within 24 h, when its file changes, or with --full; the gate still runs it (2275-fcpy)"
            _pf_bench_n=$((_pf_bench_n + 1)); _pf_bench_names="$_pf_bench_names $_pf_label"
            continue
        fi
        if [ "$_pf_rc" = "not-launched" ]; then
            # The launcher and this pass disagreed (or the launcher died): run
            # it here, serially, rather than report a guard nobody ran.
            _pf_t=$SECONDS
            _pf_rc=0
            _pf_run_guard "$_pf_path" "$_pf_gdl" "$_pf_tmp" "$_pf_args" || _pf_rc=$?
            _pf_el=$(( SECONDS - _pf_t ))
        fi
        _pf_t0=$(( SECONDS - _pf_el ))
        [ -f "$_pf_tmp" ] || : > "$_pf_tmp"
        # 1600-nn5b: what the door swept after this guard, whatever its outcome.
        [ ! -s "$_pf_tmp.swept" ] || sed "s|\$| (after $_pf_label)|" "$_pf_tmp.swept"
        if [ "$_pf_rc" -eq 0 ]; then
            _pf_ran=$((_pf_ran + 1))
            printf '%s\t%s\tdone\t%s\n' "$_pf_path" "${_pf_args:--}" "$_pf_gdl" >> "$_pf_dir/outcomes"
            grep -E '^note:' "$_pf_tmp" || true
        else
            # ORDER 1384-bqhy — ONE CLASSIFIER. This branch used to grep the
            # merged capture for ^skip:, ^could-not-run:, `not found` and `No
            # space left` itself, while the gate loop judged by exit code alone:
            # two readers over text drift, and 1359-qf3p is the door passing what
            # the gate refuses. The precedence (a named skip wins over
            # could-not-run; the guard's own words win over the runner's rc;
            # 124 is a deadline only when the guard said neither) now lives in
            # tillandsias-plan's script_run::classify, with its reasons, and the
            # gate loop reads the same function.
            _pf_kind="$(_pf_classify "$_pf_rc" "$_pf_tmp")"
            case "$_pf_kind" in
                skip)
                    # A NAMED SKIP IS NOT A FAILURE, whatever it exits with (1273-4mak).
                    grep -E '^skip:' "$_pf_tmp" | head -2
                    _pf_declskip=$((_pf_declskip + 1)) ;;
                could-not-run)
                    # THE GUARD RAN AND SAID IT COULD NOT ASK (macOS, 2026-09-22).
                    grep -E '^could-not-run:' "$_pf_tmp" | head -2
                    _pf_cantrun=$((_pf_cantrun + 1)) ;;
                timed-out)
                    echo "skip:preflight:$_pf_label:deadline:$(( SECONDS - _pf_t0 ))s — outlived the ${_pf_gdl}s front-door deadline; the gate still runs it"
                    [ "$_pf_pd" -eq 13 ] || printf '%s\t%s\tover\t%s\n' "$_pf_path" "${_pf_args:--}" "$_pf_gdl" >> "$_pf_dir/outcomes"
                    _pf_deadline_n=$((_pf_deadline_n + 1)) ;;
                cannot-start)
                    # THE RUNNER COULD NOT START IT (macneo 2026-09-22: exec: setsid: not found).
                    _pf_cantrun=$((_pf_cantrun + 1))
                    sed 's/^/  /' "$_pf_tmp" >&2
                    echo "could-not-run:preflight:$_pf_label:rc=$_pf_rc — the runner could not start it; nothing was learned about the tree" >&2 ;;
                no-space)
                    # ORDER 1349-53h6 — RUNNER RESOURCE EXHAUSTION IS NOT TREE REFUSAL.
                    _pf_cantrun=$((_pf_cantrun + 1))
                    sed 's/^/  /' "$_pf_tmp" >&2
                    echo "could-not-run:preflight:$_pf_label:no-space — runner resource exhaustion (No space left on device); nothing was learned about the tree" >&2 ;;
                refused)
                    _pf_failed=$((_pf_failed + 1))
                    printf '%s\t%s\tdone\t%s\n' "$_pf_path" "${_pf_args:--}" "$_pf_gdl" >> "$_pf_dir/outcomes"
                    cat "$_pf_tmp" >&2
                    # 1631-6w8z: a .lua guard is confirmed through its runner, not bash
                    _pf_alone="bash $_pf_path${_pf_args:+ $_pf_args}"
                    case "$_pf_path" in *.lua) _pf_alone="tillandsias-plan script run $_pf_path${_pf_args:+ -- $_pf_args}" ;; esac
                    _afford "the guard $_pf_label refused this tree; its own output is printed just above" \
                        "fix what that output names, then confirm with the guard alone: $_pf_alone (a full re-check is ./build.sh --preflight)"
                    echo "refused:preflight:$_pf_label" >&2 ;;
                *)
                    # No classifier answered (no plan binary, or one too old to
                    # know `script classify`). Never booked as a pass or a refusal.
                    _pf_cantrun=$((_pf_cantrun + 1))
                    sed 's/^/  /' "$_pf_tmp" >&2
                    echo "could-not-run:preflight:$_pf_label:no-classifier — the plan binary could not classify rc=$_pf_rc; rebuild it (cargo build --release -p tillandsias-plan)" >&2 ;;
            esac
        fi
    done <<PFEOF
$_pf_roster
PFEOF
    wait "$_pf_launcher_pid" "$_pf_lane_pid" 2>/dev/null || true

    # ORDER 1352-vmbc. NAME THE ISOLATION MODE IN THE VERDICT. A run without
    # setsid keeps every deadline and every convention but loses process-GROUP
    # signalling, so a guard that leaves background children can outlive its
    # deadline. That is a real difference in what the run PROVED, and a reader
    # must see it without opening build.sh.
    #
    # MERGE NOTE (1353-ryhq x 1352-vmbc, 2026-09-22): both orders rewrote these
    # summary lines in the same week and the conflict was real rather than
    # textual. The resolution keeps BOTH facts because they answer different
    # questions about the same run: `isolation=` says what the runner could
    # GUARANTEE about a guard it started, and the categories below say whether a
    # guard was started and answered at all. Dropping either one restores a
    # summary that reads as coverage it does not have. isolation= is carried on
    # EVERY verdict line, including the two this order added, for 1352-vmbc's
    # own reason: pinning it only to the refusal would let a green run hide a
    # degraded one.
    _pf_iso="isolation=session"
    command -v setsid >/dev/null 2>&1 || _pf_iso="isolation=none-no-setsid"
    # ORDER 1614-5x7m: and which clock judged the deadlines, for the same
    # reason. On wall-s a deadline of d seconds lands in (d-1, d] plus a poll.
    _pf_now
    _pf_iso="$_pf_iso deadline-clock=$_PF_CLOCK"
    # ORDER 1616-njfd: and the budget that applies, so a regression reads
    # against the right number (test-preflight-front-door.lua judges by it, through common.preflight_judge).
    _pf_budget
    _pf_iso="$_pf_iso budget=${_PF_BUDGET}s budget-regime=$_PF_BUDGET_REGIME decider-deadline=${_pf_ddeadline}s"

    # ORDER 1353-ryhq — THE VERDICT STATES ITS CATEGORIES AND THEIR SUM, AND
    # NEVER A FIXED COUNT. The guard set differs by checkout: two Macs measured
    # the same defect as failed=108 and failed=110 within minutes of each other
    # on 2026-09-22. So the accounting arm asserts that the categories add up to
    # the roster, which is true on every host, rather than any number, which is
    # true on none of them for long.
    _pf_wall=$(( SECONDS - _pf_wall0 ))
    _pf_iso="$_pf_iso $(_pf_tail_fields "$_pf_wall")"
    _pf_counts="ran=$_pf_ran declared-skip=$_pf_declskip skipped-by-deadline=$_pf_deadline_n benched=$_pf_bench_n could-not-run=$_pf_cantrun refused=$_pf_failed"
    _pf_sum=$(( _pf_ran + _pf_declskip + _pf_deadline_n + _pf_bench_n + _pf_cantrun + _pf_failed ))
    _pf_quiet=0
    _pf_cont="$(_pf_bench_contention "$_pf_sample0" "$(_pf_bench_sample || true)")" || _pf_cont=""
    if [ -n "$_pf_cont" ]; then
        _pf_iso="$_pf_iso contention=cpu-some:${_pf_cont% *}%,foreign:${_pf_cont#* }%"
        # shellcheck disable=SC2086
        ! _pf_bench_quiet ${_pf_cont} || _pf_quiet=1
    elif [ -n "$_pf_load0" ]; then
        _pf_iso="$_pf_iso contention=start-load:${_pf_load0}%"
        [ "$_pf_load0" -gt "$_PF_BENCH_MAX_START_LOAD" ] || _pf_quiet=1
    else
        _pf_iso="$_pf_iso contention=unmeasured"
    fi
    [ -z "$_pf_bench_file" ] || _pf_bench_save "$_pf_dir" "$_pf_bench_file" "$(date +%s)" "$_pf_quiet" || true
    if [ "$_pf_sum" -ne "$_pf_total" ]; then
        # A CATEGORY SET THAT DOES NOT ADD UP CANNOT BE READ AT ALL, and a
        # miscount here would hide exactly what this row exists to surface.
        _afford "the preflight door counted a different number of verdicts than guards it enumerated, so none of its answers can be trusted; that is a defect in the door, not in your tree" \
            "re-run ./build.sh --preflight once; if the mismatch repeats, report the counts on this line against the preflight door (1305-udgs, 1499-m9fj) and use ./build.sh --check, which runs every guard itself"
        echo "refused:preflight:accounting-mismatch: $_pf_counts sum=$_pf_sum roster=$_pf_total $_pf_iso — the door cannot account for every guard it enumerated, so no verdict it prints can be trusted" >&2
        exit 1
    fi

    # NOT VOUCHED FOR: a guard cut off by the deadline and a guard the runner
    # could not start are both guards that did not examine this tree. A
    # DECLARED skip is not in this number — that one ran and said so.
    _pf_unanswered=$(( _pf_deadline_n + _pf_bench_n + _pf_cantrun ))

    if [ "$_pf_failed" -gt 0 ]; then
        _afford "$_pf_failed guard(s) refused this tree; each is named above as refused:preflight:<guard> with its own why and remedy" \
            "fix each named guard's complaint, then re-run ./build.sh --preflight until refused=0"
        echo "refused:preflight:$_pf_counts sum=$_pf_sum $_pf_iso wall=${_pf_wall}s" >&2
        echo "benched:preflight:$_pf_bench_n${_pf_bench_names:+ —$_pf_bench_names}" >&2
        exit 1
    fi
    # ORDER 2112-nlrf. On darwin, a tree that changes a cfg-gated crate gets its
    # native lint attested HERE, as refs/attest/native-lint/<crate-subtree-sha>
    # (no commit on the branch), so the land queue needs no separate
    # attest-native-lint.lua round trip. Only a clean, committed tree: the ref
    # names committed content. A clippy failure refuses the preflight (that is a
    # real lint failure); an unpushable ref is kept locally and named.
    if [ "$(uname -s)" = Darwin ] && [ -f "$SCRIPT_DIR/scripts/lua/attest-native-lint.lua" ] \
       && [ "${TILLANDSIAS_PREFLIGHT_NATIVE_LINT:-1}" != 0 ]; then
        _nl_base="${TILLANDSIAS_GATE_DIFF_BASE:-origin/linux-next}"
        _nl_ht="$(git -C "$SCRIPT_DIR" rev-parse --verify --quiet HEAD:crates/tillandsias-macos-tray 2>/dev/null)" || _nl_ht=""
        _nl_bt="$(git -C "$SCRIPT_DIR" rev-parse --verify --quiet "$_nl_base:crates/tillandsias-macos-tray" 2>/dev/null)" || _nl_bt=""
        if [ -n "$_nl_ht" ] && [ "$_nl_ht" != "$_nl_bt" ]; then
            if ! git -C "$SCRIPT_DIR" diff --quiet || ! git -C "$SCRIPT_DIR" diff --cached --quiet; then
                echo "note:preflight:native-lint-ref:skipped:dirty-tree — commit, then re-run to attest crates/tillandsias-macos-tray=$_nl_ht" >&2
            else
                _nl_out="$(cd "$SCRIPT_DIR" && "${_pf_plan_bin:-tillandsias-plan}" script run scripts/lua/attest-native-lint.lua -- --ref --push 2>&1)"; _nl_rc=$?
                case "$_nl_rc:$_nl_out" in
                    0:*ok:attest-native-lint:ref*) echo "ok:preflight:native-lint-ref:$(printf '%s\n' "$_nl_out" | grep -m1 '^ok:attest-native-lint:' | cut -d: -f3-)" >&2 ;;
                    1:*failed:attest-native-lint:push*) echo "note:preflight:native-lint-ref:written-not-pushed — git push origin refs/attest/native-lint/$_nl_ht" >&2 ;;
                    *) printf '%s\n' "$_nl_out" >&2
                       _afford "the macOS tray crate failed its native clippy lint (clippy -p tillandsias-macos-tray --all-targets -D warnings, run by scripts/lua/attest-native-lint.lua); the land queue would refuse it, and on trunk it would redden every Mac build" \
                           "fix the clippy findings above, commit, and re-run ./build.sh --preflight"
                       echo "refused:preflight:native-lint:tillandsias-macos-tray rc=$_nl_rc" >&2
                       exit 1 ;;
                esac
            fi
        fi
    fi
    if [ "$_pf_unanswered" -gt 0 ]; then
        # DELIBERATELY NOT `ok:`. The old line said ok: here and exited 0, and a
        # reader who saw both concluded the guards had passed — on Windows that
        # was 68 of 99 with twenty cut off one or two seconds past the budget.
        # The exit stays 0 because nothing REFUSED; the token changes because
        # nothing vouched either.
        echo "partial:preflight:$_pf_counts sum=$_pf_sum $_pf_iso wall=${_pf_wall}s"
        echo "benched:preflight:$_pf_bench_n${_pf_bench_names:+ —$_pf_bench_names}"
        echo "partial:preflight: ${_pf_unanswered} guard(s) did not examine this tree — this run does not vouch for them; the gate still runs them" >&2
        exit 0
    fi
    echo "ok:preflight:$_pf_counts sum=$_pf_sum $_pf_iso wall=${_pf_wall}s"
    echo "benched:preflight:$_pf_bench_n${_pf_bench_names:+ —$_pf_bench_names}"
    exit 0
fi

if [[ -n "$CI_SPEC_LIST" ]]; then
    if [[ -z "$CI_FILTER_SPEC_LIST" ]]; then
        CI_FILTER_SPEC_LIST="$CI_SPEC_LIST"
    fi
    if [[ -z "$CI_STRICT_SPEC_LIST" ]]; then
        CI_STRICT_SPEC_LIST="$CI_SPEC_LIST"
    fi
fi

# ---------------------------------------------------------------------------
# 723-whrx: --install has no macOS meaning, so say so instead of half-doing it
# ---------------------------------------------------------------------------
# Before this, `grep -niE 'darwin|uname|OSTYPE'` over this whole file matched
# nothing: build.sh had no host branch at all. On macOS `--install` therefore
# built an x86_64 Linux musl launcher and tried to EXECUTE it, while the
# readiness guard reported the host as ready. `--ci-full --install` is the
# phased gate the release and meta-orchestration runbooks treat as the strong
# evidence path, so on macOS that path was not merely unsupported — it was
# unsupported SILENTLY, which is the part that lets a "builds from scratch on
# macOS" claim get made.
#
# PLACEMENT IS THE POINT, and it is why this sits here rather than beside the
# install block. Three things downstream mutate state before the install work
# begins: `_bump_build_version` and `_check_trace_coverage` (the FLAG_INSTALL
# pre-gate), `_prepare_ci_full_install_inputs` on the --ci-full --install path,
# and the main install block. Refusing at any of those still dirties VERSION
# first, and build.sh then tells the operator not to commit the dirt it just
# made. Refusing HERE — flags parsed, nothing done — is the only position where
# "no Linux binary was built" and "the tree is clean" are both true.
#
# Deliberately NOT gated on --check/--test: those are the paths that DO work on
# macOS and this must not touch them.
if [[ "$(uname -s)" == "Darwin" ]] && [[ "$FLAG_INSTALL" == true ]]; then
    cat >&2 <<'DARWIN_INSTALL_REFUSAL'
Error: --install is not supported on macOS.

  It builds an x86_64 Linux musl launcher and then tries to run it, which
  cannot work on this host. (--ci-full --install is the same path.)

  The macOS build is a signed .app bundle, not a musl binary:

      scripts/build-macos-tray.sh

  What DOES work here: ./build.sh --check and ./build.sh --test.
DARWIN_INSTALL_REFUSAL
    exit 2
fi

# ---------------------------------------------------------------------------
# Git hooks: install them, do not merely ship them
# ---------------------------------------------------------------------------
# scripts/install-hooks.sh has existed for months and .git/hooks/ was EMPTY on
# this checkout — every hook the repo ships was inert because installing them
# was a manual step nobody performed. That is the exact shape of enforcement the
# operator ruled out: "we should not be asking agents each time to follow git
# methodology by chance."
#
# Since push CI was removed (2026-08-03) the pre-push gate is the trunk's only
# automated protection, so shipping it uninstalled is indistinguishable from not
# having it. Every build.sh invocation now ensures it is wired.
#
# Silent when already correct; never fatal — a hook-install failure must not
# block a build, only report itself.
_ensure_git_hooks_installed() {
    [[ -d "$SCRIPT_DIR/.git" || -f "$SCRIPT_DIR/.git" ]] || return 0
    [[ -f "$SCRIPT_DIR/scripts/install-hooks.sh" ]] || return 0
    # Forge containers quarantine core.hooksPath deliberately; do not fight it.
    [[ "${TILLANDSIAS_HOST_KIND:-}" == "forge" ]] && return 0

    local hooks_dir out
    hooks_dir="$(git -C "$SCRIPT_DIR" rev-parse --absolute-git-dir 2>/dev/null)/hooks"
    if [[ -f "$hooks_dir/pre-push" ]] \
        && grep -qF "tillandsias-pre-push-v3" "$hooks_dir/pre-push" 2>/dev/null; then
        return 0
    fi
    if out="$(bash "$SCRIPT_DIR/scripts/install-hooks.sh" 2>&1)"; then
        _info "Git hooks installed (pre-push gate is now active)"
    else
        _warn "Git hook install did not complete; pushes are UNGATED until it does"
        _warn "  run: scripts/install-hooks.sh"
    fi
    return 0
}
_ensure_git_hooks_installed

_forge_check_only_without_host_podman_setup() {
    [[ "${TILLANDSIAS_HOST_KIND:-}" == "forge" ]] || return 1
    [[ "$FLAG_CHECK" == true ]] || return 1
    [[ "$FLAG_RELEASE" == false ]] || return 1
    [[ "$FLAG_TEST" == false ]] || return 1
    [[ "$FLAG_INSTALL" == false ]] || return 1
    [[ "$FLAG_INIT" == false ]] || return 1
    [[ "$FLAG_CI" == false ]] || return 1
    [[ "$FLAG_CI_FULL" == false ]] || return 1
    return 0
}

# 765-uti9 quick win (velocity audit F2): a check-only dispatch builds no
# containers and pulls nothing through the dev proxy, so host podman registry
# setup and the dev-proxy ensure (15x1s health-wait worst case) are pure
# preamble tax there — on ANY host kind, not only in-forge. Same flag predicate
# as above minus the host-kind gate; any other flag reinstates the full
# preamble. Worst case: a --check with a changed lockfile loses proxy caching
# for one cargo fetch — slower, never wrong.
_check_only_dispatch() {
    [[ "$FLAG_CHECK" == true ]] || return 1
    [[ "$FLAG_RELEASE" == false ]] || return 1
    [[ "$FLAG_TEST" == false ]] || return 1
    [[ "$FLAG_INSTALL" == false ]] || return 1
    [[ "$FLAG_INIT" == false ]] || return 1
    [[ "$FLAG_CI" == false ]] || return 1
    [[ "$FLAG_CI_FULL" == false ]] || return 1
    return 0
}

# ---------------------------------------------------------------------------
# Transparent HTTPS caching setup (dev proxy)
# ---------------------------------------------------------------------------
# @trace spec:dev-build, spec:transparent-https-caching
PODMAN_CTL="$SCRIPT_DIR/scripts/tillandsias-podman"
ensure_dev_cache() {
    # Skip if explicitly disabled
    [[ "${TILLANDSIAS_NO_PROXY:-}" == "1" ]] && return 0

    # Ensure CA cert exists
    local ca_cert="$CACHE_DIR/ca-cert.pem"
    local ca_key="$CACHE_DIR/ca-key.pem"
    if [[ ! -f "$ca_cert" || ! -f "$ca_key" ]]; then
        mkdir -p "$CACHE_DIR"
        local ca_lock="$CACHE_DIR/ca-generation.lock"
        local lock_acquired=false
        for _ in {1..50}; do
            if mkdir "$ca_lock" 2>/dev/null; then
                lock_acquired=true
                break
            fi
            sleep 0.1
        done
        if [[ "$lock_acquired" != true ]]; then
            _warn "Timed out waiting for dev proxy CA generation lock"
            return 0
        fi
        trap 'rmdir "$ca_lock" 2>/dev/null || true' RETURN
        if [[ ! -f "$ca_cert" || ! -f "$ca_key" ]]; then
            local tmp_cert tmp_key
            tmp_cert="$(mktemp "$CACHE_DIR/ca-cert.XXXXXX")"
            tmp_key="$(mktemp "$CACHE_DIR/ca-key.XXXXXX")"
            if openssl req -x509 -newkey rsa:2048 -keyout "$tmp_key" -out "$tmp_cert" \
                -days 3650 -nodes -subj "/C=US/ST=Privacy/L=Local/O=Tillandsias/CN=Tillandsias CA" 2>/dev/null; then
                chmod 600 "$tmp_key" 2>/dev/null || true
                chmod 644 "$tmp_cert" 2>/dev/null || true
                mv -f "$tmp_key" "$ca_key"
                mv -f "$tmp_cert" "$ca_cert"
            else
                rm -f "$tmp_cert" "$tmp_key"
                _warn "Failed to generate CA cert for dev proxy"
                # 2228-vt2z: release the lock and CLEAR the RETURN trap before
                # this early return. Left set, the trap outlives the function
                # and fires again at the next top-level sourced file, where
                # ca_lock is gone: `unbound variable` under set -u.
                rmdir "$ca_lock" 2>/dev/null || true
                trap - RETURN
                return 0
            fi
        fi
        rmdir "$ca_lock" 2>/dev/null || true
        trap - RETURN
    fi

    # Ensure dev proxy cache dir exists
    mkdir -p "$CACHE_DIR/dev-proxy-cache"

    # Use standard squid image for dev proxy (not tillandsias-proxy, which may be under build)
    # @trace spec:proxy-container, spec:default-image
    local proxy_image="docker.io/library/squid:6.1"

    _step "Using standard squid image for dev caching: $proxy_image"

    # Start dev proxy if not already running
    if ! "$PODMAN_CTL" container inspect tillandsias-dev-proxy &>/dev/null 2>&1; then
        _step "Starting dev proxy container..."

        # Start proxy with all interface binding so containers can reach it
        if ! "$PODMAN_CTL" container run \
            --detach \
            --rm \
            --name tillandsias-dev-proxy \
            --publish "3129:3129" \
            --userns=keep-id \
            --volume "$CACHE_DIR/dev-proxy-cache:/var/spool/squid:rw,Z" \
            --volume "$ca_cert:/etc/squid/certs/intermediate.crt:ro,Z" \
            --volume "$ca_key:/etc/squid/certs/intermediate.key:ro,Z" \
            "$proxy_image" >/dev/null 2>&1; then
            _info "Dev proxy unavailable (container builds will be uncached — normal in CI/VMs)"
            return 0
        fi

        # Wait for proxy to be healthy (listening on 3129)
        local max_retries=15
        local retry=0
        while [[ $retry -lt $max_retries ]]; do
            if nc -z 127.0.0.1 3129 &>/dev/null 2>&1; then
                _info "Dev proxy healthy on :3129"
                break
            fi
            retry=$((retry + 1))
            if [[ $retry -eq $max_retries ]]; then
                _error "Proxy health check failed after $max_retries seconds"
                "$PODMAN_CTL" container logs tillandsias-dev-proxy 20 2>&1 | tail -20
                "$PODMAN_CTL" container rm tillandsias-dev-proxy 2>/dev/null || true
                return 0
            fi
            sleep 1
        done
    fi

    # Export proxy env vars for host-side build tooling
    export HTTP_PROXY="http://127.0.0.1:3129"
    export HTTPS_PROXY="http://127.0.0.1:3129"
    export http_proxy="http://127.0.0.1:3129"
    export https_proxy="http://127.0.0.1:3129"
    export CARGO_HTTP_PROXY="http://127.0.0.1:3129"
    export CARGO_HTTP_CAINFO="$ca_cert"

    _info "Dev proxy active: $HTTP_PROXY"
}

# Setup podman registries configuration ONLY for dev builds, not portable installs
# Portable binaries must not depend on host configuration (@trace spec:linux-native-portable-executable)
# @trace spec:podman-registries-config
if _forge_check_only_without_host_podman_setup; then
    _info "Skipping host Podman registry setup for forge check-only build"
elif _check_only_dispatch; then
    _info "Skipping host Podman registry setup for check-only dispatch (765-uti9)"
elif [[ "$FLAG_INSTALL" != true ]]; then
    "$SCRIPT_DIR/scripts/setup-podman-registries.sh" || {
        _warn "Failed to setup podman registries (non-fatal, build may continue)"
    }
else
    _info "Skipping registries config for portable install (binary is self-contained)"
fi

# Dev cache (squid proxy) is optional and skipped for portable installs
# @trace spec:dev-build
if _forge_check_only_without_host_podman_setup; then
    _info "Skipping host dev cache setup for forge check-only build"
elif _check_only_dispatch; then
    _info "Skipping host dev cache setup for check-only dispatch (765-uti9)"
elif [[ "$FLAG_INSTALL" != true ]]; then
    ensure_dev_cache
else
    _info "Skipping dev cache for portable install"
fi

# ---------------------------------------------------------------------------
# Shared build helpers
# ---------------------------------------------------------------------------
# These live ABOVE the standalone dispatches below on purpose: a function
# definition only takes effect once the interpreter reaches it, so a helper
# defined after a dispatch that calls it is plain "command not found" at run
# time. That is exactly how `./build.sh --observatorium` used to die
# (_require_host_build_tools was defined ~45 lines below its only caller).

# spec:dev-build "Build churn directories opt out of copy-on-write on btrfs".
# Idempotent and best-effort: `chattr +C` affects only files created after it
# is set, so this is safe on a live tree and needs no wipe; on non-btrfs the
# chattr simply fails and we stay silent. The churn these trees hold is
# rebuildable, and CoW+zstd+checksum amplification on it is what saturated
# macuahuitl's NVMe during parallel builds (2026-08-30, io full 21.6% PSI).
_ensure_nodatacow_churn_dirs() {
    local d
    for d in "$SCRIPT_DIR/target" "$HOME/.local/share/containers/storage/overlay"; do
        [[ -d "$d" ]] || continue
        [[ "$(lsattr -d "$d" 2>/dev/null | awk '{print $1}')" == *C* ]] && continue
        chattr +C "$d" 2>/dev/null || true
    done
}

_require_host_build_tools() {
    _ensure_nodatacow_churn_dirs
    local missing=()
    local tool
    for tool in cargo rustc rustfmt clippy-driver gcc pkg-config; do
        if ! command -v "$tool" >/dev/null 2>&1; then
            missing+=("$tool")
        fi
    done
    if [[ "$FLAG_INSTALL" == true ]] && ! command -v file >/dev/null 2>&1; then
        missing+=(file)
    fi
    if [[ "${#missing[@]}" -gt 0 ]]; then
        _error "Missing host build tools: ${missing[*]}"
        # Remediation must name THIS host's package path (order 851-gpb5): the
        # Fedora line on a Mac strands the operator at the first --check.
        if [[ "$(uname -s)" == "Darwin" ]]; then
            _error "macOS: install the Xcode Command Line Tools for gcc (xcode-select --install),"
            _error "pkg-config via Homebrew (brew install pkg-config), and the Rust tools via"
            _error "rustup (https://rustup.rs; rustup component add rustfmt clippy). Then rerun."
        else
            _error "Install the Fedora build dependencies, then rerun this command."
        fi
        exit 1
    fi

    if [[ "$FLAG_INSTALL" == true ]]; then
        if ! command -v rustup >/dev/null 2>&1; then
            _error "Portable installs require a rustup-managed toolchain with the musl target."
            _error "Install rustup, initialize it, then add x86_64-unknown-linux-musl."
            exit 1
        fi
        # PIPESTATUS[1] (grep's verdict), not the pipeline's: with pipefail, a
        # SIGPIPE'd rustup would red this guard even when grep matched (795-imz3).
        _musl_target_rc=0
        rustup target list --installed | grep -qx 'x86_64-unknown-linux-musl' || _musl_target_rc="${PIPESTATUS[1]}"
        if [[ "$_musl_target_rc" -ne 0 ]]; then
            _error "Missing Rust target: x86_64-unknown-linux-musl"
            _error "Run: rustup target add x86_64-unknown-linux-musl"
            exit 1
        fi
    fi
}

# Trace coverage. Until 2026-08-09 this was clickable-trace-index REGENERATION:
# build.sh rewrote 171 tracked TRACES.md files on every build-producing dispatch,
# and the ordering rule below existed entirely to stop that write from landing
# between a gate that passed clean and the forge's dirty-start guard.
#
# The write is gone, so the hazard is gone with it. scripts/lua/trace-coverage.lua
# only reads: it computes the trace_coverage_summary the evidence bundle has
# always required and enforces the ghost-trace ratchet. Order 495's constraint is
# satisfied vacuously now — a function that cannot dirty the worktree cannot hand
# dirt to the forge gate — but the call site is kept in the same place so the
# ordering property stays true by construction rather than by luck.
#
# TILLANDSIAS_SKIP_TRACE_INDEX=1 still suppresses it, kept under its old name so
# existing callers (post-build and runtime litmus phases, which can launch a real
# forge) keep working unchanged.
# Local build counter. methodology/versioning.yaml declares this and has since
# the scheme was designed:
#
#   Build:
#     meaning: "Local monotonic build counter — increments on every local build"
#     monotonic: "Globally monotonic across all machines and branches"
#     increment_rule: "Automatic on every local build (./build.sh), manual bump at merge"
#
# It was never automatic. scripts/bump-version.sh --bump-build existed,
# scripts/verify-version-monotonic.sh existed, and build.sh called NEITHER — so
# VERSION sat at 0.4.260728.1 through days of local builds while the published
# tag moved to v0.4.260728.2, and the version-monotonicity gate was red the whole
# time. The gate was not miscategorised; it was correctly reporting a real,
# ongoing defect that nothing else surfaced.
#
# Bumped from the same dispatch set as the trace indexes — the build-PRODUCING
# ones. `--check` and `--test` produce no artifact, so they are not builds and
# must not move the counter (that distinction is already load-bearing for the
# trace indexes; reuse it rather than invent a second rule).
#
# The bump is fail-soft on the script's own errors but LOUD: it dirties a tracked
# file, and an agent that does not know that ships an unbumped VERSION.
_BUILD_VERSION_BUMPED=false
_bump_build_version() {
    [[ "$_BUILD_VERSION_BUMPED" == false ]] || return 0
    _BUILD_VERSION_BUMPED=true
    if [[ "${TILLANDSIAS_SKIP_VERSION_BUMP:-0}" == "1" ]]; then
        _info "Skipping build-counter bump (TILLANDSIAS_SKIP_VERSION_BUMP=1)"
        return 0
    fi
    local before after
    before="$(tr -d '[:space:]' < "$SCRIPT_DIR/VERSION" 2>/dev/null || echo unknown)"
    if ! "$SCRIPT_DIR/scripts/bump-version.sh" --bump-build; then
        _warn "Build-counter bump FAILED. VERSION is unchanged at ${before}; methodology/versioning.yaml requires it to increment on every local build. Run scripts/bump-version.sh --bump-build by hand and read its errors."
        return 0
    fi
    after="$(tr -d '[:space:]' < "$SCRIPT_DIR/VERSION" 2>/dev/null || echo unknown)"
    if [[ "$before" != "$after" ]]; then
        # NEVER INSTRUCT AN ACTION THE PRE-PUSH GUARD WILL REFUSE (order 643-64bx,
        # partial reduction — windows host 2026-08-10).
        #
        # This used to say, unconditionally, "Commit them with your change".
        # On any branch except main that is advice toward a wall: the pre-push
        # VERSION guard refuses a push whose commits change VERSION unless the
        # result equals main's (a sync-forward catch-up) or the branch is the
        # release bump branch. Following the advice therefore ends at one of
        #   * `git push --no-verify`, which disables the ONLY remaining gate
        #     (push CI was removed, 599-w5jd) in order to push the very file that
        #     gate protects — the worst available exit; or
        #   * a local-only commit, which the meta-orchestration exit contract
        #     forbids outright.
        #
        # The deadlock itself was closed later (2026-09-28): the operator ruled
        # the counter a tracked monotonic counter (2026-09-17), and the guard's
        # exception 5 accepts a strictly-greater bump committed alone, so
        # `./build.sh --install` then a bump-only commit pushes normally.
        local branch main_version
        branch="$(git -C "$SCRIPT_DIR" symbolic-ref --short HEAD 2>/dev/null || echo "")"
        main_version="$(git -C "$SCRIPT_DIR" show origin/main:VERSION 2>/dev/null \
            || git -C "$SCRIPT_DIR" show main:VERSION 2>/dev/null || echo "")"
        main_version="$(printf '%s' "$main_version" | tr -d '[:space:]')"

        _warn "VERSION bumped ${before} -> ${after} (local build counter). This dirties tracked files."
        if [[ -z "$branch" || "$branch" == "main" ]]; then
            _warn "  Commit them with your change: git add VERSION Cargo.toml crates/*/Cargo.toml"
            _warn "  Verify monotonicity before pushing: scripts/verify-version-monotonic.sh"
        elif [[ -n "$main_version" && "$after" == "$main_version" ]]; then
            # Sync-forward: the bump landed exactly on main's VERSION, which the
            # guard permits as a catch-up rather than a divergent bump.
            _warn "  This matches origin/main (${main_version}) — a sync-forward, which the pre-push guard allows."
            _warn "  Commit them with your change: git add VERSION Cargo.toml crates/*/Cargo.toml"
        else
            # ORDER 643-64bx, closed by the operator's 2026-09-17 ruling: the
            # build counter is a monotonic YEAR_FROM_EPOCH.MONTH.DAY.BUILD
            # counter that travels on any branch. The pre-push guard accepts a
            # well-formed, strictly-greater bump committed ALONE (exception 5),
            # so the advice is to commit it by itself, never swept into work
            # (702-eusw), and never to revert it.
            _warn "  Commit the bump ALONE (the pre-push guard accepts a strictly-greater bump that touches only these files):"
            _warn "    git commit -m 'build: VERSION ${after}' -- VERSION Cargo.toml Cargo.lock crates/*/Cargo.toml"
            _warn "  Never sweep it into another commit (702-eusw refuses that), and do NOT reach for"
            _warn "  'git push --no-verify' — it disables the only remaining gate (643-64bx)."
        fi
    fi
}

_TRACE_INDEXES_REGENERATED=false
# Trace coverage + ghost-trace ratchet. Replaces the 171 committed TRACES.md
# rendering files that scripts/generate-traces.sh used to emit and that this
# function used to regenerate on every build (operator directive 2026-08-09).
#
# The rendering was pure cost. It was ~4000 lines of generated markdown, tracked
# in git, rewritten on every build, and its only real consumers were a
# dead-trace detector exercised solely by its own tests, a handful of litmus
# greps, and the on-hold Observatorium. It dirtied worktrees, tripped
# litmus:local-ci-self-clean-evidence, and forced agents into extra commits
# whose whole content was regenerated evidence — the exact velocity tax the
# comment this replaces spent 20 lines apologising for.
#
# Crucially it was NOT what carried the convergence guarantee. That is carried
# by the @trace annotations themselves (still in source, untouched), by
# validate_spec_existence, by litmus-to-spec binding, and by the CentiColon
# signature. And `trace_coverage_summary` — a REQUIRED evidence-bundle field in
# methodology/convergence.yaml and verification.yaml — was never produced by
# anything at all. scripts/lua/trace-coverage.lua now produces it, and enforces the
# ghost ratchet, so this change closes an open obligation rather than dropping
# one. Nothing writes to the worktree here: the summary is computed on demand.
_check_trace_coverage() {
    [[ "$_TRACE_INDEXES_REGENERATED" == false ]] || return 0
    _TRACE_INDEXES_REGENERATED=true
    if [[ "${TILLANDSIAS_SKIP_TRACE_INDEX:-0}" == "1" ]]; then
        _info "Skipping trace coverage check (TILLANDSIAS_SKIP_TRACE_INDEX=1)"
        return 0
    fi
    _step "Computing trace coverage + ghost-trace ratchet..."
    # 2624-tclu: scripts/lua/trace-coverage.lua replaced scripts/trace-coverage.sh. The path
    # is passed through a variable ON PURPOSE: a literal `_run_lua_decider "scripts/lua/…"`
    # line enrols the script in the preflight door's roster, and the door already asks this
    # ratchet through check-ghost-traces.lua (1842-2q4g); one door check is enough.
    local _tc_lua="scripts/lua/trace-coverage.lua"
    local summary
    summary="$(_run_lua_decider "$_tc_lua" 2>/dev/null)"
    summary="${summary%%$'\n'*}"   # the summary line; the verdict line follows it
    if [[ -n "$summary" ]]; then
        _info "$summary"
    fi

    # The ratchet fails in BOTH directions: a new ghost, or a baseline entry
    # that is no longer a ghost and must be pruned. The baseline may only
    # shrink, which is what makes this monotonic instead of a mute button.
    local gate_out
    if ! gate_out="$(_run_lua_decider "$_tc_lua" --gate 2>&1)"; then
        _error "Ghost-trace ratchet FAILED"
        printf '%s\n' "$gate_out" >&2
        return 1
    fi
    _info "${gate_out}"
    return 0
}

# ---------------------------------------------------------------------------
# Router sidecar staging (order 710-w9kc). The tillandsias-headless build.rs
# include_bytes!()s images/router/tillandsias-router-sidecar as a REQUIRED
# runtime asset, and the router Containerfile COPYs it into the image. It is a
# BUILD ARTIFACT and is gitignored — NEVER committed to the repo. Stage a
# freshly-compiled sidecar before any cargo invocation so cargo build/check/test
# finds it. build-sidecar.sh is a cheap no-op when already up to date, and a
# build-number bump (VERSION touch) forces a fresh, version-matched recompile.
# ---------------------------------------------------------------------------
_stage_router_sidecar() {
    [[ -f "$SCRIPT_DIR/scripts/build-sidecar.sh" ]] || return 0
    _step "Staging router sidecar (build artifact — not committed)..."
    # 1750-a4re: the forge's Bash policy decider is staged here too. A lane
    # that produces an installable binary or an image (--install, --release,
    # --ci-full) needs it, and a failure to build it stops the lane; a
    # compile-only lane gets a named skip (skip:forge-plan-bin:…) instead, so a
    # `--check` in a fresh tree without a musl toolchain still compiles.
    local optional=1
    if [[ "${FLAG_INSTALL:-false}" == true || "${FLAG_RELEASE:-false}" == true \
          || "${FLAG_CI_FULL:-false}" == true ]]; then
        optional=0
    fi
    # 2690-3msj: the opt-out is refused outright in a release or --ci-full lane,
    # whose artifacts and images must carry the decider.
    if [[ "${TILLANDSIAS_FORGE_PLAN_OPTIONAL:-0}" == 1 ]] \
        && [[ "${FLAG_RELEASE:-false}" == true || "${FLAG_CI_FULL:-false}" == true \
              || "${TILLANDSIAS_RELEASE_BUILD:-}" == 1 ]]; then
        echo "refused:forge-image:plan-optional-in-release — TILLANDSIAS_FORGE_PLAN_OPTIONAL=1 is not honoured under --release, --ci-full or TILLANDSIAS_RELEASE_BUILD=1 (2690-3msj)" >&2
        _afford "release and --ci-full artifacts and images must carry the bash-policy decider; the opt-out would ship a forge that refuses every Claude Bash command" \
            "unset TILLANDSIAS_FORGE_PLAN_OPTIONAL; the lane stages images/default/policy-bin/tillandsias-plan itself"
        exit 6
    fi
    TILLANDSIAS_FORGE_PLAN_OPTIONAL="$optional" bash "$SCRIPT_DIR/scripts/build-sidecar.sh"
    # 2690-3msj: crates/tillandsias-embed/build.rs refuses a linux build with no
    # staged decider unless the opt-out is set, so a compile-only lane that
    # could not stage it carries the opt-out into cargo (build.rs warns).
    if [[ "$optional" == 1 ]]; then
        export TILLANDSIAS_FORGE_PLAN_OPTIONAL=1
    else
        export TILLANDSIAS_FORGE_PLAN_OPTIONAL=0
    fi
}

# Stage before every dispatch that compiles Rust. Pure teardown flags
# (--remove/--wipe/--clean-alone/--init) never invoke cargo, so they skip it and
# stay usable without a rustup/musl toolchain.
_stage_router_sidecar_if_compiling() {
    local f
    for f in FLAG_INSTALL FLAG_CI FLAG_CI_FULL FLAG_RELEASE FLAG_CHECK FLAG_TEST FLAG_OBSERVATORIUM; do
        if [[ "${!f:-false}" == true ]]; then _stage_router_sidecar; return; fi
    done
    if [[ "$FLAG_REMOVE" != true && "$FLAG_WIPE" != true \
       && "$FLAG_CLEAN" != true && "$FLAG_INIT" != true ]]; then
        _stage_router_sidecar   # bare debug build (no standalone flag)
    fi
}
_stage_router_sidecar_if_compiling

# ---------------------------------------------------------------------------
# Standalone operations
# ---------------------------------------------------------------------------

if [[ "$FLAG_INIT" == true ]]; then
    # 723-whrx: build the binary BEFORE the podman gate and the VERSION bump.
    #
    # This block used to execute target/debug/tillandsias without ever building
    # it, so from a clean tree --init failed on ANY platform — but only AFTER
    # require_podman had run and _bump_build_version had dirtied VERSION, and
    # build.sh then tells the operator not to commit that dirt. The failure was
    # therefore both avoidable and expensive: a missing artifact reported as a
    # podman problem or a bare "no such file", with a dirty tree left behind.
    #
    # Ordering is the property being fixed, not the message. Everything that
    # mutates state or gates on external services now happens only once the
    # thing we are about to run is known to exist.
    if [[ ! -x "${CARGO_TARGET_DIR:-$SCRIPT_DIR/target}/debug/tillandsias" ]]; then
        _step "target/debug/tillandsias is absent — building it first (723-whrx)..."
        if ! cargo build -p tillandsias-headless 2>&1; then
            _error "--init needs target/debug/tillandsias and the build failed."
            _error "Nothing was changed: no VERSION bump, no podman calls."
            exit 1
        fi
    fi
    if [[ ! -x "${CARGO_TARGET_DIR:-$SCRIPT_DIR/target}/debug/tillandsias" ]]; then
        # Built without error yet still absent: refuse rather than fall through
        # to a confusing exec failure three steps later.
        _error "--init: target/debug/tillandsias is still absent after a successful build."
        _error "Nothing was changed: no VERSION bump, no podman calls."
        exit 1
    fi

    # The only build.sh flag with a genuine, unconditional Podman need
    # (it builds every container image). Fail fast with a clear message
    # here rather than a possibly-confusing downstream Rust error.
    require_podman || exit 1
    _bump_build_version
    _check_trace_coverage
    _step "Running tillandsias --init (builds all images with versioned tags)..."
    # Runs on the host where podman works.
    "${CARGO_TARGET_DIR:-$SCRIPT_DIR/target}/debug/tillandsias" --init 2>&1
    # Also prune old images
    _step "Pruning old images..."
    "$PODMAN_CTL" image prune -f 2>/dev/null || true
    exit 0
fi

if [[ "${FLAG_OBSERVATORIUM:-false}" == true ]]; then
    _bump_build_version
    _check_trace_coverage
    _step "Building workspace (debug)..."
    _require_host_build_tools
    (cd "$SCRIPT_DIR" && cargo build --workspace)
    _step "Running tillandsias --observatorium ${OBSERVATORIUM_PROJECT}..."
    "${CARGO_TARGET_DIR:-$SCRIPT_DIR/target}/debug/tillandsias" --observatorium "$OBSERVATORIUM_PROJECT"
    exit 0
fi

if [[ "$FLAG_REMOVE" == true ]]; then
    # Remove binary symlink
    rm -f "$INSTALL_BIN"
    _info "Removed $INSTALL_BIN"
    # If --remove is the only flag, exit
    if [[ "$FLAG_RELEASE$FLAG_TEST$FLAG_CHECK$FLAG_CLEAN$FLAG_INSTALL$FLAG_WIPE$FLAG_CI$FLAG_CI_FULL" == "falsefalsefalsefalsefalsefalsefalsefalse" ]]; then
        exit 0
    fi
fi

# Wipe cache and target directories
if [[ "$FLAG_WIPE" == true ]]; then
    _step "Wiping build artifacts and caches..."
    rm -rf \
        "$SCRIPT_DIR/target" \
        "$SCRIPT_DIR/target-musl" \
        "$SCRIPT_DIR/.nix-output" \
        "$CACHE_DIR" \
        "$ACTUAL_HOME/.cache/tillandsias/build-hashes" \
        "$ACTUAL_HOME/.cache/tillandsias/packages" \
        /tmp/tillandsias-* \
        2>/dev/null || true
    _info "Wipe complete"
    # If --wipe is the only flag, exit
    if [[ "$FLAG_RELEASE$FLAG_TEST$FLAG_CHECK$FLAG_CLEAN$FLAG_INSTALL$FLAG_CI$FLAG_CI_FULL$FLAG_REMOVE" == "falsefalsefalsefalsefalsefalsefalsefalse" ]]; then
        exit 0
    fi
fi

# Clean before building
if [[ "$FLAG_CLEAN" == true ]]; then
    _step "Cleaning build artifacts..."
    rm -rf "$SCRIPT_DIR/target" "$SCRIPT_DIR/target-musl" "$SCRIPT_DIR/.nix-output"
    _info "Build artifacts cleaned"
fi

# ---------------------------------------------------------------------------
# Host build execution
# ---------------------------------------------------------------------------

# Order 785-ibu9: `_run` is the seam where a step's REAL work happens, so it is
# where the step's own cost can be measured without annotating ~40 call sites
# (765-dfry's zero-per-site-edit property is the reason its telemetry exists at
# all, and a fix that required per-step edits would rot). Accumulates rather
# than assigns: a phase may run several commands, and their sum is the phase's
# work. `|| _rc=$?` keeps the command "tested" so errexit does not abort before
# the accounting, and the original status is then returned unchanged — the
# 682-emvg contract (never alter exit codes or output) is preserved by
# construction, and a broken clock can only mis-add, never fail the step.
_run() {
    _require_host_build_tools
    local _run_t0 _run_rc=0 _run_dt _run_a
    _RED_SCRIPT=""
    _run_t0="$(_now_ms)"
    (cd "$SCRIPT_DIR" && "$@") || _run_rc=$?
    if [ "$_run_rc" -eq 1 ]; then
        for _run_a in "$@"; do
            case "$_run_a" in "$SCRIPT_DIR"/scripts/*.sh|"$SCRIPT_DIR"/scripts/*.lua) _RED_SCRIPT="${_run_a#"$SCRIPT_DIR"/}"; break ;; esac
        done
    fi
    # ORDER 1176-fn2p — A CHILD THAT DIED ON A SIGNAL IS ASKED ABOUT, ONCE.
    #
    # 128+N is a signal death, and 137 (SIGKILL) is what the OOM killer leaves.
    # The victim writes nothing, so without this the phase simply stops and the
    # reader is left with a truncated log. Consulting the kernel here costs
    # nothing on the normal path: this branch is unreachable unless a child has
    # already died on a signal.
    #
    # IT CANNOT LAUNDER AN ORDINARY FAILURE (1176-fn2p's second negative
    # control): a clippy error exits 101 and never reaches this branch, and even
    # here the verdict comes from the kernel's own record, not from the rc.
    if [ "$_run_rc" -ge 128 ]; then
        local _oom_out _oom_rc _oom_bin
        # PORTED to Lua (1526-gv3t): scripts/lua/check-oom-postmortem.lua, run
        # through the one runner; no runner is a could-not-run (the `*` case
        # below), never a silent pass.
        _oom_bin="$(cd "$SCRIPT_DIR" && . scripts/plan-binary-probe.sh 2>/dev/null && resolve_plan_binary 2>/dev/null)" || _oom_bin=""
        case "$_oom_bin" in ./*) _oom_bin="$SCRIPT_DIR/${_oom_bin#./}" ;; esac
        if [ -n "$_oom_bin" ] && grep -qx script <<<"$("$_oom_bin" capabilities 2>/dev/null)"; then
            _oom_out="$("$_oom_bin" script run "$SCRIPT_DIR/scripts/lua/check-oom-postmortem.lua" -- --since -30min 2>&1)"; _oom_rc=$?
        else
            _oom_out="could-not-run:oom-postmortem:no-script-runner — no tillandsias-plan with \`script run\` resolves; rebuild it (cargo build --release -p tillandsias-plan)"
            _oom_rc=3
        fi
        case "$_oom_rc" in
            1) _afford "the kernel killed a gate child for memory (the OOM record below names it), so the gate proved nothing about the tree" \
                   "free memory (stop other gates, builds or containers on this host) and re-run the gate; the tree itself needs no change"
               _error "refused:gate:oom-killed — a child died on signal $(( _run_rc - 128 )) and the kernel records an OOM kill (1176-fn2p)"
               printf '%s\n' "$_oom_out" >&2 ;;
            0) _warn "a child died on signal $(( _run_rc - 128 )) and the kernel records NO OOM kill — this is not a memory kill (1176-fn2p)" ;;
            *) _warn "a child died on signal $(( _run_rc - 128 )); the OOM record could not be read, so the cause is UNDETERMINED, not cleared (1176-fn2p)"
               printf '%s\n' "$_oom_out" >&2 ;;
        esac
    fi
    _run_dt=$(( $(_now_ms) - _run_t0 ))
    [[ "$_run_dt" -ge 0 ]] || _run_dt=0
    _PHASE_WORK_MS=$(( _PHASE_WORK_MS + _run_dt ))
    _PHASE_RAN_WORK=1
    return "$_run_rc"
}

# ORDER 1765-q7rg — one execution of the step the loop below has sourced, into
# _step_out / _step_rc. A function so a host-state step can run it twice.
_gs_exec_step() {
    _step_rc=0
    _step_out="$(mktemp "${TMPDIR:-/tmp}/gate-step.XXXXXX")"
    # 1924-dcoy: `cmd > >(tee)` leaves bash's process-substitution fd (63)
    # open in cmd, so EVERY background job a step starts held the pipe, even
    # one redirected to /dev/null. Open the tee on its own fd, hand the step
    # only its stdout and stderr, and close that fd in the step. fd 8, not
    # {var}: darwin's /bin/bash 3.2 has no named-fd allocation.
    local _gs_tee
    exec 8> >(tee "$_step_out")
    _gs_tee=$!
    # 2059-s42d: point stdout/stderr at the tee with `exec`, never as a
    # redirection on the `_run` call. bash 3.2 (darwin's /bin/bash) applies a
    # function call's `8>&-` by SAVING fd 8 to a high fd (12) without
    # close-on-exec, so every child, even a job redirected to /dev/null, still
    # held the step's pipe and the gate refused it. `exec` saves nothing.
    # fds 9/6 keep the gate's own stdout/stderr to restore after.
    exec 9>&1 6>&2 1>&8 2>&1 8>&-
    if [ -n "$STEP_LUA" ]; then
        # 1600-nn5b: handed the runner that runs it, the _run_lua_decider and
        # preflight-door contract (1570-mxcg), so a fixture that must ask the
        # plan binary finds one in the land queue's clean env too.
        _run env "TILLANDSIAS_SCRIPT_RUNNER_BIN=$_gs_plan" "$_gs_plan" script run "$_gs_root/$STEP_LUA" || _step_rc=$?
    else
        _run bash "$_gs_root/$STEP_SCRIPT" || _step_rc=$?
    fi
    exec 1>&9 2>&6 9>&- 6>&-
    _gs_await_step_pipe "$_gs_tee"
}

# ORDER 1924-dcoy — THE STEP'S PIPE CLOSES WHEN THE STEP DOES. tee ends at EOF,
# and EOF comes only when every writer is gone: a background job the fixture
# left on its stdout (a `sleep 60 &` decoy, or the sleep under a killed flock)
# kept the gate waiting ~248 s per run for steps that work ~11 s. Wait at most
# _GS_PIPE_GRACE_DS tenths of a second, then refuse the step, naming the
# holders where /proc can, and stop waiting. The fix is in the fixture:
# `</dev/null >/dev/null 2>&1` on the job and a kill in its EXIT trap.
_GS_PIPE_GRACE_DS="${TILLANDSIAS_GATE_PIPE_GRACE_DS:-20}"
_gs_await_step_pipe() {
    local _tee="$1" _i=0 _pipe _holders="" _seen=" " _fd _p
    while kill -0 "$_tee" 2>/dev/null && [ "$_i" -lt "$_GS_PIPE_GRACE_DS" ]; do
        sleep 0.1; _i=$((_i + 1))
    done
    if ! kill -0 "$_tee" 2>/dev/null; then
        wait "$_tee" 2>/dev/null || true
        return 0
    fi
    _pipe="$(readlink "/proc/$_tee/fd/0" 2>/dev/null || true)"
    if [ -n "$_pipe" ]; then
        for _fd in /proc/[0-9]*/fd/*; do
            [ "$(readlink "$_fd" 2>/dev/null)" = "$_pipe" ] || continue
            _p="${_fd#/proc/}"; _p="${_p%%/*}"
            [ "$_p" = "$_tee" ] && continue
            case "$_seen" in *" $_p "*) continue ;; esac
            _seen="$_seen$_p "
            _holders="${_holders:+$_holders }$_p($(tr '\0' ' ' < "/proc/$_p/cmdline" 2>/dev/null | cut -c1-60))"
        done
    elif command -v lsof >/dev/null 2>&1; then
        # 2059-s42d: no /proc (darwin). lsof names tee's read end by the
        # address of its peer (`n->0x…`); every writer holds an fd whose
        # device IS that address. Only this user's processes can hold it.
        _pipe="$(lsof -nP -a -p "$_tee" -d 0 -F n 2>/dev/null | sed -n 's/^n->//p' | head -n 1)"
        if [ -n "$_pipe" ]; then
            for _p in $(lsof -nP -u "$(id -u)" -F pd 2>/dev/null |
                awk -v want="d$_pipe" '/^p/ { p = substr($0, 2) } $0 == want { print p }' | sort -u); do
                [ "$_p" = "$_tee" ] && continue
                _holders="${_holders:+$_holders }$_p($(ps -o command= -p "$_p" 2>/dev/null | cut -c1-60))"
            done
        fi
    fi
    printf 'refused:gate-step:background-job-holds-pipe:%s holders=%s\n' \
        "${STEP_SCRIPT:-$STEP_LUA}" "${_holders:-unknown}" | tee -a "$_step_out" >&2
    _afford "a background job the step started still holds its stdout pipe, so the gate would wait for it to exit (1924-dcoy)" \
        "give the job </dev/null >/dev/null 2>&1 and kill it in the fixture's EXIT trap"
    [ "$_step_rc" -ne 0 ] || _step_rc=1
    kill "$_tee" 2>/dev/null || true
}

# _gs_declared_skip <output file> — ORDER 2343-3ch4: the step's verdict line when it is a
# skip, else nothing. The verdict is the last line at column 0 (why:/remedy: are indented
# under it); a skip: before it names one skipped arm of a run that went on. Read here, not
# by the plan binary: classify answers ok for exit 0, and an older resolved binary would too.
_gs_declared_skip() {
    awk '{ sub(/\r$/, "") } /^[^ \t]/ { l = $0 } END { if (l ~ /^(skip|SKIP):/) print substr(l, 1, 200) }' "$1" 2>/dev/null
}

# _gs_verdict_token <output file> <rc> — the step's verdict as one token for a
# flaky:/red-twice: line: its last RED verdict line's head, else rc=<n>. Never an
# ok: line: this is only asked of a step that failed (#1441 read `ok:,ok:`).
_gs_verdict_token() {
    local _v
    _v="$(grep -E '^(violation|refused|could-not-run|FAIL|fail)[: ]' "$1" 2>/dev/null | tail -n 1 | cut -d' ' -f1 | cut -c1-80)"
    printf '%s' "${_v:-rc=$2}" | tr ',' ';'
}

# ORDER 1384-bqhy — the gate-steps.d loop, as a function over a ROOT whose
# scripts/gate-steps.d it reads, so --check runs it over the checkout and the
# fixture over a scratch tree, through the SAME code. A step names STEP_SCRIPT
# (run with bash) or STEP_LUA (run with `tillandsias-plan script run`), never
# both; both are literals (1063-nraf).
# _gs_one <step file> — ONE gate step, the body the loop ran inline before order
# 2155-gpar: 0 = passed or could-not-run (named), 1 = refused. Reads _gs_root and
# _gs_plan from its caller (bash dynamic scope; a pool worker inherits them).
_gs_one() {
    local _step_file="$1"
    [ -e "$_step_file" ] || return 0
    STEP_DESC=""; STEP_SCRIPT=""; STEP_LUA=""; STEP_ERROR=""; STEP_OK=""
    STEP_SKIP_EXIT=""; STEP_SKIP_DESC=""; STEP_HOST_STATE=""; STEP_INPUTS=""
    # shellcheck disable=SC1090
    . "$_step_file"
    if [ -z "$STEP_DESC" ] || { [ -z "$STEP_SCRIPT" ] && [ -z "$STEP_LUA" ]; }; then
        _error "gate step ${_step_file##*/} declares no STEP_DESC, or neither STEP_SCRIPT nor STEP_LUA (1072-b7eq, 1384-bqhy)"
        return 1
    fi
    # ORDER 1384-bqhy: ONE RUNNER PER STEP. A step naming both would run one
    # and leave a reader of the .step guessing which.
    if [ -n "$STEP_SCRIPT" ] && [ -n "$STEP_LUA" ]; then
        _error "gate step ${_step_file##*/} names both STEP_SCRIPT and STEP_LUA — a step names exactly one (1384-bqhy)"
        return 1
    fi
    # ORDER 2630-n2mm: THE FIELD PICKS THE RUNNER, so a script under the wrong one
    # is refused here. bash given a .lua dies at "line 1: --: command not found".
    case "$STEP_SCRIPT" in *.lua)
        _error "gate step ${_step_file##*/} names $STEP_SCRIPT in STEP_SCRIPT, which runs it with bash — use STEP_LUA for a .lua (2630-n2mm)"
        return 1 ;;
    esac
    case "$STEP_LUA" in ''|*.lua) ;; *)
        _error "gate step ${_step_file##*/} names $STEP_LUA in STEP_LUA, which runs it as Lua — use STEP_SCRIPT for a shell script (2630-n2mm)"
        return 1 ;;
    esac
    _step_path="${STEP_SCRIPT:-$STEP_LUA}"
    if [ ! -f "$_gs_root/$_step_path" ]; then
        _error "gate step ${_step_file##*/} names $_step_path, which does not exist — a step that cannot run must refuse, not skip (1072-b7eq)"
        return 1
    fi
    if [ -n "$STEP_LUA" ] && [ -z "$_gs_plan" ]; then
        _error "gate step ${_step_file##*/} is a Lua step and no tillandsias-plan binary resolves to run it — refused, not skipped (1384-bqhy)"
        return 1
    fi
    _step "$STEP_DESC..."
    # ORDER 2118-tnut (operator 2026-11-20, P10 item a): a step may declare
    # STEP_INPUTS — the class selector's grammar (765-xpct): gate-stamp
    # classes and path:<glob> narrowings. When none of the changed paths
    # intersect them (and the selector's own fail-closed rules allow it:
    # recent FULL gate, readable class set, not on the keep-unconditional
    # list), the step is SKIPPED and says so on its own line. Only over the
    # real checkout: the fixture's scratch roots always run every step.
    # A step without STEP_INPUTS runs, as before.
    # IMPLICIT INPUTS, always added: the step's own .step file and script,
    # and what decides what runs (build.sh, the selector, the classifier).
    # A declaration cannot leave them out, so editing a step or the gate
    # always runs it.
    # 2155-gpar: in a pool or lane WORKER _class_skip_line's _CLASS_SKIPPED
    # increment is lost with the subshell, so the replay counts the
    # `skip:class-selector:gate-step:` lines instead (_gs_count_skips).
    if [ -n "$STEP_INPUTS" ] && [ "$_gs_root" = "$SCRIPT_DIR" ]; then
        _gs_id="gate-step:${_step_file##*/}"; _gs_id="${_gs_id%.step}"
        _gs_inputs="$STEP_INPUTS path:scripts/gate-steps.d/${_step_file##*/} path:$_step_path path:build.sh path:scripts/change-class.sh path:scripts/gate-stamp.sh"
        # ORDER 2178-luai: A STEP THAT RUNS ON THE PLAN BINARY ALSO READS WHAT THE
        # RUNTIME READS. lenovinha's atime traces (2026-11-22): every STEP_LUA step
        # read .tillandsias/command-policies.yaml, .tillandsias/branch-discipline.yaml
        # and .gitignore through proc.run's policy, and none declared them, so a
        # policy change could skip the very steps it changes. The runtime's own
        # source and the methodology file it consults are inputs the same way: a
        # Lua step judged by a changed runtime is a different check. Added for a
        # STEP_LUA step, and for a script step whose script names the plan binary.
        if [ -n "$STEP_LUA" ] || grep -qE 'tillandsias-plan|resolve_plan_binary|TILLANDSIAS_PLAN_BIN' "$_gs_root/$_step_path" 2>/dev/null; then
            _gs_inputs="$_gs_inputs path:.tillandsias/command-policies.yaml path:.tillandsias/branch-discipline.yaml path:.gitignore path:methodology/distributed-work.yaml path:VERSION path:flake.nix path:crates/tillandsias-plan/* path:crates/tillandsias-exec/* path:Cargo.lock"
        fi
        # shellcheck disable=SC2086 — the declared inputs are words by design.
        if _class_may_skip "$_gs_id" $_gs_inputs; then
            # shellcheck disable=SC2086
            _class_skip_line "$_gs_id" $_gs_inputs
            return 0
        fi
    fi
    # STEP_SKIP_EXIT (1087-h2z9 follow-up): a step may nominate ONE exit
    # code that means "this check could not run here", as distinct from
    # "this check ran and failed". Without it every non-zero exit printed
    # STEP_ERROR, so a host merely lacking the tool was told a cheatsheet
    # reference does not resolve — a content verdict about nothing that was
    # examined, and it refused the land. The sibling tier check already had
    # the right shape (it prints its own skip: line and exits 0); this
    # gives the DATA-wired steps the same vocabulary.
    #
    # NEGATIVE CONTROL, load-bearing: the skip path is reached only on an
    # EXACT match against the nominated code. Any other non-zero exit —
    # notably exit 1, the genuine content failure — still takes the
    # refusal branch below. A step that nominates nothing behaves exactly
    # as it did before.
    # ORDER 1204-3s2s — A STEP MUST NOT WRITE INTO THE SHARED METRICS PATH.
    #
    # A fixture that runs the litmus runner from a scratch dir is not in a
    # git checkout, so metrics_default_log correctly falls back to /tmp —
    # and the fallback uses the SAME BASENAME as production, so the records
    # land in /tmp/tillandsias-timing.jsonl carrying the real host name.
    # cycle-metrics.sh then sees two timing logs and refuses (1096-p3tn,
    # correctly: a runs= from either half is a partition presenting as a
    # total), the refusal emits nothing, every arm driving it observes
    # zeros, pre-build fails, ci-full never reaches post-build, and
    # check-release-tier-freshness.lua answers never:release-tier forever.
    # One missing env export makes the whole release tier unmeasurable on
    # the host that runs it.
    #
    # WHY THIS IS BEHAVIOURAL AND NOT A GREP. 1096-p3tn fixed this BY HAND
    # in eleven fixtures and wrote the convention in their comments; six of
    # sixteen did not have it and nothing enforced it, so the next fixture
    # reintroduced it the same day without any way to know. A static scan
    # for the export would be the ritual line the row's own negative control
    # forbids: a fixture that produces NO timing output should not have to
    # declare one. Observing the path is the check that distinguishes them,
    # and it costs nothing here because the steps already run.
    #
    # It also catches writers a name-based scan cannot see — a step that
    # reaches the runner indirectly, or code nobody has written yet.
    # ORDER 1916-tsel: the shared path is overridable ONLY so the
    # attribution fixture can drive two writers without touching the
    # host's real fallback log.
    _metrics_shared="${TILLANDSIAS_GATE_SHARED_TIMING_PATH:-/tmp/tillandsias-timing.jsonl}"
    _metrics_shared_before=""
    if [ -f "$_metrics_shared" ]; then
        _metrics_shared_before="$(wc -l < "$_metrics_shared" 2>/dev/null || echo 0)"
    fi
    # ORDER 1966-ubsw: the file that decides. Only this gate's tree falls
    # back into it (_gate_fallback_begin), so ANY new record is this step's.
    _metrics_private="${TILLANDSIAS_METRICS_FALLBACK_DIR:-}/tillandsias-timing.jsonl"
    _metrics_private_before=0
    if [ -n "${TILLANDSIAS_METRICS_FALLBACK_DIR:-}" ] && [ -f "$_metrics_private" ]; then
        _metrics_private_before="$(wc -l < "$_metrics_private" 2>/dev/null || echo 0)"
    fi

    # The output streams as before AND is kept, so a refusal can be named
    # by the one classifier the preflight door also reads (1384-bqhy).
    _gs_exec_step
    # ORDER 1765-q7rg — A HOST-STATE STEP GETS ONE RETRY, NEVER A SKIP.
    # A step that declares STEP_HOST_STATE (a keyring cold state, a lock
    # under load) can disagree with itself on a healthy tree. It runs once
    # more after a settle; a pass then is a pass. A retry that FAILS reproduced:
    # it is named red-twice:<step>:<first>,<second> and evicts like any red
    # (#1441: a deterministic red read as flaky was requeued, a gate each time).
    # Only a retry that could not run (exit 3, 2251-iyiu) gave no verdict, and is
    # named flaky:<step>:<first>,<second> so the land queue re-queues it once. A
    # step that declares nothing never retries, and the could-not-run code
    # is never retried either.
    if [ "$_step_rc" -ne 0 ] && [ -n "$STEP_HOST_STATE" ] \
       && { [ -z "$STEP_SKIP_EXIT" ] || [ "$_step_rc" -ne "$STEP_SKIP_EXIT" ]; }; then
        _gs_first_verdict="$(_gs_verdict_token "$_step_out" "$_step_rc")"
        rm -f "$_step_out"
        _info "retry:${_step_path##*/}:host-state=$STEP_HOST_STATE — first run red ($_gs_first_verdict); settling ${TILLANDSIAS_GATE_HOST_STATE_SETTLE_S:-10}s and running it once more"
        sleep "${TILLANDSIAS_GATE_HOST_STATE_SETTLE_S:-10}"
        _gs_exec_step
        case "$_step_rc" in
            0) ;;
            3) echo "flaky:${_step_path##*/}:${_gs_first_verdict},$(_gs_verdict_token "$_step_out" "$_step_rc")" ;;
            *) echo "red-twice:${_step_path##*/}:${_gs_first_verdict},$(_gs_verdict_token "$_step_out" "$_step_rc")" ;;
        esac
    fi

    # ORDER 1916-tsel — ATTRIBUTE BY RUN ID, NOT BY GROWTH. Growth alone
    # blamed this step for records a CONCURRENT gate on the same host
    # wrote (two land-queue evictions, 2026-10-29). Only new records
    # stamped with THIS gate's run id are this step's; another gate's are
    # ignored, and id-less ones are reported, not refused.
    #
    # ORDER 1966-ubsw: on the SHARED path an id-less record no longer
    # refuses. This gate's own fallback writes go to its private file
    # (checked below), so an id-less record here was written by something
    # outside the gate (#831, #840: two different steps, one id-less line
    # each, no gate beside them). It is reported, with the line, and only
    # a record carrying THIS gate's run id still refuses here.
    _metrics_ours=0
    _metrics_leak=""
    # ORDER 2238-3skn: ONE SNAPSHOT. Attribution, the printed lines and the kept
    # copy all come from one copy of the log taken here, before anything reads
    # it. They used to be three reads of the live file (attribute, tail, cp), and
    # a concurrent step that rotated or truncated it between them left a refusal
    # that printed an empty block and kept nothing (#1349, macuahuitl
    # 2026-11-22). TILLANDSIAS_GATE_METRICS_ATTRIBUTION is the fixture's seam.
    # ORDER 2688-ysqu: the default attributor is scripts/lua/gate-step-metrics-attribution.lua,
    # run by this gate's plan binary; its FIRST stdout line is the result (the second is
    # the runtime's house verdict). The seam still names a bash script.
    _metrics_attr_bin="${TILLANDSIAS_GATE_METRICS_ATTRIBUTION:-}"
    _metrics_snap="${TMPDIR:-/tmp}/gate-leak-$$-${_step_path##*/}.jsonl"
    _metrics_snap_why=""
    if [ -f "$_metrics_shared" ]; then
        # The step's WINDOW only (lines past the count taken before it ran): the
        # shared log can be large, and this runs after every step.
        tail -n "+$(( ${_metrics_shared_before:-0} + 1 ))" "$_metrics_shared" > "$_metrics_snap" 2>/dev/null \
            || { : > "$_metrics_snap" 2>/dev/null; _metrics_snap_why="copy-failed"; }
        if [ -n "$_metrics_attr_bin" ]; then
            _metrics_attr="$(bash "$_metrics_attr_bin" "$_metrics_snap" 0 "${TILLANDSIAS_TIMING_RUN_ID:-none}" "$$")" || _metrics_attr="verdict=refuse could-not-attribute"
        elif [ -n "${_gs_plan:-}" ]; then
            _metrics_attr="$("$_gs_plan" script run "$SCRIPT_DIR/scripts/lua/gate-step-metrics-attribution.lua" -- "$_metrics_snap" 0 "${TILLANDSIAS_TIMING_RUN_ID:-none}" "$$")" || _metrics_attr="verdict=refuse could-not-attribute"
            _metrics_attr="${_metrics_attr%%$'\n'*}"
        else
            _metrics_attr="verdict=refuse could-not-attribute:no-plan-binary"
        fi
        case "$_metrics_attr" in
            ours=0\ *verdict=refuse*)
                _warn "the shared timing log gained id-less record(s) during ${_step_path##*/} ($_metrics_attr); this gate's own fallback is private (1966-ubsw), so they were written outside it and this step is not refused. The line(s):"
                head -n 5 "$_metrics_snap" 2>/dev/null | sed 's/^/    /' >&2
                _metrics_attr="${_metrics_attr%verdict=refuse*}verdict=warn" ;;
            *verdict=warn*) _warn "the shared timing log gained record(s) with no run id during ${_step_path##*/} while another gate is live ($_metrics_attr); they may be that gate's, so this step is not refused (1916-tsel)" ;;
        esac
        [ "${_metrics_attr#*verdict=refuse}" != "$_metrics_attr" ] && _metrics_leak="$_metrics_shared"
    fi
    if [ -z "$_metrics_leak" ] && [ -n "${TILLANDSIAS_METRICS_FALLBACK_DIR:-}" ] && [ -f "$_metrics_private" ] \
       && [ "$(wc -l < "$_metrics_private" 2>/dev/null || echo 0)" -gt "${_metrics_private_before:-0}" ]; then
        _metrics_leak="$_metrics_private"
        _metrics_snap_why=""
        tail -n "+$(( ${_metrics_private_before:-0} + 1 ))" "$_metrics_private" > "$_metrics_snap" 2>/dev/null \
            || { : > "$_metrics_snap" 2>/dev/null; _metrics_snap_why="copy-failed"; }
        _metrics_attr="private-fallback:+$(( $(wc -l < "$_metrics_private") - ${_metrics_private_before:-0} )) verdict=refuse"
        _metrics_shared_before="$_metrics_private_before"
    fi
    if [ -n "$_metrics_leak" ]; then
        if [ "${_metrics_attr#*verdict=refuse}" != "$_metrics_attr" ]; then
            _error "gate step ${_step_path##*/} leaked record(s) into $_metrics_leak — $_metrics_attr (1204-3s2s; 1966-ubsw: the gate's private fallback, or the shared path under this gate's run id)"
            # ORDER 2189-lktp + 2238-3skn: the lines and the kept copy are the
            # SNAPSHOT the verdict was attributed from, so a log rotated or
            # truncated since cannot empty them. An empty window says so by name.
            _leak_window="$(head -n 5 "$_metrics_snap" 2>/dev/null)"
            if [ -n "$_leak_window" ]; then
                _error "  The leaked line(s), kept so the next one is diagnosable:"
                printf '%s\n' "$_leak_window" | sed 's/^/    /' >&2
                _error "  this step's window of the log (from line $(( ${_metrics_shared_before:-0} + 1 )), as attributed) is kept at $_metrics_snap"
            else
                _error "  could-not-keep:${_metrics_snap_why:-window-empty} — the snapshot taken before attribution holds no line past $(( ${_metrics_shared_before:-0} )) (2238-3skn); the verdict above is the attribution's own"
            fi
            _error "  That path is the NON-CHECKOUT FALLBACK and it shares production's basename, so those"
            _error "  records carry this host's real name and split the timing log. cycle-metrics.sh will then"
            _error "  refuse to publish any number, every arm driving it reads zero, and"
            _error "  check-release-tier-freshness.lua answers never:release-tier on this host from now on."
            _error "  FIX: export TILLANDSIAS_TIMING_LOG (and any other TILLANDSIAS_*_LOG the step drives)"
            _error "  to a path inside the step's own scratch dir, so a hermetic fixture cannot reach the"
            _error "  host's metrics. See the eleven fixtures 1096-p3tn already converted for the shape."
            return 1
        fi
    fi
    # Not refused: the snapshot is kept only as a refusal's evidence.
    rm -f "$_metrics_snap"

    if [ "$_step_rc" -ne 0 ] \
       && [ -n "$STEP_SKIP_EXIT" ] \
       && [ "$_step_rc" -eq "$STEP_SKIP_EXIT" ]; then
        rm -f "$_step_out"
        _info "skip:${_step_path##*/}:could-not-run (exit $_step_rc; ${STEP_SKIP_DESC:-the step nominated this code as could-not-run}; check not run — see the reason above)"
        return 0
    fi
    if [ "$_step_rc" -ne 0 ]; then
        _step_kind="refused"
        [ -z "$_gs_plan" ] || _step_kind="$("$_gs_plan" script classify --rc "$_step_rc" --file "$_step_out" 2>/dev/null || echo refused)"
        rm -f "$_step_out"
        _error "${STEP_ERROR:-$_step_path failed} — see the verdict line above (class: ${_step_kind:-refused}; 1384-bqhy)"
        _kg_note "${_step_file##*/}" "$_step_rc" && return 0  # ORDER 2253-iher: recorded; the scheduler carries on
        return 1
    fi
    # Exit 0 says nothing failed, not that the check ran: no STEP_OK for a skip.
    _gs_skip="$(_gs_declared_skip "$_step_out")"
    rm -f "$_step_out"
    if [ -n "$_gs_skip" ]; then
        _info "skip:${_step_path##*/}:declared ($_gs_skip; check not run)"
        return 0
    fi
    _info "${STEP_OK:-${_step_path##*/} passed}"
    return 0
}

# _gs_derive_jobs <nproc> <meminfo path> <floor MB> — ORDER 2785-22yi. Prints
# "<width> <why>": min(nproc - 1, MemAvailable_MB / floor - 1), clamped to 1..4.
# Any input it cannot read gives width 1 and names what was missing.
_gs_derive_jobs() {
    local _n="$1" _mi="$2" _fl="$3" _kb _bc _bm _w
    case "$_n" in ''|*[!0-9]*) echo "1 nproc-unreadable"; return 0 ;; esac
    case "$_fl" in ''|*[!0-9]*|0) echo "1 floor-invalid:$_fl"; return 0 ;; esac
    _kb="$(sed -n 's/^MemAvailable:[[:space:]]*\([0-9][0-9]*\)[[:space:]]*kB.*/\1/p' "$_mi" 2>/dev/null | head -1)"
    case "$_kb" in ''|*[!0-9]*) echo "1 memavailable-unreadable:$_mi"; return 0 ;; esac
    _bc=$(( _n - 1 ))
    _bm=$(( _kb / 1024 / _fl - 1 ))
    _w=$_bc; [ "$_bm" -lt "$_w" ] && _w=$_bm
    [ "$_w" -gt 4 ] && _w=4
    [ "$_w" -lt 1 ] && _w=1
    echo "$_w cores=$_n->$_bc mem=$(( _kb / 1024 ))MB/${_fl}MB->$_bm cap=4"
}

_run_gate_steps() {  # $1 = root
    local _gs_root="$1" _gs_plan=""
    _gate_fallback_begin
    _gs_plan="$(cd "$SCRIPT_DIR" && . scripts/plan-binary-probe.sh 2>/dev/null && resolve_plan_binary 2>/dev/null)" || _gs_plan=""
    case "$_gs_plan" in ./*) _gs_plan="$SCRIPT_DIR/${_gs_plan#./}" ;; esac
    # ORDER 2155-gpar (build speed): TILLANDSIAS_GATE_STEP_JOBS > 1 runs the steps
    # through a worker pool; 1 is the serial loop, unchanged.
    #
    # ORDER 2785-22yi: on Linux the REAL gate (root = this checkout) now runs the
    # pool as wide as THIS host allows, derived at run time (operator: no fixed
    # limits), never more than 4 and never less than 1:
    #   by cores   nproc - 1                  (one core for the dispatcher)
    #   by memory  MemAvailable / floor - 1   (one floor for the gate itself;
    #              floor = TILLANDSIAS_GATE_MEMORY_FLOOR_MB, the gate's own
    #              minimum, 1024 by default, used as each worker's budget)
    # A value it cannot read gives 1, the serial loop: an unknown host is never
    # made wider. An explicit TILLANDSIAS_GATE_STEP_JOBS always wins.
    # Nothing in the repo set the variable before, so a plain --check ran ~350
    # steps one at a time. Measured on yoga 2026-12-11, two forced full gates on
    # the same tree: serial 1604 s, jobs=4 981 s, rc 0 both, and the 348
    # pass/declared-skip verdict lines IDENTICAL (one skip message differs only
    # by a scratch-path timestamp). The pool already refuses a gate that ran
    # fewer step files than exist (2155-gpar), and STEP_SERIAL/STEP_LANES keep
    # resource-holding steps apart. Darwin and msys keep 1 until a run there is
    # measured; a fixture driving a scratch root keeps 1 unless it asks; set
    # TILLANDSIAS_GATE_STEP_JOBS=1 to opt out.
    local _gs_jobs_default=1
    if [ "$_gs_root" = "$SCRIPT_DIR" ] && [ "$(uname -s 2>/dev/null)" = "Linux" ] \
        && [ -z "${TILLANDSIAS_GATE_STEP_JOBS:-}" ]; then
        local _gs_derived
        _gs_derived="$(_gs_derive_jobs "$(nproc 2>/dev/null)" /proc/meminfo "${TILLANDSIAS_GATE_MEMORY_FLOOR_MB:-1024}")"
        _gs_jobs_default="${_gs_derived%% *}"
        _info "gate-steps pool width: $_gs_jobs_default (derived: ${_gs_derived#* }; set TILLANDSIAS_GATE_STEP_JOBS to override)"
    fi
    local _gs_jobs="${TILLANDSIAS_GATE_STEP_JOBS:-$_gs_jobs_default}" _gs_f
    case "$_gs_jobs" in ''|*[!0-9]*) _gs_jobs=1 ;; esac
    if [ "$_gs_jobs" -le 1 ]; then
        for _gs_f in "$_gs_root"/scripts/gate-steps.d/*.step; do
            _gs_one "$_gs_f" || exit 1
        done
        return 0
    fi
    # The class set is computed ONCE here, so workers inherit the memo rather
    # than each recomputing it (and so it is the same answer for every step).
    if [ "$_gs_root" = "$SCRIPT_DIR" ] && declare -F _class_set_once >/dev/null; then _class_set_once; fi
    _gs_pool "$_gs_jobs"
}

# _gs_count_skips <worker output> — 2155-gpar: a worker's class-selector skips
# reach the gate stamp's scope through this, not through the lost subshell
# counter, so a pooled gate that skipped a step never stamps scope=full.
_gs_count_skips() {
    local _c
    _c="$(grep -c '^.*skip:class-selector:gate-step:' "$1" 2>/dev/null)" || _c=0
    _CLASS_SKIPPED=$(( ${_CLASS_SKIPPED:-0} + ${_c:-0} ))
}

# _gs_pool <jobs> — ORDER 2155-gpar. Every step WITHOUT a `STEP_SERIAL="<why>"`
# line runs in a pool of <jobs> workers, each writing its own output and exit
# code; then the outputs are replayed IN FILENAME ORDER and the first refused
# step ends the gate exactly as the serial loop would (a later step's output is
# never shown ahead of an earlier one's). Then the STEP_SERIAL steps run one at
# a time, in order: a step that builds with cargo into the shared target,
# drives podman, binds a fixed port, runs the litmus runner (which wipes its
# own runtime dirs) or reads host state cannot share the host with a sibling.
#
# The serial set is DECLARED per step file (no shared list, so two hosts adding
# steps still touch two files). A step that is wrongly left parallel shows up
# as a red that passes alone — the cue to add STEP_SERIAL with the reason.
# KNOWN LIMIT: the 1204-3s2s metrics-leak check counts lines appended to a
# shared log around each step, so in the pool a leak is still REFUSED but may
# be named against a neighbouring step.
# No `wait -n` (bash 4.3+): darwin's /bin/bash 3.2 runs this gate too.
# SECOND REGIME (2155-gpar): tlatoanis-macbook-air 2026-11-20 darwin ok:gate-step-pool:jobs6:209
# (bash 3.2 + BSD; darwin serial 944 s, pool 730 s). Linux yoga: 844.8 s -> 480.8 s.
_gs_pool() {
    local _jobs="$1" _d _f _i=0 _n _rc _t0=$SECONDS _total=0 _ran=0
    local -a _ser=()
    local -a _pool=() _disp=()
    local _red="" _k _seen _ord _l
    _d="$(mktemp -d "${TMPDIR:-/tmp}/gate-pool.XXXXXX")" || { _error "gate-steps pool: no scratch dir"; exit 1; }
    for _f in "$_gs_root"/scripts/gate-steps.d/*.step; do
        [ -e "$_f" ] || continue
        _total=$((_total + 1))
        if grep -q '^STEP_SERIAL=' "$_f"; then _ser+=("$_f"); continue; fi
        _pool+=("$_f")
    done
    # ORDER 2430-ffst: DISPATCH order is fail-fast — steps named in
    # TILLANDSIAS_GATE_STEP_ORDER (one step basename per line, most red per
    # second first; scripts/lua/gate-step-order.lua derives it from the timing
    # log) start first, the rest follow in filename order. Indices stay the
    # FILENAME order, so the replay below is unchanged.
    _ord="${TILLANDSIAS_GATE_STEP_ORDER:-}"
    if [ -n "$_ord" ] && [ -r "$_ord" ]; then
        while IFS= read -r _l; do
            _l="${_l%$'\r'}"; [ -n "$_l" ] || continue
            _k=0; for _f in ${_pool[@]+"${_pool[@]}"}; do _k=$((_k + 1)); [ "${_f##*/}" = "$_l" ] && _disp+=("$_k"); done
        done < "$_ord"
    fi
    _k=0; for _f in ${_pool[@]+"${_pool[@]}"}; do
        _k=$((_k + 1)); _seen=0
        for _i in ${_disp[@]+"${_disp[@]}"}; do [ "$_i" = "$_k" ] && { _seen=1; break; }; done
        [ "$_seen" = 1 ] || _disp+=("$_k")
    done
    _n=${#_pool[@]}
    for _k in ${_disp[@]+"${_disp[@]}"}; do
        # ORDER 2430-ffst: the pool used to `wait` for EVERY worker before it
        # looked at a single rc, so a red PR paid the whole pool before failing.
        # Without --keep-going, a finished red stops dispatch and the gate ends.
        if [ "$FLAG_KEEP_GOING" != true ]; then
            for _i in "$_d"/*.rc; do
                [ -e "$_i" ] || continue
                [ "$(cat "$_i" 2>/dev/null)" = 0 ] || { _red="$_i"; break; }
            done
            [ -z "$_red" ] || break
        fi
        while [ "$(jobs -rp | wc -l)" -ge "$_jobs" ]; do sleep 0.2; done
        _f="${_pool[$((_k - 1))]}"
        printf '%s\n' "$_f" > "$_d/$_k.name"
        # A worker never inherits the pool size: a fixture that runs a nested
        # gate (--gate-steps on a scratch tree) must run it serially.
        { ( unset TILLANDSIAS_GATE_STEP_JOBS; _gs_one "$_f" ) > "$_d/$_k.out" 2>&1; echo $? > "$_d/$_k.rc.tmp"; mv -f "$_d/$_k.rc.tmp" "$_d/$_k.rc"; } &
    done
    if [ -n "$_red" ]; then
        # Let the running workers finish (killing one mid-step can strand its
        # scratch state), dispatch nothing more, then name the red.
        wait
        _i=0
        while [ "$_i" -lt "$_n" ]; do
            _i=$((_i + 1))
            [ -e "$_d/$_i.rc" ] || continue
            _rc="$(cat "$_d/$_i.rc" 2>/dev/null)"
            [ "$_rc" = 0 ] && continue
            cat "$_d/$_i.out" 2>/dev/null
            _error "gate-steps pool: $(basename "$(cat "$_d/$_i.name")") refused (rc=${_rc:-none}); fail-fast stopped dispatch (2430-ffst); a step that passes alone and reds here is a missing STEP_SERIAL (2155-gpar)"
            rm -rf "$_d"; exit 1
        done
    fi
    wait
    _i=0
    while [ "$_i" -lt "$_n" ]; do
        _i=$((_i + 1))
        cat "$_d/$_i.out" 2>/dev/null
        _gs_count_skips "$_d/$_i.out"
        _rc="$(cat "$_d/$_i.rc" 2>/dev/null)"
        if [ "$_rc" != 0 ]; then
            _error "gate-steps pool: $(basename "$(cat "$_d/$_i.name")") refused (rc=${_rc:-none}); a step that passes alone and reds here is a missing STEP_SERIAL (2155-gpar)"
            rm -rf "$_d"; exit 1
        fi
    done
    _ran=$_n
    rm -rf "$_d"
    _info "gate-steps pool: $_n step(s) in parallel (jobs=$_jobs) in $((SECONDS - _t0))s; now the serial set"
    # An ARRAY, never a here-string: a step that reads stdin would swallow the
    # rest of a here-string list, and the gate would end green having skipped
    # the steps after it (measured: 164 of 210 ran, exit 0).
    _gs_lanes "$_jobs" ${_ser[@]+"${_ser[@]}"} || exit 1
    _ran=$((_ran + ${#_ser[@]}))
    # The next checkpoint, not an absence: every step file ran exactly once.
    if [ "$_ran" -ne "$_total" ]; then
        _error "gate-steps pool: ran $_ran of $_total step files — refusing a gate that skipped steps (2155-gpar)"
        exit 1
    fi
}

# _gs_lanes <jobs> <step file>... — ORDER 2156-glan. The serial set, grouped by
# the resource each step holds (STEP_LANES="cargo podman ..."): every LANE runs
# its steps one at a time, and the lanes run beside each other, so a cargo
# step and a podman step share the host while two cargo steps never do. A step
# naming more than one lane, or none, runs ALONE after the lanes. Outputs
# replay in filename order and the first refused step ends the gate, as in the
# serial loop; a lane stops at its own first red, so any step it left unrun
# sorts after that red and is never reported as passed.
# SECOND REGIME (2156-glan): tlatoanis-macbook-air 2026-11-20 darwin ok:gate-step-lanes:jobs6:209
# (bash 3.2 + BSD; 393 s, 2.4x darwin serial). Linux yoga: 844.8 s -> 234.3 s.
_gs_lanes() {
    local _jobs="$1" _d _f _l _lanes _i=0 _n _rc _ln _t0=$SECONDS
    shift
    local -a _excl=() _names=()
    [ "$#" -gt 0 ] || return 0
    _d="$(mktemp -d "${TMPDIR:-/tmp}/gate-lanes.XXXXXX")" || { _error "gate-steps lanes: no scratch dir"; return 1; }
    for _f in "$@"; do
        _lanes="$(sed -n 's/^STEP_LANES="\(.*\)"$/\1/p' "$_f" | head -n 1)"
        set -- $_lanes
        # 2192-excl: `exclusive` (alone or beside other lanes) means NOTHING else may
        # run with this step: it reads or counts a fixed host-wide file. It joins the
        # exclusive phase after the lanes, as a step naming several lanes does.
        case " $_lanes " in *" exclusive "*) _excl+=("$_f"); continue ;; esac
        if [ "$#" -ne 1 ]; then _excl+=("$_f"); continue; fi
        _i=$((_i + 1)); _names+=("$_f")
        printf '%s\t%s\n' "$_i" "$_f" >> "$_d/lane-$1.list"
    done
    _n=$_i
    for _l in "$_d"/lane-*.list; do
        [ -e "$_l" ] || continue
        # The lane's list is loaded into an ARRAY before any step runs: not
        # stdin (a step that reads stdin swallows it, 2155-gpar) and not a
        # spare fd (fd 9 is the shared-target lock's, fd 8 the step tee's —
        # measured: fd 9 died after a lane's first step).
        ( unset TILLANDSIAS_GATE_STEP_JOBS
          _li=(); while IFS= read -r _ln; do _li+=("$_ln"); done < "$_l"
          for _ln in ${_li[@]+"${_li[@]}"}; do
              _i="${_ln%%$'\t'*}"; _f="${_ln#*$'\t'}"
              _gs_one "$_f" > "$_d/$_i.out" 2>&1; _rc=$?
              echo "$_rc" > "$_d/$_i.rc"
              [ "$_rc" -eq 0 ] || break
          done ) &
    done
    wait
    _i=0
    while [ "$_i" -lt "$_n" ]; do
        _i=$((_i + 1))
        cat "$_d/$_i.out" 2>/dev/null
        _gs_count_skips "$_d/$_i.out"
        _rc="$(cat "$_d/$_i.rc" 2>/dev/null)"
        if [ "$_rc" != 0 ]; then
            _error "gate-steps lanes: $(basename "${_names[$((_i - 1))]}") refused or did not run (rc=${_rc:-none}); a step that passes alone and reds here is missing a lane (2156-glan); lane outputs kept at $_d"
            return 1
        fi
    done
    _ln="$(ls "$_d"/lane-*.list 2>/dev/null | sed 's|.*/lane-||; s|\.list$||' | tr '\n' ' ')"
    rm -rf "$_d"
    _info "gate-steps lanes: $_n step(s) in lanes [${_ln% }] in $((SECONDS - _t0))s; ${#_excl[@]} exclusive step(s) next"
    for _f in ${_excl[@]+"${_excl[@]}"}; do
        _gs_one "$_f" || return 1
    done
}

if [ -n "$GATE_STEPS_ROOT" ]; then
    # ORDER 2413-39uv: a root this shell cannot enter used to become "" here, match no
    # step file and exit 0, so a gate that ran nothing read as green. Refuse instead.
    if ! _gs_root_abs="$(cd "$GATE_STEPS_ROOT" 2>/dev/null && pwd)" || [ -z "$_gs_root_abs" ]; then
        echo "refused:gate-steps:root-unreadable:$GATE_STEPS_ROOT"
        _afford "--gate-steps was given a root this shell cannot cd into, so no step could run and none was counted" \
            "pass an existing directory that holds scripts/gate-steps.d/ (on Windows, one the shell running build.sh can read)"
        exit 2
    fi
    if [ -n "$GATE_STEP_ONLY" ]; then
        _gs_root="$_gs_root_abs"
        _gs_sel=()
        for _gs_f in "$_gs_root"/scripts/gate-steps.d/"$GATE_STEP_ONLY"-*.step; do
            [ -e "$_gs_f" ] && _gs_sel+=("$_gs_f")
        done
        if [ "${#_gs_sel[@]}" -ne 1 ]; then
            echo "refused:gate-step:$GATE_STEP_ONLY:matches=${#_gs_sel[@]} (exactly one scripts/gate-steps.d/$GATE_STEP_ONLY-*.step)" >&2
            _afford "--gate-step runs exactly one step file, and $GATE_STEP_ONLY matched ${#_gs_sel[@]} under $_gs_root/scripts/gate-steps.d" \
                "pass a step number that names exactly one file: ls $_gs_root/scripts/gate-steps.d/$GATE_STEP_ONLY-*.step"
            exit 2
        fi
        _gs_plan="$(cd "$SCRIPT_DIR" && . scripts/plan-binary-probe.sh 2>/dev/null && resolve_plan_binary 2>/dev/null)" || _gs_plan=""
        case "$_gs_plan" in ./*) _gs_plan="$SCRIPT_DIR/${_gs_plan#./}" ;; esac
        _gate_fallback_begin
        _gs_one "${_gs_sel[0]}"
        exit $?
    fi
    _kg_arm
    _run_gate_steps "$_gs_root_abs" || builtin exit $?
    _kg_summary || builtin exit 1  # ORDER 2253-iher
    builtin exit 0
fi
if [ -n "$GATE_STEP_ONLY" ]; then echo "error: --gate-step needs --gate-steps <root>" >&2; exit 2; fi

# ORDER 2243-urcy — WHICH TEST RUNNER THIS HOST USES, SAID ONCE, BY NAME.
# nextest when `cargo nextest` answers (the builder toolbox installs it from a
# pinned release asset, scripts/with-tillandsias-builder.sh); otherwise the
# cargo test path the gate always had. Either way one line names the regime,
# so a host that silently fell back is visible in its gate log, never a guess.
# TILLANDSIAS_GATE_NEXTEST=0 forces cargo test (a named, deliberate choice).
# ORDER 2764-gub9 — NO TEST RUN UNDER THE GATE REACHES A REAL PODMAN.
# Unseamed, the headless suite ran `volume create`/`volume rm` of fixed
# tillandsias-{audio,imagegen}-* names and `exec tillandsias-router
# router-reload.sh` against the host's real podman (recorded 2026-12-10 on
# tlatoanis-macbook-air: 328 calls). Every test pass now runs with
# TILLANDSIAS_PODMAN_BIN at a stub that records `<test>\t<argv>` and fails the
# call, and with the 880-tdwn tripwire armed, so a test that clears the
# variable panics rather than falling through to PATH. The stub never execs
# anything. scripts/lua/check-podman-test-stub-hits.lua then holds the set of
# tests that reach it to the shrink-only scripts/podman-test-stub-allowlist.txt.
_PODMAN_STUB_DIR="$SCRIPT_DIR/target/podman-test-stub"
_podman_stub_arm() {  # $1 = pass name; sets _PODMAN_STUB_BIN and _PODMAN_STUB_LOG
    mkdir -p "$_PODMAN_STUB_DIR" || return 1
    _PODMAN_STUB_BIN="$_PODMAN_STUB_DIR/podman"
    _PODMAN_STUB_LOG="$_PODMAN_STUB_DIR/hits-$1.tsv"
    : >"$_PODMAN_STUB_LOG" || return 1
    cat >"$_PODMAN_STUB_BIN" <<'STUB' || return 1
#!/bin/sh
# Written by build.sh (2764-gub9). Records the calling test and the argv, never execs.
t=$(ps -o args= -p "$PPID" 2>/dev/null | sed -n 's/.*--exact \([^ ]*\).*/\1/p')
printf '%s\t%s\n' "${t:-unknown}" "$*" >>"${TILLANDSIAS_PODMAN_STUB_LOG:-/dev/null}"
echo "refused:podman-test-stub: a test reached podman ($*); the gate never runs a real podman (2764-gub9)" >&2
echo "  why: the gate points TILLANDSIAS_PODMAN_BIN here so no test touches the host's podman store" >&2
echo "  remedy: give the test a fake under crate::runtime_assets::podman_seam_lock, or tolerate this failure" >&2
exit 125
STUB
    chmod +x "$_PODMAN_STUB_BIN"
}
_podman_stub_check() {  # $1 = the pass's hit log; red if a test off the list reached podman
    local _base="$_PODMAN_STUB_DIR/base-list.txt" _base_arg=""
    if git -C "$SCRIPT_DIR" show origin/linux-next:scripts/podman-test-stub-allowlist.txt >"$_base" 2>/dev/null; then
        _base_arg="${_base#"$SCRIPT_DIR"/}"
    fi
    _run_lua_decider "scripts/lua/check-podman-test-stub-hits.lua" "${1#"$SCRIPT_DIR"/}" \
        scripts/podman-test-stub-allowlist.txt ${_base_arg:+"$_base_arg"} 2>&1
}

_TEST_RUNNER=""
_test_runner_is_nextest() {
    if [ -z "$_TEST_RUNNER" ]; then
        local _v=""
        if [ "${TILLANDSIAS_GATE_NEXTEST:-auto}" = 0 ]; then
            _TEST_RUNNER=cargo-test
            _info "test-runner:cargo-test:forced-by-TILLANDSIAS_GATE_NEXTEST=0"
        elif _v="$(cargo nextest --version 2>/dev/null)" && _v="${_v%%$'\n'*}" && [ -n "$_v" ]; then
            _TEST_RUNNER=nextest
            _info "test-runner:nextest:${_v#cargo-nextest }"
        else
            _TEST_RUNNER=cargo-test
            _info "test-runner:cargo-test:nextest-absent"
        fi
    fi
    [ "$_TEST_RUNNER" = nextest ]
}
# _nextest_transcript <nextest.log> — the log in cargo test's transcript shape.
_nextest_transcript() {
    local _nt_bin=""
    _nt_bin="$(cd "$SCRIPT_DIR" && . scripts/plan-binary-probe.sh 2>/dev/null && resolve_plan_binary 2>/dev/null)" || return 1
    case "$_nt_bin" in ./*) _nt_bin="$SCRIPT_DIR/${_nt_bin#./}" ;; esac
    ( cd "$SCRIPT_DIR" && "$_nt_bin" script run --helper scripts/lua/nextest-to-libtest.lua -- "$1" )
}

# ORDER 1384-ddua — a gate-inline decider that is a .lua runs through the ONE
# runner. A host whose plan binary is absent or predates `script run` gets a
# LOUD could-not-run (exit 3), which the gate refuses like any failure: a stale
# binary on a Mac must never wave a bash-4 idiom through by reading as a pass.
# The literal `_run_lua_decider "scripts/lua/…"` form is what the preflight
# door's roster scans for (source 5), so a Lua decider cannot drop out of it.
_run_lua_decider() {  # $1 = scripts/lua/<name>.lua, remaining args are explicit inputs
    local _ld_script="$1"
    shift
    local _ld_bin=""
    _ld_bin="$(cd "$SCRIPT_DIR" && . scripts/plan-binary-probe.sh 2>/dev/null && resolve_plan_binary 2>/dev/null)" || _ld_bin=""
    case "$_ld_bin" in ./*) _ld_bin="$SCRIPT_DIR/${_ld_bin#./}" ;; esac
    if [ -z "$_ld_bin" ] || ! grep -qx script <<<"$("$_ld_bin" capabilities 2>/dev/null)"; then
        echo "could-not-run:lua-decider:${_ld_script##*/}:no-script-runner"
        _afford "no tillandsias-plan with \`script run\` resolves, so ${_ld_script##*/} was not run and says nothing about this tree" \
            "cargo build --release -p tillandsias-plan (or refresh the installed copy), then re-run"
        return 3
    fi
    # ORDER 1570-mxcg: a decider that must ASK the plan binary (the fold, the
    # fragment verbs) is handed the runner this helper already resolved, so it
    # never re-resolves (704-zcgi: one probe). A new name with no prior meaning,
    # so no other decider's behaviour changes.
    TILLANDSIAS_SCRIPT_RUNNER_BIN="$_ld_bin" _run "$_ld_bin" script run "$SCRIPT_DIR/$_ld_script" -- "$@"
}

# ORDER 1270-5mz8: the litmus runtime shim routes every podman call through
# scripts/tillandsias-podman, which runs a PREBUILT tillandsias-podman-cli. Build
# it once, before the first phase mints the shim, and say so in the gate log, so
# a release gate can never measure the forge lane on a binary older than the
# tree (2026-09-19: two release gates did). The shim refuses a stale one too.
_LITMUS_PODMAN_CLI_READY=0
_ensure_litmus_podman_cli() {
    [ "$_LITMUS_PODMAN_CLI_READY" = 1 ] && return 0
    _LITMUS_PODMAN_CLI_READY=1
    local _pc_rc=0
    (cd "$SCRIPT_DIR" && cargo build -q -p tillandsias-podman-cli) || _pc_rc=$?
    if [ "$_pc_rc" -eq 0 ]; then
        echo "podman-cli: built-before-litmus-shim (cargo build -p tillandsias-podman-cli rc=0; 1270-5mz8)"
    else
        echo "podman-cli: build-failed-before-litmus-shim rc=$_pc_rc — the shim will refuse a stale prebuilt by name (1270-5mz8)"
    fi
}

_run_litmus_phase() {
    _ensure_litmus_podman_cli
    local phase="$1"
    local size="$2"
    local log_file="$3"
    shift 3
    local -a phase_args=()
    local arg
    for arg in ${CI_ARG_LIST[@]+"${CI_ARG_LIST[@]}"}; do
        # run-litmus-test runs the full selected phase by default; strict-all is
        # a local-ci frontier-expansion flag and is not part of its CLI.
        [[ "$arg" == "--strict-all" ]] || phase_args+=("$arg")
    done

    # Order 495 (litmus:local-ci-self-clean-evidence): these phases run after
    # the pre-build gate and can launch a real forge whose dirty-start guard
    # inspects the tracked checkout. A nested build.sh must not regenerate the
    # tracked trace indexes inside that window, so suppress it for the phase.
    TILLANDSIAS_SKIP_TRACE_INDEX=1 \
        bash "$SCRIPT_DIR/scripts/run-litmus-test.sh" \
        --phase "$phase" \
        --size "$size" \
        --compact \
        "${phase_args[@]}" \
        "$@" 2>&1 | tee "$log_file"
}

# ORDER 1185-9qx6. Record a phase THIS script ran into the check-log index, as
# part of the run id exported at the top of the ci-full dispatch, so
# check-release-tier-freshness.lua can see a full tier was exercised.
#
# BEST-EFFORT BY CONSTRUCTION: a missing plan binary or an unwritable index costs a
# record and never the gate that earned it. The inverse — failing a green
# ci-full because its bookkeeping failed — would make the guard's own fix a
# reason to bypass the tier, which is the shape 758-jw6v warns about.
_record_ci_phase() {
    local phase="$1" check_id="$2" status="$3" log="${4:-}"
    [[ -n "${TILLANDSIAS_CI_RUN_ID:-}" ]] || return 0
    # 2741-u47a: the recorder is scripts/lua/record-ci-phase-result.lua (no jq).
    local out plan
    plan="$(cd "$SCRIPT_DIR" && . scripts/plan-binary-probe.sh 2>/dev/null && resolve_plan_binary 2>/dev/null)" || return 0
    [[ -n "$plan" ]] || return 0
    if out="$("$plan" script run "$SCRIPT_DIR/scripts/lua/record-ci-phase-result.lua" -- \
        "$TILLANDSIAS_CI_RUN_ID" "$phase" "$check_id" "$status" "$log" "" --root "$SCRIPT_DIR" 2>&1)"; then
        _info "$out"
    else
        _warn "Could not record the $phase phase in the check-log index: $out"
        _warn "  The phase's own result above stands; only the release-tier freshness record is missing."
    fi
    return 0
}

# Record that a gate passed against THIS tree, for the pre-push hook to verify.
# Called from EVERY passing gate. It was originally only in the --check path,
# which meant `--ci-full` — the STRONGER gate, and the one the release skill
# requires — left the stamp stale, so a release run had to go back and run the
# lesser gate just to be allowed to push. Found by the gate refusing its own
# release push on 2026-08-04.
_write_gate_stamp() {
    # Order 765-mza8 makes the `scope full` paragraph below enforceable rather
    # than aspirational. run-litmus-test.sh drops this sentinel when it actually
    # skipped tests under --diff-scope; if it is present, this dispatch did NOT
    # validate the whole tree and must not say it did.
    #
    # Refusing to write ANY stamp is the fail-closed choice, and it is the right
    # one: no stamp means pre-push asks for a full gate, which is exactly what a
    # partially-verified tree needs. Downgrading to a scoped stamp would be
    # worse — this function cannot know WHICH classes the scoped litmus run
    # actually covered, and inventing a class list is how a stamp starts lying.
    #
    # FIRST, before the ghost ratchet and before the gate-stamp.sh existence
    # check. Both can fail or return early, and either would leave the sentinel
    # on disk to veto every LATER, legitimately-full run. The sentinel is
    # one-shot: consuming it here is what bounds the veto to the run that
    # earned it.
    local _scoped_sentinel
    _scoped_sentinel="$(git rev-parse --absolute-git-dir 2>/dev/null)/tillandsias-litmus-diff-scoped"
    if [[ -f "$_scoped_sentinel" ]]; then
        local _scoped_detail
        _scoped_detail="$(cat "$_scoped_sentinel" 2>/dev/null || echo 'diff-scope')"
        rm -f "$_scoped_sentinel" 2>/dev/null || true
        _warn "NOT writing a gate stamp: this run's litmus lane was diff-scoped (${_scoped_detail})"
        _warn "  A scoped run cannot vouch for the whole tree. Re-run the gate without --diff-scope before pushing."
        return 0
    fi

    [[ -f "$SCRIPT_DIR/scripts/gate-stamp.sh" ]] || return 0

    # Order 584-2qq2: a stamp is authority for the pre-push hook, so it must
    # cover trace evidence as well as Rust/ledger checks. What it covered until
    # 2026-08-09 was the FRESHNESS of 171 generated TRACES.md files — a property
    # of a rendering, satisfiable only by committing regenerated markdown, and
    # the reason a passing gate routinely demanded an extra commit before it
    # would let you push.
    #
    # The stamp now covers the property that actually matters and that a
    # rendering could never express: no annotation references a spec that does
    # not exist. Non-mutating, as before — nothing is written to the worktree,
    # so a stamp can no longer be blocked by evidence the build itself dirtied.
    # Announced so it is attributable. This ran silently, and the pause it
    # produced was read as "trace-coverage is slow" when measurement later put
    # most of the time elsewhere (758-jw6v). A phase with no name cannot be
    # blamed correctly OR exonerated.
    _step "Ratcheting ghost traces for the gate stamp (584-2qq2)..."
    local ghost_status
    local _tc_lua="scripts/lua/trace-coverage.lua"   # a variable, not the roster's literal form (see _check_trace_coverage)
    if ! ghost_status="$(_run_lua_decider "$_tc_lua" --gate 2>&1)"; then
        _error "Ghost-trace ratchet failed — gate stamp NOT recorded"
        printf '%s\n' "$ghost_status" >&2
        return 1
    fi

    # Order 765-dt8h: the stamp records WHICH gate wrote it and WHAT it
    # validated. Every dispatch here validates the whole tree, so all of them
    # write `scope full` — the field exists so that a future scoped run (the
    # diff-scoped litmus / change-class selector packets, all of which depend
    # on this one) physically cannot write a stamp that overstates its
    # coverage. `dispatch` is provenance only: --check and --ci-full both
    # cover everything, but they do not cover it equally, and a reader of a
    # refused push deserves to know which one ran.
    local _stamp_dispatch="check"
    if [[ "$FLAG_CI_FULL" == true ]]; then
        _stamp_dispatch="ci-full"
    elif [[ "$FLAG_CI" == true ]]; then
        _stamp_dispatch="ci"
    fi

    # ORDER 940-f77j — issue the PASS TOKEN that authorises the stamp.
    #
    # This function is reached only after every check passed, so reaching it IS
    # the gate's verdict. Until now that invariant lived only in this control
    # flow, while `gate-stamp.sh write` stayed callable by anyone — so a caller
    # could assert a pass the gate never granted, and on 2026-08-29 one did
    # (`./build.sh --check; scripts/gate-stamp.sh write; git push`, semicolons
    # rather than `&&`: red gate, stamped anyway, pushed).
    #
    # Emitting the token here moves the invariant out of build.sh's shell and
    # into an artifact only a green run produces. The token names the TREE it
    # covers, so it cannot vouch for a tree edited after the gate ran, and
    # gate-stamp.sh consumes it, so it cannot vouch twice.
    local _pass_token _token_digest
    _pass_token="$(git rev-parse --absolute-git-dir 2>/dev/null)/tillandsias-gate-pass-token"
    if _token_digest="$(bash "$SCRIPT_DIR/scripts/gate-stamp.sh" compute 2>/dev/null)" \
       && [[ -n "$_token_digest" ]]; then
        {
            printf 'version 1\n'
            printf 'digest %s\n' "$_token_digest"
            printf 'dispatch %s\n' "$_stamp_dispatch"
            printf 'issued %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
        } > "$_pass_token" 2>/dev/null || true
    fi

    # ORDER 1063-363b. Verify BEFORE the stamp: the stamp's whole claim is "the
    # gate validated THIS tree", and a tree the gate itself rewrote mid-run is
    # not that tree. Refusing here keeps a corrupted run from minting the token
    # that lets it push.
    if [ -n "${_TRACKED_STATE:-}" ]; then
        _step "Checking the gate did not write into the checkout (1063-363b)..."
        if ! _run_lua_decider "scripts/lua/check-tracked-files-unwritten.lua" verify "$_TRACKED_STATE" 2>&1; then
            _error "the gate modified tracked files while measuring them (1063-363b) — every verdict after the write is suspect; restore with 'git checkout --' and see the named paths above"
            exit 1
        fi
        _info "No tracked file was written during the gate"
    fi

    # ORDER 765-xpct — A RUN THAT SKIPPED GUARDS MUST NOT STAMP `--scope full`.
    # That stamp is what every later reader consults to ask "was this tree fully
    # gated", including the release gate's freshness check. Writing `full` after
    # the selector skipped anything would make a scoped run indistinguishable
    # from a whole one — which is precisely the silence this row exists to
    # prevent, one level up from the litmus tier that --check never runs.
    #
    # The scope written is the class set the run actually covered, in
    # gate-stamp's own vocabulary (765-dt8h), so `gate-stamp.sh scope` reads it
    # back and enforce_stamp_scope compares it against what is being pushed.
    # AND THE FULL-RUN MARKER IS ONLY TOUCHED WHEN NOTHING WAS SKIPPED: a chain
    # of scoped runs must never renew its own licence to keep being scoped.
    _step "Writing the gate stamp..."
    _stamp_scope=full
    if [ "${_CLASS_SKIPPED:-0}" -gt 0 ]; then
        _stamp_scope="$(printf '%s' "$_CLASS_SET_MEMO" | tr '\n' ',' | sed 's/,$//')"
        _warn "class selector skipped ${_CLASS_SKIPPED} guard(s); stamping scope=$_stamp_scope, NOT full"
    fi
    if bash "$SCRIPT_DIR/scripts/gate-stamp.sh" write --scope "$_stamp_scope" --dispatch "$_stamp_dispatch" >/dev/null 2>&1; then
        # 2162-bpqz: the tree this green gate built, for the next gate's touch.
        _record_gate_tree_snapshot
        if [ "${_CLASS_SKIPPED:-0}" -eq 0 ]; then
            change_class_record_full_run
            _info "Gate stamp recorded, scope=full (pre-push will accept this tree)"
        else
            _info "Gate stamp recorded, scope=$_stamp_scope — this run was NOT full and the last-full marker is unchanged"
        fi
    else
        _warn "Could not record gate stamp — pre-push may ask you to re-run the gate"
        # Never leave a live token behind: an unconsumed token is a standing
        # authorisation to stamp this tree later, which is the thing 940-f77j
        # removes. If the stamp could not be written, the remedy is to re-run
        # the gate, not to hold a credit note for it.
        rm -f "$_pass_token" 2>/dev/null || true
    fi
    return 0
}

_run_local_ci_gate() {
    local -a command=(bash "$SCRIPT_DIR/scripts/local-ci.sh" "$@")
    if [[ "$FLAG_GRAPHS" == true ]]; then
        MD_OUT="$SCRIPT_DIR/target/convergence/centicolon-dashboard.md" \
            JSON_OUT="$SCRIPT_DIR/target/convergence/centicolon-dashboard.json" \
            SUMMARY_OUT="$SCRIPT_DIR/target/convergence/summary.md" \
            "${command[@]}" >/tmp/tillandsias-ci-graphs.log 2>&1
    else
        MD_OUT="$SCRIPT_DIR/target/convergence/centicolon-dashboard.md" \
            JSON_OUT="$SCRIPT_DIR/target/convergence/centicolon-dashboard.json" \
            SUMMARY_OUT="$SCRIPT_DIR/target/convergence/summary.md" \
            "${command[@]}"
    fi
}

# ORDER 1925-77h4 — --ci-full CHECKS THE PLAN BINARY BEFORE THE PRE-BUILD
# LITMUS. A release worktree reused across days kept a target/release
# tillandsias-plan built before #742 changed crates/tillandsias-plan, and
# fixtures that resolve it through plan-binary-probe.sh validated pushes with
# the old rules (claims-fleet-visible and plan-only-lane-structural red alone,
# macuahuitl 2026-10-30). Every binary the probe or a target dir can name is
# asked `validator-surface-hash --check`: a stale one (rc 3) triggers ONE
# rebuild, and a binary still stale after it refuses the run. unknown: (rc 4)
# is not a freshness verdict and is reported, not refused.
# Pinned by scripts/lua/test-ci-full-refreshes-stale-plan-binary.lua.
# BEGIN-PLAN-BIN-CURRENT
_ci_full_plan_bins_current() {
    local _cands _b _seen=" " _stale="" _still="" _rc _probe
    _probe="$(cd "$SCRIPT_DIR" && . scripts/plan-binary-probe.sh 2>/dev/null && resolve_plan_binary 2>/dev/null)" || _probe=""
    case "$_probe" in ./*) _probe="$SCRIPT_DIR/${_probe#./}" ;; esac
    _cands="$_probe
${CARGO_TARGET_DIR:-$SCRIPT_DIR/target}/release/tillandsias-plan
$SCRIPT_DIR/target/release/tillandsias-plan"
    while IFS= read -r _b; do
        [ -n "$_b" ] && [ -x "$_b" ] || continue
        case "$_seen" in *" $_b "*) continue ;; esac
        _seen="$_seen$_b "
        _rc=0; (cd "$SCRIPT_DIR" && "$_b" validator-surface-hash --check >/dev/null 2>&1) || _rc=$?
        case "$_rc" in
            0) echo "ok:ci-full-plan-binary:current:$_b" >&2 ;;
            3) _stale="${_stale:+$_stale }$_b" ;;
            *) echo "note:ci-full-plan-binary:unknown:$_b rc=$_rc — not a freshness verdict" >&2 ;;
        esac
    done <<< "$_cands"
    [ -n "$_stale" ] || return 0
    echo "stale:ci-full-plan-binary:$_stale — rebuilding: cargo build --release -p tillandsias-plan" >&2
    (cd "$SCRIPT_DIR" && cargo build --release -p tillandsias-plan) >&2 || true
    for _b in $_stale; do
        _rc=0; (cd "$SCRIPT_DIR" && "$_b" validator-surface-hash --check >/dev/null 2>&1) || _rc=$?
        if [ "$_rc" -eq 3 ]; then
            _still="${_still:+$_still }$_b"
        else
            echo "ok:ci-full-plan-binary:rebuilt:$_b" >&2
        fi
    done
    [ -n "$_still" ] || return 0
    echo "refused:ci-full-plan-binary:stale-after-rebuild:$_still" >&2
    _afford "a plan binary the pre-build litmus can resolve still embeds an older validator surface than this checkout (1925-77h4)" \
        "rebuild or remove each named copy (cargo build --release -p tillandsias-plan builds only \${CARGO_TARGET_DIR:-target}), then re-run --ci-full"
    return 1
}
# END-PLAN-BIN-CURRENT

_prepare_ci_full_install_inputs() {
    [[ "$FLAG_CI_FULL" == true ]] || return 0
    [[ "$FLAG_INSTALL" == true ]] || return 0

    _step "Preparing trace indexes and staged guest binaries for full install CI..."
    # DELIBERATELY NO _bump_build_version here. This is the meta-orchestration
    # cycle's own build path, and litmus:meta-orchestration-dirty-tree-safety
    # (order 495) requires it to leave tracked RELEASE state untouched: a cycle
    # must exit with a clean worktree, and a monotonically-increasing counter
    # never converges to a value a second cycle would agree on the way a
    # regenerated trace index does. Developer dispatches still bump — that is
    # methodology/versioning.yaml's increment_rule — but the cycle's internal
    # build must not.
    _check_trace_coverage

    if [[ ! -x "$SCRIPT_DIR/scripts/build-guest-binaries.sh" ]]; then
        _error "Missing executable guest binary builder: scripts/build-guest-binaries.sh"
        exit 1
    fi

    "$SCRIPT_DIR/scripts/build-guest-binaries.sh"
}

# The install dispatch owns the only path with a post-build forge phase, and its
# CI gate runs below — ahead of the install block itself. Regenerate here so the
# order 495 rule holds for every install variant (--install, --ci --install,
# --ci-full --install): trace indexes are refreshed BEFORE the gate, never
# between the gate and the forge dirty-start guard. The call inside the install
# block is latched to a no-op by this one. The release dispatch owns its own
# gate and regenerates at the top of its own block.
# Order 1237-f9dy: a deferred `--check --install` bumps HERE, before the check,
# so the tree the check stamps is the tree the install builds.
if [[ "$FLAG_INSTALL" == true || "$DEFER_INSTALL_UNTIL_CHECK" == true ]]; then
    _bump_build_version
    _check_trace_coverage
fi

# CI validation
if [[ "$FLAG_CI" == true ]] || [[ "$FLAG_CI_FULL" == true ]]; then
    CI_ARG_LIST=()
    if [[ -n "$CI_IGNORE_SPEC_LIST" ]]; then
        CI_ARG_LIST+=(--ignore "$CI_IGNORE_SPEC_LIST")
    fi
    if [[ -n "$CI_FILTER_SPEC_LIST" ]]; then
        CI_ARG_LIST+=(--filter "$CI_FILTER_SPEC_LIST")
    fi
    if [[ -n "$CI_STRICT_SPEC_LIST" ]]; then
        CI_ARG_LIST+=(--strict "$CI_STRICT_SPEC_LIST")
    fi
    if [[ "$FLAG_STRICT_ALL" == true ]]; then
        CI_ARG_LIST+=(--strict-all)
    fi
    if [[ "$FLAG_CI_FULL" == true ]]; then
        # ORDER 1185-9qx6 — NAME THIS RUN, so the phases that run OUTSIDE
        # local-ci.sh can be recorded as part of it. The pre-build gate below is
        # the only phase local-ci.sh (the sole writer of the convergence check
        # log, common.check_log_index) sees; the post-build status smoke
        # and the runtime residual litmus run from this script through
        # run-litmus-test.sh and wrote no record at all. That is why
        # check-release-tier-freshness.lua read `never:release-tier` after a GREEN
        # ci-full on macuahuitl 2026-09-14 — every one of the index's 245 entries
        # was ci_phase pre-build, so the FULL-tier run its 1174-6r4k rule requires
        # could never come from the run it guards. Each phase records its own real
        # status below; nothing here claims a phase that did not run.
        TILLANDSIAS_CI_RUN_ID="${TILLANDSIAS_CI_RUN_ID:-local-ci-$(date -u +%Y%m%dT%H%M%SZ)}"
        export TILLANDSIAS_CI_RUN_ID
        _step "Running full CI/CD validation (pre-build gate)..."
        _prepare_ci_full_install_inputs
        _ci_full_plan_bins_current || exit 1
        CI_ARGS=(--phase pre-build)
    else
        _step "Running quick CI/CD validation (pre-build gate, fast mode)..."
        CI_ARGS=(--phase pre-build --fast)
    fi

    if _run_local_ci_gate "${CI_ARGS[@]}" "${CI_ARG_LIST[@]}"; then
        :
    else
        if [[ "$FLAG_GRAPHS" == true ]]; then
            cat /tmp/tillandsias-ci-graphs.log >&2 || true
        fi
        _error "CI/CD validation failed — fix issues and retry"
        exit 1
    fi
    if [[ "$FLAG_CI_FULL" == true ]]; then
        _info "Pre-build CI/CD validation passed — continuing to install"
    else
        _info "Quick CI/CD validation passed — ready for development"
    fi
    _write_gate_stamp
    # If --ci is the only flag, exit with success
    if [[ "$FLAG_RELEASE$FLAG_TEST$FLAG_CHECK$FLAG_CLEAN$FLAG_INSTALL$FLAG_WIPE$FLAG_REMOVE" == "falsefalsefalsefalsefalsefalsefalse" ]]; then
        if [[ "$FLAG_GRAPHS" == true ]]; then
            if [[ -f "$SCRIPT_DIR/target/convergence/centicolon-dashboard.md" ]]; then
                cat "$SCRIPT_DIR/target/convergence/centicolon-dashboard.md"
            fi
        fi
        exit 0
    fi
fi

# ---------------------------------------------------------------------------
# Install binary — build release and copy to ~/.local/bin/
# ---------------------------------------------------------------------------

if [[ "$FLAG_INSTALL" == true ]]; then
    # 765-evbt: a staged artifact must never carry false provenance. Refuse
    # loudly if a non-artifact lane's fingerprint overrides leaked into the
    # environment.
    if [[ -n "${TILLANDSIAS_GIT_SHA_OVERRIDE:-}" ]] || [[ -n "${BUILD_COMMIT_SHA_OVERRIDE:-}" ]]; then
        _error "Fingerprint overrides must not be set during --install (TILLANDSIAS_GIT_SHA_OVERRIDE=${TILLANDSIAS_GIT_SHA_OVERRIDE:-}, BUILD_COMMIT_SHA_OVERRIDE=${BUILD_COMMIT_SHA_OVERRIDE:-})"
        _error "A staged artifact must carry real provenance. Unset the overrides and retry."
        exit 1
    fi

    # Order 1237-f9dy: say what this install was verified by, or that it was not.
    if [[ -n "${TILLANDSIAS_INSTALL_VERIFIED_BY:-}" ]]; then
        _info "install:verified-by:$TILLANDSIAS_INSTALL_VERIFIED_BY"
    elif [[ "$FLAG_CI" == true || "$FLAG_CI_FULL" == true ]]; then
        _info "install:verified-by:ci-gate (passed above)"
    else
        _warn "install:verified-by:nothing — a bare --install builds and installs without a gate; ./build.sh --check --install installs only after a green check"
    fi
    _step "Building portable launcher (musl-static) with tray support for install..."
    _bump_build_version
    _check_trace_coverage

    # Build only the Linux launcher here. macOS and Windows tray binaries share
    # the `tillandsias-tray` bin name and have platform-specific release paths.
    _run cargo build --package tillandsias-headless --bin tillandsias --release --target x86_64-unknown-linux-musl --features tray --manifest-path "$SCRIPT_DIR/Cargo.toml" 2>&1

    # Validate musl-static headless launcher
    RELEASE_BIN="${CARGO_TARGET_DIR:-$SCRIPT_DIR/target}/x86_64-unknown-linux-musl/release/tillandsias"
    if [[ ! -f "$RELEASE_BIN" ]]; then
        _error "Portable headless launcher not found at $RELEASE_BIN"
        exit 1
    fi

    _step "Validating portable launcher..."
    # Test 1: Verify musl-static launcher (no external libc dependency)
    if file "$RELEASE_BIN" | grep -q "statically linked"; then
        _info "✓ Launcher is musl-static (portable)"
    else
        _error "✗ Binary is NOT statically linked (has glibc dependency)"
        exit 1
    fi

    # Test 2: Verify headless mode starts
    # 3065-f9y8: NOT WHILE AN ENCLAVE IS LIVE. A --headless instance takes the
    # launcher singleton, which SIGTERMs the running tray; the tray then gives
    # up ownership, so when this 5 s instance exits it owns the enclave and
    # stops proxy, vault, router and any forge (yoga 2026-12-23, reproduced
    # with no forge; macuahuitl twice the same day, with a live agent whose
    # forge lost its network). The binary is still replaced below; the
    # running tray keeps the old one until it restarts.
    _iv_live=""
    _iv_pid="$(tr -dc '0-9' 2>/dev/null < "${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/tillandsias/launcher.lock" || true)"
    if [ -n "$_iv_pid" ] && kill -0 "$_iv_pid" 2>/dev/null; then
        _iv_live="launcher-pid-$_iv_pid"
    elif command -v podman >/dev/null 2>&1; then
        # is_stack_managed_name (crates/tillandsias-headless/src/main.rs).
        _iv_names="$(podman ps --format '{{.Names}}' 2>/dev/null || true)"
        _iv_live="$(grep -m 1 -E '^tillandsias-(vault|proxy|router|nix-cache|inference)$|^tillandsias-.*-forge|^tillandsias-(git|browser|ssh-sidecar|observatorium|status-check)-' <<<"$_iv_names" || true)"
    fi
    if [ -n "$_iv_live" ]; then
        _warn "skip:install:headless-validation:enclave-live:$_iv_live — not run, it would stop the running tray and its enclave; the new version takes effect on the next tray restart"
    else
        HEADLESS_OUTPUT="$(timeout 5 "$RELEASE_BIN" --headless /tmp/test-install-validation 2>&1 || true)"
        if grep -q '"event":"app.started"' <<<"$HEADLESS_OUTPUT" && grep -q '"event":"app.stopped"' <<<"$HEADLESS_OUTPUT"; then
            _info "✓ Headless mode works"
        else
            _error "✗ Headless mode failed to start"
            exit 1
        fi
    fi

    # Copy binary to install location
    mkdir -p "$INSTALL_DIR"
    rm -f "$INSTALL_BIN"
    cp "$RELEASE_BIN" "$INSTALL_BIN"
    chmod +x "$INSTALL_BIN"
    _info "Portable launcher installed: $INSTALL_BIN ($(du -h "$INSTALL_BIN" | cut -f1))"
    _info "Launcher is self-contained; native tray/wrapper surfaces may use platform libraries"

    # Ensure container images exist for the newly installed version so post-build
    # E2E litmus tests (which use the versioned images) can pass.
    if [[ "$FLAG_CI_FULL" == true ]]; then
        _step "Ensuring container images exist for version $(cat "$SCRIPT_DIR/VERSION")..."
        "$INSTALL_BIN" --init 2>&1 || _warn "Failed to build images (non-fatal, post-build CI may fail)"
    fi

    if [[ "$FLAG_CI_FULL" == true ]]; then
        _step "Running post-build status smoke..."
        if TILLANDSIAS_STATUS_CHECK_BIN="$INSTALL_BIN" \
            _run_litmus_phase post-build e2e /tmp/litmus-post-build.log; then
            _info "Post-build status smoke passed"
            _record_ci_phase post-build post-build-status-smoke pass /tmp/litmus-post-build.log
        else
            # RECORD THE RED BEFORE EXITING. The guard has a red channel
            # (`red:release-tier:`) and it can only ever fire if a failing phase
            # leaves a record; exiting silently would make every non-green tier
            # run indistinguishable from one that never happened.
            _record_ci_phase post-build post-build-status-smoke fail /tmp/litmus-post-build.log
            _error "Post-build status smoke failed"
            exit 1
        fi

        _step "Running runtime residual litmus..."
        RUNTIME_STATUS_FILE="$SCRIPT_DIR/target/convergence/runtime-phase.status"
        mkdir -p "$(dirname "$RUNTIME_STATUS_FILE")"
        rm -f /tmp/litmus-runtime.log
        if podman_runtime_health_probe; then
            if _run_litmus_phase runtime e2e /tmp/litmus-runtime.log; then
                printf 'PASS\n' >"$RUNTIME_STATUS_FILE"
                _info "Runtime residual litmus passed"
                _record_ci_phase runtime runtime-residual-litmus pass /tmp/litmus-runtime.log
            else
                printf 'FAIL\n' >"$RUNTIME_STATUS_FILE"
                _record_ci_phase runtime runtime-residual-litmus fail /tmp/litmus-runtime.log
                _error "Runtime residual litmus failed"
                exit 1
            fi
        else
            printf 'SKIP\n' >"$RUNTIME_STATUS_FILE"
            # A skipped runtime phase is recorded as skipped, not omitted. The
            # run still covered the tier's shape (the reader's coverage rule
            # counts the phase), and the verdict line it prints says `skip`, so a
            # reader can tell "runtime was not exercised on this host" from
            # "runtime passed" — which dropping the record would hide.
            _record_ci_phase runtime runtime-residual-litmus skipped /tmp/litmus-runtime.log
            if [[ -f "$RUNTIME_STATUS_FILE" ]] && grep -q '^SKIP$' "$RUNTIME_STATUS_FILE"; then
                _warn "Runtime residual litmus skipped (host Podman runtime unhealthy)"
            fi
        fi

        _step "Generating evidence bundle..."
        # 2708-itkj: the generator is Lua since its port; it stays non-fatal.
        if DASHBOARD_FILE="$SCRIPT_DIR/target/convergence/centicolon-dashboard.json" \
            _run_lua_decider "scripts/lua/generate-evidence-bundle.lua" --reuse-ci-results; then
            _info "Evidence bundle generated for convergence validation"
        else
            _warn "Evidence bundle generation failed (non-fatal)"
        fi
    fi

    # 765-dfry: flush install-stage phase records (portable-launcher build,
    # image ensure, status smoke, evidence bundle) so a --ci-full --install
    # run's wall clock is attributable from the timing records alone.
    _phase_emit_timing

    # If --install is the only remaining flag, exit
    if [[ "$FLAG_RELEASE$FLAG_TEST$FLAG_CHECK$FLAG_CLEAN$FLAG_CI$FLAG_CI_FULL$FLAG_REMOVE$FLAG_WIPE" == "falsefalsefalsefalsefalsefalsefalsefalse" ]]; then
        exit 0
    fi
fi

# Test build
if [[ "$FLAG_TEST" == true ]]; then
    # --no-fail-fast (order 829-g4xf) and the feature pass (order 831-wmn4).
    # Both exist because the count this prints did not mean what it said. BOTH
    # FIGURES BELOW WERE MEASURED ON MACOS (2026-08-19) and neither is this
    # host's:
    #
    #   cargo test --workspace                 -> 801 passed,  1 failed   [macOS]
    #   cargo test --workspace --no-fail-fast  -> 1911 passed, 8 failed   [macOS]
    #
    # Cargo runs test binaries sequentially and STOPS at the first one that
    # fails, so more than half the workspace never ran and seven failures were
    # invisible behind the first. A truncated run and a complete one look
    # identical except for totals nobody knows in advance.
    #
    # LINUX'S FAILURE SET IS 1, NOT 8 — and that 8 sat here unattributed until
    # 2026-08-21. Measured on THIS host at f9ee195a9, same command, complete
    # run:
    #
    #   cargo test --workspace --no-fail-fast  -> 1894 passed, 1 failed,
    #                                             10 ignored              [Linux]
    #
    # The one failure is proxy_cache_policy's
    # bumped_origin_tls_and_signed_url_logs_fail_closed (also measured red on
    # 2026-08-20 at 81d2315f5, so it predates this cycle). The other seven were
    # macOS's and arrived with that host's merge. An unattributed count in a
    # shared file is how a real Linux regression gets waved through as a
    # known-bad baseline, so every figure here names the host it came from.
    #
    # THE VERDICT IS A RATCHET, NOT CARGO'S EXIT CODE. cargo exits non-zero for
    # that one standing failure, so this dispatch was red on a clean tree and
    # its exit code carried no information about THIS change. What carries
    # information is whether the failure SET moved: a failure not named in
    # scripts/test-known-red.txt is a new regression, and a listed test that
    # PASSED is a stale entry that must be deleted. Both are red.
    #
    # PIPESTATUS, not `$?`: `cmd | tee f` returns TEE's status, and tee happily
    # succeeds while cargo is failing. The pipe costs `_run`'s phase accounting
    # for this step (the function body runs in a subshell); --test emits no
    # phase report, and a live-streamed transcript is worth more here than a
    # timing record nothing prints.
    _TEST_TRANSCRIPT="$SCRIPT_DIR/target/test-transcript-workspace.log"
    mkdir -p "$(dirname "$_TEST_TRANSCRIPT")"
    _step "Running tests..."
    _test_rc=0
    _run cargo test --workspace --no-fail-fast --manifest-path "$SCRIPT_DIR/Cargo.toml" 2>&1 |
        tee "$_TEST_TRANSCRIPT" || _test_rc="${PIPESTATUS[0]}"
    if ! _test_baseline_verdict="$(_run_lua_decider "scripts/lua/check-test-baseline.lua" --from "$_TEST_TRANSCRIPT")"; then
        _error "$_test_baseline_verdict"
        _error "the workspace failure set moved (cargo rc=$_test_rc) — see the named tests above; transcript: $_TEST_TRANSCRIPT"
        _error "if a failure is genuinely pre-existing, file its issue and add its key to scripts/test-known-red.txt"
        exit 1
    fi
    _info "$_test_baseline_verdict"

    # `tray` and `listen-vsock` are NOT default features, so the plain pass
    # above compiles neither `mod tray` nor `mod vsock_server` — 139 of that
    # binary's 522 tests. They are not peripheral: one is the Linux tray's
    # control socket, the other the in-VM control wire's server half. A test
    # added there runs nowhere and the suite still counts it as coverage
    # (measured 2026-08-19: two new bound tests reported "0 passed; 383
    # filtered out", indistinguishable from a filter typo).
    #
    # local-ci.sh already runs the `tray` half for exactly this reason and
    # documents it at length; it does not run `listen-vsock`, which is why
    # this pass names both.
    #
    # Deliberately NOT routed through the baseline ratchet: no known-red entry
    # lives in this pass today, so strict is both correct and stricter. If one
    # ever does, wrap it the same way rather than deleting the entry.
    _step "Running feature-gated tests (tray, listen-vsock)..."
    _run cargo test -p tillandsias-headless --bin tillandsias \
        --features tray,listen-vsock --no-fail-fast \
        --manifest-path "$SCRIPT_DIR/Cargo.toml" 2>&1
    _info "Feature-gated tests passed"

    # Prune dangling images accumulated during the test
    _step "Pruning dangling podman images..."
    "$PODMAN_CTL" image prune -f 2>/dev/null && _info "Dangling images pruned" || true

    # If --test is the only remaining flag, exit
    if [[ "$FLAG_RELEASE$FLAG_CHECK$FLAG_CLEAN$FLAG_INSTALL$FLAG_CI$FLAG_CI_FULL$FLAG_REMOVE$FLAG_WIPE" == "falsefalsefalsefalsefalsefalsefalsefalse" ]]; then
        exit 0
    fi
fi

# Type-check only
if [[ "$FLAG_CHECK" == true ]]; then
    # Time the WHOLE --check (the pre-push gate, run every cycle) as a telemetry
    # side-channel (packet 682-emvg). The trap fires on any exit while set —
    # including a set -e abort when a sub-step fails — recording the real exit
    # code; it is cancelled at normal completion so a single record is emitted
    # and combined-flag runs do not over-count. NEVER alters the gate's exit.
    # 765-uti9: emit the preamble duration first — best-effort per the
    # 682-emvg contract, never alters the gate's exit.
    _gate_run_id_begin
    _kg_arm  # ORDER 2253-iher: no-op unless --keep-going
    timing_emit build-preamble check "${_PREAMBLE_T0:-$(timing_now_ms)}" 0 || true
    _CHECK_T0="$(timing_now_ms)"
    # 1915-gtph: a FAILED gate flushes its phase rows too — the gate that died
    # at minute 20 is the one whose minutes most need attributing.
    trap '_gate_rc=$?; _phase_emit_timing; timing_emit build-check check "$_CHECK_T0" "$_gate_rc"; _run_lua_decider scripts/lua/gate-tree-hygiene.lua psi gate-end 2>/dev/null || true' EXIT
    # ORDER 2150-qd38 (priority:build-speed): host pressure at both ends of the gate
    # and the checkout's untracked scratch, so a slow gate can say whether the
    # HOST or the TREE was the cause. ~0.1 s; a warning never blocks, and only
    # TILLANDSIAS_GATE_SCRATCH_REFUSE=1 turns >1 GB of scratch into a refusal.
    # Ported to scripts/lua/gate-tree-hygiene.lua: ONLY its exit 1 (the opt-in
    # refusal) stops the gate. A missing script runner answers could-not-run
    # with 3 and, like a warning, never blocks a land on its own.
    _run_lua_decider scripts/lua/gate-tree-hygiene.lua psi gate-start 2>/dev/null || true
    _hygiene_rc=0
    _hygiene_out="$(_run_lua_decider scripts/lua/gate-tree-hygiene.lua scratch 2>&1)" || _hygiene_rc=$?
    printf '%s\n' "$_hygiene_out"
    if [ "$_hygiene_rc" -eq 1 ]; then
        _error "the checkout carries more untracked scratch than TILLANDSIAS_GATE_SCRATCH_REFUSE allows (2150-qd38) — see the line above"
        exit 1
    fi
    # 1826-gi8e: hold the coordinator lane marker while the gate runs, so the
    # `coord heartbeat` stands down. The reader checks the pid, so an aborted
    # gate leaves a marker that no longer holds anything, and the EXIT trap
    # above stays untouched. Best-effort: it can never fail the gate.
    _LANE_MARKER="$SCRIPT_DIR/.cache/lane-markers/gate-$$"
    { mkdir -p "$SCRIPT_DIR/.cache/lane-markers" && printf '%s\n' "$$" > "$_LANE_MARKER"; } 2>/dev/null || true

    # ── Stamp memoization (order 765-tkq2) ────────────────────────────────
    #
    # `--check` runs 2-5x per cycle and the 2nd..5th are usually against an
    # identical tree: a cycle re-runs the gate after a ledger-only commit,
    # after the attestation commit, after a rebase. The gate is a pure
    # function of (tree bytes, toolchain), and the stamp already records
    # exactly that pair — so when both match a PASSING run, re-running cannot
    # produce a different verdict.
    #
    # WHY THE WHOLE GATE AND NOT THE EXPENSIVE STEPS. Memoizing individual
    # steps (clippy is ~17s of a ~20s gate) needs each step's INPUT SET —
    # which files that step's verdict depends on. The stamp makes no such
    # claim and cannot: it vouches for the tree as a whole. Inventing
    # per-step input sets here would duplicate the change-class taxonomy
    # 765-xpct is building and would be a scope claim with no verification
    # behind it. So this memo asserts exactly what the stamp already proves,
    # and nothing more; partial credit on a CHANGED tree stays with 765-xpct.
    #
    # This is the same trust pre-push already places in the stamp — it skips
    # the entire gate on a fresh one. Extending that trust to the gate's own
    # entry point is consistency, not a new assumption.
    #
    # SAFETY, in the order the failure modes matter:
    #   * only a GREEN run writes a stamp (_write_gate_stamp is reached only
    #     after every check passes), so a red gate can never be memoized;
    #   * memo-check is fail-closed on every unknown — legacy stamp, absent
    #     toolchain, scoped stamp, different dispatch, any digest drift;
    #   * combined dispatches never memoize: the guard below is the SAME
    #     "only flag" condition this block uses to decide whether to exit, so
    #     `--check --install` still runs the full gate and still installs;
    #   * TILLANDSIAS_FORCE_CHECK=1 bypasses unconditionally.
    #
    # The record is emitted as `build-check-memoized`, NOT `build-check`:
    # folding sub-second skips into the build-check series would drag
    # build_check_ms_avg down and misreport the gate's real cost, which is
    # the metric the velocity work steers by.
    if [[ "$FLAG_RELEASE$FLAG_TEST$FLAG_CLEAN$FLAG_INSTALL$FLAG_CI$FLAG_CI_FULL$FLAG_REMOVE$FLAG_WIPE" == "falsefalsefalsefalsefalsefalsefalsefalse" ]] &&
        [[ "${TILLANDSIAS_FORCE_CHECK:-0}" != "1" ]] &&
        [[ "$DEFER_INSTALL_UNTIL_CHECK" != true ]] &&
        [[ -f "$SCRIPT_DIR/scripts/gate-stamp.sh" ]]; then
        # A deferred `--check --install` (1237-f9dy) clears FLAG_INSTALL, so
        # without the guard above a fresh stamp exited 0 here and installed
        # nothing. A combined dispatch never memoizes.
        _memo_verdict="$(bash "$SCRIPT_DIR/scripts/gate-stamp.sh" memo-check check 2>/dev/null)" || _memo_verdict=""
        case "$_memo_verdict" in
            "ok:gate-fresh-except-plan "*)
                # ORDER 1127-waxf. The code is still vouched for; only the plan
                # ledger moved, and the stamp's digest deliberately cannot see
                # that (930-i6x4). Run exactly the guards that read those paths
                # and nothing else.
                #
                # WHY NOT JUST RE-GATE: a full gate for every fragment is the
                # cost 930-i6x4 removed, and re-imposing it here would trade one
                # defect for the nine-commits-inside-one-gate problem. WHY NOT
                # SKIP: these two guards are the only thing that reads a
                # fragment, and skipping them is how a 'completed' event beside
                # a status that folds 'ready' reached trunk on 2026-09-12 and
                # froze every host's gate for an hour.
                _info "ok:gate-fresh-except-plan (stamped ${_memo_verdict#ok:gate-fresh-except-plan })"
                _info "  Code is unchanged since that passing gate; the plan ledger moved, so the ledger guards run."
                if ! _run_lua_decider "scripts/lua/check-fragment-status-loss.lua" 2>&1; then
                    _error "a fragment declares a status the fold does not apply — write a status: LWW entry instead (plan/index.d/README.md)"
                    exit 1
                fi
                _info "Fragment status-loss check passed"
                # UNCONDITIONAL, and through the probe — never an `-x` on a
                # hardcoded target/ path. The exec bit is a CLAIM; running the
                # binary is evidence (721-nyev), and this arm's first draft got
                # that wrong in the one file check-plan-binary-probe-usage
                # does not scan (it walks scripts/ and the litmus corpus, not
                # build.sh) — so the guard written to refuse exactly this could
                # not see it. Filed separately; not worked around here.
                #
                # NO "SKIP IF ABSENT" BRANCH, because a missing binary is
                # already impossible at this line: check-fragment-status-loss.lua
                # ran above and exits 2 or 3 when none resolves, which the refusal
                # above turns into a failed gate. A conditional here would be a
                # second opinion on a question already settled — and the shape
                # of it, a skip that reads as a pass, is what this whole packet
                # is about.
                if ! _run bash -c '. "$0/scripts/plan-binary-probe.sh"
                    PLAN="$(resolve_plan_binary)" || PLAN=""
                    if [ -z "$PLAN" ]; then
                        echo "violation:plan-ledger-unverifiable:0" >&2
                        echo "  why: no runnable tillandsias-plan resolved, so the fold was not checked (1127-waxf)" >&2
                        echo "  remedy: build it (cargo build --release -p tillandsias-plan), then re-run" >&2
                        exit 2
                    fi
                    "$PLAN" check --strict-fragments' "$SCRIPT_DIR" 2>&1; then
                    _error "the plan ledger does not fold cleanly, or no binary could fold it (1127-waxf) — see the verdict above"
                    exit 1
                fi
                _info "Plan ledger check passed"
                # ORDER 1142-85zx. plan/issues/*.md joined the fast lane, so the
                # guard whose SUBJECT is that directory has to run here for the
                # same reason the two above do: the exclusion and the guard cover
                # the same paths in opposite directions, and a lane that skips
                # the guard is how a change reaches trunk unvalidated.
                #
                # Measured on yoga: 11ms. This arm exists to be cheap, and a
                # guard that costs a hundredth of a second is not the thing that
                # makes it expensive — the whole memoised-plan arm is seconds.
                if ! _run_lua_decider "scripts/lua/check-issue-citation-convention.lua" 2>&1; then
                    _error "a plan/issues record does not cite its subject as the convention requires (1142-85zx) — see the verdict above"
                    exit 1
                fi
                _info "Issue citation convention check passed"
                trap - EXIT
                timing_emit build-check-memoized-plan check "$_CHECK_T0" 0 || true
                exit 0
                ;;
            "ok:gate-fresh "*)
                _info "ok:gate-fresh (stamped ${_memo_verdict#ok:gate-fresh }; TILLANDSIAS_FORCE_CHECK=1 to re-run)"
                _info "  Tree bytes and toolchain are unchanged since that passing gate; nothing re-run."
                trap - EXIT
                timing_emit build-check-memoized check "$_CHECK_T0" 0 || true
                exit 0
                ;;
        esac
    fi

    # 765-evbt: export tray-crate build fingerprint overrides for non-artifact
    # lanes. These stabilize the build fingerprint across git activity during
    # --check, preventing unnecessary recompilations of downstream crates.
    # NEVER export in --install or --release — a staged artifact must carry
    # real provenance (guarded below). 920-ijwa: also WITHHOLD them when
    # --release rides alongside --check — the release guard is (correctly) a
    # hard refuse on any override value, so an unconditional export made the
    # perfectly legal `--check --release` combination fatal before it could
    # build anything.
    if [[ "$FLAG_RELEASE" != true ]]; then
        export TILLANDSIAS_GIT_SHA_OVERRIDE="non-artifact"
        export BUILD_COMMIT_SHA_OVERRIDE="non-artifact"
    fi

    _step "Checking Rust formatting..."
    if ! _run cargo fmt --check --all --manifest-path "$SCRIPT_DIR/Cargo.toml" 2>&1; then
        _error "Rust code not formatted: run 'cargo fmt --all'"
        exit 1
    fi
    _info "Formatting check passed"

    # ── FAST REFUSALS (order 1009-gccx) ─────────────────────────────────────
    #
    # ADD NEW SUB-SECOND GUARDS HERE, not at the end of the gate.
    #
    # THE DEFECT THIS CLOSES. Roughly a fifth to a third of gate runs end red,
    # and the checks that end them are decidable in milliseconds — but they used
    # to run AFTER everything expensive. Measured from the timing log, the five
    # guards below cost 12ms, 43ms, 92ms, 458ms and 869ms; they sat at build.sh
    # lines 2584-3210, behind the terminology dictionary (33s), the ruby
    # could-not-run check (23s), the plan archiver (23s), the plan-ledger tests
    # (18s) and the workspace suite (79s). So a tree whose only fault was a
    # dropped exec bit paid the entire gate to be told in 92ms.
    #
    # That is not hypothetical: on 2026-09-04 an awk rewrite dropped the exec
    # bit on scripts/local-ci.sh, and both macbookair and lenovinha lost a full
    # gate run to 731-d89b discovering it at the end. The same day cost yolanda
    # four re-runs (fmt, a clippy lint, 977-448j, 885-92iu) and the coordinator
    # four landing refusals.
    #
    # NOTHING IS REMOVED OR WEAKENED — the same checks run, with the same
    # negative controls, in a different order. Only the ORDER changes, so the
    # expensive phases run on a tree that has already passed the cheap ones.
    #
    # WHAT BELONGS HERE, and the line is measured rather than felt: a guard
    # whose median is UNDER A SECOND and which can decide from the working tree
    # alone. `checking plan/long-running.md matches the live multi_cycle set`
    # (251 LM-04) is deliberately NOT here — it measures 4.1s, which is more
    # than the clippy pass it would jump ahead of (2.3s), so hoisting it would
    # add more to every GREEN run than it saves on the red ones. If a guard here
    # ever grows past a second, it belongs back in the body.
    # ORDER 1063-363b: BASELINE THE TREE THE GATE IS ABOUT TO MEASURE.
    # On lenovinha 2026-09-05 something in the gates and litmus overwrote
    # scripts/plan-binary-probe.sh in the WORKING TREE with the contents of
    # check-fragment-status-loss.sh (since ported to Lua). That file is an instrument — half
    # the gate resolves the plan binary through it — so every verdict taken
    # after the write measured something other than the tree under test, and
    # said so confidently. 61ms against a 254s gate.
    _TRACKED_STATE="$(git rev-parse --absolute-git-dir 2>/dev/null)/tillandsias-tracked-baseline"
    _run_lua_decider "scripts/lua/check-tracked-files-unwritten.lua" snapshot "$_TRACKED_STATE" >/dev/null 2>&1 || true

    _step "Fast refusals: sub-second deciders before any compile (1009-gccx)..."

    # ORDER 1176-fn2p — CAN THIS HOST START THE EXPENSIVE PHASES AT ALL?
    #
    # A gate SIGKILLed for memory writes nothing: the log ends mid-line and a
    # reader cannot tell an OOM from a hang, which need opposite responses (wait
    # longer versus stop and hand off). Measured on lenovinha 2026-09-14: two
    # land attempts killed in clippy strict+listen-vsock, no verdict, LAND_EXIT
    # never set, and the 1047-h88p job cap ALREADY at its floor of one job --
    # there is no rung below one, so the cap had nothing left to say.
    #
    # THIS IS A LEGIBILITY FLOOR, NOT A CAPACITY PREDICTOR, and the distinction
    # is what keeps it from becoming a second cliff (1176-fn2p's first negative
    # control). The default is 1 GiB available against yoga's measured 11-12 GiB
    # at rest on a host that completes this gate routinely, so no host that
    # would have finished is refused here. It catches the START state; the OOM
    # post-mortem in _run catches the RUN state, which is the kind lenovinha hit.
    #
    # NOT A REFUSAL ON could-not-run. A host with no readable MemAvailable
    # (darwin, a stripped container) gets exit 3 and is waved past with a note:
    # refusing a gate because a probe could not read a file would be a capacity
    # claim from an instrument that never looked (965-sxec).
    # set -e-SAFE CAPTURE (macbookair, 2026-09-14, the 1175-wuwr class one day
    # later): this file runs under `set -euo pipefail`, and a bare
    # `_mem_out="$(…)"` whose probe exits 3 (darwin, a stripped container: no
    # /proc/meminfo) ABORTED THE GATE at this line — the case below, written
    # to wave exactly that host past, never ran, and every macOS land died at
    # "Fast refusals…" with a 606-byte log that read as a killed child.
    # `cmd || rc=$?` is the only capture that survives errexit; the consumer
    # fixture drives this block under set -e with a stub exiting 3 and
    # asserts the gate PROCEEDS.
    _mem_rc=0
    # ORDER 1471-8ydv — inside a WSL2 guest the floor refuses to judge its own
    # meminfo (1337-7jr5), because the Windows host is what reaps the gate.
    # with-wsl2-builder.sh samples the HOST's free memory on the Windows side
    # and forwards it here. Hand it to the floor as a one-line meminfo through
    # the floor's existing judged path, so a WSL gate is guarded again. Unset
    # (every non-WSL host) leaves the call exactly as it was.
    # (No case/esac here: the consumer fixture cuts this block at its first
    # four-space `esac`.)
    _mem_src=""
    if [[ "${TILLANDSIAS_GATE_HOST_MEMAVAILABLE_KB:-}" =~ ^[0-9]+$ ]]; then
        _mem_src="$(mktemp "${TMPDIR:-/tmp}/gate-host-meminfo.XXXXXX")" \
            && printf 'MemAvailable:   %s kB\n' "$TILLANDSIAS_GATE_HOST_MEMAVAILABLE_KB" > "$_mem_src" \
            || _mem_src=""
    fi
    _mem_out="$(bash "$SCRIPT_DIR/scripts/check-gate-memory-floor.sh" ${_mem_src:+--meminfo-from "$_mem_src"} 2>&1)" || _mem_rc=$?
    [ -n "$_mem_src" ] && rm -f "$_mem_src"
    case "$_mem_rc" in
        0) _info "${_mem_out%%$'\n'*}" ;;
        1) _error "${_mem_out%%$'\n'*}"
           printf '%s\n' "$_mem_out" >&2
           exit 1 ;;
        *) _warn "${_mem_out%%$'\n'*} — the memory floor could not be evaluated here; the gate proceeds unguarded by it (1176-fn2p)" ;;
    esac

    # ORDER 1141-vf9w — is another gate already using this checkout?
    #
    # ADVISORY BY DEFAULT, and deliberately so. A cancelled gate could outlive
    # its launcher and keep running against this tree (the wrapper now
    # propagates termination, but a survivor from before that fix, from a kill
    # -9, or from a host where propagation cannot run, still holds the
    # checkout). Reporting it HERE is worth a lot -- it is the cheapest possible
    # place to learn that the verdict you are about to spend six minutes on may
    # be raced.
    #
    # It does not REFUSE yet because this discriminator has been wrong three
    # times in two cycles and twice only a measurement caught it, and a wrong
    # refusal on this line stops every Linux host rather than one. Promotion is
    # a flag (TILLANDSIAS_COMPETING_GATE_ADVISORY=0), pinned by the fixture, to
    # be flipped on fleet evidence rather than on confidence -- the same staging
    # check-portability-idioms (now scripts/lua/) argues for itself.
    # DELIBERATELY UNFLAGGED. By the time this runs on a Silverblue or WSL host
    # we are INSIDE the dispatch, where the host-side wrapper is unreadable (or,
    # on WSL, has no /proc entry at all), so any verdict from here is a guess —
    # and the guess it made was to accuse every gate of being its own
    # competitor. Without --host-side the check now says so and stops. On a host
    # that does NOT re-exec, this is the host side, and wiring the assertion
    # here is the follow-up rather than a silent widening.
    #
    # ORDER 1221-vkbj: it now SAYS WHICH SILENCE, and this caller reads the code.
    #
    # The context is decided on TILLANDSIAS_WRAPPER_MARK (2031-z4rm; the retired
    # TILLANDSIAS_WRAPPER_TOKEN is still read), not on container
    # markers. The markers are the enumeration this check already inverted away
    # from — yolanda measured a WSL distro with TOOLBOX_PATH, container,
    # /run/.toolboxenv, /run/.containerenv and /.dockerenv ALL absent while
    # genuinely inside a dispatch, so a marker sweep answers "undispatched"
    # there and lies. The token is a positive fact about OUR wrapper, which is
    # the only dispatch this check has an opinion about: with-tillandsias-builder.sh
    # exports it into the dispatched process, so its presence here means a
    # tillandsias wrapper ran, and its absence means none did.
    #
    # Still advisory, still no --host-side from here: see the long note in
    # check-no-competing-gate.sh about why asserting from an undispatched gate
    # would manufacture a vacuous clean.
    if [ -n "${TILLANDSIAS_WRAPPER_MARK:-${TILLANDSIAS_WRAPPER_TOKEN:-}}" ]; then
        _cg_ctx=dispatched
    else
        _cg_ctx=undispatched
    fi
    _cg_rc=0
    _run bash "$SCRIPT_DIR/scripts/check-no-competing-gate.sh" \
        --caller-context "$_cg_ctx" 2>&1 || _cg_rc=$?
    case "$_cg_rc" in
        0) : ;;                       # answered clean, or advisory-downgraded
        1) echo "  advisory: a competing gate was reported above (1141-vf9w)" ;;
        2) echo "  CALLER CONTRACT BUG at this call site (1150-q462): the competing-gate check refused the way it was invoked. This is NOT a substrate limit and will not fix itself — read the line above and fix build.sh." ;;
        3) : ;;                       # cannot answer here; the cause line says which
        *) echo "  UNKNOWN competing-gate exit code $_cg_rc — the four-code grammar (1150-q462) has grown a fifth and this consumer does not know it. Do not read silence as clean." ;;
    esac
    unset _cg_ctx _cg_rc

    # ORDER 1313-w78k — the same check the plan-only lane runs, here so a GATED
    # land cannot carry what the cheap lane refuses. Tree-only, sub-second,
    # diff-scoped against the base ref.
    if ! _run_lua_decider "scripts/lua/check-fragment-ts-skew.lua" 2>&1; then
        _error "a ledger fragment carries a ts AHEAD of this host's clock — a future timestamp is not a backfill, it is an invented time (1313-w78k); see the verdict line above"
        exit 1
    fi

    if ! _run_lua_decider "scripts/lua/check-scorable-obligation-added.lua" 2>&1; then
        _error "this change files a packet with no scorable obligation — name a litmus:<test> in its verifiable_closure (977-448j)"
        exit 1
    fi

    if ! _run_lua_decider "scripts/lua/check-unique-bin-names.lua" 2>&1; then
        _error "two workspace crates declare the same [[bin]] name — they overwrite each other in target/ and tests run the wrong binary (1043-kvvn)"
        exit 1
    fi

    if ! _run_lua_decider "scripts/lua/check-workspace-members-used.lua" 2>&1; then
        _error "a workspace member has no dependent, no binary and no allowlist reason, or a crates/ directory has no Cargo.toml (2080-8i25)"
        exit 1
    fi

    if ! _run_lua_decider "scripts/lua/check-smoke-agent-prompt-is-minimal.lua" 2>&1; then
        _error "a smoke skill hands its forge agent the /meta-orchestration loop — a smoke spends one short turn on the shared hosted model (1941-smkp)"
        exit 1
    fi

    # ORDER 1958-yfib. Tillandsias is GPL-3.0-or-later; a file of ours declaring
    # another licence, or an image leaving the OCI licence label to its base
    # layer (measured: tillandsias-inference shipped fedora-minimal's MIT), is
    # refused. Vendored upstream files are listed in the guard with reasons.
    if ! _run_lua_decider "scripts/lua/check-own-licence-declarations.lua" 2>&1; then
        _error "a file of ours declares a licence other than GPL-3.0-or-later, or an image inherits its base image's licence label (1958-yfib) — see the refused: lines above"
        exit 1
    fi

    # ORDER 1958-yfib. The stack ledger (docs/credits/stack.v1.json) is generated
    # from cargo metadata, the Containerfiles, the lockfiles and the model
    # register. ADVISORY here: it is refreshed at each stable release (1958-jyfk),
    # not on every dependency bump, so a stale ledger warns and does not red the gate.
    if ! _run_lua_decider "scripts/lua/build-stack-ledger.lua" --check 2>&1; then
        _warn "advisory: docs/credits/stack.v1.json is stale against the sources of truth — regenerate with \`tillandsias-plan script run scripts/lua/build-stack-ledger.lua\` (refreshed at each stable release, 1958-jyfk)"
    fi
    # ORDER 2702-id3t. ...but a change that ADDS or REMOVES a crate or an image
    # regenerates it in the same PR: #2065 added a crate without one and every
    # gate after it printed the stale line for a change none of them made.
    # Scoped to this tree's own diff, so trunk-wide staleness blocks nobody.
    if ! _run_lua_decider "scripts/lua/check-stack-ledger-scoped.lua" 2>&1; then
        _error "this diff adds or removes a crate or an image and docs/credits/stack.v1.json is stale — regenerate it in this PR (2702-id3t); see the refused: line above"
        exit 1
    fi

    # ORDER 1484-uf29. The typed Lua runner is the decision path. Every input
    # is named here rather than discovered by the evaluator or a manifest.
    if ! _run_lua_decider "scripts/lua/source-agreements.lua" \
        tray_process_naming crates/tillandsias-macos-tray/src/diagnose.rs 2>&1; then
        _error "the --diagnose field that observes a PROCESS is named for a VM again (980-ja2m) — see the verdict line above"
        exit 1
    fi

    # STEP_LUA deliberately takes no arguments. Keep this one explicit inline
    # invocation rather than widening the gate-step data API for named inputs.
    if ! _run_lua_decider "scripts/lua/source-agreements.lua" \
        dev_embed_model_agreement images/default/config-overlay/mcp/lib-dev-env.sh \
        scripts/dev-inference-ensure.sh 2>&1; then
        _error "the dev embedding model disagrees between callers (1087-h2z9) — see the verdict line above"
        exit 1
    fi

    if ! _run_lua_decider "scripts/lua/check-issue-citation-convention.lua" 2>&1; then
        _error "a newly added plan/issues citation names a source LINE (881-29me) — see the verdict line above"
        exit 1
    fi

    if ! _run_lua_decider "scripts/lua/check-script-exec-bits.lua" 2>&1; then
        _error "a script is invoked by path but tracked non-executable (731-d89b) — see the verdict line above"
        exit 1
    fi

    # ORDER 1234-zade. `@trace order:<id>` had no resolver: validate-traces.lua
    # detects ghost traces for `spec:` and never looks at `order:`, though the
    # documented annotation carries both. Order UNIQUENESS was gated among filed
    # packets and order EXISTENCE was not, so ten fabricated citations landed in
    # one night and every gate passed them.
    #
    # BELONGS IN THE FAST LANE, unlike its closure-guard sibling: this reads the
    # ledger FILES directly rather than resolving a built tillandsias-plan, so it
    # cannot degrade into the no-op that hoisting 885-92iu produced on a cold
    # tree. It refuses with `blocked:` if the ledger read yields nothing, which
    # is the difference between a clean tree and a broken instrument.
    if ! _run_lua_decider "scripts/lua/check-order-citations-resolve.lua" 2>&1; then
        _error "an @trace cites an order that names no packet (1234-zade) — an invented suffix on a real order reads as legitimate and resolves to nothing; see the verdict line above"
        exit 1
    fi

    # Order 1842-2q4g: the ghost-trace ratchet, asked in the fast lane so the
    # preflight door (source 5 of _preflight_roster) refuses a @trace naming an
    # absent spec in seconds. It used to run only at the end of the full gate:
    # #607 lost ~64 minutes to `spec:forge-container`. Measured 0.3 s.
    if ! _run_lua_decider "scripts/lua/check-ghost-traces.lua" 2>&1; then
        _error "a @trace names a spec that does not exist, or the ghost baseline is stale (1842-2q4g) — see the spec named above"
        exit 1
    fi

    # NOT HERE: check-declared-closures-added.sh (885-92iu). It was hoisted in
    # the first cut of 1009-gccx and that was WRONG — caught by yoga, confirmed
    # by measurement here. It resolves a built `tillandsias-plan` and, when the
    # binary is absent, emits `note: tillandsias-plan not built — declared-closures
    # gate skipped` and PASSES. Nothing builds that binary before this phase, so
    # hoisting it converted a gate into a no-op on any cold tree: exactly the
    # "wired in name only" state this order exists to remove, introduced by the
    # order itself. It stays in the body, after the workspace build, where it
    # has a binary to resolve.
    #
    # THE RULE THIS ADDS to "median under a second, decidable from the working
    # tree alone": a guard that DEGRADES TO A SKIP when a build artefact is
    # missing must not be hoisted above the build. Speed is not the only axis —
    # a faster check that cannot fail is worse than a slow one that can.

    # 2706-pxc6: Lua since its port. _run_lua_decider refuses (never skips) with
    # no plan binary, so this stays a fast guard that can fail.
    if ! _run_lua_decider "scripts/lua/check-litmus-pin-claims.lua" 2>&1; then
        _error "a litmus pin claim does not resolve or execute (721-77yu) — see the verdict line above"
        exit 1
    fi

    # 972-umik: tree-only, sub-second, and it ratchets the number of files
    # deciding whether the control wire is encrypted. Belongs in the fast phase
    # by both of lenovinha's criteria — it reads the tree and it can FAIL.
    # PORTED to Lua (1526-gv3t): scripts/lua/check-secure-wire-single-reader.lua.
    if ! _run_lua_decider "scripts/lua/check-secure-wire-single-reader.lua" 2>&1; then
        _error "a new reader of TILLANDSIAS_SECURE_CONTROL_WIRE appeared (972-umik) — see the verdict line above"
        exit 1
    fi
    # 1053-a7qr: a cheatsheet `sources:` anchor must name the file that
    # DECLARES the order. Tree-only, sub-second, and it can fail — the fast
    # phase by lenovinha's two criteria. Nothing read these anchors before:
    # a fixture naming a nonexistent file AND a nonexistent order passed both
    # the ghost-trace gate and trace-coverage.sh, because those scan `@trace`
    # ANNOTATIONS and frontmatter is a different field.
    # PORTED to Lua (1526-gv3t): scripts/lua/check-cheatsheet-source-anchors.lua.
    if ! _run_lua_decider "scripts/lua/check-cheatsheet-source-anchors.lua" 2>&1; then
        _error "a cheatsheet anchors an order to a file that does not declare it (1053-a7qr) — see the verdict line above"
        exit 1
    fi
    # ORDER 2080-kkki: a staged cheatsheet without a Provenance section is refused unless the floor
    # lists it, and the floor only shrinks (28 of 254 on 2026-11-27).
    if ! _run_lua_decider "scripts/lua/check-cheatsheet-provenance.lua" 2>&1; then
        _error "a cheatsheet the forge reads has no Provenance section, or the floor did not shrink (2080-kkki) — the REFUSED lines are above"
        exit 1
    fi

    _step "Checking the enclave membership list matches the code (245 P8)..."
    # PORTED to Lua (1527-v7cy): scripts/lua/check-enclave-membership-documented.lua.
    if ! _run_lua_decider "scripts/lua/check-enclave-membership-documented.lua" 2>&1; then
        _error "an enclave attach site is undocumented, or the spec names one that is gone (245 P8) — see the verdict line above"
        exit 1
    fi
    _info "Enclave membership documentation check passed"
    # 1762-bano: the enclave CA (a year, unconstrained: squid signs real domains
    # with it) is never installed in a HOST trust store; only 1761-bvyn's
    # name-constrained preview CA may be, on a line marked host-trust-ok.
    _step "Checking no host trust store gets the enclave CA (1762-bano)..."
    if ! _run_lua_decider "scripts/lua/check-enclave-ca-not-host-trusted.lua" 2>&1; then
        _error "host code installs a CA into a host trust store (1762-bano) — see the site lines above"
        exit 1
    fi
    _info "Host trust-store check passed"
    _info "Fast refusals passed"

    # 765-uti9 quick win (velocity audit F3): the dedicated `cargo check
    # --workspace` step was fully subsumed by the clippy pass below — same
    # virtual-manifest workspace, a strict SUPERSET of targets (--all-targets),
    # -D warnings failing on every diagnostic check would report, and
    # _require_host_build_tools hard-requires clippy-driver so no host can run
    # check but not clippy. The two also share no fingerprints (clippy drives
    # its own compiler), so the removed step was a full second frontend pass.
    # Type errors now surface under the clippy banner.
    # double_must_use is allowed ONCE, in Cargo.toml [workspace.lints.clippy]
    # (1572-dmus), not by a flag here: a flag reached build.sh and local-ci.sh
    # but never scripts/build-macos-tray.sh, so the lanes disagreed.
    # ORDER 2440-8893: both passes skip against a daily full proof when nothing that COMPILES
    # IN changed (_CARGO_CLIPPY_INPUTS: rust, the manifests and toolchain, every include*!
    # target and build.rs read, scanned with --compile-only and held by step 954). Clippy
    # runs nothing, so a run-time read is not its input. The type-check stays covered: the
    # workspace test pass, which never skips, compiles every target.
    # shellcheck disable=SC2086 — the declared inputs are words by design.
    if _class_may_skip cargo-clippy-strict $_CARGO_CLIPPY_INPUTS; then
    # shellcheck disable=SC2086
    _class_skip_line cargo-clippy-strict $_CARGO_CLIPPY_INPUTS
    else
    _step "Running clippy (strict; includes the workspace type-check)..."
    _run cargo clippy --all-targets --manifest-path "$SCRIPT_DIR/Cargo.toml" -- -D warnings 2>&1
    _info "Clippy passed"
    fi

    # shellcheck disable=SC2086
    if _class_may_skip cargo-clippy-listen-vsock $_CARGO_CLIPPY_INPUTS; then
    # shellcheck disable=SC2086
    _class_skip_line cargo-clippy-listen-vsock $_CARGO_CLIPPY_INPUTS
    else
    _step "Running clippy (strict + listen-vsock)..."
    _run cargo clippy --all-targets --manifest-path "$SCRIPT_DIR/Cargo.toml" -p tillandsias-headless --features listen-vsock -- -D warnings 2>&1
    _info "Clippy (listen-vsock) passed"
    fi

    # ORDER 2958-m2ya: the tray feature set (what --install ships) and the musl
    # target were built by no clippy pass, so `render_claims` (dead outside
    # tests under tray) and a deprecated `libc::time_t` (musl only) sat red on
    # trunk for anyone who ran them. Same inputs and class gate as above.
    # shellcheck disable=SC2086
    if _class_may_skip cargo-clippy-tray $_CARGO_CLIPPY_INPUTS; then
    # shellcheck disable=SC2086
    _class_skip_line cargo-clippy-tray $_CARGO_CLIPPY_INPUTS
    else
    _step "Running clippy (strict + tray)..."
    _run cargo clippy --all-targets --manifest-path "$SCRIPT_DIR/Cargo.toml" -p tillandsias-headless -p tillandsias-metrics --features tillandsias-headless/tray -- -D warnings 2>&1
    _info "Clippy (tray) passed"
    fi
    # The musl target exists only where it is installed (the Linux builder);
    # elsewhere the pass says it did not run, by name.
    _musl_targets="$(rustup target list --installed 2>/dev/null || true)"
    # shellcheck disable=SC2086
    if _class_may_skip cargo-clippy-musl $_CARGO_CLIPPY_INPUTS; then
    # shellcheck disable=SC2086
    _class_skip_line cargo-clippy-musl $_CARGO_CLIPPY_INPUTS
    elif [[ $'\n'"$_musl_targets"$'\n' != *$'\n'x86_64-unknown-linux-musl$'\n'* ]]; then
    _info "not-run:cargo-clippy-musl:target-not-installed — x86_64-unknown-linux-musl is not installed here"
    else
    _step "Running clippy (strict, musl: tray, then listen-vsock)..."
    _run cargo clippy --manifest-path "$SCRIPT_DIR/Cargo.toml" -p tillandsias-headless --bin tillandsias --features tray --target x86_64-unknown-linux-musl -- -D warnings 2>&1
    _run cargo clippy --all-targets --manifest-path "$SCRIPT_DIR/Cargo.toml" -p tillandsias-headless --features listen-vsock --target x86_64-unknown-linux-musl -- -D warnings 2>&1
    _info "Clippy (musl) passed"
    fi

    # ORDER 1488-m96k: the headless crate WITHOUT its default features (no
    # vault). No pass built this set, so it drifted from 35 to 64 errors
    # unseen (2026-09-15 to 2026-12-10). Same inputs and class gate as above.
    # shellcheck disable=SC2086
    if _class_may_skip cargo-clippy-no-default-features $_CARGO_CLIPPY_INPUTS; then
    # shellcheck disable=SC2086
    _class_skip_line cargo-clippy-no-default-features $_CARGO_CLIPPY_INPUTS
    else
    _step "Running clippy (strict, headless without default features)..."
    _run cargo clippy --all-targets --manifest-path "$SCRIPT_DIR/Cargo.toml" -p tillandsias-headless --no-default-features -- -D warnings 2>&1
    _info "Clippy (no default features) passed"
    fi

    # ORDER 835-kjuv: this step was `cargo run -q -p tillandsias-plan -- check`,
    # a cold DEBUG build of a binary cycle-preflight had already built in
    # release — 1050 s of a 1072 s gate on yoga, to run a check that costs
    # 0.1 s prebuilt. The shared probe (721-nyev) resolves the release binary
    # and ensure_fresh_plan_binary rebuilds it ONLY when a source file is
    # newer: the same contract the fragment-events-land step below relies on.
    # No fresh binary and no cargo is a refusal, never a pass.
    _step "Checking plan ledger integrity (tillandsias-plan check)..."
    if ! _ledger_check_bin="$(cd "$SCRIPT_DIR" && . scripts/plan-binary-probe.sh && ensure_fresh_plan_binary)"; then
        _error "plan ledger check could not run: no fresh tillandsias-plan resolves (cargo build --release -p tillandsias-plan, or scripts/cycle-preflight.sh)"
        exit 1
    fi
    case "$_ledger_check_bin" in ./*) _ledger_check_bin="$SCRIPT_DIR/${_ledger_check_bin#./}" ;; esac
    if ! _run "$_ledger_check_bin" check 2>&1; then
        _error "plan/index.yaml failed integrity check: run '$_ledger_check_bin check' for details"
        exit 1
    fi
    _info "Plan ledger check passed"

    # ── The test baseline (2026-08-20 archive-sweep regression) ───────────
    #
    # An archive sweep moved 550 packets out of plan/index.yaml. `--check` was
    # green every run, so were archive-plan-packets.sh --check (both
    # invariants), check-fragment-status-loss.sh, and two hand-written
    # acceptance assertions. Seven tests in `-p tillandsias-plan --lib` were
    # red the whole time: the expert system could no longer ANSWER about an
    # archived packet, and a real query returned `unsupported: no packet in
    # the ledger matches any token`. NONE of those gates runs cargo test — it
    # lived only in the --test dispatch, which the pre-push gate never calls.
    # It was caught by accident, taking an unrelated baseline for a pending
    # merge.
    #
    # A ledger SHAPE gate cannot see a CAPABILITY loss. So the smallest suite
    # that can is now part of the gate that runs every cycle.
    #
    # SCOPE IS DELIBERATE: `-p tillandsias-plan --lib` only, 10.4s measured in
    # this gate on 2026-08-21 (203 tests), and it is exactly where the
    # regression was — the same suite went 180/0 pre-sweep, 173/7 post-sweep
    # and 180/0 after the revert, at the 180 tests it held on 2026-08-20. The
    # FULL workspace suite stays in --test: it is minutes long and --check runs
    # 2-5x per cycle, which is how a gate gets bypassed.
    #
    # The fixture runs first (0.1s, hermetic). A ratchet that cannot go red is
    # indistinguishable from a passing one — the whole failure class this
    # block exists for — and the fixture is what proves both directions still
    # fail. Its own non-vacuity is proven by mutation, in its header.
    # Host identity seeds work selection on every host in the fleet, and its
    # two vendor-detection traps ("VGA compatible controller" contains `ati`;
    # "Non-VGA unclassified device" contains `vga`) are invisible on any single
    # box — they only misfire on hardware that machine does not have. The
    # fixture is hermetic for exactly that reason.
    # set-field writes the ledger's LWW channel, and it has now emitted
    # unparseable YAML twice from two different value shapes (832-698m's
    # colon-space, then a multi-line block scalar indented under its own key).
    # Both times it printed `ok:` and the pre-push gate was the only thing that
    # noticed. A writer that reports success while corrupting an append-only
    # record needs a fixture, not a third incident.
    # WHOLE-OVERLAY, not diff-scoped. check-added-fragments-parse.sh refuses a
    # push that ADDS an unreadable fragment, and check-fragment-status-loss.lua
    # already wrote the caveat down: a fragment damaged by MERGE is outside it.
    # On 2026-08-23 git rename detection paired two hosts' set-field fragments
    # after concurrent compactions and wrote conflict markers into both; they
    # presented as renames, so the diff-scoped gate could not see them.
    # A typo'd packet_id does not corrupt anything and does not fail anything —
    # the fold refuses the fragment, the file survives, and the record is
    # invisible. One sat here for fourteen hours being reported on every
    # compaction while three cycle reports called it a benign refusal.
    _step "Checking every fragment event lands on a real packet..."
    # ORDER 1021-a944. The script distinguishes could-not-run (exit 2, no fresh
    # plan binary) from a real violation (exit 1, orphan events) on purpose.
    # A bare `if ! _run` collapses both into one branch and reports the
    # violation message for a run where the instrument never executed — an
    # UNEARNED RED that sends the reader chasing a misfiled packet_id that does
    # not exist. Follow the archiver's exit-code discipline (923-ws3r): capture
    # the true code and name the could-not-run case with the script's own
    # verdict line plus the remedy, so a gate that cannot RUN a check never
    # asserts what the check would have found (965-sxec).
    # FOLLOW-UP to 43e33dd5d: TEE the output and echo the script's OWN verdict
    # line rather than naming its cause in this file. The landed text hardcoded
    # "no fresh plan binary", which is correct today because the script's exit-2
    # grammar has exactly one cause — and is a second place for the two to
    # disagree the moment it gains another. The archiver's branch reads its
    # cause out of the log for the same reason (965-sxec).
    # ORDER 1631-6w8z: the decider is Lua now, and runs INSIDE a tillandsias-plan,
    # so it cannot judge that binary's currency (a stale binary vouching for
    # itself). The .sh called ensure_fresh_plan_binary before `compact`; that
    # call is HERE now, before any plan binary runs, and the decider is handed
    # the fresh binary through TILLANDSIAS_PLAN_BIN, which _run_lua_decider's
    # resolver honours. No fresh binary is the same exit-2 could-not-run.
    # Exit 3 is _run_lua_decider's own could-not-run (no script runner).
    _events_land_rc=0
    _events_land_log="$(mktemp "${TMPDIR:-/tmp}/tillandsias-fel.XXXXXX")"
    if ! _events_land_bin="$(cd "$SCRIPT_DIR" && . scripts/plan-binary-probe.sh && ensure_fresh_plan_binary)"; then
        # affordance-ok: read by the exit-2 branch below, which prints it as the cause with the cycle-preflight remedy
        echo "blocked:fragment-events-land:no-fresh-plan-binary" | tee "$_events_land_log"
        _events_land_rc=2
    else
        case "$_events_land_bin" in ./*) _events_land_bin="$SCRIPT_DIR/${_events_land_bin#./}" ;; esac
        TILLANDSIAS_PLAN_BIN="$_events_land_bin" _run_lua_decider "scripts/lua/check-fragment-events-land.lua" 2>&1 | tee "$_events_land_log" || true
        _events_land_rc="${PIPESTATUS[0]}"
    fi
    if [ "$_events_land_rc" -eq 2 ] || [ "$_events_land_rc" -eq 3 ]; then
        _error "check-fragment-events-land COULD NOT RUN (exit $_events_land_rc) — this says NOTHING about whether any event lands on a packet; the instrument is what needs repair (1021-a944). Verdict: $(tr -d '
' < "$_events_land_log" | tail -n 1)"
        _error "remedy: scripts/cycle-preflight.sh rebuilds the plan binary for this tree, or run 'cargo build --release -p tillandsias-plan' in this locus"
        rm -f "$_events_land_log"
        exit 1
    elif [ "$_events_land_rc" -ne 0 ]; then
        _error "an event is attached to no packet — invisible, not merely unfolded"
        rm -f "$_events_land_log"
        exit 1
    fi
    rm -f "$_events_land_log"
    _info "All fragment events land"

    # ORDER 1021-a944. The fixture for the branch above. It pins the VERDICT
    # TEXT, not the exit code alone: build.sh failed the same way either way and
    # what regressed is what this call site SAYS — it named the silent-loss
    # class on a run where the check never executed. A test that checked only
    # the code would have stayed green through the incident.
    _step "Checking a fragment-events check that could not run never claims what it would have found (1021-a944)..."
    if ! _run_lua_decider "scripts/lua/test-fragment-events-land-callsite.lua" 2>&1; then
        _error "the fragment-events could-not-run path regressed (1021-a944) — a gate that cannot RUN a check must never assert what the check would have FOUND"
        exit 1
    fi
    _info "Fragment-events could-not-run verdict fixture passed"

    _step "Checking the whole-overlay fragment guard's negative controls..."
    if ! _run_lua_decider "scripts/lua/test-all-fragments-intact.lua" 2>&1; then
        _error "the fragment-integrity guard cannot distinguish valid YAML, parse damage, and conflict markers"
        exit 1
    fi
    _info "Fragment-integrity fixture passed"
    _step "Checking the sanctioned YAML reader is present here (746-htj9)..."
    if ! _run_lua_decider "scripts/lua/test-yaml-reader-availability.lua" 2>&1; then
        _error "no sanctioned YAML reader in this environment, or the load-failure verdict collapsed into the divergence verdict (720-24u6)"
        exit 1
    fi
    _info "YAML reader available and its verdicts stay distinct"

    _step "Checking the wsl.exe transport can carry an exit status (1155-jurn)..."
    if ! _run_lua_decider "scripts/lua/test-wsl-exec-channel-carries-exit-status.lua" 2>&1; then
        _error "the exit-status canary is wrong: a check that probes the local shell cannot see a transport that drops the status written in the argument string"
        exit 1
    fi
    _info "Exit-status canary sound"

    _step "Checking set-field emits valid YAML for every value shape..."
    if ! _run_lua_decider "scripts/lua/test-set-field-yaml-shapes.lua" 2>&1; then
        _error "set-field can write an unparseable ledger fragment — the ledger is append-only"
        exit 1
    fi
    _info "set-field YAML-shape fixture passed"

    # ORDER 877-mynm's fixture, wired 2026-08-25. It shipped INVOKED BY NOTHING:
    # named only in a comment inside the hook it guards and in plan prose, so
    # `grep -Rl` saw the name and nothing ever ran the file. A negative control
    # nobody executes cannot protect the hole it names (calmecacpilli).
    #
    # The guard-activation audit (then scripts/audit-guard-activation.sh, now
    # scripts/lua/audit-guard-activation.lua) did not catch it for two reasons, both
    # worth knowing: its population is the 76 `check-*` guards, so `test-*`
    # fixtures are not audited at all; and its own source (line ~74) records that
    # it decides activation by `grep -Rl <basename>`, which cannot tell an
    # invocation from a mention. 6.2s, and it guards the plan-only fast lane —
    # the path a widening is about to make busier (889-twhe).
    # RE-WIRED 2026-08-26 after the fixture was made parity-independent
    # (d678058ea). Verified here before restoring the call, in BOTH parities:
    # ambient stamp PRESENT 11/11, ambient stamp ABSENT 11/11, stamp restored
    # afterwards. The history below is kept because the failure mode is subtle
    # and the next author should not have to rediscover it.
    #
    # WAS UNWIRED BRIEFLY, by the same host that wired it in at b5f6399cc, because
    # the fixture was NOT HERMETIC and wiring it exposed that to the trunk's only
    # gate.
    #
    # MEASURED on macuahuitl: with a valid .git/tillandsias-gate-stamp present the
    # fixture reports 8 passed / 2 failed; with the stamp removed, 10 passed / 0
    # failed. Arm 7 pipes a synthetic outgoing ref through the REAL
    # pre-push-local-gate.sh against a scratch bare repo and asserts a refusal —
    # but the hook resolves the stamp from the AMBIENT repository, finds this
    # checkout's valid stamp, and correctly accepts. The arm then reports "a real
    # outgoing ref was accepted without gating" while observing nothing but its
    # own contamination. Independently found and isolated by yoga.
    #
    # WHY THIS MATTERS MORE THAN A FLAKY TEST: the gate WRITES its stamp at the
    # END of a run, so a tree whose last gate was RED runs green and a tree whose
    # last gate was GREEN runs red. A gate that alternates on an unchanged tree
    # makes "re-run it and see" return whichever answer the parity lands on, and
    # a single green stops being evidence of anything.
    #
    # THE DEFECT IS LATENT AND PREDATES ME — the fixture landed 292ff7607
    # (877-mynm, pirria) on 2026-08-25 and was orphaned, invoked by nothing.
    # calmecacpilli was right that a negative control nobody executes cannot
    # protect the hole it names, and I was right to wire it; I was wrong not to
    # check that it was safe to EXERCISE first. Making an unexercised thing
    # exercised without verifying it is hermetic is its own instance of tonight's
    # class.
    #
    # AND THE OBVIOUS FIX WAS WRONG — recorded because it nearly shipped. Both
    # yoga and I proposed isolating the guard into the scratch repo via
    # GIT_DIR/GIT_WORK_TREE. yoga implemented it and found it makes arms 7 and 8
    # pass VACUOUSLY: in a hermetic scratch repo the guard finds no gate
    # machinery, takes its nothing-to-gate path, and accepts everything, so the
    # arms assert nothing at all. The gate would have gone green with two arms
    # measuring nothing. They reverted it.
    #
    # The arms invoke a real checkout DELIBERATELY — that is what makes them mean
    # anything. The contamination was never the real checkout; it was that the
    # STAMP's presence varies with what the host last did. So the landed fix makes
    # that variable a constant rather than hiding from it: hold the ambient stamp
    # aside for the arms that need its absence, and restore it on every exit path
    # including INT/TERM. Arm 9 (pirria's design) asserts arm 7's verdict is
    # IDENTICAL whichever way the stamp happens to be, so a future leak fails
    # loudly instead of flipping silently.
    # 877-mynm's pre-push empty-ref-list fixture is gate step 950 (2173-inst).

    # ORDER 1194-davi. The advisory itself runs from the LAND path (a land that
    # adopts a valid stamp skips this gate entirely, 1174-u5wp), but its fixture
    # belongs in BOTH gates. Wired here as well as in local-ci.sh deliberately:
    # at 0.15s hermetic it is far too cheap to justify a declared divergence,
    # and 1087-h2z9's ratchet is for differences worth keeping, not for ones
    # nobody measured.
    _step "Checking the cross-platform unrunnable-arm advisory (1194-davi)..."
    if ! _run_lua_decider "scripts/lua/test-unrunnable-platform-arms.lua" 2>&1; then
        _error "the cross-platform arm advisory regressed — an author can again break an arm their gate cannot run, with no signal"
        exit 1
    fi
    _info "cross-platform unrunnable-arm advisory fixture passed"

    # ORDER 1218-25z3. The advisory runs from the RELEASE path
    # (release-preflight.sh), not from this gate; its fixture belongs in both
    # gates, where fixtures run. Hermetic apart from two real-history arms that
    # read this repo's own log, and those skip rather than fail when a tag is
    # absent from a shallow clone.
    # 1218-25z3's must-ship-next advisory fixture is gate step 951 (2173-inst).

    # ORDER 1369-sjbc and 1380-zmpi: the unstable-installer default and the
    # PENDING ACTIONS banner fixtures moved to gate steps 405 and 404 (Lua, 2111-inst).

    # ORDER 970-7fqk. The stale-stamp refusal names paths whose CONTENT moved,
    # on the same axis the staleness decision uses, and keeps the mtime list as
    # the live-writer hint 864-q7dm built it to be. Hermetic: every arm stamps
    # in a throwaway repo, never this checkout.
    _step "Checking the stale-stamp refusal names content movers (970-7fqk)..."
    if ! _run_lua_decider "scripts/lua/test-gate-stamp-names-content-movers.lua" 2>&1; then
        _error "the stale-stamp refusal regressed — it can again name files that are not the cause and omit the one that is"
        exit 1
    fi
    _info "stale-stamp content-mover fixture passed"

    # Sibling advisory, same surface and same strength (order 914-nkc4). The
    # README release-ledger distillation policy was documented in two places
    # with its destination line already present, and NOTHING RAN IT — measured
    # at 19 rows against its own ~10 threshold, with no row ever distilled. The
    # fixture's teeth are HISTORICAL REFS: the live table sits AT threshold, so
    # a run against HEAD can only print ok:, and a check that only ever prints
    # ok: on a healthy tree cannot be told from a broken one.
    _step "Checking the release-ledger distillation advisory (914-nkc4)..."
    if ! _run_lua_decider "scripts/lua/test-ledger-distillation-advisory.lua" 2>&1; then
        _error "the ledger-distillation advisory regressed — the release ledger can again outgrow its own policy with nothing reporting it"
        exit 1
    fi
    _info "release-ledger distillation advisory fixture passed"

    # Order 1226-jb8y. 872-c9nd's salvage net saved macbookair's finished work
    # when its gate could not pass — and the work sat on origin for hours
    # because nobody queried the refs. Making that query routine then produced
    # two confidently WRONG answers in opposite directions before a right one:
    # ancestry is not integration, three-dot overcounts, two-dot overcounts far
    # worse, and "differs" is not "outstanding". The fixture's first arm pins
    # the false negative the script itself shipped with — a ref lookup that
    # silently finds nothing reads exactly like "nothing is stranded".
    # 1226-jb8y's salvage audit fixture is gate step 952 (2173-inst).

    # TWO GUARDS THAT EXISTED, WERE BROKEN, AND WERE INVOKED BY NOTHING.
    #
    # Found by pirria 2026-09-03 by sweeping every fixture that inits a repo
    # AND drives git: 20 such fixtures, 5 of which also reference hooks, of
    # which these two FAILED. Both failed for the core.hooksPath reason — a
    # forge sets it globally, git then replaces .git/hooks outright, and a
    # fixture that installs its own hook silently measures nothing. Fourth
    # and fifth instances of that class in one day.
    #
    # THE PART THAT MATTERS MORE THAN THE FIX: neither was wired here, so a
    # forge whose gate had just gone green stayed green with two of its own
    # guards broken. A gate cannot report on a check it never invokes. This
    # is the uninvoked-guard shape audit-guard-activation exists to catch,
    # reached from the other side — not a guard an audit noticed nobody had
    # wired, but one discovered because it was ALSO broken and nothing said
    # so. An unwired guard does not merely fail to protect: it ROTS, and the
    # longer it sits the likelier it is already broken when someone wires it.
    #
    # COST, measured before deciding rather than asserted: 435 ms and 631 ms,
    # 1.07 s combined against a 109 s gate — 0.98%. pirria declined to wire
    # them because gate time is a real cost on the floor and this was a scope
    # decision rather than a side effect of their bug fix; that was right, and
    # with the number in hand it is not a close call. Note the second one pins
    # the gate STAMP scope (887-bz88) — the guard whose weakening was refused
    # hours earlier the same day, sitting unwired and broken the whole time.
    # ORDER 2118-9kqp: test-check-credential-channel (now Lua, 2794-3bsv) (860-g798) runs ONCE, in
    # gate step 350-1903-djsq, under the sentinel session bus.

    # ORDER 1903-djsq — gnome-keyring-daemon aborted DURING full gates
    # (macuahuitl 2026-10-25 20:36, 20:51, 2026-10-26 02:01 PDT; lenovinha
    # 2026-10-26 01:03 PDT; the 1265-8qr6 shape) because credential fixtures
    # inherited the operator's session bus. This runs each against a sentinel
    # dbus-daemon and fails on any bus event. Exit 3 = no dbus-daemon here
    # (macOS); its static arm still fails with 1.
    # ORDER 2118-9kqp: this check is gate step 350-1903-djsq now, and it runs
    # the eight credential fixtures once each (their verdicts and their bus).

    # The brew autoinstall shim must not re-enter itself (966-rq7f). `brew` is a
    # Ruby program and `ruby` is a shimmed tool, so an unguarded shim recurses:
    # measured at 3663 live processes on a floor forge — 89.4% of its pid
    # ceiling — from an ordinary check that merely probed for ruby, installing
    # nothing. The fixture is hermetic (a fake brew, no network, its own depth
    # stop) because a test for a fork bomb must not be one.
    _step "Checking the brew shim re-entrancy guard (966-rq7f)..."
    if ! _run_lua_decider "scripts/lua/test-brew-shim-reentrancy.lua" 2>&1; then
        _error "the brew shim re-entrancy guard regressed — a tool probe can fork until it hits the pid ceiling"
        exit 1
    fi
    _info "brew shim re-entrancy fixture passed"

    # A cycle that attests must not refuse the checkout to its own successor
    # (899-q9di). Wired here rather than left standing because an uninvoked
    # guard is the shape audit-guard-activation exists to catch — and because
    # the defect it pins was MEASURED on this host: the hourly fire was refused
    # by pid 2393229, its own $PPID, a live harness that had already emitted a
    # valid MO-FULL. The fixture's negative controls (cases 2 and 4) are the
    # load-bearing half: they fail if the fix ever widens into "reclaim a lock",
    # which would retire 873-zcim while every positive case stayed green.

    _step "Checking the checkout-lock attested-release fixture (899-q9di)..."
    if ! _run_lua_decider "scripts/lua/test-cycle-lock-attested-release.lua" 2>&1; then
        _error "the checkout-lock attested-release fixture regressed — either a finished cycle strands its lock again, or the lock stopped refusing concurrent agents"
        exit 1
    fi
    _info "checkout-lock attested-release fixture passed"

    # ORDER 1137-da83. Belt for the litmus binding's braces, and deliberately
    # the same wiring as the attested-release fixture above rather than a new
    # pattern. A fixture reaches the gate by ONE of two routes — an explicit
    # line here, or a litmus binding under openspec/litmus-bindings.yaml — and
    # scripts/test-*.sh is NOT globbed, so a fixture with neither is a file
    # rather than a gate. This one pins what a caller reads from a REFUSED
    # land: three false claims in one hour came from reading that verdict
    # through `| tail`, the worst of them accusing land-on-platform-branch.sh
    # of the exact defect its header exists to prevent.
    _step "Checking the land-verdict-through-a-pipe fixture (1137-da83)..."
    if ! _run_lua_decider "scripts/lua/test-land-verdict-through-a-pipe.lua" 2>&1; then
        _error "the land-verdict pipe fixture regressed — either the land tool stopped exiting 3 and naming a refused gate, or the trap it documents changed shape and the row's guidance is now wrong"
        exit 1
    fi
    _info "land-verdict-through-a-pipe fixture passed"

    # The release runbook must not prescribe pushing the tag before the
    # back-merge (898-zhf3). That order is UNEXECUTABLE with the pre-push hook
    # installed — creating the tag locally is enough for the monotonicity guard
    # to resolve it as "latest release" and refuse the branch's pre-release
    # VERSION, and the back-merge that fixes it was prescribed afterwards.
    # Measured during the v0.4.260826.1 cut. The pressure at that point is
    # toward --no-verify, on the one ref where bypassing the gate ships.
    # Evidence capture must not be truncated by its own display (899-6pwv).
    # Arms 1 and 2 reproduce the two original incidents with the original
    # idioms, so if `tee|head` ever stops truncating — or the pipe-status rule
    # changes — this fails and tells us the helper's premise moved.
    _step "Checking the evidence capture helper (899-6pwv)..."
    if ! _run_lua_decider "scripts/lua/test-capture-helper.lua" 2>&1; then
        _error "capture.sh regressed — evidence files can be silently truncated by the excerpt that displays them"
        exit 1
    fi
    _info "capture helper fixture passed"

    # `expire-claims --list-live` must NAME every in_progress packet it counts
    # (905-wjfj). The count and the rows had different sources: the summary
    # counted all in_progress, the rows came from a claim-event filter, and a
    # packet that was fresh but unclaimed fell through every bucket — observed
    # on two hosts an hour apart as `in_progress=1` with zero rows. The arm that
    # matters is the fresh-unclaimed one; it fails against the pre-fix binary.
    _step "Checking expire-claims --list-live names what it counts (905-wjfj)..."
    if ! _run_lua_decider "scripts/lua/test-expire-claims-list-live-rows.lua"; then
        _error "--list-live is counting in_progress packets it will not name — the sibling-overlap step built on it is blind again"
        exit 1
    fi
    _info "expire-claims --list-live rows fixture passed"

    # `expire-claims` must not mutate unless asked (1067-24q6). It defaulted to
    # write mode, so asking what it would do RELEASED another host's claim —
    # three independent hosts did it in one day, each catching it only by
    # reading `git status` afterwards. The victim is by construction a host that
    # is not present to object. Both directions are pinned: bare invocation
    # leaves the ledger byte-identical, and --write still expires a genuinely
    # stale claim, because "writes nothing" is trivially satisfied by breaking
    # the reaper and would silently delete 641-e2qa criterion 2.
    _step "Checking expire-claims writes only when asked (1067-24q6)..."
    if ! _run_lua_decider "scripts/lua/test-expire-claims-write-is-opt-in.lua" 2>&1; then
        _error "expire-claims mutates without an explicit --write, or --write no longer expires — a read probe can release another host's lease"
        exit 1
    fi
    _info "expire-claims write-is-opt-in fixture passed"

    # The release-runbook tag-order fixture moved to gate step 916-2262-bke7 (Lua).

    # ORDER 1140-i6ct. The HERMETIC half only. The live fixture
    # (scripts/lua/test-vault-shutdown-forwards-sigterm.lua) stops a real container and is
    # deliberately NOT wired here — 1140-i6ct says in as many words that
    # wiring it would red every host whose image is behind trunk. This drives
    # its classifier with injected values, so it needs no podman and cannot
    # red on a stale enclave. Its arm 3 is the one that matters: a vintage
    # check that short-circuited the measurement would make the live fixture
    # unable to fail at all.
    _step "Checking the vault-shutdown classifier keeps all four outcomes reachable (1140-i6ct)..."
    if ! _run_lua_decider "scripts/lua/test-vault-shutdown-fixture-classifier.lua" 2>&1; then
        _error "the vault shutdown fixture can no longer tell a stale image from the 1134-u934 defect — or can no longer fail at all"
        exit 1
    fi
    _info "vault-shutdown classifier fixture passed"

    _step "Checking the promote-stable evidence gate and dry-run..."
    if ! _run_lua_decider "scripts/lua/test-promote-stable-evidence-gate.lua" 2>&1; then
        _error "promote-stable's gate or its --dry-run regressed — this script flips an outward-facing release channel"
        exit 1
    fi
    _info "promote-stable gate + dry-run fixture passed"

    _step "Checking host-identity derivation..."
    if ! _run_lua_decider "scripts/lua/test-derive-host-identity.lua" 2>&1; then
        _error "host identity derivation is wrong — every host's work seed depends on it"
        exit 1
    fi
    _info "Host-identity fixture passed"

    _step "Checking the test-baseline ratchet's own fixture..."
    if ! _run_lua_decider "scripts/lua/test-check-test-baseline.lua" 2>&1; then
        _error "the test-baseline ratchet's fixture failed — the gate below cannot be trusted to go red"
        exit 1
    fi
    _info "Test-baseline fixture passed"
    _step "Checking blocking-counts --epic reproduces the selector's frontier (1081-gynk)..."
    if ! _run_lua_decider "scripts/lua/test-blocking-counts-epic.lua" 2>&1; then
        _error "blocking-counts --epic no longer reproduces the selector's frontier blocking= — a coordinator checking a figure cannot tell wrong from mis-asked (1081-gynk)"
        exit 1
    fi

    # Order 843-624y. Compaction is the ONE ledger operation that can destroy:
    # everything else here is append-only. Both compaction paths used to report
    # every LOADED fragment as consumed and the caller deleted exactly that
    # list, so a fragment the fold could not absorb was removed having
    # contributed nothing. A v0.4 release-gate closure went that way
    # (9d12276ca^, order 735-6iki) and 1,144 fragment files have been deleted
    # across history with nothing distinguishing folded from eaten.
    #
    # Hermetic — the fixture builds its own ledger under mktemp and never
    # touches plan/, which matters more than usual for a test of a deleter.
    _step "Checking compaction deletes only what it folded (843-624y)..."
    if ! _run_lua_decider "scripts/lua/test-compaction-coverage.lua" 2>&1; then
        _error "compaction would delete fragments it never folded — that is silent data loss"
        exit 1
    fi
    _info "Compaction coverage fixture passed"

    # Order 851-cduu. The instrument gate for every ledger check in this file:
    # a stale tillandsias-plan does not fail, it answers wrong (measured twice
    # on 2026-08-23 — yolanda's WSL gate cache, macuahuitl's mid-cycle pull).
    # ensure_fresh_plan_binary's point-of-use contract is what stands between
    # those checks and a binary built for another checkout; this fixture pins
    # the contract hermetically.
    _step "Checking point-of-use instrument freshness (851-cduu)..."
    if ! _run_lua_decider "scripts/lua/test-plan-binary-freshness.lua" 2>&1; then
        _error "ensure_fresh_plan_binary broke its contract — a stale instrument could pass for HEAD"
        exit 1
    fi
    _info "Instrument freshness fixture passed"

    # Order 1267-uafx. The same lane's REMEDY line: a fresher candidate is
    # named only if it RUNS, so the WSL gate's Linux ELF is never recommended
    # to a Windows host whose .exe it sits beside.
    _step "Checking the stale-binary remedy names only a runnable binary (1267-uafx)..."
    if ! _run_lua_decider "scripts/lua/test-plan-binary-remedy-names-only-a-runnable-binary.lua" 2>&1; then
        _error "the plan-only lane's remedy named a binary that cannot run on this host"
        exit 1
    fi
    _info "Runnable-remedy fixture passed"

    # 920-tqhs. The negative control for the populate_hot_paths fail-loud
    # change: with /opt/cheatsheets unwritable by a lane user, the entrypoint
    # lifecycle trace must NAME the copy failure (never the old unconditional
    # success line) and tellme must still answer from the shipped
    # /opt/cheatsheets-image bundle. Root-gated — a host without root, runuser,
    # or the /opt fixtures prints "skip: ..." and exits 0; the skip is the
    # point, not the gate.
    _step "Checking populate_hot_paths silent-failure regression (920-tqhs)..."
    if ! _run_lua_decider "scripts/lua/test-populate-hot-paths-negative-control.lua" 2>&1; then
        _error "populate_hot_paths silence regressed — an unwritable hot mount could break tellme with a success trace again"
        exit 1
    fi
    _info "Populate hot paths negative control fixture passed"

    # Order 859-b2zc. Host identity must resolve WITHOUT a `hostname` binary —
    # no Fedora image this project runs ships one, so five scripts that
    # re-derived the chain inline were blind in the forge and in both WSL
    # distros. The forge case is the one that hid: `unavailable:` is the single
    # verdict that asks nobody to do anything, so the capability gate never
    # once prompted it.
    _step "Checking capability-row host resolution (859-b2zc)..."
    if ! _run_lua_decider "scripts/lua/test-capability-row-check.lua" 2>&1; then
        _error "check-capability-row cannot resolve a host without \`hostname\` — the forge goes silent again"
        exit 1
    fi
    _info "Capability-row host-resolution fixture passed"

    # ORDER 1172-dyvd. The guard above proves the host can NAME itself; this one
    # proves the probe will not SPEAK for it out of a stale binary.
    # host-capability-probe.lua's resolver admitted any candidate whose
    # `--inference-tier` exited 0, which proves a binary runs and nothing about
    # whether it knows the vocabulary the ledger is written in — and that script
    # writes the ledger. Measured on yolanda: an Aug-29 PE answered rc 0 and
    # published a row saying the host had no GPU and no NPU; it has both, and
    # the matrix routes on that row. Wired here rather than only as a litmus
    # because scripts/test-*.sh is not globbed and a fixture reaching the gate
    # by neither route is a file, not a gate.
    _step "Checking the probe refuses a stale candidate (1172-dyvd)..."
    if ! _run_lua_decider "scripts/lua/test-probe-refuses-stale-candidate.lua" 2>&1; then
        _error "host-capability-probe.lua would publish a capability row from a binary it cannot show is current — the matrix routes on that row"
        exit 1
    fi
    _info "Probe stale-candidate refusal fixture passed"

    # Order 889-ewvt. The guard above proves the host can NAME itself. This one
    # proves the row it publishes is still TRUE: check-capability-row printed
    # `ok:capability-row-reported:yoga` all night over a row advertising an
    # ollama engine the host did not have, and that false row routed the
    # authoritative release gate to a host that could not run it. A missing row
    # routes nothing; a false row routes confidently and wrongly.
    _step "Checking capability-row truth dimension (889-ewvt)..."
    # 2807-srgq: the .sh's built-in `fixture` mode is now a Lua behaviour fixture.
    if ! _run_lua_decider "scripts/lua/test-check-capability-row.lua" 2>&1; then
        _error "the capability-row truth fixture broke — a stale row can be consumed as a current fact again"
        exit 1
    fi
    _info "Capability-row truth fixture passed"
    _step "Checking common.shell runs embedded shell as a file with empty stdin, strict, and its pilot names a shell that cannot run (2775-rq38)..."
    if ! _run_lua_decider "scripts/lua/test-common-shell.lua" 2>&1; then
        _error "common.shell or its pilot (check-no-python-scripts.lua) lets a stdin-reading child eat the script, or reads a missing shell as an answer (2775-rq38)"
        exit 1
    fi
    _step "Checking common.git keeps git's answer apart from no answer, ignores a decoy GIT_DIR, and lands a push only by ls-remote (2777-8kch)..."
    if ! _run_lua_decider "scripts/lua/test-common-git.lua" 2>&1; then
        _error "common.git answered about the wrong repository, called a rejected push landed, or check-committable-branch read a missing git as a repo state (2777-8kch)"
        exit 1
    fi
    _step "Checking mo-full-attest's Lua port agrees with the .sh on every check and self scenario (2779-h9hn)..."
    if ! _run_lua_decider "scripts/lua/test-mo-full-attest-parity.lua" 2>&1; then
        _error "mo-full-attest.lua and mo-full-attest.sh disagree on a scenario, or the Lua stopped naming a git that cannot run (2779-h9hn)"
        exit 1
    fi
    _step "Checking no new script hands a shell its script on stdin or as a string (2775-rq38, shrink-only)..."
    if ! _run_lua_decider "scripts/lua/check-raw-shell-sites-ratchet.lua" 2>&1; then
        _error "raw-shell-sites ratchet: a new raw <shell> -s/-c site, or the floor lists a fixed one (scripts/portability/raw-shell-sites-floor.txt)"
        exit 1
    fi
    _step "Checking common.proc types process outcomes and its pilot refuses a git that cannot run (2768-ys8s)..."
    if ! _run_lua_decider "scripts/lua/test-common-proc-outcome.lua" 2>&1; then
        _error "common.proc or its pilot (check-added-test-is-referenced.lua) reads a process that never ran as an answer (2768-ys8s)"
        exit 1
    fi
    _step "Checking no new decider calls proc.run without reading its outcome (2768-ys8s, shrink-only)..."
    if ! _run_lua_decider "scripts/lua/check-proc-outcome-ratchet.lua" 2>&1; then
        _error "proc-outcome ratchet: a new decider ignores proc.run's outcome, or the floor lists a fixed one (scripts/portability/proc-outcome-unread-floor.txt)"
        exit 1
    fi
    _step "Checking plan_lua_run refuses a host that cannot run Lua by name, and local-ci's pilot archives could-not-run (2770-4fk6)..."
    if ! _run_lua_decider "scripts/lua/test-plan-lua-run.lua" 2>&1; then
        _error "plan_lua_run (scripts/plan-binary-probe.sh) or local-ci.sh's dead-env pilot reads a runner that never ran as an answer (2770-4fk6)"
        exit 1
    fi
    _step "Checking the capability probe resolves a debug-only build (1154-6big)..."
    if ! _run_lua_decider "scripts/lua/test-resolve-probe-finds-a-debug-binary.lua" 2>&1; then
        _error "host-capability-probe.lua no longer finds ./target/debug/tillandsias — a debug-built host reports no binary while one runs (1154-6big)"
        exit 1
    fi
    _step "Checking headless integration tests reach production code (1138-qvjf)..."
    if ! _run_lua_decider "scripts/lua/check-integration-tests-reach-production.lua" 2>&1; then
        _error "a headless integration test reaches nothing outside its own file — it can only test its own mocks (1138-qvjf)"
        exit 1
    fi
    _step "Checking the MO-FULL attestation checker's Lua port agrees with the .sh (2764-phiz)..."
    if ! _run_lua_decider "scripts/lua/test-check-mo-full-attestations.lua" 2>&1; then
        _error "check-mo-full-attestations.lua and .sh disagree on a ledger, or one stopped refusing a bad one (2764-phiz)"
        exit 1
    fi
    _step "Checking the pre-push lane refuses by name when the attestation checker cannot run (2764-sbrf)..."
    if ! _run_lua_decider "scripts/lua/test-pre-push-mo-full-lane.lua" 2>&1; then
        _error "the plan-only lane no longer refuses an attestation push by name when its Lua checker or runner is missing or stale (2764-sbrf)"
        exit 1
    fi
    _step "Checking the image-build convergence test's Lua port agrees with the .sh (2765-38p7)..."
    if ! _run_lua_decider "scripts/lua/test-image-build-convergence-parity.lua" 2>&1; then
        _error "test-image-build-convergence .lua and .sh disagree on a world, or one stopped refusing a broken build-image.sh (2765-38p7)"
        exit 1
    fi

    # Order 823-u3k9. check-mcp-expert-health.lua launches its OWN server from
    # the registration, so it validates the FILE and reads green by construction
    # over a long-lived process running pre-fix code — measured on macuahuitl
    # 2026-08-18, where 799-j4xd's fix was in the file and not in the server the
    # session actually reached. This fixture pins the join that can see it.
    _step "Checking the live MCP server build join (823-u3k9)..."
    if ! _run_lua_decider "scripts/lua/test-mcp-live-build.lua" 2>&1; then
        _error "the live-build join broke — a stale MCP server can read healthy again"
        exit 1
    fi
    _info "Live MCP server build fixture passed"

    # Order 965-hz3f. The forge lifecycle warms the tier's SELECTED model
    # before expert-serve reports ready, so a cold VRAM load is not charged
    # against a tier budget that only ever promised inference latency
    # (measured on an RTX A5000: 7b 23353ms cold vs 938ms warm, 14b 9996ms vs
    # 1474ms — both warm figures inside Quick's 3000ms). The SELECTION is the
    # part that can be wrong silently: warming a 14b on the CPU floor would
    # recreate the very stall it removes on a GPU. Wired here so the policy
    # cannot ship as a guard nobody invokes (the 865-n8vq shape).
    _step "Checking the tier-model warm selection (965-hz3f)..."
    if ! _run_lua_decider "scripts/lua/test-warm-tier-model.lua" 2>&1; then
        _error "the tier-model warm selection regressed — the CPU floor could be handed a model it cannot serve in-budget"
        exit 1
    fi
    _info "Tier-model warm selection fixture passed"

    # Order 448. images/default/cheatsheets/ is a TRACKED copy derived from the
    # authored tree, so an authoring commit that omits it leaves every OTHER
    # host unable to push (the v5 pre-push hook refuses) while the author's own
    # commit succeeds — three measured instances, the latest 2026-09-02. The
    # commit-time guard re-syncs into the same commit; this pins it, including
    # the mutation arm that proves the drift is real without it.
    _step "Checking the commit-time cheatsheet image sync (448)..."
    if ! _run_lua_decider "scripts/lua/test-sync-image-cheatsheets-for-commit.lua" 2>&1; then
        _error "the commit-time cheatsheet sync regressed — an authored cheatsheet can again strand every other host's push"
        exit 1
    fi
    _info "Commit-time cheatsheet sync fixture passed"

    # Order 969-nhh7. The forge installs the pre-commit/pre-push guards into
    # the PROJECT checkout, repo-local. This fixture cannot prove a hook fires
    # (the live negative control on the packet does that); it pins the property
    # whose regression silently undoes the fix — that the guards go repo-local
    # and the GLOBAL hooks dir is left alone. A global guard fires in every
    # repo on the box, which cost six litmus suites and a red gate on
    # 2026-09-01, so the obvious implementation is the known-bad one.
    _step "Checking the forge project guard-hook install (969-nhh7)..."
    if ! _run_lua_decider "scripts/lua/test-forge-project-guard-hooks.lua" 2>&1; then
        _error "the forge guard-hook install regressed — a forge may ship with no pre-push gate, or with a GLOBAL one that breaks every other repo"
        exit 1
    fi
    _info "Forge project guard-hook fixture passed"
    # Order 1442-wyf9: the same invariant from the installer's side — run in a
    # clone whose core.hooksPath is GLOBAL (any second clone inside a forge),
    # scripts/install-hooks.sh must refuse rather than arm the guards box-wide.
    if ! _run_lua_decider "scripts/lua/test-install-hooks-refuses-global-hookspath.lua" 2>&1; then
        _error "scripts/install-hooks.sh wrote into a GLOBAL core.hooksPath — that arms the guards in every repo on the box"
        exit 1
    fi

    # Order 748-tkjx. ./build.sh --check runs NO litmus (deliberate — the suite
    # is minutes and a gate that slow gets bypassed with --no-verify), so a
    # green gate plus the spec you happened to run can both pass over another
    # spec's broken pin. Measured twice: an edit to images/default/lib-common.sh
    # left litmus:startup-context-addendum-shape red through both on 2026-08-15,
    # and 921-vtf4 found three tests red back to af745f3fd on 2026-08-28. This
    # fixture pins the reverse map that lets an editor ask what to re-run.
    _step "Checking the file -> covering-litmus-specs query (748-tkjx)..."
    if ! _run_lua_decider "scripts/lua/test-litmus-covering-relay-scope.lua" 2>&1; then
        _error "the litmus coverage query broke — an editor of a shared file cannot learn which specs cover it"
        exit 1
    fi
    _info "Litmus coverage query fixture passed"

    # Order 925-erjs. A litmus step that asserts through `grep -A<N>` measures
    # FORMATTING: a comment inserted above the anchor reddens correct code, and
    # a window too narrow to reach the real arm greens a broken one. 25 such
    # windows across 15 tests were converted to structural ranges; the seven
    # that remain are argued in
    # openspec/litmus-tests/LINE-WINDOW-DISPOSITIONS.txt. ADVISORY, per
    # 634-39ik's recorded scope — enforcement never halts the line — but the
    # count must not silently grow back: it went from 21 to 23 in the one day
    # between filing the packet and starting it.
    _step "Reporting litmus line-window pins (925-erjs, advisory)..."
    _run_lua_decider "scripts/lua/check-litmus-line-windows.lua" 2>&1 || true
    _info "Litmus line-window report emitted"

    # Order 928-qm8k. A groundtruth case that asserts on ANSWER PROSE has a
    # verdict that belongs to the HOST, not to the answer: measured on yoga, the
    # same query yields a synthesised sentence with inference up and the raw
    # pasted section with it down. `answer_contains: "## Direction"` therefore
    # passed on retrieval-only hosts and failed on synthesising ones — three
    # hosts, three rounds, 24 hours. This grades the whole corpus under both
    # regimes and names any case whose verdict moves. ~4s; the deterministic
    # engines never touch the network.
    _step "Checking groundtruth cases grade the same with inference up or down (928-qm8k)..."
    if ! _run_lua_decider "scripts/lua/check-groundtruth-regime-invariance.lua" --strict 2>&1; then
        _error "a groundtruth case grades differently by inference regime — its verdict is a property of the host (928-qm8k)"
        exit 1
    fi
    _info "Groundtruth regime-invariance check passed"

    # Order 923-rmtw. containers.conf's [engine] env proxy block was written by
    # an init that could only CREATE it (its guard was a presence test), so
    # every host provisioned before 801-kqme kept a no_proxy list without
    # nix-cache — four days of phantom 883-ncrs "cache RSTs" and a broken e2e,
    # repaired BY HAND on two hosts. This fixture pins the converger that
    # removes the block and the check that would have caught the drift.
    _step "Checking the containers.conf proxy-env converger (923-rmtw)..."
    if ! _run_lua_decider "scripts/lua/test-containers-conf-proxy-env.lua" 2>&1; then
        _error "the containers.conf proxy-env check broke — a stale enclave proxy can strand fleet hosts again"
        exit 1
    fi
    _info "containers.conf proxy-env fixture passed"

    # Order 972-a8vh. --internal is what makes the enclave an enclave: without
    # it podman attaches a gateway and every member gets NAT egress, so the
    # proxy stops being the only way out. Three Rust paths passed the flag and
    # scripts/orchestrate-enclave.sh did not, so WHICH BINARY created the
    # network decided whether the isolation existed. The check covers the
    # deployed half too, because adding the flag reaches no host that already
    # has a network — creation is skipped for an existing one, so an unisolated
    # network survives every future launch (the same installed-base gap as the
    # containers.conf block above).
    _step "Checking the enclave network is internal (972-a8vh)..."
    if ! _run_lua_decider "scripts/lua/check-enclave-network-internal.lua" source 2>&1; then
        _error "a launcher creates the enclave network without --internal — the proxy would not be the only way out"
        exit 1
    fi
    _info "Enclave network internal check passed"

    # Order 971-7muc. A ledger write that silently deletes the words it is
    # quoting, while producing valid YAML and plausible prose, is invisible to
    # every other check here — validate-yaml, the ledger check and the
    # fragment-keys guard all pass the corrupted text. Only byte-identity sees
    # it, so this asserts it directly, and its negative control reproduces the
    # shell mangling that started the order.
    _step "Checking ledger prose round-trips byte-identically (971-7muc)..."
    if ! _run_lua_decider "scripts/lua/test-ledger-prose-roundtrip.lua" 2>&1; then
        _error "a ledger write alters the prose it was given — the record cannot be trusted to say what its author wrote"
        exit 1
    fi
    _info "Ledger prose round-trip passed"

    # The DEPLOYED half is host state, so it is REPORTED and never fatal: a
    # network created before this fix reds no build, because the repair is
    # `podman network rm`, not a code change, and failing here would make one
    # host's stale network every host's red build (699-dycj). The launcher
    # refuses to reuse it at the point where reuse would happen.
    _run_lua_decider "scripts/lua/check-enclave-network-internal.lua" check 2>&1 || true

    # Order 923-rmtw, shell half. A pasted copy of a Rust constant stops
    # tracking its source: run-forge-project.sh and orchestrate-enclave.sh each
    # carried their own no_proxy list, both frozen at pre-801-kqme values for
    # eleven days — naming git-service after the constant dropped it, missing
    # nix-cache after it gained it. One definition now, and this gate parses
    # main.rs rather than restating the value, so the next change to
    # ENCLAVE_NO_PROXY_BASE breaks the build instead of stranding the fleet.
    _step "Checking the enclave proxy list has one definition (923-rmtw)..."
    if ! _run_lua_decider "scripts/lua/test-enclave-proxy-lib.lua" 2>&1; then
        _error "the shell enclave proxy list drifted from ENCLAVE_NO_PROXY_BASE, or a script re-pasted it"
        exit 1
    fi
    _info "Enclave proxy list single-source check passed"

    # Order 858-ihcb. A benchmark that measures a warm prompt cache reports a
    # number that is wrong by 10x and looks plausible. This fixture inspects
    # the payloads the harness's REAL call sites put on the wire, because the
    # defect's second incarnation — a nonce counter incremented inside `$( )`,
    # which never advances in the parent — is invisible to any test that calls
    # the helper directly.
    _step "Checking bench prompt uniqueness (858-ihcb)..."
    if ! _run_lua_decider "scripts/lua/test-bench-prompt-uniqueness.lua" 2>&1; then
        _error "bench-inference-floor.lua can reach a measured call with a reused prompt — prefill numbers would be cache hits"
        exit 1
    fi
    _info "Bench prompt-uniqueness fixture passed"

    # PIPESTATUS, not `$?` — `cmd | tee f` returns TEE's status. The verdict is
    # the ratchet's, not cargo's: a failure not in scripts/test-known-red.txt
    # is a regression, a listed test that PASSED is a stale entry, and a listed
    # test this run never built is neither (the workspace's one known-red entry
    # lives in a different binary and is simply absent here).
    # `--lib` WAS HERE UNTIL 2026-08-22, and it made this ratchet blind to the
    # binary's own tests. Two of them — the pair asserting every dispatch arm
    # and every declared capability appears in the usage text — sat RED for
    # several cycles while `--check` reported green, because a subcommand added
    # earlier in the campaign was never documented. The ratchet's whole premise
    # is that no gate ran `cargo test`; scoping it to one target recreated that
    # blind spot inside the fix. Dropping `--lib` covers the bin and integration
    # targets too, and cost ~0.0s: the bin suite is 23 assertions of pure text.
    # ORDER 1003-444f. THE GATE NOW RUNS EVERY WORKSPACE CRATE'S SUITE, and
    # names the crates whose suites produced nothing.
    #
    # It used to run exactly ONE: `-p tillandsias-plan`. Measured on yoga
    # 2026-09-04 by appending a deliberately-failing test to
    # crates/tillandsias-core/src/ca_path.rs — the crate went red
    # (`test result: FAILED. 201 passed; 1 failed`) and a forced
    # `./build.sh --check` still returned rc=0. The same log printed
    # `Checking tillandsias-core` twice: the gate COMPILED the crate and
    # stopped one step short of running its suite. The coverage gap was one
    # flag wide, not an architectural absence.
    #
    # WHY --workspace RATHER THAN A LIST OF CRATES. The comment above records
    # that scoping the ratchet to one target recreated the blind spot inside
    # the fix; a hand-maintained crate list is that mistake with more entries,
    # and it goes stale silently the day someone adds a crate. `--workspace`
    # IS the derivation: cargo enumerates the members, so a new crate is
    # covered the day it lands rather than the day someone remembers it.
    #
    # WHAT IT COST, measured before it was written rather than defended after:
    # `cargo test --workspace --no-fail-fast` is 61s on this host against a
    # warm cache, versus a 103s gate. The crates were already being COMPILED by
    # the gate, so the marginal cost is running assertions, and most of these
    # suites are pure-assertion.
    #
    # --no-fail-fast is not optional here (829-g4xf). A suite that stops at its
    # first failure hides its own tail: yolanda's windows-tray crate concealed
    # TWO stale pins that way, the second invisible because the first aborted
    # the run. Running every crate is not enough if each one stops early.
    #
    # WHAT THIS TURNED UP THE FIRST TIME IT RAN, which is the packet's own
    # argument: two red targets in tillandsias-headless, invisible to every
    # gate for as long as they had been red.
    #   proxy_cache_policy::bumped_origin_tls_and_signed_url_logs_fail_closed
    #     — already in test-known-red.txt (845-7a88), so it becomes `tolerated`
    #       rather than a surprise; it had simply never been EXERCISED.
    #   tests::foreground_git_mirror_lanes_revoke_issued_approle_accessors_on_return
    #     — a stale COUNT pin, fixed in this commit. It asserted exactly 5 CLI
    #       dispatches wrap themselves in the vault-credential cleanup; the
    #       --ensure-enclave dispatch made it 6, and the assertion's own message
    #       says "a new dispatch that wraps itself in the cleanup is compliance,
    #       not drift". Same cause as the tray-contract pin fixed at ae85ee471
    #       (1022-y7kc cause 1) — one change, two stale pins, and this one sat
    #       in a target no gate ran.
    # ORDER 1484-uf29. This dedicated, uncached integration target invokes the
    # production `script run` CLI for every retained case. Keep it unfiltered:
    # a selected count of zero would otherwise certify no production decision.
    _step "Running Lua source-agreement production integration (1484-uf29)..."
    # ORDER 1843-idfv — ONE RETRY, ONLY ON THE INCREMENTAL-LINK SIGNATURE. This
    # target relinks the tillandsias-plan bin in the shared incremental cache,
    # and that cache can hold codegen units from two compilations: rust-lld then
    # fails "undefined hidden symbol … .llvm.<hash>" on a tree that links
    # cleanly from scratch. Land-queue run 4 (macuahuitl 2026-10-23) evicted
    # #608, #612, #613 and #614 this way; the same tree linked once the crate's
    # cache was cleared. 1803-pcap met the same signature and retries without
    # incremental; that is the remedy here. Any OTHER failure stays red.
    _lsa_log="$(mktemp "${TMPDIR:-/tmp}/lua-source-agreements.XXXXXX")"
    _lsa_rc=0
    _run cargo test -p tillandsias-plan --test lua_source_agreements \
        --manifest-path "$SCRIPT_DIR/Cargo.toml" -- --test-threads=1 >"$_lsa_log" 2>&1 || _lsa_rc=$?
    cat "$_lsa_log"
    if [ "$_lsa_rc" -ne 0 ] && grep -qE 'undefined hidden symbol|collect2: error: ld returned' "$_lsa_log"; then
        _info "retry:lua_source_agreements:incremental-link — the shared incremental cache produced a link failure; rebuilding this target once with CARGO_INCREMENTAL=0 (1843-idfv)"
        _lsa_rc=0
        CARGO_INCREMENTAL=0 _run cargo test -p tillandsias-plan --test lua_source_agreements \
            --manifest-path "$SCRIPT_DIR/Cargo.toml" -- --test-threads=1 2>&1 || _lsa_rc=$?
    fi
    rm -f "$_lsa_log"
    if [ "$_lsa_rc" -ne 0 ]; then
        _error "the Lua source-agreement production integration target failed (1484-uf29)"
        exit 1
    fi
    _info "Lua source-agreement production integration passed"

    # ORDER 2261-8gx5 — a fixture that DECLARES its inputs is selected only by
    # them, so a file it names but does not declare would never select it.
    # Inline rather than a .step: it passes an argument, and a new .step owes a
    # second-regime record this host cannot produce.
    _step "Checking declared fixture inputs cover every path the fixture names (2261-8gx5)..."
    if ! _run bash "$SCRIPT_DIR/scripts/gate-changed.sh" --check-declared 2>&1; then
        _error "a fixture's inputs: declaration misses a repo path it names; add it, or a directory prefix ending in / (2261-8gx5)"
        exit 1
    fi
    _info "Declared fixture inputs check passed"

    # ORDER 1916-tsel — the shared-timing-log leak check names a step only for
    # records carrying ITS gate's run id; two concurrent writers prove a
    # concurrent gate no longer gets the running step blamed and evicted.
    _step "Checking the timing-log leak check blames only its own gate (1916-tsel)..."
    # 2233-vxu9: the fixture is Lua (gate B is a proc.spawn'ed writer). No
    # runnable plan binary is a failed check, never a pass.
    _gsma_plan="$(cd "$SCRIPT_DIR" && . scripts/plan-binary-probe.sh 2>/dev/null && resolve_plan_binary 2>/dev/null)" || _gsma_plan=""
    case "$_gsma_plan" in ./*) _gsma_plan="$SCRIPT_DIR/${_gsma_plan#./}" ;; esac
    if [[ -z "$_gsma_plan" ]]; then
        _error "could-not-run:gate-step-metrics-attribution:no-plan-binary — scripts/lua/test-gate-step-metrics-attribution.lua needs tillandsias-plan script run (1916-tsel)"
        exit 1
    fi
    if ! (cd "$SCRIPT_DIR" && _run "$_gsma_plan" script run scripts/lua/test-gate-step-metrics-attribution.lua) 2>&1; then
        _error "the shared-timing-log leak check attributes records by growth again, or no longer names a leaking step (1916-tsel)"
        exit 1
    fi
    _info "Timing-log leak attribution fixture passed"

    # ORDER 1118-pifa: THIS STEP IS LOAD-BEARING. Do not skip or memoise it on
    # its run count. It tops `skippable:` on two hosts at ~95s with fail_pct=0,
    # but a step that never fails is as consistent with "nothing regressed" as
    # with "tests nothing", so the question was answered by SEEDING DEFECTS
    # (tlatoanis-macbook-air, 2026-09-28, against each cargo command this gate
    # runs):
    #   tillandsias-otp parse_cookie_value accepting a short cookie
    #     clippy -D warnings: green   feature-gated pass (below): green
    #     THIS STEP: red (otp's own unit test + router-sidecar's e2e test)
    #   headless INIT_IMAGES dropping "web"
    #     clippy: green   feature-gated pass: red   THIS STEP: red
    # So every crate except the headless bin is tested ONLY here. The one
    # overlap is small: the headless bin's default-feature suite (632 tests,
    # ~5s) is a strict subset of the feature-gated pass (809), with no
    # default-only tests.
    # WHERE THE TIME GOES (the same run): one test,
    # tillandsias-plan fragments::compaction_on_the_real_ledger_preserves_every_comment_and_item,
    # was 117s of this step's ~196s (debug; 32s in release). It compacts a copy
    # of the LIVE ledger, so its cost grows with plan/ rather than with the
    # code. It is also load-bearing, and deliberately live. Speed it up
    # (optimise that crate's test profile, or move it to a tier that owns
     # ledger-scale checks) rather than cutting this step.
     _step "Running workspace tests (cargo test --workspace, all targets)..."
    _WS_TEST_TRANSCRIPT="$SCRIPT_DIR/target/test-transcript-workspace-gate.log"
    mkdir -p "$(dirname "$_WS_TEST_TRANSCRIPT")"
    _ws_test_rc=0
    # SERIAL, and it is not a tax. A ratchet compares FAILURE SETS, so it needs
    # the set to be a function of the tree and nothing else. Measured on yoga
    # 2026-09-04, clean tree, tillandsias-headless's bin target:
    #   parallel run 1 -> 1 failure    (the stale count pin)
    #   parallel run 2 -> 1 failure    (forge_credential_quarantine_mounts_present)
    #   parallel run 3 -> 2 failures   (count pin + forge_agent_run_args_export_debug)
    #   --test-threads=1 -> 1 failure, the count pin, every time
    # Three runs, three different sets. Those tests share process-global state
    # (the ca_path HOME race macbookair fixed in tillandsias-core is the same
    # family), so under threads the loser of the race is whichever test got
    # there second. A ratchet fed a non-deterministic set reports new-red on a
    # coin flip, and a gate that fails at random is a gate that gets switched
    # off.
    #
    # It is also FASTER here: 51.6s serial against 61s parallel, because the
    # contention these suites create costs more than the threads win. So this
    # buys determinism at negative cost on this host, and the interference is
    # filed separately — serial execution is a mitigation, not a cure, and the
    # shared state is still there for anyone who runs the suite by hand.
    # ORDER 1021-hf9e CLOSES THE ABOVE. The shared process-global state those
    # suites carried is REMOVED, not serialised: host_mount and the gitconfig
    # cache root are parameters now, and the tests that used to redirect them by
    # writing HOME no longer touch it. MEASURED on yoga 2026-09-16 at one commit:
    #   headless bin suite, TEN consecutive default parallel runs -> 544 passed,
    #     identical (empty) failure set every time
    #   cargo test --workspace, FIVE consecutive default parallel runs -> 74
    #     result lines, zero failures, identical sets
    # So the set is a function of the tree again and the pin is no longer load-
    # bearing for determinism.
    #
    # THE SPEED ARGUMENT ABOVE INVERTS TOO, and for the same reason: serial was
    # faster only because the contention cost more than the threads won. With
    # the contention gone the bin suite runs 1.9s parallel against 4.7s serial.
    #
    # WHAT THIS EVIDENCE DOES NOT COVER: it is one host. A platform whose tests
    # carry their own process-global state would still contend, and the failure
    # would land on the ratchet as new-red. If that happens, restoring
    # `-- --test-threads=1` here is a one-line mitigation and the real defect is
    # the shared state on that host, not this line.
    # ORDER 2243-urcy: the transcript conversion below must not hide a new red.
    # Red-first: a single failing test through the converter is refused by the
    # ratchet, and a converter that reports FAIL as ok is the mutant it catches.
    _nxr_bin="$(cd "$SCRIPT_DIR" && . scripts/plan-binary-probe.sh && resolve_plan_binary)" || _nxr_bin=""
    case "$_nxr_bin" in ./*) _nxr_bin="$SCRIPT_DIR/${_nxr_bin#./}" ;; esac
    if ! TILLANDSIAS_PLAN_BIN="$_nxr_bin" \
        _run_lua_decider "scripts/lua/test-nextest-transcript-ratchet.lua" 2>&1; then
        _error "the nextest transcript conversion no longer feeds the failure-set ratchet faithfully (2243-urcy)"
        exit 1
    fi
    # ORDER 2243-urcy: nextest when this host has it. It runs the test BINARIES
    # concurrently and each test in its own process: ~28 s against ~91 s on
    # yoga, 0 failures in a 10-run soak. Its log is rewritten into this
    # transcript's shape by scripts/lua/nextest-to-libtest.lua (same keys), and
    # doctests, which nextest does not run, still come from `cargo test --doc`.
    # ORDER 2408-rkvd. The run gets its own temp dir, under /tmp (a TMPDIR under the checkout
    # fails tests that assert the temp dir is outside the repository), and must leave it empty:
    # leftover test dirs filled /tmp's inodes on 2026-11-26 and the land queue evicted 19 PRs.
    _ws_tmp="$(mktemp -d /tmp/tillandsias-gate-tests.XXXXXX)" || { _error "could not make the test run's temp dir under /tmp (2408-rkvd)"; exit 1; }
    _podman_stub_arm workspace || {
        _error "refused:podman-test-stub:not-armed — could not write the podman stub under $_PODMAN_STUB_DIR (2764-gub9)"
        _afford "without the stub the tests would reach the host's real podman store" \
            "make $_PODMAN_STUB_DIR writable (it is under target/), then re-run"
        exit 1
    }
    if _test_runner_is_nextest; then
        _ws_nx_log="$SCRIPT_DIR/target/test-nextest-workspace-gate.log"
        TMPDIR="$_ws_tmp" TILLANDSIAS_PODMAN_BIN="$_PODMAN_STUB_BIN" TILLANDSIAS_PODMAN_REFUSE_REAL=1 TILLANDSIAS_PODMAN_STUB_LOG="$_PODMAN_STUB_LOG" _run cargo nextest run --workspace --no-fail-fast --manifest-path "$SCRIPT_DIR/Cargo.toml" \
            >"$_ws_nx_log" 2>&1 || _ws_test_rc=$?
        cat "$_ws_nx_log"
        _nextest_transcript "$_ws_nx_log" >"$_WS_TEST_TRANSCRIPT" || { _error "could not convert the nextest log $_ws_nx_log (2243-urcy)"; exit 1; }
        _ws_doc_rc=0
        TMPDIR="$_ws_tmp" TILLANDSIAS_PODMAN_BIN="$_PODMAN_STUB_BIN" TILLANDSIAS_PODMAN_REFUSE_REAL=1 TILLANDSIAS_PODMAN_STUB_LOG="$_PODMAN_STUB_LOG" _run cargo test --workspace --doc --no-fail-fast --manifest-path "$SCRIPT_DIR/Cargo.toml" \
            2>&1 | tee -a "$_WS_TEST_TRANSCRIPT" || _ws_doc_rc="${PIPESTATUS[0]}"
        [ "$_ws_test_rc" -eq 0 ] && _ws_test_rc="$_ws_doc_rc"
    else
    TMPDIR="$_ws_tmp" TILLANDSIAS_PODMAN_BIN="$_PODMAN_STUB_BIN" TILLANDSIAS_PODMAN_REFUSE_REAL=1 TILLANDSIAS_PODMAN_STUB_LOG="$_PODMAN_STUB_LOG" _run cargo test --workspace --no-fail-fast --manifest-path "$SCRIPT_DIR/Cargo.toml" \
        2>&1 |
        tee "$_WS_TEST_TRANSCRIPT" || _ws_test_rc="${PIPESTATUS[0]}"
    fi
    _ws_tmp_rc=0
    _run_lua_decider "scripts/lua/check-test-tmp-leftovers.lua" "$_ws_tmp" 2>&1 || _ws_tmp_rc=$?
    rm -rf -- "${_ws_tmp:?}"
    if [ "$_ws_tmp_rc" -ne 0 ]; then
        _error "the workspace tests left entries in their temp dir (the REFUSED lines above name them) — 2408-rkvd"
        exit 1
    fi
    if ! _podman_stub_check "$_PODMAN_STUB_LOG"; then
        _error "a workspace test reached podman off the shrink-only list (the REFUSED lines above name it) — 2764-gub9"
        exit 1
    fi
    if ! _ws_baseline_verdict="$(_run_lua_decider "scripts/lua/check-test-baseline.lua" --from "$_WS_TEST_TRANSCRIPT")"; then
        _error "$_ws_baseline_verdict"
        _error "the workspace suite's failure set moved (cargo rc=$_ws_test_rc) — transcript: $_WS_TEST_TRANSCRIPT"
        _error "a ledger change every shape gate calls clean can still break what the expert system can ANSWER"
        exit 1
    fi
    _info "$_ws_baseline_verdict"

    # ORDER 1074-w7qv. THE FEATURE-GATED PASS BELONGS IN THE GATE THAT GUARDS
    # LANDING, and until now it ran only under `--test`.
    #
    # `tray` and `listen-vsock` are not default features, so the --workspace
    # pass above compiles neither `mod tray` nor `mod vsock_server`. A test
    # added there ran nowhere before a push and the suite still counted it as
    # coverage. The fix for order 254 was applied to `--test`, which a human
    # runs deliberately; `--check` is what the pre-push hook stamps and what
    # land-on-platform-branch.sh runs before every push.
    #
    # MEASURED on yoga 2026-09-06, `-- --list` counts, --all-targets:
    #   tillandsias-headless        581 -> 745 under --all-features   +164
    #   tillandsias-vm-layer         94 -> 159                         +65
    #   tillandsias-router-sidecar   27 ->  57                         +30
    #   tillandsias-control-wire     70 ->  69                          -1
    # 258 tests no per-land gate compiled. This step closes the
    # tillandsias-headless half — the crate whose gated modules are the tray's
    # control socket and the in-VM control wire's server.
    #
    # NOT `--all-features`, AND THE -1 IS WHY. --all-features is NOT a superset
    # of default: `transport::tests::vsock_listener_unsupported_on_non_linux`
    # exists only when `vsock` is OFF, correctly, because it tests the
    # unsupported path. A gate that reached for the maximum would add 258 and
    # silently drop 1, with the larger number as its evidence of improvement.
    # A maximum is not a matrix; this names its feature set explicitly.
    #
    # COST, measured on yoga 2026-09-06, and the first number I was given for
    # this was wrong so all three are stated:
    #   compile, FIRST run for this feature set   13.7s   (one-time per tree)
    #   compile, steady state (artifacts cached)   0.16s
    #   running the pass, parallel                33.9s
    #   running the pass, SERIAL (what ships)     46.1s   for 679 tests
    # So the recurring marginal cost is ~46s on a ~420s gate, about 11%. The
    # 12s serial premium buys a failure set that does not move between runs,
    # which is the difference between a gate and a coin flip.
    #
    # THE FEATURE SETS DO NOT THRASH EACH OTHER, which is the obvious fear and
    # is measurable rather than arguable: `cargo test --workspace --no-run`
    # immediately after the feature-gated build takes 247ms, so cargo keeps
    # both artifact sets and neither pass rebuilds the other. Alternating them
    # every gate costs nothing beyond the first build.
    #
    # A cited ~1.1s marginal compile turned out to be a warm measurement for an
    # already-built feature set; measured cold here it is 13.7s. Re-measured
    # rather than repeated.
    #
    # Deliberately NOT routed through the baseline ratchet, matching the
    # --test pass: no known-red entry lives here today, so strict is correct.
    # ORDER 2175-ctin: skippable against a daily full proof when no change
    # touches what these tests read (_CARGO_FEATURE_TEST_INPUTS, scanned).
    # shellcheck disable=SC2086 — the declared inputs are words by design.
    if _class_may_skip cargo-feature-gated-tests $_CARGO_FEATURE_TEST_INPUTS; then
    # shellcheck disable=SC2086
    _class_skip_line cargo-feature-gated-tests $_CARGO_FEATURE_TEST_INPUTS
    else
    _step "Running feature-gated tests (tray, listen-vsock) — 1074-w7qv..."
    _fg_transcript="$SCRIPT_DIR/target/test-transcript-feature-gated-gate.log"
    mkdir -p "$(dirname "$_fg_transcript")"
    _fg_rc=0
    # SERIAL, for the reason the --workspace pass above is serial, and it was
    # not a precaution — it was measured here. Adding ONE deliberately failing
    # probe to pty_handler also failed an unrelated
    # `tray::tests::mcp_connection_is_denied_when_the_host_knows_no_projects`,
    # which passes 3/3 on its own. These tests share process-global state, so
    # under threads the failure set is a function of scheduling as well as of
    # the tree, and merely ADDING a test can red a different one. A gate whose
    # red set moves when you add an unrelated test teaches people to re-run it
    # until it passes.
    # ORDER 2161-ctdd (build speed, report packet 8): DO NOT RE-RUN THE DEFAULT
    # TESTS HERE. The --workspace pass above already ran every test the default
    # build of this binary has (1091 on 2026-11-21); this build adds the ones
    # that only compile under tray,listen-vsock (533). Both lists come from
    # libtest's own --list (the default build is already compiled, so it costs
    # seconds), and this pass runs exactly the difference with --exact. Kept
    # serial (above). A list that cannot be produced, or an empty difference,
    # falls back to the whole set and says so: a filter must never silently
    # run less than it claims.
    # KNOWN LIMIT: a default test whose body has a cfg(feature = "tray") or
    # "listen-vsock" branch is run only in its default form.
    _fg_filter=()
    _fg_def="$(cargo test -q -p tillandsias-headless --bin tillandsias \
        --manifest-path "$SCRIPT_DIR/Cargo.toml" -- --list 2>/dev/null | sed -n 's/: test$//p' | LC_ALL=C sort)"
    _fg_all="$(cargo test -q -p tillandsias-headless --bin tillandsias --features tray,listen-vsock \
        --manifest-path "$SCRIPT_DIR/Cargo.toml" -- --list 2>/dev/null | sed -n 's/: test$//p' | LC_ALL=C sort)"
    _fg_new="$(LC_ALL=C comm -13 <(printf '%s\n' "$_fg_def") <(printf '%s\n' "$_fg_all") | grep -c .)"
    if [[ -n "$_fg_def" && -n "$_fg_all" && "$_fg_new" -gt 0 ]]; then
        while IFS= read -r _fg_t; do
            [[ -n "$_fg_t" ]] && _fg_filter+=("$_fg_t")
        done < <(LC_ALL=C comm -13 <(printf '%s\n' "$_fg_def") <(printf '%s\n' "$_fg_all"))
        _info "feature-gated: $_fg_new test(s) only this build has; the $(printf '%s\n' "$_fg_def" | grep -c .) default ones ran in the --workspace pass (2161-ctdd)"
        _fg_filter=(--exact "${_fg_filter[@]}")
    else
        _warn "feature-gated: could not form the default/feature test lists (default=$(printf '%s\n' "$_fg_def" | grep -c .), all=$(printf '%s\n' "$_fg_all" | grep -c .), new=$_fg_new); running the WHOLE set (2161-ctdd)"
    fi
    # ORDER 2243-urcy: under nextest each test is its own process, so the
    # in-process races --test-threads=1 serialised cannot occur (~45 s against
    # ~97 s on yoga, 0 failures in a 10-run soak); _fg_filter is libtest's
    # --exact form, which nextest accepts after `--`.
    # ORDER 2408-rkvd: this pass compiles mod tray, which the --workspace pass cannot see, so
    # it gets its own temp dir under /tmp and the same leftovers check.
    _fg_tmp="$(mktemp -d /tmp/tillandsias-gate-fg-tests.XXXXXX)" || { _error "could not make the feature-gated run's temp dir under /tmp (2408-rkvd)"; exit 1; }
    _podman_stub_arm tray || {
        _error "refused:podman-test-stub:not-armed — could not write the podman stub under $_PODMAN_STUB_DIR (2764-gub9)"
        _afford "without the stub the tests would reach the host's real podman store" \
            "make $_PODMAN_STUB_DIR writable (it is under target/), then re-run"
        exit 1
    }
    if _test_runner_is_nextest; then
    TMPDIR="$_fg_tmp" TILLANDSIAS_PODMAN_BIN="$_PODMAN_STUB_BIN" TILLANDSIAS_PODMAN_REFUSE_REAL=1 TILLANDSIAS_PODMAN_STUB_LOG="$_PODMAN_STUB_LOG" _run cargo nextest run -p tillandsias-headless --bin tillandsias \
        --features tray,listen-vsock --no-fail-fast \
        --manifest-path "$SCRIPT_DIR/Cargo.toml" ${_fg_filter[@]+-- "${_fg_filter[@]}"} 2>&1 |
        tee "$_fg_transcript" || _fg_rc="${PIPESTATUS[0]}"
    else
    TMPDIR="$_fg_tmp" TILLANDSIAS_PODMAN_BIN="$_PODMAN_STUB_BIN" TILLANDSIAS_PODMAN_REFUSE_REAL=1 TILLANDSIAS_PODMAN_STUB_LOG="$_PODMAN_STUB_LOG" _run cargo test -p tillandsias-headless --bin tillandsias \
        --features tray,listen-vsock --no-fail-fast \
        --manifest-path "$SCRIPT_DIR/Cargo.toml" -- --test-threads=1 ${_fg_filter[@]+"${_fg_filter[@]}"} 2>&1 |
        tee "$_fg_transcript" || _fg_rc="${PIPESTATUS[0]}"
    fi
    _fg_tmp_rc=0
    _run_lua_decider "scripts/lua/check-test-tmp-leftovers.lua" "$_fg_tmp" 2>&1 || _fg_tmp_rc=$?
    rm -rf -- "${_fg_tmp:?}"
    if [ "$_fg_tmp_rc" -ne 0 ]; then
        _error "the tray/listen-vsock tests left entries in their temp dir (the REFUSED lines above name them) — 2408-rkvd"
        exit 1
    fi
    if ! _podman_stub_check "$_PODMAN_STUB_LOG"; then
        _error "a tray/listen-vsock test reached podman off the shrink-only list (the REFUSED lines above name them) — 2764-gub9"
        exit 1
    fi
    if [[ $_fg_rc -ne 0 ]]; then
        _error "the tray/listen-vsock test set failed (cargo rc=$_fg_rc) — transcript: $_fg_transcript"
        _error "these tests compile only with --features tray,listen-vsock; the --workspace pass above cannot see them"
        exit 1
    fi
    # 2000-camv: the one host-services INTEGRATION test the gate runs. The
    # --workspace pass builds integration tests with default features, where
    # --cloud-usage is not compiled, so this fixture (a read must never mint
    # the operator's CA) only blocks when it is run here, by name.
    _step "Running --cloud-usage never-mints fixture (2000-camv)..."
    _cu_rc=0
    _run cargo test -p tillandsias-headless --test cloud_usage_never_mints \
        --features tray,listen-vsock --manifest-path "$SCRIPT_DIR/Cargo.toml" 2>&1 |
        tee -a "$_fg_transcript" || _cu_rc="${PIPESTATUS[0]}"
    if [[ $_cu_rc -ne 0 ]]; then
        _error "fail:cloud-usage-never-mints: --cloud-usage changed the CA directory or did not run (cargo rc=$_cu_rc) — transcript: $_fg_transcript"
        _error "  why: a read-only command that mints replaces the host CA under a running Vault, and every tray read then fails TLS verification"
        _error "  remedy: keep --cloud-usage read-only (set_read_only_process) and re-run: cargo test -p tillandsias-headless --test cloud_usage_never_mints --features tray,listen-vsock"
        exit 1
    fi
    # CRITERION 2: state how many actually RAN, so "ran 0 because the feature
    # was off" is distinguishable from "ran and passed". A pass that silently
    # executes nothing is the failure this packet exists to close, and it has
    # a precedent — two bound tests once reported "0 passed; 383 filtered out",
    # indistinguishable from a filter typo.
    _fg_ran="$(awk '/^test result:/ { p += $4; f += $6 } END { print p + f + 0 }' "$_fg_transcript" 2>/dev/null)"
    case "$_fg_ran" in ''|*[!0-9]*) _fg_ran=0 ;; esac
    if [[ "$_fg_ran" -eq 0 ]]; then
        _error "the feature-gated pass executed ZERO tests — the features did not take effect (1074-w7qv)"
        _error "  transcript: $_fg_transcript"
        exit 1
    fi
    _info "Feature-gated tests passed: $_fg_ran test(s) executed under tray,listen-vsock"
    fi

    # ORDER 1713-1dnx: the VM GUEST's feature set, exactly as
    # build-macos-tray.sh and build-guest-binaries.sh build it (listen-vsock,
    # WITHOUT tray). The pass above always has both features, so it could not
    # see a service that only the tray compiled: v56.10.14.1 shipped every
    # macOS VM forge an empty /run/host/tillandsias-mcp while every test here
    # was green. Only the guest_feature_set_* tests run, so the marginal cost
    # is one more compile of the crate's test binary (58 s cold on a MacBook
    # Air), not a second full suite. Same zero-ran refusal as above.
    # ORDER 2437-v9vv: skippable against a daily full proof like the pass above. It
    # tests the same crate closure (tillandsias-headless), and a feature changes which
    # code compiles, not which repo files the crate reads, so the same scanned input
    # list judges it. It ran on every land, scripts-only included (run 110).
    # shellcheck disable=SC2086 — the declared inputs are words by design.
    if _class_may_skip cargo-guest-feature-tests $_CARGO_FEATURE_TEST_INPUTS; then
    # shellcheck disable=SC2086
    _class_skip_line cargo-guest-feature-tests $_CARGO_FEATURE_TEST_INPUTS
    else
    _step "Running guest-feature-set tests (listen-vsock, no tray) — 1713-1dnx..."
    _gf_transcript="$SCRIPT_DIR/target/test-transcript-guest-feature-set-gate.log"
    _gf_rc=0
    _run cargo test -p tillandsias-headless --bin tillandsias \
        --features listen-vsock --no-fail-fast \
        --manifest-path "$SCRIPT_DIR/Cargo.toml" -- guest_feature_set_ --test-threads=1 2>&1 |
        tee "$_gf_transcript" || _gf_rc="${PIPESTATUS[0]}"
    if [[ $_gf_rc -ne 0 ]]; then
        _error "the guest-feature-set tests failed (cargo rc=$_gf_rc) — transcript: $_gf_transcript"
        _error "a VM guest built with --features listen-vsock lacks something its forges need"
        exit 1
    fi
    _gf_ran="$(awk '/^test result:/ { p += $4; f += $6 } END { print p + f + 0 }' "$_gf_transcript" 2>/dev/null)"
    case "$_gf_ran" in ''|*[!0-9]*) _gf_ran=0 ;; esac
    if [[ "$_gf_ran" -eq 0 ]]; then
        _error "the guest-feature-set pass executed ZERO tests (filter guest_feature_set_) — 1713-1dnx"
        _error "  transcript: $_gf_transcript"
        exit 1
    fi
    _info "Guest-feature-set tests passed: $_gf_ran test(s) executed under listen-vsock alone"
    fi

    # CRITERION 3 (1003-444f) IS SATISFIED BY --workspace, NOT BY A SECOND
    # CHECK, and the check I wrote first is deleted rather than shipped.
    #
    # I built scripts/check-workspace-test-coverage.sh to name crates whose
    # suites produced nothing. It read the transcript's `Running …
    # (target/debug/deps/<stem>-<hash>)` lines and matched <stem> against the
    # workspace member names. That premise is false: the stem is a TARGET name,
    # and target names have no reliable relation to package names.
    # tillandsias-headless declares `name = "tillandsias"`; macos-tray and
    # windows-tray BOTH declare `name = "tillandsias-tray"`; integration
    # targets are named after their file in tests/. The check duly reported
    # tillandsias-headless as silent in a run where its suite had just caught a
    # red. A check that misreports is the defect this order is about, so it is
    # gone.
    #
    # What replaces it is the structural fact, which needs no parsing: cargo
    # enumerates the workspace members itself, so with --workspace there is no
    # subset to name — every member is included by construction, and a member
    # added tomorrow is included the day it lands. A crate whose tests are
    # cfg'd out on this platform contributes `running 0 tests`, which is
    # visible in the transcript and honest: there is nothing to run here, and
    # the ratchet's ran= total (2199, from 331) is the figure that moves if
    # that stops being true.

    # ORDER 835-kjuv (slice 2): the gate's last `cargo run`. The debug artifact
    # is built once here (a no-op when a Lua guard above already built it) and
    # resolved BY EXECUTION through the shared probe (770-ifeg: on a shared
    # Windows/WSL checkout the extensionless target/ path can hold the other
    # platform's artifact), the same shape check-no-python-scripts.lua uses.
    # A build that fails or a binary that does not run is a named refusal.
    _step "Checking plan order uniqueness (tillandsias-policy plan-orders)..."
    if ! _run cargo build -q --manifest-path "$SCRIPT_DIR/Cargo.toml" -p tillandsias-policy 2>&1; then
        _error "tillandsias-policy did not build, so plan order uniqueness could not be checked"
        exit 1
    fi
    if ! _policy_bin="$(cd "$SCRIPT_DIR" && . scripts/plan-binary-probe.sh && resolve_target_binary tillandsias-policy debug "$SCRIPT_DIR")"; then
        _error "no runnable tillandsias-policy resolves (probed target/debug and CARGO_TARGET_DIR by execution)"
        exit 1
    fi
    if ! _run "$_policy_bin" plan-orders 2>&1; then
        _error "plan/index.yaml has open duplicate order tokens: run '$_policy_bin plan-orders' for details"
        exit 1
    fi
    _info "Plan order uniqueness passed"

    # Order 635-i6vm. `tillandsias-plan check` validates the ledger's SCHEMA and
    # references; it cannot see a status transition the fold discarded, because
    # the discarded result is itself perfectly valid. Re-declaring a packet under
    # `packets:` with a new status parses, validates, reviews correctly — and is
    # a no-op, because `packets:` is a G-Set. 11 of 21 fragment-recorded
    # completions were being thrown away when this was found, and the batch
    # selector was handing already-completed packets back out as next work.

    # PILOT 1 of the class selector (765-xpct). Declared inputs: the plan ledger
    # and the plan crate, because this guard reads plan/index.d and the fold that
    # tillandsias-plan performs — measured at 2,381ms of the warm --check by the
    # velocity audit, and a pure function of those two path families.
    _step "Checking for fragment status transitions the fold discards..."
    if _class_may_skip fragment-status-loss plan-ledger path:crates/tillandsias-plan/*; then
        _class_skip_line fragment-status-loss plan-ledger path:crates/tillandsias-plan/*
    elif ! _run_lua_decider "scripts/lua/check-fragment-status-loss.lua" 2>&1; then
        _error "a fragment declares a status the fold does not apply — write a status: LWW entry instead (plan/index.d/README.md)"
        exit 1
    else
        _info "Fragment status-loss check passed"
    fi

    # ORDER 751-i9mb. The closure-event pass applied to the BASE ledger, where
    # compaction puts every fragment's events. The sibling gate above scans
    # plan/index.d only, so the moment a ledger is compacted its closure events
    # move out of that gate's reach — packet 532 sat claimable with its exit
    # criterion already green while --check printed
    # ok:no-fragment-status-loss:16 checked.
    #
    # ADVISORY, on the same terms as the carry-forward line above and for the
    # same reason: a terminal event beside a non-terminal status is a QUESTION
    # for a cycle, not a fact to apply. Auto-promoting a status from an event is
    # how a false completion becomes permanent, and 532 was only closable
    # because its litmus was re-run and passed. The `if !` guards that the
    # advisory can RUN — a broken checkout is a build break; a ledger finding is
    # not.
    _step "Checking the base ledger for completions the fold hides (751-i9mb, advisory)..."
    if ! _run_lua_decider "scripts/lua/check-base-ledger-status-loss.lua" 2>&1; then
        _error "the base-ledger status-loss advisory could not run — that is a broken checkout, not a clean ledger"
        exit 1
    fi
    _info "Base-ledger status-loss advisory reported"

    # Its fixture, written with the 1577-568c port (the shell original had
    # none): a Lua fixture through the one runner, so no .step file.
    _step "Checking the fragment-backlog advisory's fixture (941-trcf, 1577-568c)..."
    if ! _run_lua_decider "scripts/lua/test-fragment-backlog.lua" 2>&1; then
        _error "check-fragment-backlog.lua miscounts or misreports a constructed plan/index.d — see the FAIL lines above (941-trcf)"
        exit 1
    fi
    _info "Fragment-backlog fixture passed"

    # Order 1395-ue3i. The CentiColon R line — obligations below
    # positively_tested, with the satisfied count, denominator, histogram and
    # regime — printed on EVERY --check. ADVISORY by operator ruling
    # (2026-09-26): it warns on a lost satisfaction and never refuses, so the
    # Lua advisory always exits 0; a non-zero exit here means it could not run.
    _step "Reporting the CentiColon R line (1395-ue3i, advisory)..."
    if ! TILLANDSIAS_REPO_ROOT="$SCRIPT_DIR" _run_lua_decider "scripts/lua/check-centicolon-ratchet.lua" 2>&1; then
        _error "the CentiColon advisory could not run — that is a broken checkout, not a score"
        exit 1
    fi
    _info "CentiColon advisory reported"

    # Order 810-k8jy. Which file classes under a corpus root the RAG indexer
    # indexes, declines, or has never been told about. ADVISORY like the
    # carry-forward line above, and for the same reason: a new file class in the
    # tree is news, not a build break, and redding the gate the first time
    # someone adds a .lock is how a check gets switched off.
    #
    # The packet's complaint was not that HCL, PowerShell and SELinux policy
    # were unindexed — it was that their absence was INVISIBLE. walk_files
    # returns "no files matched" for a class deliberately declined and for a
    # class nobody has considered, and those two silences are identical.
    # UNCLASSIFIED is the difference.
    # The probe-resolved binary, like the ledger-integrity step above (835-kjuv;
    # before that `cargo run -q`, a per-gate debug build), never a hardcoded
    # target/ path: check-plan-binary-probe-usage.lua reds the build for one,
    # and it is right to (704-zcgi). The subcommand lives on the LEDGER-FREE
    # dispatch path, so this costs a walk, not a fold.
    _step "Reporting RAG corpus coverage (810-k8jy, advisory)..."
    if ! _corpus_bin="$(cd "$SCRIPT_DIR" && . scripts/plan-binary-probe.sh && ensure_fresh_plan_binary)"; then
        _error "the corpus-coverage report could not run — no fresh tillandsias-plan resolves"
        exit 1
    fi
    case "$_corpus_bin" in ./*) _corpus_bin="$SCRIPT_DIR/${_corpus_bin#./}" ;; esac
    if ! _run "$_corpus_bin" corpus-coverage >/dev/null 2>&1; then
        _error "the corpus-coverage report could not run — a broken checkout, not an unclassified tree"
        exit 1
    fi
    # The verdict is the report's last line. Captured whole, then cut in the
    # shell, so no pipeline's exit status can swallow it (727-kmks, hit twice
    # the day that pipeline was written).
    _corpus_out="$("$_corpus_bin" corpus-coverage 2>/dev/null)"
    _info "${_corpus_out##*$'\n'}"

    # Order 831-ezea, the OTHER half of the same arithmetic. Carry-forward above
    # is about SERVICE — did the cycle leave the rows it touched resumable. This
    # one is about ARRIVAL — should the rows the cycle FILED have been rows at
    # all. Arrivals measured at lambda = 2.2 + 1.80*mu, so dL/dt = a + (b-1)*mu
    # and the sign flips at b = 1: at b = 1.80 the ready queue drains at NO
    # service rate and adding hosts diverges faster. Every budget in the
    # methodology caps service; new_row_only_if_independently_schedulable is the
    # only rule that touches arrival, and until this line it was prose with no
    # checker — written by the host measured as the largest single filer.
    #
    # ADVISORY, AND ONLY HALF THE RULE — the script's header says so in its own
    # words. It checks the owned_files disjunct (reusing answer.rs
    # `owned_file_owners`, the same fold the selector uses for claim exclusion)
    # plus a normalized-equality heuristic on deliverable/title. It does NOT
    # decide the pickup_role disjunct and does not judge whether two rows are
    # really the same work; it prints both roles and leaves the call to the
    # filer. Diff-scoped to fragments this change ADDS, so an inherited row can
    # never shout at a host that did not file it (699-dycj).
    #
    # `_run` with `if !` is deliberate, exactly as above: the advisory itself
    # exits 0, so only a pass that CANNOT RUN reds the build. Promotion bar —
    # open rows carrying owned_files at >= 40%, today 0.6% (3/490) — is recorded
    # in the script header along with the clause that must never be promoted.
    _step "Checking that newly filed rows are independently schedulable (831-ezea, advisory)..."
    if ! _run_lua_decider "scripts/lua/check-arrival-routing.lua" 2>&1; then
        _error "the arrival-routing advisory could not run — that is a broken checkout, not a clean ledger"
        exit 1
    fi
    _info "Arrival-routing advisory reported"

    # Order 965-sxec. The fixture for the archiver step (scripts/gate-steps.d/955-831-ezea.step, 2186-niam). It pins the VERDICT
    # TEXT, not the exit code alone: build.sh failed either way before this, and
    # what was wrong was what it SAID — "the plan archiver would CHANGE THE READY
    # SET" on a run where the check never executed. A test that checked only the
    # code would have stayed green through the whole incident.
    _step "Checking a check that could not run never claims what it would have found (965-sxec)..."
    if ! _run_lua_decider "scripts/lua/test-archiver-could-not-run-verdict.lua" 2>&1; then
        _error "the archiver's could-not-run path regressed (965-sxec) — a gate that cannot RUN a check must never assert what the check would have FOUND"
        exit 1
    fi
    _info "Archiver could-not-run verdict fixture passed"

    # Order 698-7n6q. The sibling of the check above: that one catches a
    # fragment whose declared status the fold DISCARDS; this one catches a
    # fragment the fold cannot READ AT ALL. `tillandsias-plan check` warns about
    # the latter and exits 0, so until now an unparseable fragment could be
    # committed, gated green, and pushed — carrying packets that exist in git
    # and in no answer. Packet 697-s3by reached origin in exactly that state on
    # 2026-08-12. Diff-scoped like 634-39ik's enforcement, so a fragment
    # inherited from a sibling only warns and can never red-gate this host.
    _step "Checking that fragments added by this change parse..."
    if ! _run_lua_decider "scripts/lua/check-added-fragments-parse.lua" 2>&1; then
        _error "this change adds a ledger fragment the fold cannot read — its packets would be invisible to every host; the offending file and reason are named on the check's own output above, and the fragment format is documented in plan/index.d/README.md"
        exit 1
    fi
    _info "Added-fragment parse check passed"

    # ORDER 2806-gfdp: a fragment that FILES a row at in_progress is a claim, and
    # meets the same WIP limit set-field enforces (1367-2sbc). The plan-only lane
    # asks the same question per pushed fragment; this is the gated path's half.
    _step "Checking that fragments added by this change file no claim past the WIP limit..."
    if ! _run_lua_decider "scripts/lua/check-wip-added-fragments.lua" 2>&1; then
        _error "this change files a row at in_progress past its host's WIP limit (the held orders are named above)"
        _afford "a row filed at in_progress is a claim, and set-field refuses a claim past the limit (1367-2sbc)" \
            "file the row at ready and claim it with set-field once a held packet is terminal or released"
        exit 1
    fi
    _info "Added-fragment WIP check passed"

    # Order 1473-scdq: the Rust half of the rule above. A NEWLY ADDED Rust test
    # may not pin a literal in source text read by include_str! (or a window
    # cut from it) without a negative control or a reasoned `source-pin-ok:`.
    # 827-d3dc found 92 such pins; four of the ten costliest were this shape,
    # and one kept a product defect green (1472-3d29). Diff-scoped.
    _step "Checking newly-added Rust source-literal pins (1473-scdq)..."
    # 2242-rspn: a Lua decider on the one runner since its port.
    if ! _run_lua_decider "scripts/lua/check-rust-source-pin-added.lua" 2>&1; then
        _error "a newly-added Rust test pins source text with no negative control or reason (1473-scdq); the site and the remedy are printed above"
        exit 1
    fi
    _info "Rust source-pin enforcement passed"

    # Order 792-ksr8. Refuse a NEWLY ADDED pipeline whose verdict SIGPIPE can
    # decide: an unbounded producer into an early-exiting consumer, under
    # pipefail, in an if/while condition. A match then surfaces as a failure
    # whenever the producer is still writing — which is how a push-blocking
    # gate returned 1/2/3/4/5/6/13/27 violations on unchanged trees and blocked
    # four agents in one night. Diff-scoped for the same reason as 634-39ik
    # above, and here the whole-repo sweep is the ARGUMENT for it: ~50 legacy
    # sites carry the shape and nearly all are benign (producer size decides,
    # and it is not statically decidable), so a corpus-wide gate would be a
    # false-alarm generator. New code gets the safe idiom for free.
    _step "Checking for newly-added SIGPIPE-decidable verdict pipelines (792-ksr8)..."
    if ! _run_lua_decider "scripts/lua/check-sigpipe-verdict-pipelines-added.lua" 2>&1; then
        _error "a newly-added pipeline lets SIGPIPE decide a verdict (792-ksr8)"
        exit 1
    fi
    _info "SIGPIPE verdict-pipeline enforcement passed"

    # Order 2815-heta. ONE resolver reads TILLANDSIAS_PLAN_BIN:
    # common.fixture.plan_binary(), which also reads the runner this function
    # hands every decider (TILLANDSIAS_SCRIPT_RUNNER_BIN, 1570-mxcg). A script
    # reading the variable itself falls back to target/release and spawns a
    # missing path in a worktree with no target/ (2813-xihx). Whole-tree: the
    # sweep left zero direct readers outside a reasoned allowlist.
    _step "Checking for direct TILLANDSIAS_PLAN_BIN readers (2815-heta)..."
    if ! _run_lua_decider "scripts/lua/check-no-direct-plan-bin-env.lua" 2>&1; then
        _error "a Lua script reads TILLANDSIAS_PLAN_BIN directly (2815-heta); use common.fixture.plan_binary() — the site and the remedy are printed above"
        exit 1
    fi
    _info "plan-binary resolver enforcement passed"

    # Order 1470-v67y (1247-amcu criterion 1). Refuse a NEWLY ADDED refusal
    # verdict (refused:/blocked:/violation:) that ships without its
    # affordance: why it refused and what clears it (operator ruling
    # 2026-09-17). Diff-scoped like the two above, so the ~500 bare standing
    # sites (`tillandsias-plan script run scripts/lua/check-refusal-affordance-added.lua -- --audit`, per site) are
    # converted by the 1247 slices rather than blocking every push.
    _step "Checking newly-added refusals carry an affordance (1470-v67y)..."
    if ! _run_lua_decider "scripts/lua/check-refusal-affordance-added.lua" 2>&1; then
        _error "a newly-added refusal says neither why it refused nor what clears it (1247-amcu); the site and the remedy are printed above"
        exit 1
    fi
    _info "Refusal affordance enforcement passed"

    # Order 1401-x76w. RUN every added scripts/test-*.sh in the regime an
    # ordinary checkout has: CARGO_TARGET_DIR and TILLANDSIAS_PLAN_BIN unset and
    # every PATH entry holding a plan binary stripped, from a cwd outside the
    # checkout. A fixture that passes only where the plan binary is found some
    # other way (the builder toolbox's absolute CARGO_TARGET_DIR, an installed
    # ~/.local/bin copy) is refused by name. Three relay bounces on 2026-09-26
    # (1380-u7sq, 1395-88tp, 1375-2x4e), the last red on every Mac --check.
    # Diff-scoped: it runs fixtures, so its cost is the added fixtures twice.
    _step "Checking added fixtures pass without a masking plan-binary regime (1401-x76w)..."
    if ! _run bash "$SCRIPT_DIR/scripts/preflight-fixtures-default-target.sh" 2>&1; then
        _error "an added fixture passes only where CARGO_TARGET_DIR or an installed plan binary finds tillandsias-plan (1401-x76w)"
        exit 1
    fi
    _info "Default-target fixture regime passed"

    # Order 686-7qcm criterion 3. Refuse a NEWLY ADDED fragment that records a
    # closure rung (completed/verified/done) with no evidence-bearing event —
    # the gate-time backstop to set-field's write-time --evidence requirement,
    # catching hand-authored fragments that bypass set-field. Diff-scoped, so
    # the base ledger's historical closures are never re-judged.
    _step "Checking that added fragment closures carry evidence (686-7qcm)..."
    if ! _run_lua_decider "scripts/lua/check-fragment-closure-evidence-added.lua" 2>&1; then
        _error "this change adds a fragment recording a closure (completed/verified/done) with no evidence-bearing event (686-7qcm)"
        exit 1
    fi
    _info "Closure-evidence enforcement passed"

    # Order 885-92iu. Refuse a NEWLY FILED packet whose `verifiable_closure`
    # NAMES a litmus test that cannot run — one no test declares, or one no
    # spec binds (execution is binding-driven, so an unbound test runs in no
    # suite and is as inert as a missing one). 721-77yu already caught this
    # shape in shell scripts; the ledger, where the claim carries more weight,
    # was never scanned. 795-5itp declared a closure on 2026-08-17 that existed
    # in exactly one place in the repository — that field — for eight days,
    # while three slices landed against it and this gate stayed green.
    # Diff-scoped: standing debt is REPORTED by `tillandsias-plan
    # declared-closures` (exit 0), never redded here.

    _step "Checking that added fragments' declared closures resolve (885-92iu)..."
    if ! _run_lua_decider "scripts/lua/check-declared-closures-added.lua" 2>&1; then
        _error "this change files a packet whose verifiable_closure names a litmus test that does not resolve (885-92iu)"
        exit 1
    fi
    _info "Declared-closure resolution check passed"

    # ORDER 977-448j. The GATE for this (moved to the fast-refusal phase near the
    # top of --check by 1009-gccx) refuses a NEW packet whose closure names a
    # test that cannot run. It never asks whether a closure exists AT ALL — so a
    # new row with no pin, or a pin that is pure prose, passed it silently, and
    # that is exactly the row the retroactive backfill could not score (977-3dee
    # measured 2.6% coverage over 600 packets).
    #
    # "Require it hard going forward" is the operator's wording, and the fleet
    # has the evidence for why a soft version is the same as none: the
    # daily-maintenance marker existed only as prose for four days, so "did the
    # gate run" had no answer and the cheapest way to satisfy it was to skip it.
    #
    # Diff-scoped to NEW rows: the standing debt (451 of 563 packets carry no
    # verifiable_closure) is NOT redded here. A gate that reds the trunk on day
    # one gets switched off.

    # ADVISORY, never a gate (885-92iu). The gate above refuses NEW debt; this
    # names the STANDING debt, every run, so it cannot go quiet the way
    # 795-5itp's closure did for eight days. Reporting on demand is not
    # reporting: a number nobody is shown is a number nobody acts on.
    if _plan_bin="$(TILLANDSIAS_PLAN_BIN="${TILLANDSIAS_PLAN_BIN:-}" bash -c '. scripts/plan-binary-probe.sh; resolve_plan_binary')" \
       && [ -n "$_plan_bin" ] \
       && "$_plan_bin" capabilities 2>/dev/null | grep -qx declared-closures; then
        _closure_debt="$("$_plan_bin" declared-closures 2>/dev/null || true)"
        case "$_closure_debt" in
            violation:*) _warn "standing declared-closure debt: $_closure_debt (see 'tillandsias-plan declared-closures'; not a gate)" ;;
        esac
    fi

    # ADVISORY, never a gate (1130-i6xj). Shell idioms that pass on the host
    # that wrote them and fail somewhere else: SEVEN landed across three hosts
    # on 2026-09-12, every one green on trunk before it bit, four of them
    # freezing a platform apiece. A check able to freeze a platform in order to
    # fix them would cost more than it saves, so this only COUNTS — and the
    # count is split silent-degrade first, because a hook that quietly stops
    # guarding is worse than a fixture that fails by name.
    # ORDER 1570-g4rx: Lua on the one runner; stdout is the ONE verdict line,
    # read as a value (no `| head -1`), and a runner that cannot run it is
    # named rather than silently dropped.
    _portability="$(_run_lua_decider "scripts/lua/check-portability-idioms.lua" 2>/dev/null || true)"
    case "$_portability" in
        "portability-idioms: silent-degrade=0 loud-fail=0 (advisory)") : ;;
        portability-idioms:*) _warn "$_portability (see scripts/lua/check-portability-idioms.lua; not a gate)" ;;
        could-not-run:*) _warn "$_portability (the portability advisory did not run)" ;;
    esac

    # ORDER 656-spux. Every host compiles for itself and nothing else, so
    # cfg-gated code is verified by exactly the platform that cannot exercise
    # the other arms. This builds the workspace for ONE non-host target on hosts
    # that can. It SKIPS (exit 0, one line saying why) where the rustup std or
    # the C cross-toolchain is absent — 115 MiB of mingw is not something to
    # force onto every machine as a side effect of a lint, and a check that
    # reddens a host for lacking an optional toolchain would be turned off.
    #
    # Its first run found a live break on linux-next: a `#[cfg(unix)]`
    # definition with three unguarded callers and no fallback arm, invisible to
    # every host's gate. Same shape as 653-7rag.
    _step "Cross-target workspace clippy (656-spux, 958-w4kq)..."
    # PORTED to Lua and upgraded to clippy -D warnings (958-w4kq):
    # scripts/lua/check-cross-target-build.lua. A host with the mingw C
    # toolchain now gets the target for the PINNED toolchain added, so the
    # check refuses instead of skipping on every gate since 1562-tc7p.
    if ! _run_lua_decider "scripts/lua/check-cross-target-build.lua" 2>&1; then
        _error "the workspace does not compile or lint clean for a non-host target (656-spux, 958-w4kq) — a cfg arm is missing a fallback, or cfg(windows) code fails clippy"
        exit 1
    fi

    # Order 1148-3439. The salvage-refs ledger (plan/salvage-refs.d/) is the
    # standing record the sweep files to now that its old target is archived;
    # every line must parse and name a ref still on origin or marked deleted.
    _step "Checking the salvage-refs ledger (1148-3439)..."
    if ! _run_lua_decider "scripts/lua/check-salvage-refs-ledger.lua" 2>&1; then
        _error "the salvage-refs ledger carries a malformed line or names a ref that is gone without a ' deleted' marker (plan/salvage-refs.d/)"
        exit 1
    fi
    _info "salvage-refs ledger check passed"

    # Order 795-imz3. `if ! <pipeline>` verdicts invert under pipefail when the
    # consumer exits early (grep -q SIGPIPEs its producer), so the gate refuses
    # the shape outright across scripts/ and build.sh. The gate shipped in
    # 3b71b105a but was invoked by nothing here; wiring it activates it as a
    # real --check gate (same activation shape as 599-4wzr below).
    # ORDER 1305-udgs — HOISTED into the fast-refusal tier above. It ran here,
    # after the compile phase, so a guard decidable in about a second cost a full
    # gate to report.

    # Order 680-zphp. Fail loud if an expert-groundtruth case pins `status:` on a
    # packet whose LIVE status is non-terminal — such a pin reds the 4-verifier
    # ratification harness on the next legitimate ledger update (it fired 3x:
    # 394d twice, 394e). Terminal pins and frozen-fixture pins are exempt.
    # PILOT 2 of the class selector (765-xpct). Declared inputs: the spec/litmus
    # corpus, the plan ledger, and the plan crate — it compares groundtruth pins
    # against LIVE packet status, so it reads all three and nothing else.
    # Measured at 1,083ms of the warm --check by the velocity audit.
    _step "Checking groundtruth cases for mutable-status pins (680-zphp)..."
    if _class_may_skip groundtruth-mutable-status-pins specs plan-ledger path:crates/tillandsias-plan/*; then
        _class_skip_line groundtruth-mutable-status-pins specs plan-ledger path:crates/tillandsias-plan/*
    elif ! _run_lua_decider "scripts/lua/check-groundtruth-mutable-status-pins.lua" 2>&1; then
        _error "an expert-groundtruth case pins status on a live non-terminal packet — it will red the harness on the next ledger update (680-zphp)"
        exit 1
    else
        _info "Groundtruth status-pin guard passed"
    fi

    # Order 440 / 599-4wzr: the status vocabulary in plan/index.yaml
    # (default_status_values) and plan/schema.yaml (statuses) must not diverge —
    # a silent divergence would let the 650-dq6u ladder and the schema disagree.
    # This guard shipped (order 440) but was ORPHANED (invoked by nothing) until
    # the guard-activation audit (599-4wzr) surfaced it; wiring it here activates
    # it as a real --check gate.
    # Order 761-g36m: a bash-4-only construct in a shared script fails on
    # Apple's bash 3.2 as a silent bad substitution or an empty verdict —
    # the class that blocked every macOS push on 2026-08-16
    # (agent-identity.sh) and emptied the windows sources verdict on
    # 2026-08-14 (723-b9cn). Scripts must be 3.2-clean, refuse loudly, or
    # carry the probed-fallback dual marker; the allowlist inside the
    # checker is a burndown list, never an escape hatch.
    # Order 309: the guest headless unit forks podman, and order 308 proved a
    # cap-stripped uid-0 podman selects ROOTLESS mode and wedges every ensure.
    # Re-adding confinement without the listener/orchestrator split reproduces
    # that outage, so the absence of those directives is now enforced rather
    # than merely true.
    _step "Checking guest headless unit hardening (309)..."
    if ! _run_lua_decider "scripts/lua/check-guest-unit-hardening.lua" 2>&1; then
        _error "the guest headless unit carries confinement directives that wedge podman — see the verdict above (309)"
        exit 1
    fi
    _info "Guest unit hardening guard passed"

    # ORDER 1582-c32p — the dialect gate's case-in-$( ) rule on the shape bash
    # 3.2 misparses when the `$(` opens MID-line (a continued pipeline) and the
    # unparenthesised pattern sits lines later; red on it, green on (pat) and
    # inside single quotes, comments, escaped regexes and awk programs.
    _step "Checking the dialect gate's open-\$( ) case fixture (1582-c32p)..."
    if ! _run_lua_decider "scripts/lua/test-bash-dialect-open-cs-case.lua" 2>&1; then
        _error "the dialect gate no longer refuses an unparenthesised case pattern inside a multi-line \$( ), or refuses a safe form — see the FAIL lines above (1582-c32p)"
        exit 1
    fi
    _info "Dialect open-\$( ) case fixture passed"

    # The cheatsheet-reference checker's own fixture (1570-k4fx), a Lua fixture
    # on the one runner: both reference shapes, See-also scoping, a dangling
    # reference refused by name and its negative control, a PATH that resolves
    # nothing, no cheatsheets/ refused. The checker itself is gate step 165.
    _step "Checking the cheatsheet-reference checker's fixture (1570-k4fx)..."
    if ! _run_lua_decider "scripts/lua/test-cheatsheet-refs.lua" 2>&1; then
        _error "the cheatsheet-reference checker's fixture failed — see the FAIL lines above (1570-k4fx)"
        exit 1
    fi
    _info "Cheatsheet-reference fixture passed"

    # Locale bundles and help scripts are complete and parse (2096-pq2g; the
    # Lua port of the never-run scripts/test-locale-coverage.sh).
    _step "Checking locale bundle coverage and help-script syntax (2096-pq2g)..."
    if ! _run_lua_decider "scripts/lua/check-locale-coverage.lua" 2>&1; then
        _error "a full locale bundle lacks an L_* name en.sh defines, or a bundle/help script does not parse (2096-pq2g)"
        exit 1
    fi
    _info "Locale coverage check passed"

    # The forge browser-claim guard's own fixture (1746-2szd): this tree, the
    # pre-fix forge-quick-intro refused, negations, an image that ships a
    # browser, and no Containerfile.
    _step "Checking the forge browser-claim guard's fixture (1746-2szd)..."
    if ! _run_lua_decider "scripts/lua/test-forge-skill-browser-claims-match-image.lua" 2>&1; then
        _error "the forge browser-claim guard's fixture failed — see the FAIL lines above (1746-2szd)"
        exit 1
    fi
    _info "Forge browser-claim fixture passed"

    # The no-host-browser-launch guard's own fixture (1713-3v3f): this tree, a
    # planted second launch site refused, cardinality, comment/test blindness,
    # launcher context, and an empty root.
    _step "Checking the no-host-browser-launch guard's fixture (1713-3v3f)..."
    if ! _run_lua_decider "scripts/lua/test-no-host-browser-launch.lua" 2>&1; then
        _error "the no-host-browser-launch guard's fixture failed — see the FAIL lines above (1713-3v3f)"
        exit 1
    fi
    _info "No-host-browser-launch fixture passed"

    # 1750-a4re: the forge's Claude Bash hook fails CLOSED (no decider -> every
    # command refused, a decider that fails -> refused), the overlay names a
    # shipped absolute path, the pre-1750 bare command exits 127 (the
    # fail-open), and the host bridge still allows on the same missing binary.
    _step "Checking the forge Bash policy hook fails closed (1750-a4re)..."
    if ! _run_lua_decider "scripts/lua/test-forge-bash-policy-hook-fails-closed.lua" 2>&1; then
        _error "the forge Bash policy hook fixture failed — see the FAIL lines above (1750-a4re)"
        exit 1
    fi
    _info "Forge Bash policy hook fixture passed"

    # 1750-a4re: staging the decider is loud where an image is built, a named
    # skip on compile-only lanes, and never blocks the router sidecar.
    _step "Checking forge decider staging (1750-a4re)..."
    if ! _run_lua_decider "scripts/lua/test-forge-plan-bin-staging.lua" 2>&1; then
        _error "the forge decider staging fixture failed — see the FAIL lines above (1750-a4re)"
        exit 1
    fi
    _info "Forge decider staging fixture passed"

    # 1762-bano: the host trust-store guard's fixture (live tree, an NSS add
    # refused, a Rust update-ca-trust refused, a marked preview CA allowed, a
    # comment ignored).
    _step "Checking the host trust-store guard's fixture (1762-bano)..."
    if ! _run_lua_decider "scripts/lua/test-enclave-ca-not-host-trusted.lua" 2>&1; then
        _error "the host trust-store guard's fixture failed — see the FAIL lines above (1762-bano)"
        exit 1
    fi
    _info "Host trust-store fixture passed"

    # 1776-ch4m: the launch-images guard's fixture (live tree, the operator's
    # chromium-framework hole refused, a site / ensure line / dependency /
    # marker covering it, test code ignored, zero literals refused).
    _step "Checking the launch-images guard's fixture (1776-ch4m)..."
    if ! _run_lua_decider "scripts/lua/test-launch-images-table.lua" 2>&1; then
        _error "the launch-images guard's fixture failed — see the FAIL lines above (1776-ch4m)"
        exit 1
    fi
    _info "Launch-images fixture passed"

    # 1756-z3kz: the embedded-ELF arch check release.yml runs on every binary:
    # matching images pass, a foreign one is refused by offset, a decoy magic is
    # not an image, too few images are refused, a non-ELF is could-not-run.
    _step "Checking the embedded-ELF arch checker's fixture (1756-z3kz)..."
    if ! _run_lua_decider "scripts/lua/test-embedded-elf-arch.lua" 2>&1; then
        _error "the embedded-ELF arch checker's fixture failed — see the FAIL lines above (1756-z3kz)"
        exit 1
    fi
    _info "Embedded-ELF arch fixture passed"

    # ORDER 1800-nvsc — the parameterised litmus deciders (scripts/lua/
    # litmus-decide.lua) replace piped `command:` strings family by family.
    # Their fixture constructs every outcome against a fake cargo: a FAILED
    # run names its tests (the 1799-5kvy empty-output red), zero tests is
    # could-not-run, a missing tool is could-not-run, one cached producer run
    # serves two judgements, transient-only retries, file-grep's three modes.
    _step "Checking the litmus decider fixture (1800-nvsc)..."
    if ! _run_lua_decider "scripts/lua/test-litmus-decide.lua" 2>&1; then
        _error "litmus-decide.lua no longer keeps its contract — see the FAIL lines above (1800-nvsc)"
        exit 1
    fi
    _info "Litmus decider fixture passed"

    # The litmus-piped-commands backlog counter (methodology/convergence.yaml,
    # advisory): piped command: lines by decision family. Printed, never
    # refused; the ratchet above is what refuses growth.
    _step "Counting piped litmus commands by family (1800-nvsc, advisory)..."
    _run_lua_decider "scripts/lua/census-litmus-pipes.lua" 2>&1 || _warn "the litmus pipe census could not run (advisory; 1800-nvsc)"

    # ORDER 1590-j20f — a test that builds a path from compile-time
    # env!("CARGO_MANIFEST_DIR") reads the checkout that COMPILED it, and with
    # a shared CARGO_TARGET_DIR cargo reuses that binary from another worktree
    # (it drops the env-dep it set itself). Refuses a new site in test code
    # beyond its per-file floor and prints the count; the fixture shows the
    # defect on a real cargo (two copies, one target) and the guard's arms.
    # ORDER 2007-vy3p — a grep pattern this host's grep cannot compile makes
    # grep exit 2, and `if grep -q` reads exit 2 as a clean miss: the check
    # passes without having run (2006-wahn: BSD grep rejected the attestation
    # grammar's '^(|...' and the plan-only lane admitted every line). Compiles
    # every literal pattern in scripts/ and the hooks under THIS grep; the
    # fixture also proves the push and purge gates refuse on exit 2.
    _step "Checking every literal grep pattern compiles under this grep (2007-vy3p)..."
    if ! _run_lua_decider "scripts/lua/check-grep-patterns-compile.lua" 2>&1; then
        _error "a grep pattern does not compile under this host's grep — a gate using it would pass without running (2007-vy3p)"
        exit 1
    fi
    _step "Checking gate greps fail closed on exit 2 (2007-vy3p)..."
    if ! _run_lua_decider "scripts/lua/test-grep-exit-two-fails-closed.lua" 2>&1; then
        _error "a gate grep reads exit 2 as a pass — see the FAIL lines above (2007-vy3p)"
        exit 1
    fi
    _step "Checking for new compile-time CARGO_MANIFEST_DIR paths in tests (1590-j20f)..."
    if ! _run_lua_decider "scripts/lua/check-manifest-dir-env.lua" 2>&1; then
        _error "a test reads a fixture through compile-time env!(\"CARGO_MANIFEST_DIR\") — use std::env::var(\"CARGO_MANIFEST_DIR\") at runtime (1590-j20f)"
        exit 1
    fi
    _info "CARGO_MANIFEST_DIR ratchet passed"
    _step "Checking the CARGO_MANIFEST_DIR ratchet's fixture (1590-j20f)..."
    if ! _run_lua_decider "scripts/lua/test-manifest-dir-env.lua" 2>&1; then
        _error "the CARGO_MANIFEST_DIR fixture failed — see the FAIL lines above (1590-j20f)"
        exit 1
    fi
    _info "CARGO_MANIFEST_DIR fixture passed"

    # The guard-activation auditor's own fixture (1570-25iq), a Lua fixture on
    # the one runner: parity with the pre-port .sh, an orphan that refuses, the
    # 1087-h2z9 symlink-farm shape, an empty population refused. The auditor
    # itself runs as gate step 190.
    _step "Checking the guard-activation auditor's fixture (1570-25iq)..."
    if ! _run_lua_decider "scripts/lua/test-audit-guard-activation.lua" 2>&1; then
        _error "the guard-activation auditor no longer agrees with its pre-port .sh, or stopped refusing an orphan — see the FAIL lines above (1570-25iq)"
        exit 1
    fi
    _info "Guard-activation auditor fixture passed"

    # ORDER 1584-ik5v. The local-expert health probe is Lua; its fixture runs
    # the port and the pre-port .sh against a stub curl in four modes and
    # requires the same line and exit code from both (skips by name on a
    # native Windows host, which cannot exec the shell stub by bare name).
    _step "Checking the local-expert health probe answers as before (1584-ik5v)..."
    if ! _run_lua_decider "scripts/lua/test-check-local-expert-health.lua" 2>&1; then
        _error "the local-expert health probe no longer answers line-for-line as the .sh did — see the FAIL lines above (1584-ik5v)"
        exit 1
    fi
    _info "Local-expert health probe fixture passed"

    # The end-user-installer output guard's own fixture (1561-47a8), a Lua
    # fixture on the one runner: a flag-naming line refused by file:line, the
    # power-user-only exemption, a retired PENDING-1560-UAM3 marker exempting
    # nothing (1560-uam3), a comment not counted,
    # install.sh above its floor refused. The guard itself runs as gate step 800.
    _step "Checking the end-user installer output guard's fixture (1561-47a8)..."
    if ! _run_lua_decider "scripts/lua/test-check-installer-end-user-output.lua" 2>&1; then
        _error "the end-user installer output guard stopped refusing a diagnostic line, or lost an exemption — see the FAIL lines above (1561-47a8)"
        exit 1
    fi
    _info "End-user installer output guard fixture passed"

    # The Linux installer runs the SOFT reset quietly into its setup log
    # (1738-wqmt): the fixture RUNS install.sh's own reset block against a stub.
    _step "Checking the Linux installer runs the soft reset quietly (1738-wqmt)..."
    if ! _run_lua_decider "scripts/lua/test-install-linux-setup-is-quiet.lua" 2>&1; then
        _error "install.sh prints power-user text, calls a non-SOFT reset, or does not log it — see the FAIL lines above (1738-wqmt)"
        exit 1
    fi
    _info "Linux installer soft-reset fixture passed"

    _step "Checking the litmus step model (901-jtvi)..."
    if ! _run_lua_decider "scripts/lua/test-litmus-step-model.lua" 2>&1; then
        _error "the litmus step model regressed — a producer's failure or its stderr can go missing again (901-jtvi)"
        exit 1
    fi
    _info "Litmus step-model fixture passed"

    # ORDER 1588-27v3 — a claim names a fleet host. The WIP cap counts claims
    # per host string, so `--host x` held nothing and passed it; set-field now
    # refuses a host outside methodology packet_discipline.fleet_hosts.
    _step "Checking a claim by an unlisted host is refused (1588-27v3)..."
    if ! _run_lua_decider "scripts/lua/test-claim-unknown-host.lua" 2>&1; then
        _error "set-field no longer refuses a claim by a host outside packet_discipline.fleet_hosts, or no longer admits a listed one — see the FAIL lines above (1588-27v3)"
        exit 1
    fi
    _info "Unknown-host claim fixture passed"

    # ORDER 2244-ge9s — step 380's negative control splits a log on purpose;
    # it must never do it into the host's shared log under this gate's run id,
    # where a step in another lane is charged with it (#1369, #1349).
    _step "Checking the metrics-isolation fixture keeps off the shared timing log (2244-ge9s)..."
    if ! _run_lua_decider "scripts/lua/test-metrics-isolation-keeps-off-the-shared-log.lua" 2>&1; then
        _error "test-gate-step-metrics-isolation.lua wrote a record carrying the gate's run id into a log the gate's leak check reads — keep its split in a fixture-private fallback dir with the run id unset; see the FAIL lines above (2244-ge9s)"
        exit 1
    fi
    _info "Metrics-isolation shared-log fixture passed"

    # ORDER 1592-idmu — the diff-scoped guards read the base frozen at gate
    # start (TILLANDSIAS_GATE_DIFF_BASE), so a fetch mid-gate cannot move it.
    _step "Checking the diff-scoped guards read a frozen base (1592-idmu)..."
    if ! _run_lua_decider "scripts/lua/test-gate-diff-base-frozen.lua" 2>&1; then
        _error "a diff-scoped guard reads the live origin/linux-next again, or the gate no longer freezes the base — see the FAIL lines above (1592-idmu)"
        exit 1
    fi
    _info "Frozen diff-base fixture passed"

    # ORDER 2241-f8jg — `rev-parse --verify <40-hex>` answers 0 for a missing
    # object, so a frozen base absent from a checkout read as valid and the
    # diff-scoped guards judged nothing. Each must take its named
    # unavailable-base path instead.
    _step "Checking the diff-scoped guards name a missing base (2241-f8jg)..."
    if ! _run_lua_decider "scripts/lua/test-added-deciders-refuse-a-missing-base.lua" 2>&1; then
        _error "a diff-scoped guard verified a base that names no commit and judged past it — verify the base as <base>^{commit}; see the FAIL lines above (2241-f8jg)"
        exit 1
    fi
    _info "Missing diff-base fixture passed"

    # ORDER 1581-d9ig — no fixture prunes or gcs the operator's checkout. Two
    # fixtures' teardown ran `git -C "$ROOT" worktree prune`, which inside the
    # WSL guest deletes every Windows worktree whose C:/ path the guest cannot
    # see. A fixture removes its OWN worktree; pruning a scratch repo is fine.
    _step "Checking no script or litmus step prunes the operator checkout (1581-d9ig)..."
    if ! _run_lua_decider "scripts/lua/check-fixture-prunes-checkout.lua" 2>&1; then
        _error "a script or litmus step runs git worktree prune or git gc against the checkout — see the lines above; remove only its own worktree (1581-d9ig)"
        exit 1
    fi
    _info "No fixture prunes the checkout"

    _step "Checking the fixture-prune guard's fixture (1581-d9ig)..."
    if ! _run_lua_decider "scripts/lua/test-fixture-prunes-checkout.lua" 2>&1; then
        _error "the fixture-prune guard no longer refuses a root prune or allows a scratch one — see the FAIL lines above (1581-d9ig)"
        exit 1
    fi
    _info "Fixture-prune guard fixture passed"

    _step "Checking every litmus definition parses (933-4gm8)..."
    # PORTED to Lua (1585-hb8w): scripts/lua/check-litmus-yaml-parses.lua.
    if ! _run_lua_decider "scripts/lua/check-litmus-yaml-parses.lua" 2>&1; then
        _error "a litmus YAML does not load — the runner's fallbacks would silently re-bucket it (933-4gm8; the named file is above)"
        exit 1
    fi
    _info "Litmus YAML parse gate passed"

    # ORDER 2402-mw57 — two files declared one litmus id and the runner loaded
    # only one of them, so the other's steps never ran.
    _step "Checking every litmus id is declared once, by the file it resolves to (2402-mw57)..."
    if ! _run_lua_decider "scripts/lua/check-litmus-id-unique.lua" 2>&1; then
        _error "a litmus id is declared twice, or by a file it does not resolve to — the runner loads one and the other never runs (2402-mw57; the REFUSED lines are above)"
        exit 1
    fi
    _info "Litmus id uniqueness gate passed"

    # ORDER 814-75yf — --check runs the workspace suite on Linux on every host, so a test
    # that reads /proc is green here and red natively on Windows and macOS.
    _step "Checking no ungated test reads a Linux-only host path (814-75yf)..."
    if ! _run_lua_decider "scripts/lua/check-test-host-paths.lua" 2>&1; then
        _error "a test reads /proc, /sys or /dev (or builds MetricsSampler::new()) outside cfg(target_os); it can only pass on Linux (814-75yf; the REFUSED lines are above)"
        exit 1
    fi
    _info "Test host-path gate passed"

    # ORDER 1594-mtc3 — relay-preflight's phase 5 does not select a test-*.sh
    # the diff deletes (every shell->lua port deletes one) as a touched fixture.
    _step "Checking relay-preflight skips deleted fixtures (1594-mtc3)..."
    if ! _run_lua_decider "scripts/lua/test-relay-preflight-deleted-fixture.lua" 2>&1; then
        _error "relay-preflight phase 5 selects a fixture the diff deleted, or lost a present one — see the FAIL lines above (1594-mtc3)"
        exit 1
    fi
    _info "Relay-preflight deleted-fixture check passed"

    # ORDER 2065-skdk — relay-preflight runs its tray,listen-vsock pass for any
    # tillandsias-headless source change, not only src/tray/ (#1034 was evicted
    # at the land gate on tray tool-count pins its preflight never ran).
    _step "Checking relay-preflight's tray pass trigger (2065-skdk)..."
    if ! _run_lua_decider "scripts/lua/test-relay-preflight-tray-trigger.lua" 2>&1; then
        _error "relay-preflight's tray,listen-vsock trigger skips a headless source change or runs for an unrelated one — see the FAIL lines above (2065-skdk)"
        exit 1
    fi
    _info "Relay-preflight tray trigger check passed"

    # ORDER 2282-asxn — relay-preflight runs every check-* decider the diff
    # touches, derived by gate-changed.sh --checks (#1109, #1135 and #1190 were
    # evicted on deciders its hand-kept list lacked).
    _step "Checking relay-preflight's derived decider phase (2282-asxn)..."
    if ! _run_lua_decider "scripts/lua/test-relay-preflight-derived-checks.lua" 2>&1; then
        _error "relay-preflight no longer runs the check-* deciders the diff touches, or runs none when it cannot scope the change — see the FAIL lines above (2282-asxn)"
        exit 1
    fi
    _info "Relay-preflight derived-checks fixture passed"

    # ORDER 2285-jvg6 — at intake, a green nextest run reads green, and a result
    # log that could not be converted is named with its reason.
    _step "Checking intake judges nextest's own results (2285-jvg6)..."
    if ! _run_lua_decider "scripts/lua/test-gate-changed-nextest-transcript.lua" 2>&1; then
        _error "gate-changed --intake misreads a nextest run, or hides why its log could not be converted — see the FAIL lines above (2285-jvg6)"
        exit 1
    fi
    _info "Intake nextest transcript fixture passed"

    # ORDER 1597-rrku — the mirror's discipline parser and its fixture probe
    # ruby by running it: a forge's `ruby` is a Homebrew shim that exits 127.
    _step "Checking the discipline parser probes ruby by running it (1597-rrku)..."
    if ! _run_lua_decider "scripts/lua/test-ruby-probe-runs.lua" 2>&1; then
        _error "the mirror discipline parser or its fixture checks ruby by presence again — a shim that cannot run would read as ruby (1597-rrku)"
        exit 1
    fi
    _info "Ruby probe fixture passed"

    # ORDER 1599-egzz — every gate touches the gating checkout's tracked files
    # before any cargo, so a shared target cannot serve another checkout's units.
    _step "Checking every gate touches its checkout's tracked files (1599-egzz)..."
    if ! _run_lua_decider "scripts/lua/test-gate-touch.lua" 2>&1; then
        _error "the gate-start touch moved, lost a gate mode, or no longer reaches every tracked file — a shared target could serve another checkout's code (1599-egzz)"
        exit 1
    fi
    _info "Gate-touch fixture passed"

    # ORDER 1602-3ave — a gate-failed eviction comment carries the failing
    # step's verdict lines, not only the last five lines of the gate log.
    _step "Checking eviction comments name the failing step (1602-3ave)..."
    if ! _run_lua_decider "scripts/lua/test-land-queue-eviction-comment.lua" 2>&1; then
        _error "the land queue's eviction comment no longer carries the failing step's FAIL lines — an eviction could not be diagnosed after the fact (1602-3ave)"
        exit 1
    fi
    _info "Eviction-comment fixture passed"

    # ORDER 1606-25nf — the mirror follows a work ref upstream rewrote (when
    # upstream provably held every commit it drops) and publishes the rest as
    # diverged, instead of serving a dead tip under heads-current.
    _step "Checking the mirror follows rewritten work refs (1606-25nf)..."
    if ! _run_lua_decider "scripts/lua/test-mirror-follows-rewritten-work-refs.lua" 2>&1; then
        _error "the mirror's reconcile pass no longer follows an upstream rewrite, clobbers an un-relayed head, or reports heads-current over a diverged work ref (1606-25nf)"
        exit 1
    fi
    _info "Mirror rewrite-follow fixture passed"

    _step "Checking the nix-capability probe's evidence survives a noisy shell (917-zkge)..."
    if ! _run_lua_decider "scripts/lua/test-probe-nix-capability-evidence.lua" 2>&1; then
        _error "a capable row can carry shell noise as its proof that nix answered (917-zkge)"
        exit 1
    fi
    _info "Probe evidence-capture guard passed"

    _step "Checking a gate stamp cannot be written unearned (940-f77j)..."
    # 2234-gmmc: the fixture is Lua. No runnable plan binary is a failed check.
    _gsme_plan="$(cd "$SCRIPT_DIR" && . scripts/plan-binary-probe.sh 2>/dev/null && resolve_plan_binary 2>/dev/null)" || _gsme_plan=""
    case "$_gsme_plan" in ./*) _gsme_plan="$SCRIPT_DIR/${_gsme_plan#./}" ;; esac
    if [[ -z "$_gsme_plan" ]]; then
        _error "could-not-run:gate-stamp-must-be-earned:no-plan-binary — scripts/lua/test-gate-stamp-must-be-earned.lua needs tillandsias-plan script run (940-f77j)"
        exit 1
    fi
    if ! (cd "$SCRIPT_DIR" && _run "$_gsme_plan" script run scripts/lua/test-gate-stamp-must-be-earned.lua) 2>&1; then
        _error "a caller can stamp a tree the gate never passed — the stamp stops meaning 'this tree is green' (940-f77j)"
        exit 1
    fi
    _info "Gate-stamp earned-only guard passed"

    _step "Checking the hardware fingerprint refuses an untrue twin claim (805-r98w)..."
    # 2333-rqjn: the fixture is Lua. No runnable plan binary is a failed check.
    _hwfp_plan="$(cd "$SCRIPT_DIR" && . scripts/plan-binary-probe.sh 2>/dev/null && resolve_plan_binary 2>/dev/null)" || _hwfp_plan=""
    case "$_hwfp_plan" in ./*) _hwfp_plan="$SCRIPT_DIR/${_hwfp_plan#./}" ;; esac
    if [[ -z "$_hwfp_plan" ]]; then
        _error "could-not-run:hardware-fingerprint:no-plan-binary — scripts/lua/test-hardware-fingerprint.lua needs tillandsias-plan script run (805-r98w)"
        exit 1
    fi
    if ! (cd "$SCRIPT_DIR" && _run "$_hwfp_plan" script run scripts/lua/test-hardware-fingerprint.lua) 2>&1; then
        _error "the hardware fingerprint would bless two different machines as a control — every tier number keyed on it inherits the difference (805-r98w)"
        exit 1
    fi
    _info "Hardware-fingerprint gate passed"

    # The uninstall app-dir sweep moved to gate step 402-2109-umac (Lua).

    # The approved-UX-string gate moved to gate step 909-2257-ba7e (Lua).

    # ORDER 1022-y7kc cause 2. An orphaned guard is fixed by INVOKING it
    # (865-n8vq): a guard with no caller on any activation surface is a file
    # that looks like protection and provides none, and audit-guard-activation
    # fails --ci-full on exactly that. Both of these are STATIC — they read
    # source and nothing else — so --check is their surface.
    # ORDER 1022-y7kc cause 2, the fifth orphan. lenovinha's guard, wired here
    # with their go-ahead: build.sh was mine while 1003-444f was open and two
    # of us editing it inside one hour is how the merge conflict earlier this
    # cycle happened.
    #
    # It refuses \t, \d, \s and \w inside a grep/grep -E pattern in a litmus
    # command, because GNU ERE does not define them. GNU grep warns "stray \
    # before t" on STDERR — which a `-q` step discards — and then matches a
    # literal `t`, so the pattern silently never matches. That is not
    # hypothetical: it is how two --by-hardware steps of mine passed every
    # standalone check and failed in the runner, and I misdiagnosed it as
    # SIGPIPE from a comment block I had just read. The divergence is silent in
    # both directions, because an interactive shell here has `grep` shadowed by
    # a ugrep wrapper that DOES interpret those escapes, so hand-verification
    # and the runner disagree without either being wrong about itself.
    #
    # STATIC and unconditional — it reads openspec/litmus-tests/*.yaml and
    # nothing else, no podman, no network, no host state — so it has no skip
    # path and cannot be green-in-name-only. Measured green on two hosts:
    # `ok:litmus-grep-escapes:421 checked` on yoga and on lenovinha at HEAD.
    #
    # The rule and its entry point are one Lua file since 1637-5765 (the .sh
    # and scripts/lib/litmus-grep-escapes.awk are retired). The 8-arm fixture
    # (scripts/lua/test-litmus-grep-escapes.lua) is already wired into local-ci.sh,
    # so --check needs only the check itself.
    _step "Checking litmus grep patterns use no GNU-undefined escapes (901-jtvi)..."
    # PORTED to Lua (1637-5765): scripts/lua/check-litmus-grep-escapes.lua.
    if ! _run_lua_decider "scripts/lua/check-litmus-grep-escapes.lua" 2>&1; then
        exit 1
    fi

    _step "Checking no litmus step declares a phase the runner does not read (2349-b3u2)..."
    if ! _run_lua_decider "scripts/lua/check-litmus-step-phase.lua" 2>&1; then
        exit 1
    fi

    _step "Checking every script a litmus step names exists (2731-rt75)..."
    if ! _run_lua_decider "scripts/lua/check-litmus-step-scripts-exist.lua" 2>&1; then
        exit 1
    fi

    _step "Checking every litmus is bound under a spec or tombstoned (2736-8vbc)..."
    if ! _run_lua_decider "scripts/lua/check-litmus-bound-or-tombstoned.lua" 2>&1; then
        exit 1
    fi

    _step "Checking the CA path has one declaration (998-3z6g)..."
    # PORTED to Lua (1526-gv3t): scripts/lua/check-ca-path-literals.lua.
    if ! _run_lua_decider "scripts/lua/check-ca-path-literals.lua" 2>&1; then
        exit 1
    fi

    # 1027-539s. SIBLING of the check above, not a widening of it: that one
    # counts the PRE-migration `/tmp/tillandsias-ca`, this one counts the state
    # ROOT the manifest now declares. Neither has ever watched the other's
    # subject, which is how a second root literal landed in 1019-ivia without
    # tripping anything.
    _step "Checking the state root has one declaration (1027-539s)..."
    # PORTED to Lua (1527-v7cy): scripts/lua/check-state-root-literals.lua.
    if ! _run_lua_decider "scripts/lua/check-state-root-literals.lua" 2>&1; then
        exit 1
    fi

    # 967-6ax6 criterion 1, ported by 1484-uf29. The creator and consumer are
    # explicit cacheable reads; no Bash compatibility branch remains.
    _step "Checking the inference container name agrees across producers (967-6ax6)..."
    if ! _run_lua_decider "scripts/lua/source-agreements.lua" \
        inference_container_name_agreement scripts/dev-inference-ensure.sh \
        crates/tillandsias-headless/src/accel_probe.rs 2>&1; then
        exit 1
    fi

    # ORDER 1054-zvq4. The check is pure over the dictionary, the locale files
    # it scans and the checker itself, so its verdict is memoised on a digest of
    # exactly those inputs (scripts/lua/terminology-check-memo.lua). A hit repeats a
    # verdict the same bytes earned; a change to any of them is a miss and runs
    # it. Measured before memoising: 14.3s (yoga), 33.4s (lenovinha), 29.8s
    # (macbookair), 25.4s (pirria), fail_pct=0 on all four — the step topped the
    # skippable list on three hosts in the 2026-09-05 recurrence audit.
    #
    # The timing record carries hit= so the NEXT audit can measure the hit rate
    # instead of bounding it: saved_ms_upper was only ever an upper bound
    # because the timing log carried no input identity, and a memo that did not
    # say whether it hit would leave the next reader with the same bound.
    _step "Checking user-visible terminology against the dictionary (629-t6bx)..."
    _term_t0="$(timing_now_ms)"
    if _term_memo="$(_run_lua_decider "scripts/lua/terminology-check-memo.lua" check 2>/dev/null)"; then
        _info "$_term_memo — dictionary, locales and checker unchanged since the last pass; check not re-run"
        timing_emit terminology-check-hit check "$_term_t0" 0 || true
    else
        # 1247-nx5c: ported to scripts/lua (the shell-to-lua carried
        # obligation); the verdict grammar is unchanged.
        if ! _run_lua_decider "scripts/lua/check-terminology.lua" 2>&1; then
            timing_emit terminology-check-miss check "$_term_t0" 1 || true
            # The script names the file, the variant and the offending string, and
            # says the two remedies (fix the string, or add the variant to the
            # dictionary if it is correct). Do not restate a cause here — its
            # verdict distinguishes a violation from a blocked/unreadable
            # dictionary, and a wrapper that collapses those sends the reader to
            # the wrong fix.
            exit 1
        fi
        # RECORD ONLY AFTER A PASS, the same rule the gate stamp follows: a red
        # verdict must never be memoised, or the next gate would repeat a
        # failure's exit code as a hit and the check would go permanently green.
        _run_lua_decider "scripts/lua/terminology-check-memo.lua" record >/dev/null 2>&1 || true
        timing_emit terminology-check-miss check "$_term_t0" 0 || true
    fi
    _info "Terminology gate passed"

    _step "Checking plan/schema status-vocab divergence (440)..."
    if ! _run_lua_decider "scripts/lua/check-plan-schema-divergence.lua" 2>&1; then
        # Do NOT restate the cause here: the script emits one of three verdicts
        # (diverges / index-load-failed / unreadable) and this wrapper used to
        # assert "vocabularies diverge" for all of them, which sent a reader to
        # diff two identical lists while the real fault was an unloadable index
        # (order 720-24u6). The verdict line above is the cause.
        _error "plan/schema status-vocab gate refused (440) — see the verdict line above"
        exit 1
    fi
    _info "Plan/schema status-vocab check passed"

    # Order 631-wpkd. Canonical skills/ is the single source of truth and every
    # runtime reaches a skill by symlink. The layout section CLAIMED that while
    # thirteen skills lived only under .claude/skills/ — including a macOS build
    # skill invisible to every non-Claude harness. What a host can do must not
    # depend on which harness launched it, and prose could not notice it had
    # stopped being true.
    _step "Checking skills have exactly one source of truth (631-wpkd)..."
    if ! _run_lua_decider "scripts/lua/check-skills-single-source.lua" 2>&1; then
        # Order 1256-f7td. The remedy follows the VIOLATION printed above, and it
        # never offers HARNESS-SCOPED.txt for a link-shape problem: a skill that
        # is reachable is not harness-scoped, and "declare it" is the one-commit
        # exit that silences this check permanently under push pressure.
        _error "skills are not single-source (631-wpkd): read the violation line above. missing-from-runtime / link-leaves-canonical / a real directory where a link belongs => LINK the runtime tree to canonical skills/ (one directory symlink or per-skill links). skills/HARNESS-SCOPED.txt is ONLY for a skill that genuinely exists for one runtime alone, never a fix for a link-shape mismatch."
        exit 1
    fi
    _info "Skills single-source check passed"

    # Order 721-77yu. A script that says "Pinned by litmus:<name>" is making a
    # verification claim, and until this gate existed nothing checked it: the
    # fragment-parse gate carried such a line for weeks against a test that had
    # never been written. Both empty shapes fail here — a name no test declares,
    # and a test no spec binds (execution is binding-driven, so an unbound test
    # runs in no suite and is as inert as a missing one).
    # Order 660-ryhn. The mirror image of 721-77yu: a litmus FILE nothing
    # binds never executes in any suite, and the suite prints PASS while the
    # author's assertions have run zero times. 26 files were in that state
    # when measured, security-critical ones among them. Creation-time gate:
    # retired files are exempt, historical strays are grandfathered (ratchet
    # list — deletions only), NEW unbound files refuse here.
    _step "Checking every litmus file is bound, retired, or grandfathered (660-ryhn)..."
    if ! _run_lua_decider "scripts/lua/check-litmus-bindings.lua" 2>&1; then
        _error "a litmus file exists that no suite will ever run, or a binding names no file (660-ryhn) — see the verdict line above"
        exit 1
    fi
    _info "Litmus bindings reconciliation passed"

    # Order 3038-5jga. Every litmus_tests list in byte order (2793-69kq). The
    # check lived only in litmus:litmus-bindings-sorted, which the door never
    # ran, so a PR that appended its binding passed preflight and was evicted
    # by the land queue before the gate (#2726 and one more, week of
    # 2026-12-21). As a literal step here, the door runs it too.
    _step "Checking every litmus_tests list is sorted (2793-69kq)..."
    if ! _run_lua_decider "scripts/lua/check-litmus-bindings-sorted.lua" 2>&1; then
        _error "a litmus_tests list is out of byte order, or has a duplicate or a malformed line — see the verdict line above; tillandsias-plan script run scripts/lua/check-litmus-bindings-sorted.lua -- --fix sorts it"
        exit 1
    fi
    _info "Litmus bindings are sorted"

    # Order 1397-eppt. CentiColon counts obligations from each spec's `## Status`
    # while tooling reads the litmus registry; 21 pairs disagreed (7 specs
    # counted active that the registry had retired, 3 with no status at all),
    # corrupting the denominator. A spec and its registry entry must now agree;
    # a pair that could not be decided from evidence is NAMED on every run.
    _step "Checking every spec and its registry entry agree on status (1397-eppt)..."
    # PORTED to Lua (1525-c6jm): scripts/lua/check-spec-registry-status.lua.
    if ! _run_lua_decider "scripts/lua/check-spec-registry-status.lua" 2>&1; then
        _error "a spec's ## Status disagrees with openspec/litmus-bindings.yaml (1397-eppt) — reconcile the pair with a recorded reason"
        exit 1
    fi
    _info "Spec/registry status agreement passed"
    # ...and the guard itself can fail: hermetic arms for a flipped word, a
    # missing section, an annotated line, and a named undecided pair.
    if ! _run_lua_decider "scripts/lua/test-spec-registry-status.lua" 2>&1; then
        _error "the spec/registry status guard no longer refuses what it must (1397-eppt)"
        exit 1
    fi

    # The six live/adversarial inference arms run through the dedicated Rust
    # production-CLI target above; a shell fixture would be a second authority.
    _step "Checking source-agreement production fixtures ran (1484-uf29)..."
    if ! _run cargo test -p tillandsias-plan --test lua_source_agreements \
        --manifest-path "$SCRIPT_DIR/Cargo.toml" production_script_run_preserves_pinned_exit_stdout_and_stderr_bytes -- --exact --test-threads=1 2>&1; then
        _error "the source-agreement production fixture matrix failed (1484-uf29)"
        exit 1
    fi
    _info "Source-agreement production fixture matrix passed"

    # 1034-whsp's cross-branch claim visibility fixture is gate step 953 (2173-inst).

    _step "Checking the raw frame-decode ratchet (795-5itp)..."
    # PORTED to Lua (1527-v7cy): scripts/lua/check-framing-raw-decodes.lua.
    if ! _run_lua_decider "scripts/lua/check-framing-raw-decodes.lua" 2>&1; then
        _error "the framing ratchet refused (795-5itp) — a new hand-rolled u32-BE frame decode, or a baseline nobody tightened after a migration"
        exit 1
    fi
    _info "Framing ratchet passed"

    _step "Checking the stale-base revert guard (1000-rqmx)..."
    if ! _run_lua_decider "scripts/lua/test-no-stale-base-revert.lua" 2>&1; then
        _error "the stale-base revert guard regressed (1000-rqmx) — a force push whose diff reverts untouched files would not be refused"
        exit 1
    fi
    _info "Stale-base revert guard passed"

    _step "Checking the stale-base revert guard's RECEIVING half (1001-i5ux)..."
    if ! _run_lua_decider "scripts/lua/test-no-stale-base-revert-pre-receive.lua" 2>&1; then
        _error "the pre-receive stale-base revert guard regressed (1001-i5ux) — a fast-forward push whose merge discards the trunk would be accepted by the mirror, which --no-verify cannot be blamed for"
        exit 1
    fi
    _info "Pre-receive stale-base revert guard passed"

    # 956-llei: a `phase: retired` litmus runs only under an explicit
    # `--phase retired`; the "all" default (which --diff-scope fails closed
    # into) must skip it with the retired reason. Two arms through the real
    # runner in a temp root; the retired probe fails loudly if it ever runs.
    _step "Checking retired-phase litmus tests run only when asked for (956-llei)..."
    if ! _run_lua_decider "scripts/lua/test-litmus-retired-phase-skip.lua" 2>&1; then
        _error "the litmus runner executes retired-phase tests under the default phase filter (956-llei) — see the verdict line above"
        exit 1
    fi
    _info "Litmus retired-phase check passed"

    # 956-llei: a litmus step that reads stdin must not swallow the rest of its
    # spec's bound test list (the instant sweep ran 1 of 29 ci-release tests
    # and reported PASS before the runner fed steps from /dev/null).
    _step "Checking a stdin-reading litmus step does not eat its spec's test list (956-llei)..."
    if ! _run_lua_decider "scripts/lua/test-litmus-stdin-does-not-eat-the-spec-list.lua" 2>&1; then
        _error "a stdin-reading litmus step swallows the rest of its spec's test list (956-llei) — see the verdict line above"
        exit 1
    fi
    _info "Litmus stdin isolation check passed"

    # 1054-zvq4: the terminology memo's sibling fixture. Same bar as the
    # archiver's above — a memo is only safe while it still MISSES, so the
    # negative controls (dictionary, scanned source, a file appearing, the
    # checker) are what this pins. A memo that only ever hits has stopped
    # checking and would turn a gate green by never running it.
    _step "Checking the terminology memo keys on the dictionary, the locales and the checker (1054-zvq4)..."
    if ! _run_lua_decider "scripts/lua/test-terminology-check-memo.lua" 2>&1; then
        _error "the terminology memo does not miss on a dictionary, locale or instrument change (1054-zvq4) — see the verdict line above"
        exit 1
    fi
    _info "Terminology memo check passed"

    # 876-irn7 + 1005-m6rz. The suite existed and was invoked by NOTHING — it
    # pinned the cargo-resolution fix and could have rotted silently, which is
    # the shape it was written to prevent one layer down. Binding it here is
    # part of 1005-m6rz's closure. It compiles nothing and touches no real
    # toolchain: every arm is hermetic in a scratch tree.
    _step "Checking cargo resolution, git identity and the cargo-site registry (876-irn7, 1005-m6rz)..."
    if ! _run_lua_decider "scripts/lua/test-cycle-preflight-cargo-resolution.lua" 2>&1; then
        _error "a preamble host-readiness arm regressed (876-irn7, 1005-m6rz) — see the verdict line above"
        exit 1
    fi
    _info "Preamble host-readiness checks passed"

    # ORDER 1072-b7eq — THE GATE'S STEP LIST IS DATA AT THIS INSERTION POINT.
    #
    # Every host used to append its new fixture step to the end of this block,
    # so every merge conflicted in the same thirty lines. The conflicts were
    # content-free — both sides were additions, and every resolution was "keep
    # both in sequence" — but resolving one is a CODE EDIT to build.sh, which
    # sits outside the plan-only push lane, so a conflict that changed nothing
    # anyone reviewed obliged a full ~25-minute re-gate on whichever host
    # merged. Four such merges on 2026-09-05, one of them committed with its
    # markers still in it.
    #
    # Now each step is one file under scripts/gate-steps.d/, so two hosts
    # adding steps touch two different files and git merges them without a
    # conflict. TO ADD A STEP: write a new .step file there. Do not add one
    # here.
    #
    # THE LITERAL PATH STAYS GREPPABLE, and that is a constraint rather than a
    # detail (1063-nraf): a binding assembled from a variable is invisible to
    # every name-based scan, including the bound-or-retired guard — and thirty
    # fixtures were already invoked by nothing when that was measured. Each
    # .step file therefore carries `STEP_SCRIPT="scripts/test-<name>.sh"` as a
    # plain string a grep can find, and this loop refuses a file whose script
    # is missing rather than skipping it.
    #
    # Numeric prefixes fix the order and are spaced by ten so a later step can
    # land between two without renaming either.
    _run_gate_steps "$SCRIPT_DIR"

    # Order 881-29me. A `plan/issues/` audit cites its evidence and nothing
    # checked those citations still resolved. Measured in one document: every
    # factual claim re-verified TRUE while every `file:line` citation
    # supporting it pointed at unrelated code — total drift, not an offset,
    # because the cited file had passed 22,000 lines. A reader following one
    # lands in plausible-looking neighbouring code and can "verify" a claim
    # against something unrelated.
    #
    # A convention ratchet, NOT a resolver, and deliberately so: checking that
    # the cited file has that many lines would PASS all six drifted citations.
    # Diff-scoped, because 1,282 citations already exist across 487 files and a
    # fleet-wide refusal would flip every host red at once (699-dycj).

    # Order 889-twhe. The plan-only fast lane admits NEW plan/issues captures,
    # which WIDENS what may bypass this gate — so the fixture proving each
    # boundary of that admission runs INSIDE the gate. Half a second, and a
    # negative control nothing executes cannot protect the hole it names.
    _step "Checking the issue-capture fast lane keeps its boundaries (889-twhe)..."
    if ! _run_lua_decider "scripts/lua/test-pre-push-issue-capture-lane.lua" 2>&1; then
        _error "the plan-only lane's plan/issues admission lost a boundary (889-twhe) — see the verdict line above"
        exit 1
    fi
    _info "Issue-capture lane fixture passed"

    # Order 1058-fenk. That fixture's precondition guarded on the executable
    # BIT, so an ELF that cannot link inside the toolbox took the branch meant
    # for a present binary and every gate on a rolling-release host went red at
    # a head that was green with an empty target/release. This pin drives the
    # fixture with an unlinkable stub at target/release and asserts it SKIPS
    # with a named reason, plus the control that a runnable binary still
    # exercises the ledger arms — a fix of "skip always" would pass the first
    # arm and remove the validation the lane depends on.
    _step "Checking an unrunnable plan binary skips with a reason, not a precondition FAIL (1058-fenk)..."
    # The fixture is Lua. No runnable plan binary is a failed check.
    _pbrp_plan="$(cd "$SCRIPT_DIR" && . scripts/plan-binary-probe.sh 2>/dev/null && resolve_plan_binary 2>/dev/null)" || _pbrp_plan=""
    case "$_pbrp_plan" in ./*) _pbrp_plan="$SCRIPT_DIR/${_pbrp_plan#./}" ;; esac
    if [[ -z "$_pbrp_plan" ]]; then
        _error "could-not-run:plan-binary-runnability:no-plan-binary — scripts/lua/test-plan-binary-runnability-precondition.lua needs tillandsias-plan script run (1058-fenk)"
        exit 1
    fi
    if ! (cd "$SCRIPT_DIR" && _run env TILLANDSIAS_PLAN_BIN="$_pbrp_plan" "$_pbrp_plan" script run scripts/lua/test-plan-binary-runnability-precondition.lua) 2>&1; then
        _error "the issue-capture precondition no longer distinguishes an unrunnable binary from an absent one (1058-fenk) — see the verdict line above"
        exit 1
    fi
    _info "Plan-binary runnability pin passed"

    # Order 1060-wxdh. cycle-preflight installs the resolved plan binary over
    # ~/.local/bin/tillandsias-plan, and resolve_plan_binary honours an explicit
    # override WITHOUT running it — so a preflight with a broken override
    # replaced this host's canonical copy with a binary that could not link.
    # 30ms, and it pins both the refusal and that preflight still routes through
    # the guarded function rather than installing directly.
    _step "Checking an unrunnable binary is never installed over the canonical copy (1060-wxdh)..."
    # 2662-qd4b: the fixture is Lua. No runnable plan binary is a failed check.
    _pbcr_plan="$(cd "$SCRIPT_DIR" && . scripts/plan-binary-probe.sh 2>/dev/null && resolve_plan_binary 2>/dev/null)" || _pbcr_plan=""
    case "$_pbcr_plan" in ./*) _pbcr_plan="$SCRIPT_DIR/${_pbcr_plan#./}" ;; esac
    if [[ -z "$_pbcr_plan" ]]; then
        _error "could-not-run:plan-binary-copy-refresh:no-plan-binary — scripts/lua/test-plan-binary-copy-refresh.lua needs tillandsias-plan script run (1060-wxdh)"
        exit 1
    fi
    if ! (cd "$SCRIPT_DIR" && _run "$_pbcr_plan" script run scripts/lua/test-plan-binary-copy-refresh.lua) 2>&1; then
        _error "the expert-refresh no longer refuses an unrunnable binary (1060-wxdh) — see the verdict line above"
        exit 1
    fi
    _info "Expert-refresh runnability pin passed"

    # Order 1060-6fx7. The lane set have_plan from "the probe returned a path",
    # and the probe honours an explicit override without executing it — so a
    # binary that could not link became a validator and its failures were
    # reported as faults in the pushed LEDGER. Both controls matter: a real
    # malformed fragment must still be refused, and a real ledger fault must not
    # be blamed on the instrument.
    _step "Checking the lane blames the instrument, not the ledger, when the binary cannot run (1060-6fx7)..."
    if ! _run_lua_decider "scripts/lua/test-lane-instrument-vs-ledger.lua" 2>&1; then
        _error "the plan-only lane misattributes an instrument failure to the ledger (1060-6fx7) — see the verdict line above"
        exit 1
    fi
    _info "Instrument-vs-ledger pin passed"

    # Order 1059-pb2j. A litmus step whose NAME promises a MUTATION or SABOTAGE
    # while its command performs none is asserting nothing, and a reader
    # auditing the suite reads names. Three instances were found by three
    # unrelated routes before this was mechanised. Sub-second; the fixture
    # carries the real pre-fix arm from git history as its positive control.
    _step "Checking litmus steps named MUTATION/SABOTAGE actually mutate (1059-pb2j)..."
    if ! _run_lua_decider "scripts/lua/check-litmus-mutation-arms-mutate.lua" 2>&1; then
        _error "a litmus step named for a mutation performs none (1059-pb2j) — rename it to what it asserts; see the verdict line above"
        exit 1
    fi
    if ! _run_lua_decider "scripts/lua/test-litmus-mutation-arm-guard.lua" 2>&1; then
        _error "the mutation-arm guard lost a control (1059-pb2j) — see the verdict line above"
        exit 1
    fi
    _info "Mutation-arm guard and fixture passed"

    # Order 734-sjb3. The pre-commit spec sweep now excludes build output, which
    # is only safe if it does not change the ANSWER — a spec referenced solely
    # from target/ would otherwise be reported as a zero-trace spec that is not
    # one, a false accusation produced by an optimisation.
    # Order 1024-c3h3. An evidence SHA captured before land-on-platform-branch
    # rewrites the commit names a ref that never reaches origin, and a reader
    # cannot tell that from "the code never landed" — opposite diagnoses. The
    # fixture reproduces the rewrite and pins that the two stay separable.
    _step "Checking a rewritten evidence SHA is named with its landed replacement (1024-c3h3)..."
    if ! _run_lua_decider "scripts/lua/test-closure-evidence-survives-landing.lua" 2>&1; then
        _error "the closure-evidence check no longer separates a rewritten ref from work that never landed (1024-c3h3) — see the verdict line above"
        exit 1
    fi
    _info "Closure-evidence landing pin passed"

    # Order 1063-363b. The guard above only helps if it can still SEE a write —
    # a comparison that drops paths with spaces, or reads a missing baseline as
    # a clean tree, would be worse than none.
    _step "Checking the tracked-file guard still detects a write (1063-363b)..."
    if ! _run_lua_decider "scripts/lua/test-tracked-files-unwritten-guard.lua" 2>&1; then
        _error "the tracked-file guard lost an arm (1063-363b) — see the verdict line above"
        exit 1
    fi
    _info "Tracked-file guard fixture passed"

    # Order 1064-5hv2. The hook can now report its own per-phase timings, so a
    # host measuring drift no longer has to make a throwaway copy with the
    # warning forced true — which macbookair and yoga both did, independently,
    # hours apart. The last arm pins that the 1x-to-4x blind band is still OPEN,
    # so closing it cannot happen quietly without the volume evidence.
    _step "Checking the hook can report its own phase timings (1064-5hv2)..."
    # 2342-9f4k: the fixture is Lua. No runnable plan binary is a failed check.
    _hpin_plan="$(cd "$SCRIPT_DIR" && . scripts/plan-binary-probe.sh 2>/dev/null && resolve_plan_binary 2>/dev/null)" || _hpin_plan=""
    case "$_hpin_plan" in ./*) _hpin_plan="$SCRIPT_DIR/${_hpin_plan#./}" ;; esac
    if [[ -z "$_hpin_plan" ]]; then
        _error "could-not-run:hook-phase-instrumentation:no-plan-binary — scripts/lua/test-hook-phase-instrumentation.lua needs tillandsias-plan script run (1064-5hv2)"
        exit 1
    fi
    if ! (cd "$SCRIPT_DIR" && _run "$_hpin_plan" script run scripts/lua/test-hook-phase-instrumentation.lua) 2>&1; then
        _error "the hook's phase instrumentation or its drift warning changed (1064-5hv2) — see the verdict line above"
        exit 1
    fi
    _info "Hook phase-instrumentation pin passed"

    # Order 1034-whsp. A claim lands on the claimant's PLATFORM branch and only
    # reaches a trunk host when the coordinator relays it — measured gaps of 19
    # minutes to 2h02m — so a selector reading its own branch alone hands out
    # work another host is doing. The third arm is the one that matters: a
    # checker that cannot fold the siblings must leave the batch ALONE and say
    # so, or a network blip stops every host.
    _step "Checking the selector drops packets held on a sibling branch (1034-whsp)..."
    if ! _run_lua_decider "scripts/lua/test-selector-drops-cross-branch-claims.lua" 2>&1; then
        _error "the selector's cross-branch claim filter changed (1034-whsp) — see the verdict line above"
        exit 1
    fi
    _info "Selector cross-branch filter pin passed"

    # Order 1033-iycs. The land tool discarded the gate's entire output, so its
    # refusal named no step and no log — in the file whose header records that
    # discarding the PUSH's output reported LANDED for a refused push. The
    # negative control matters as much as the rest: arms that only check a
    # refusal are satisfied by a tool that refuses unconditionally.
    _step "Checking a land gate refusal names its step and its log (1033-iycs)..."
    if ! _run_lua_decider "scripts/lua/test-land-gate-refusal-names-its-step.lua" 2>&1; then
        _error "the land tool's gate refusal lost its diagnostic (1033-iycs) — see the verdict line above"
        exit 1
    fi
    _info "Land-refusal diagnostic pin passed"

    # Order 1056-5344. The lane now scopes PAST a mandated merge of
    # origin/linux-next, which widens the bypass further: without the ancestry
    # gate a host could park code on a side branch, merge it --no-ff, and the
    # first-parent view would not see it. Arm 3 of this fixture is that negative
    # control, so it belongs inside the gate for the same reason its sibling
    # does — a control nothing executes cannot protect the hole it names.
    _step "Checking the plan-only lane survives the mandated merge without opening a bypass (1056-5344)..."
    if ! _run_lua_decider "scripts/lua/test-pre-push-plan-lane-after-merge.lua" 2>&1; then
        _error "the plan-only lane's merge scoping lost a boundary (1056-5344) — see the verdict line above"
        exit 1
    fi
    _info "Plan-lane merge-scoping fixture passed"

    _step "Checking the reclaim-stranded-claims fixture (943-unii)..."
    if ! _run_lua_decider "scripts/lua/test-reclaim-stranded-claims.lua" 2>&1; then
        _error "the stranded-claim reaper regressed (943-unii) — see the failing case above"
        exit 1
    fi
    _info "Reclaim-stranded-claims fixture passed"

    _step "Checking the stranded-sweep predicate fixture (946-pdpi)..."
    if ! _run_lua_decider "scripts/lua/test-check-stranded-in-progress.lua" 2>&1; then
        _error "the stranded sweep's age predicate regressed (946-pdpi) — see the failing case above"
        exit 1
    fi
    _info "Stranded-sweep predicate fixture passed"

    _step "Checking the inference pull-failure classifier (525)..."
    if ! _run_lua_decider "scripts/lua/test-inference-pull-failure-classification.lua" 2>&1; then
        _error "a TLS-trust pull failure stopped being distinguishable from an empty cache (525) — see the failing case above"
        exit 1
    fi
    _info "Inference pull-failure classifier passed"

    _step "Checking backgrounded entrypoint jobs redirect stderr (702-6jza D4)..."
    # PORTED to Lua (1526-gv3t): scripts/lua/check-backgrounded-jobs-redirect-stderr.lua.
    if ! _run_lua_decider "scripts/lua/check-backgrounded-jobs-redirect-stderr.lua" 2>&1; then
        _error "a backgrounded agent-entrypoint job redirects only fd 1 — its stderr lands on a live TUI (702-6jza D4)"
        exit 1
    fi
    _info "Backgrounded-job stderr check passed"

    _step "Checking bound litmus files are RUNNABLE, not merely parseable (958-b36m)..."
    if ! _run_lua_decider "scripts/lua/test-bound-litmus-is-runnable.lua" 2>&1; then
        _error "the bound-but-unrunnable check regressed (958-b36m) — see the failing case above"
        exit 1
    fi
    _info "Bound-litmus-runnable fixture passed"

    _step "Checking every spec requirement carries a unique stable id (976-suab)..."
    # PORTED to Lua (1527-v7cy): scripts/lua/check-requirement-ids.lua.
    if ! _run_lua_decider "scripts/lua/check-requirement-ids.lua" 2>&1; then
        _error "a spec requirement is missing a req-id or shares one (976-suab) — see the verdict line above"
        exit 1
    fi
    _info "Requirement-id check passed"

    _step "Verifying the requirement-id generator stays idempotent (976-suab)..."
    if ! _run_lua_decider "scripts/lua/test-requirement-ids.lua" 2>&1; then
        _error "the requirement-id generator/validator fixture regressed (976-suab) — see the failing case above"
        exit 1
    fi
    _info "Requirement-id fixture passed"

    # ORDER 2118-9kqp: test-credential-verdict-script.lua (995-srbf) runs ONCE, in
    # gate step 350-1903-djsq, under the sentinel session bus.

    _step "Checking the freshness budget is regime-named and still catches a regression (1038-d7vw)..."
    if ! _run_lua_decider "scripts/lua/test-freshness-regime-budget.lua" 2>&1; then
        _error "the freshness budget stopped discriminating by filesystem regime, or drifted outside the measurements that derived it (1038-d7vw) — one global number cannot serve 725ms on ext4 and 13.8s over drvfs, and a remote budget raised past the 25.2s pre-fix cost would stay green through a full quadratic regression"
        exit 1
    fi
    _info "Freshness regime-budget fixture passed"

    # ── 1063-nraf: TEN ORPHANED FIXTURES BOUND ─────────────────────────────
    #
    # These ran only when a human remembered to run them. Each was triaged
    # individually (what it pins, whether its exit code is environmental or a
    # defect, what would break on a host unlike this one) and then ADVERSARIALLY
    # REFUTED by a second reader whose job was to find a reason NOT to wire it.
    # Only these ten survived both passes.
    #
    # THE REFUTATION PASS IS WHY THIS LIST IS TEN AND NOT THIRTEEN. Three more
    # were proposed for wiring on the first pass and refuted: check-carry-forward,
    # skills-single-source and secrets. All three PASS on this host and are still
    # unsafe to bind — which is the finding, not the exception. A green exit code
    # was never evidence that a fixture belongs in the gate; eleven of the
    # twenty-six pass here and are recorded as FIX_FIRST on the packet with the
    # reason each one would red a host that is not this one.
    #
    # COST, measured rather than assumed, so the fleet's slowest gate does not
    # grow silently: 1.39s total for all ten (scorable-obligation-gate 580ms,
    # forge-findings-persisted 283ms, check-engine-cpu-dispatch 206ms,
    # podman-sync-budgets 116ms, guest-unit-hardening 62ms, plan-binary-probe
    # 45ms, litmus-steps-can-fail 38ms, git-credential-helper 28ms,
    # build-sh-forge-check-only 18ms, subdomain-routing 14ms) against a ~332s
    # gate — 0.4%. None touches podman, the network, or the working tree.
    # LITERAL NAMES, NOT A LOOP, AND THAT IS THE POINT. The first version of
    # this block wired all ten through `for _orphan in ...; do _run bash
    # "$SCRIPT_DIR/scripts/test-${_orphan}.sh"`. It worked — every fixture ran —
    # and it left the orphan count UNCHANGED at 26, because no name-based scan
    # can see a reference assembled from a variable. That includes the
    # bound-or-retired guard this packet exists to build, and it includes a
    # human grepping for the fixture name. A binding nobody can find is the
    # defect this packet is about, so the compact form was the wrong form.
    _step "Checking test-build-sh-forge-check-only (1063-nraf; 18ms)..."
    if ! _run_lua_decider "scripts/lua/test-build-sh-forge-check-only.lua" 2>&1; then
        _error "scripts/lua/test-build-sh-forge-check-only.lua failed — orphaned until 1063-nraf bound it, so this is the first gate that can see it; read the fixture output above rather than assuming the binding is at fault"
        exit 1
    fi
    _step "Checking test-check-engine-cpu-dispatch (1063-nraf; 206ms)..."
    if ! _run_lua_decider "scripts/lua/test-check-engine-cpu-dispatch.lua" 2>&1; then
        _error "scripts/lua/test-check-engine-cpu-dispatch.lua failed — orphaned until 1063-nraf bound it, so this is the first gate that can see it; read the fixture output above rather than assuming the binding is at fault"
        exit 1
    fi
    _step "Checking the forge findings-persistence fixture (1063-nraf, 741-3y48; 283ms)..."
    if ! _run_lua_decider "scripts/lua/test-forge-findings-persisted.lua" 2>&1; then
        _error "scripts/lua/test-forge-findings-persisted.lua failed (the .sh fixture, ported in 2761-h4fg) — orphaned until 1063-nraf bound it, so this is the first gate that can see it; read the fixture output above rather than assuming the binding is at fault"
        exit 1
    fi
    _step "Checking the git credential helper fixture (1063-nraf; 28ms)..."
    if ! _run_lua_decider "scripts/lua/test-git-credential-helper.lua" 2>&1; then
        _error "scripts/lua/test-git-credential-helper.lua failed — orphaned until 1063-nraf bound it, so this is the first gate that can see it; read the fixture output above rather than assuming the binding is at fault"
        exit 1
    fi
    # test-guest-unit-hardening moved to gate step 924-2262-bke7 (Lua).
    _step "Checking test-release-freeze-audit (1255-s4im)..."
    if ! _run_lua_decider "scripts/lua/test-release-freeze-audit.lua" 2>&1; then
        _error "scripts/lua/test-release-freeze-audit.lua failed — the server-visible freeze audit may no longer name a breach, or the release preflight may no longer refuse one (1255-s4im); read the fixture output above"
        exit 1
    fi
    _step "Checking test-litmus-steps-can-fail (1063-nraf; 38ms)..."
    if ! _run_lua_decider "scripts/lua/test-litmus-steps-can-fail.lua" 2>&1; then
        _error "scripts/lua/test-litmus-steps-can-fail.lua failed — orphaned until 1063-nraf bound it, so this is the first gate that can see it; read the fixture output above rather than assuming the binding is at fault"
        exit 1
    fi
    _step "Checking test-plan-binary-probe (1063-nraf; 45ms)..."
    # 2710-nyjs: a Lua fixture since its port; the probe it tests stays shell.
    if ! _run_lua_decider "scripts/lua/test-plan-binary-probe.lua" 2>&1; then
        _error "scripts/lua/test-plan-binary-probe.lua failed — orphaned until 1063-nraf bound it, so this is the first gate that can see it; read the fixture output above rather than assuming the binding is at fault"
        exit 1
    fi
    _step "Checking the probe-usage guard answers the same twice (1130-qk7d; 20 runs)..."
    if ! _run_lua_decider "scripts/lua/test-plan-binary-probe-usage-determinism.lua" 2>&1; then
        _error "scripts/lua/test-plan-binary-probe-usage-determinism.lua failed — the probe-usage guard gave more than one verdict on an unchanged tree. That is 1130-qk7d: grep -q SIGPIPEs its upstream, pipefail reports 141, and an eligible file is silently dropped. Read WHICH arm failed: arm 1 is the regression pin, arm 2 is only a positive control and passes on the unfixed code"
        exit 1
    fi
    _step "Checking the probe-usage guard walks its whole population (1128-j9fc)..."
    if ! _run_lua_decider "scripts/lua/test-plan-binary-probe-usage-population.lua" 2>&1; then
        _error "scripts/lua/test-plan-binary-probe-usage-population.lua failed — this fixture asserts that scripts/lua/check-plan-binary-probe-usage.lua WALKS repo-root *.sh and scripts/gate-steps.d/*.step, not merely that it passes. An unwalked surface and a clean surface produce the same verdict, which is how that guard was found too narrow three times; read which arm failed rather than assuming the binding is at fault"
        exit 1
    fi
    _step "Checking test-podman-sync-budgets (1063-nraf; 116ms)..."
    if ! _run_lua_decider "scripts/lua/test-podman-sync-budgets.lua" 2>&1; then
        _error "scripts/lua/test-podman-sync-budgets.lua failed — orphaned until 1063-nraf bound it, so this is the first gate that can see it; read the fixture output above rather than assuming the binding is at fault"
        exit 1
    fi
    _step "Checking test-scorable-obligation-gate (1063-nraf; 580ms)..."
    if ! _run_lua_decider "scripts/lua/test-scorable-obligation-gate.lua" 2>&1; then
        _error "scripts/lua/test-scorable-obligation-gate.lua failed — orphaned until 1063-nraf bound it, so this is the first gate that can see it; read the fixture output above rather than assuming the binding is at fault"
        exit 1
    fi
    _step "Checking the held-claim report (1115-srfr)..."
    if ! _run_lua_decider "scripts/lua/test-cycle-claims-report.lua" 2>&1; then
        _error "scripts/lua/test-cycle-claims-report.lua failed — the exit-time held-claim report is what stops a cycle ending on an unreleased claim; read the fixture output above"
        exit 1
    fi
    _step "Checking test-subdomain-routing (1063-nraf; 14ms)..."
    if ! _run_lua_decider "scripts/lua/test-subdomain-routing.lua" 2>&1; then
        _error "scripts/lua/test-subdomain-routing.lua failed — orphaned until 1063-nraf bound it, so this is the first gate that can see it; read the fixture output above rather than assuming the binding is at fault"
        exit 1
    fi
    _info "Ten formerly-orphaned fixtures passed (1063-nraf)"
    _step "Checking test-forge-plan-bin-contract (2690-3msj)..."
    if ! _run_lua_decider "scripts/lua/test-forge-plan-bin-contract.lua" 2>&1; then
        _error "scripts/lua/test-forge-plan-bin-contract.lua failed — the forge image's tillandsias-plan staging, opt-out and release refusal contract; read the FAIL arm lines above"
        exit 1
    fi

    _step "Checking litmus steps can actually fail (972-cvdg)..."
    # 1247-ngc5: ported to scripts/lua (the shell-to-lua carried obligation);
    # the verdict grammar is unchanged.
    if ! _run_lua_decider "scripts/lua/check-litmus-steps-can-fail.lua" 2>&1; then
        _error "a litmus step prints the same token on success and failure (972-cvdg) — see the verdict line above"
        exit 1
    fi
    _info "Litmus steps-can-fail check passed"

    _step "Checking worker and coordinator agree on the claim protocol (943-unii)..."
    # 888-vgs8: ported to scripts/lua (the shell-to-lua carried obligation);
    # the verdict grammar is unchanged.
    if ! _run_lua_decider "scripts/lua/check-claim-protocol-agrees.lua" 2>&1; then
        _error "the worker and coordinator skills specify different claim mechanisms (943-unii) — see the verdict line above"
        exit 1
    fi
    _info "Claim-protocol agreement check passed"

    # ORDER 1305-udgs — HOISTED into the fast-refusal tier above. It ran here,
    # after the compile phase, so a guard decidable in about a second cost a full
    # gate to report.

    _step "Checking the proxy's permissive port agrees with its consumers (245 P6)..."
    # 1663-6mns: ported to scripts/lua (the shell-to-lua carried obligation);
    # the verdict grammar is unchanged.
    if ! _run_lua_decider "scripts/lua/check-proxy-permissive-port-routing.lua" 2>&1; then
        _error "squid.conf and the code disagree about whether :3129 is routed (245 P6) — see the verdict line above"
        exit 1
    fi
    _info "Proxy permissive-port routing check passed"

    # Order 2713-injn: the Lemonade host relay disarms when host mode goes off,
    # and that disarm requests a CAP rewrite.
    _step "Checking the Lemonade relay disarm requests a CAP rewrite (2713-injn)..."
    if ! _run_lua_decider "scripts/lua/check-capability-relay-disarm.lua" 2>&1; then
        _error "the relay disarm no longer requests a CAP rewrite (2713-injn) — see the verdict line above"
        exit 1
    fi
    _info "Relay disarm check passed"

    # Order 797-8dzt. A test that slices its own source between two SYMBOL
    # NAMES silently widens when one of those symbols is renamed away:
    # `str::split` on an absent needle returns the WHOLE remainder, so the
    # window runs past its intended end and the assertion is satisfied by
    # unrelated code. Measured in remote_projects.rs — a guard bounded by
    # `fn run_command_with_timeout`, a function no longer in that file, had
    # been unable to fail for as long as the bound had been missing, and
    # deleting the exact line it protected left it green. Same family as the
    # pin-claim gate (721-77yu, moved to the fast-refusal phase by 1009-gccx):
    # both ask whether an assertion can still fail.
    _step "Checking source-slice bounds still resolve (797-8dzt)..."
    # 1247-jq4e: ported to scripts/lua (the shell-to-lua carried obligation);
    # the verdict grammar is unchanged.
    if ! _run_lua_decider "scripts/lua/check-source-slice-bounds.lua" 2>&1; then
        _error "a source-slicing test is bounded by a symbol that no longer exists (797-8dzt) — see the verdict line above"
        exit 1
    fi
    _info "Source-slice bound check passed"

    # Order 731-d89b. A script a caller RUNS by path must be tracked executable.
    # resolve-release-run.sh reached linux-next at mode 100644 from the Windows
    # host, so the release runbook's direct invocation of it was a permission
    # error rather than the verdict it exists to produce. Narrow by design: a
    # `bash scripts/x.sh` caller works at any mode, and sourced libraries here
    # are correctly non-executable.

    # Order 795-jjw3. Exactly one module may construct a `wsl.exe` child, so a
    # cross-cutting policy about wsl.exe is set once rather than N times.
    # Collapsing the duplicate constructors was a one-time edit; this check is
    # what keeps it collapsed. The previous duplication cost something real:
    # WSL_UTF8 landed at 6 of 17 call sites and the other 11 hand-scrubbed NUL
    # bytes out of UTF-16LE output, indistinguishable by grep from the
    # legitimate scrubs on hcsdiag.exe and CIM output.
    _step "Checking wsl.exe has a single constructor (795-jjw3)..."
    # PORTED to Lua (1525-c6jm): scripts/lua/check-wsl-exe-single-constructor.lua.
    if ! _run_lua_decider "scripts/lua/check-wsl-exe-single-constructor.lua" 2>&1; then
        _error "a second wsl.exe constructor appeared (795-jjw3) — see the violation lines above"
        exit 1
    fi
    _info "wsl.exe single-constructor check passed"

    _step "Checking test-check-toolchain-pinned (1562-tc7p)..."
    if ! _run_lua_decider "scripts/lua/test-check-toolchain-pinned.lua" 2>&1; then
        _error "scripts/lua/test-check-toolchain-pinned.lua failed — the toolchain-pin guard no longer refuses a float it must refuse; read the fixture output above"
        exit 1
    fi

    # Order 803-49re. A purge that destroys the guest must also clear the host's
    # copy of that guest's Vault identity. Part A landed the clearing in ONE of
    # the two installers and the packet read as fixed; the other one went on
    # unregistering the distro and clearing nothing for six days, reproducing the
    # 2026-08-17 GitHub-login incident in full on the developer-facing path. The
    # guard is here rather than a third careful edit because "one copy fixed, one
    # copy missed" is the defect this project repeats most.
    _step "Checking every guest-destroying purge clears the host vault credentials (803-49re)..."
    if ! _run_lua_decider "scripts/lua/check-purge-clears-vault-credentials.lua" 2>&1; then
        _error "a script unregisters the tillandsias distro without clearing the host's copy of that guest's Vault identity (803-49re) — call Clear-TillandsiasVaultHostCredentials from scripts/clear-vault-host-credentials.ps1"
        exit 1
    fi
    _info "Purge credential-clearing check passed"

    # Order 2722-eyvg (lane A of router-adaptive-runtime-and-ab-testing). The
    # router names a param_set id in every router.decision span; the CUDA lane's
    # resident args and the role map's param_sets must be the same parameters,
    # or a span attributes a turn to the wrong ones. Negative controls inside.
    _step "Checking the CUDA lane's resident args match the role map's param_sets (2722-eyvg)..."
    if ! _run_lua_decider "scripts/lua/check-lane-param-sets.lua" 2>&1; then
        _error "images/inference/lemonade-lane.sh resident args and local-models-roles.json linux-cuda param_sets disagree (2722-eyvg) — change both together and key each param_set by the id the check prints"
        exit 1
    fi
    _info "Lane param_set check passed"

    _step "Checking the router emits a text-free router.decision span per turn (2722-eyvg)..."
    # Live against the real router under node. A host without node (Silverblue:
    # node lives in the tillandsias-builder toolbox) runs it THROUGH that
    # toolbox, as the router media-guidance step does (2711-iykj); only a host
    # with neither answers could-not-run (named, not passed). The fixture's own
    # verdict line is the judge: a toolbox that fails to start also exits 1.
    _rds_rc=0
    if command -v node >/dev/null 2>&1 || [ -n "${TOOLBOX_PATH:-}" ]; then
        _run_lua_decider "scripts/lua/test-router-decision-span.lua" 2>&1 || _rds_rc=$?
    elif command -v toolbox >/dev/null 2>&1 && grep -q 'tillandsias-builder' <<<"$(toolbox list -c 2>/dev/null)"; then
        _rds_bin="$(cd "$SCRIPT_DIR" && . scripts/plan-binary-probe.sh 2>/dev/null && resolve_plan_binary 2>/dev/null)" || _rds_bin=""
        case "$_rds_bin" in ./*) _rds_bin="$SCRIPT_DIR/${_rds_bin#./}" ;; esac
        if [ -z "$_rds_bin" ]; then
            _afford "no tillandsias-plan resolves, so test-router-decision-span.lua was not run" \
                "cargo build --release -p tillandsias-plan, then re-run"
            _rds_rc=3
        else
            _info "no host node: running test-router-decision-span.lua in the tillandsias-builder toolbox"
            _rds_out="$( (cd "$SCRIPT_DIR" && toolbox run -c tillandsias-builder "$_rds_bin" script run "$SCRIPT_DIR/scripts/lua/test-router-decision-span.lua") 2>&1 )" || true
            printf '%s\n' "$_rds_out"
            if grep -q '^ok:router-decision-span:' <<<"$_rds_out"; then
                _rds_rc=0
            elif grep -q '^violation:router-decision-span:' <<<"$_rds_out"; then
                _rds_rc=1
            else
                _rds_rc=3
            fi
        fi
    else
        echo "could-not-run:lua-decider:test-router-decision-span.lua:no-node-no-toolbox"
        _rds_rc=3
    fi
    if [ "$_rds_rc" -eq 1 ]; then
        _error "the router's router.decision span is missing, carries text, leaves the allowlist, or names the wrong param_set (2722-eyvg)"
        exit 1
    elif [ "$_rds_rc" -ne 0 ]; then
        _afford "router decision-span fixture could not run here (exit $_rds_rc) — not evidence either way" \
            "install node on the host or create the tillandsias-builder toolbox, then re-run"
    else
        _info "Router decision span fixture passed"
    fi

    # Order 2727-w6xp (lane C of router-adaptive-runtime-and-ab-testing). The
    # A/B verdict's seeded bootstrap has a Lua twin held to the same shared
    # fixture the Rust test pins, so a reported CI is reproducible; and the
    # router holds no path into the tray's durable tuning store.
    _step "Checking the A/B verdict bootstrap twin and the router's no-durable-write guard (2727-w6xp)..."
    if ! _run_lua_decider "scripts/lua/test-router-ab-verdict.lua" 2>&1; then
        _error "the A/B verdict bootstrap twin disagrees with the pinned fixture, or the router names the durable tuning store (2727-w6xp) — read the FAIL lines; the Rust side is crates/tillandsias-metrics/src/ab_verdict.rs"
        exit 1
    fi
    _info "A/B verdict twin passed"

    # Order 716-f5kc. REPORT, not refusal. A Linux build of the Windows tray
    # compiles src/stubs/ and goes green without ever parsing the edited file,
    # which produced two unverified changes on 2026-08-13 alone. Refusing here
    # would strand finished work on a host whose native toolchain is blocked —
    # which the exit contract forbids more strongly than it forbids an
    # unverified commit — so the cycle is TOLD, and carries the verdict into its
    # handoff. Promotion to a refusal is an operator decision, and the moment
    # for it is when dev binaries are signed and SAC stops being a coin flip.
    _step "Reporting Windows-only source verification state (716-f5kc)..."
    _wo_plan="$(cd "$SCRIPT_DIR" && . scripts/plan-binary-probe.sh 2>/dev/null && resolve_plan_binary 2>/dev/null)" || _wo_plan=""
    # 2243-wosv: the Lua port (one file, --platform macos for the macOS scope).
    _windows_only_verdict="$( [ -n "$_wo_plan" ] && cd "$SCRIPT_DIR" && "$_wo_plan" script run scripts/lua/check-windows-only-sources-verified.lua 2>/dev/null </dev/null )" || _windows_only_verdict=""
    case "$_windows_only_verdict" in ok:*|skip:*|stale:*|missing:*) ;; *) _windows_only_verdict="stale:sources-check-failed:windows-only" ;; esac
    case "$_windows_only_verdict" in
        ok:* | skip:*)
            _info "Windows-only sources: $_windows_only_verdict"
            ;;
        missing:*)
            # ORDER 738-3pft. This says the REPOSITORY holds no attestation —
            # never that the sources are unverified. Reading the second meaning
            # into the first is what held a release on 2026-08-14 while the
            # Windows host had run the suite natively, twice, and stamped both
            # times into a $GIT_DIR nobody else could see.
            _warn "Windows-only sources: $_windows_only_verdict"
            _warn "  No host has committed an attestation for these yet — this is a fact about"
            _warn "  the repository, NOT a claim that the sources are broken or unverified."
            _warn "  On a Windows host: cargo test -p tillandsias-windows-tray --bins | \\"
            _warn "    tillandsias-plan script run scripts/lua/check-windows-only-sources-verified.lua -- attest --from -"
            ;;
        *)
            _warn "Windows-only sources: $_windows_only_verdict"
            _warn "  A Linux build compiles src/stubs/ for these — this gate did NOT read them."
            _warn "  Verify natively (cargo test -p tillandsias-windows-tray), then:"
            _warn "    tillandsias-plan script run scripts/lua/check-windows-only-sources-verified.lua -- attest --from <transcript>"
            ;;
    esac

    # ORDER 739-6r6n. The macOS twin, reported in the SAME breath as the windows
    # one — the asymmetry this closes was not a missing script, it was that one
    # platform had a loud warning and the other had SILENCE, and the silent one
    # read as healthy. Same gate, same vocabulary, same attestation format; only
    # the scope differs.
    _step "Reporting macOS-only source verification state (739-6r6n)..."
    _macos_only_verdict="$( [ -n "$_wo_plan" ] && cd "$SCRIPT_DIR" && "$_wo_plan" script run scripts/lua/check-windows-only-sources-verified.lua -- --platform macos 2>/dev/null </dev/null )" || _macos_only_verdict=""
    case "$_macos_only_verdict" in ok:*|skip:*|stale:*|missing:*) ;; *) _macos_only_verdict="stale:sources-check-failed:macos-only" ;; esac
    case "$_macos_only_verdict" in
        ok:* | skip:*)
            _info "macOS-only sources: $_macos_only_verdict"
            ;;
        missing:*)
            # Same distinction the windows arm draws, and for the same reason:
            # this says the REPOSITORY holds no attestation, never that the
            # sources are unverified.
            _warn "macOS-only sources: $_macos_only_verdict"
            _warn "  No host has committed an attestation for these yet — this is a fact about"
            _warn "  the repository, NOT a claim that the sources are broken or unverified."
            _warn "  On a macOS host: cargo test -p tillandsias-macos-tray --bins | \\"
            _warn "    tillandsias-plan script run scripts/lua/check-windows-only-sources-verified.lua -- --platform macos attest --from -"
            ;;
        *)
            _warn "macOS-only sources: $_macos_only_verdict"
            _warn "  A Linux or Windows build compiles stubs for these — this gate did NOT read them."
            _warn "  Verify natively (cargo test -p tillandsias-macos-tray --bins), then:"
            _warn "    tillandsias-plan script run scripts/lua/check-windows-only-sources-verified.lua -- --platform macos attest --from <transcript>"
            ;;
    esac

    # ORDER 2253-iher: a keep-going run with any red names them all and stops
    # HERE, before the stamp: a gate that refused anything never stamps a tree.
    _kg_summary || builtin exit 1

    # Record that the gate passed against THIS exact tree. The pre-push hook
    # verifies this stamp instead of re-running the whole gate: a multi-minute
    # hook gets --no-verify'd on its second use and then enforces nothing, while
    # hashing the diff costs milliseconds for the same guarantee. Push CI was
    # removed 2026-08-03, so this is the trunk's only remaining protection.
    _write_gate_stamp

    # Normal completion: cancel the abort-trap and emit exactly one success
    # record for the whole gate. (packet 682-emvg)
    trap - EXIT
    rm -f "${_LANE_MARKER:-/nonexistent}" 2>/dev/null || true
    _phase_report
    # 765-dfry: flush per-phase records AFTER the printed report (report reads
    # the same log; the flush consumes it).
    _phase_emit_timing
    timing_emit build-check check "$_CHECK_T0" 0

    # Order 1237-f9dy: the check is green and its stamp is written; install the
    # tree it stamped. The child verifies the stamp against the tree before it
    # builds anything, skips the version bump (done before the check), and
    # prints which gate it is installing on the strength of.
    if [[ "$DEFER_INSTALL_UNTIL_CHECK" == true ]]; then
        _stamp_verdict="$(bash "$SCRIPT_DIR/scripts/gate-stamp.sh" verify 2>/dev/null)" || true
        if [[ "$_stamp_verdict" != "ok:gate-fresh" ]]; then
            _error "refused:install-after-check:${_stamp_verdict:-no-verdict} — the check passed but its stamp does not vouch for this tree, so nothing is installed"
            _error "  why: an install must name the green gate it builds; a stamp that is missing or stale for this tree names none (1237-f9dy)"
            _error "  remedy: run ./build.sh --check --install again with nothing writing to the checkout; scripts/gate-stamp.sh verify says what moved"
            exit 1
        fi
        _stamp_digest="$(bash "$SCRIPT_DIR/scripts/gate-stamp.sh" compute 2>/dev/null)" || _stamp_digest=unknown
        _info "Green --check stamped tree ${_stamp_digest:0:12}; installing it (1237-f9dy)"
        TILLANDSIAS_SKIP_VERSION_BUMP=1 \
            TILLANDSIAS_INSTALL_VERIFIED_BY="check:gate-stamp:${_stamp_digest}" \
            exec "$SCRIPT_DIR/build.sh" --install
    fi

    # If --check is the only remaining flag, exit
    if [[ "$FLAG_RELEASE$FLAG_TEST$FLAG_CLEAN$FLAG_INSTALL$FLAG_CI$FLAG_CI_FULL$FLAG_REMOVE$FLAG_WIPE" == "falsefalsefalsefalsefalsefalsefalsefalse" ]]; then
        exit 0
    fi
fi

# Release build
if [[ "$FLAG_RELEASE" == true ]]; then
    # 765-evbt: a release artifact must never carry false provenance.
    if [[ -n "${TILLANDSIAS_GIT_SHA_OVERRIDE:-}" ]] || [[ -n "${BUILD_COMMIT_SHA_OVERRIDE:-}" ]]; then
        _error "Fingerprint overrides must not be set during --release (TILLANDSIAS_GIT_SHA_OVERRIDE=${TILLANDSIAS_GIT_SHA_OVERRIDE:-}, BUILD_COMMIT_SHA_OVERRIDE=${BUILD_COMMIT_SHA_OVERRIDE:-})"
        _error "A release artifact must carry real provenance. Unset the overrides and retry."
        exit 1
    fi

    _bump_build_version
    _check_trace_coverage
    if ! _run_local_ci_gate --fast "${CI_ARG_LIST[@]}"; then
        _error "CI/CD validation failed — fix issues before releasing"
        exit 1
    fi
    _info "CI/CD validation passed — proceeding with release build"

    _step "Building release (native launcher)..."

    # Clean old binaries to avoid confusion
    rm -rf "${CARGO_TARGET_DIR:-$SCRIPT_DIR/target}/release/tillandsias"

    # Build optimized release binary
    _run cargo build --workspace --release --manifest-path "$SCRIPT_DIR/Cargo.toml" 2>&1
    _info "Release build complete"

    # Prune dangling images accumulated during the build
    _step "Pruning dangling podman images..."
    "$PODMAN_CTL" image prune -f 2>/dev/null && _info "Dangling images pruned" || true

    # Show built artifacts
    RELEASE_BIN="${CARGO_TARGET_DIR:-$SCRIPT_DIR/target}/release/tillandsias"
    if [[ -f "$RELEASE_BIN" ]]; then
        _info "Binary: tillandsias ($(du -h "$RELEASE_BIN" | cut -f1))"
    fi

# Default: debug build (only if no other build or CI action was requested)
elif [[ "$FLAG_TEST$FLAG_CHECK$FLAG_INSTALL$FLAG_CI$FLAG_CI_FULL" == "falsefalsefalsefalsefalse" ]]; then
    _bump_build_version
    _check_trace_coverage
    _step "Building workspace (debug)${TILLANDSIAS_DEV_BUILD_FEATURES:+, dev regime: assets from source}..."
    # shellcheck disable=SC2086 # the features word list is split on purpose
    _run cargo build --workspace --manifest-path "$SCRIPT_DIR/Cargo.toml" $TILLANDSIAS_DEV_BUILD_FEATURES 2>&1
    _info "Debug build complete"

    # Prune dangling images accumulated during the build
    _step "Pruning dangling podman images..."
    "$PODMAN_CTL" image prune -f 2>/dev/null && _info "Dangling images pruned" || true
fi
