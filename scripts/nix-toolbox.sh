#!/usr/bin/env bash
# @trace order:736-mcy3, spec:ci-release
#
# nix-toolbox.sh — give this host a usable `nix` invocation, creating and
# initializing a toolbox if that is what it takes. Idempotent: safe to run on a
# host that already has everything, and safe to run twice concurrently-ish.
#
# WHY THIS EXISTS. Verifying order 736-mcy3 needs a real `nix build` from a
# pristine clone, and the obvious route was blocked in three different ways on
# this Silverblue host, none of which are unusual:
#
#   1. `nix` is installed but `nix-daemon` is INACTIVE, and starting it needs
#      privileges an unattended session does not have (`sudo` prompts).
#   2. `podman pull` fails because ~/.config/containers/containers.conf sets
#      http_proxy=http://proxy:3128 for the tillandsias enclave — and `proxy`
#      only resolves while that container runs. A stopped enclave breaks image
#      pulls for everything else on the host.
#   3. A fresh `fedora-toolbox` has neither /nix nor passwordless sudo, so
#      "just use a toolbox" is not by itself a nix.
#
# So the strategy is a PREFERENCE ORDER, and the script says which rung it
# landed on rather than pretending they are equivalent — a chroot-store build
# repopulates from substituters and is much slower than a shared daemon store.
#
#   daemon   host nix + running nix-daemon        (fastest; shares /nix)
#   chroot   host nix + rootless store under HOME (no daemon, no privileges)
#   toolbox  containerized nix                    (hosts with no nix at all)
#
# THE STORE IS THE CACHE (order 795-h8er)
#
# `CHROOT_STORE` is anchored in $HOME, not in the worktree, so it is ALREADY
# shared by every worktree on the host and already survives toolbox recreation
# — the toolbox is disposable, the store is not. Measured on macuahuitl
# 2026-08-17: 5.8 GiB, 4,478 paths, rust toolchains + the whole vendored cargo
# set. So persistence was never the missing piece. Two real defects were:
#
#   1. NOTHING WAS ROOTED. All four GC roots were `auto` indirect roots
#      pointing into a fork worktree that had since been deleted, so every
#      byte of that 5.8 GiB was garbage by nix's reckoning. The daily
#      `build_cache_hygiene` lane prescribes `nix store gc` — which would have
#      deleted the entire cache it was meant to be pruning. A cache with no
#      roots is not a cache; it is garbage that has not been collected yet.
#
#   2. NOTHING WAS RECLAIMED. The expensive artifact is crane's deps closure,
#      and it moves whenever Cargo.lock or flake.lock moves — three times in
#      the two days before this was written. Each move orphans the previous
#      multi-GiB closure forever. Measured at the same moment: FIVE stale deps
#      closures resident, ZERO current ones.
#
# Hence `pin` and `gc`, and the shape of the policy: PIN WHAT IS CURRENT,
# COLLECT THE REST, AND ONLY ABOVE A CEILING. Pinning is what makes collecting
# safe, so `gc` refuses to collect when it could not work out what to pin —
# see the eval-failure guard in `store_gc`. Roots live inside the store itself,
# never in a worktree, which is what defect 1 was.
#
# GRAMMAR (exactly one line on stdout)
#   ok:nix-toolbox:<daemon|chroot|toolbox>
#   blocked:nix-toolbox:<no-nix-and-no-toolbox|image-pull-failed|create-failed>
#   ok:nix-capability:<daemon|chroot|toolbox>
#   none:nix-capability:<no-nix-and-no-toolbox>
#   ok:nix-store:<absent|empty|populated>:paths=<n>:size=<n>G:pinned=<n>
#   ok:nix-store:<cold|warm>:deps=<present>/<resolved>:paths=<n>:size=<n>G:pinned=<n>
#   ok:nix-store-pin:<pinned>/<resolved> of <total>
#   ok:nix-store-gc:<under-ceiling|would-free=<n>G|freed=<n>G>:size=<n>G:ceiling=<n>G
#   skip:nix-store:<no-store>
#   blocked:nix-store-gc:<unresolved-deps|nix-unusable|collection-failed>
#
# The `ensure` line is UNCHANGED and stays byte-identical — callers and
# scripts/lua/test-nix-toolbox.lua match it anchored. Cold/warm is reported by
# `store-status --deps` rather than bolted onto `ensure`, because deciding it
# honestly costs a flake evaluation and `ensure` must stay cheap.
#
# USAGE
#   scripts/nix-toolbox.sh ensure            # print the verdict, prepare the rung
#   scripts/nix-toolbox.sh run -- <cmd...>   # run <cmd> with a working nix
#   scripts/nix-toolbox.sh nix-args          # print the flags for the chosen rung
#   scripts/nix-toolbox.sh capability        # is this host nix-capable? NEVER creates
#   scripts/nix-toolbox.sh store-path        # print the persistent store root
#   scripts/nix-toolbox.sh store-status      # cheap facts; --deps adds cold/warm
#   scripts/nix-toolbox.sh pin               # root the CURRENT deps closures
#   scripts/nix-toolbox.sh gc                # pin, then collect above the ceiling
#
# Exit 0 on ok/skip, 1 on blocked.

set -uo pipefail


# ORDER 799-tb7q — resolve `jq` through the shared host-preferred /
# toolbox-fallback dispatch instead of assuming the host has it.
# shellcheck source=scripts/lib/tool-dispatch.sh
# Resolve the lib by WALKING UP, not by a fixed depth (order 914-ahsy). The
# fixed form `dirname "${BASH_SOURCE[0]}"/lib/...` is correct only for a caller
# sitting directly in scripts/. From scripts/refusal-calibration/ it points at a
# lib that does not exist, the `|| true` swallows the miss, and the tool variable
# silently falls back to the bare name — a conversion that passes review, passes
# the suite, and changes nothing.
_td_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)"
while [ -n "$_td_dir" ] && [ "$_td_dir" != "/" ] && [ ! -f "$_td_dir/lib/tool-dispatch.sh" ]; do
    _td_dir="$(dirname "$_td_dir")"
done
if [ -f "$_td_dir/lib/tool-dispatch.sh" ]; then
    . "$_td_dir/lib/tool-dispatch.sh" 2>/dev/null || true
fi
if command -v resolve_tool >/dev/null 2>&1; then
    JQ="$(resolve_tool jq || printf 'jq')"
else
    JQ="jq"   # lib unavailable: preserve the previous behaviour exactly
fi

TOOLBOX_NAME="${TILLANDSIAS_NIX_TOOLBOX:-tillandsias-nix}"
TOOLBOX_IMAGE="${TILLANDSIAS_NIX_TOOLBOX_IMAGE:-registry.fedoraproject.org/fedora-toolbox:44}"
CHROOT_STORE="${TILLANDSIAS_NIX_CHROOT_STORE:-$HOME/.local/share/tillandsias/nix-store}"
NIX_FEATURES=(--extra-experimental-features "nix-command flakes")

# Size ceiling for the persistent store, in GiB. Chosen against the sibling
# figure in methodology `build_cache_hygiene`, which reclaims target/ at 40
# GiB: one generation of deps closures across the four musl outputs is a few
# GiB, so 20 leaves room for the current set plus a couple of in-flight
# generations while still bounding the "ephemeral-ish because it caches"
# growth the operator asked about.
STORE_CEILING_GIB="${TILLANDSIAS_NIX_STORE_CEILING_GIB:-20}"

# Roots go INSIDE the store, which is the fix for defect 1 above: a root under
# a worktree dies with the worktree and takes the cache with it.
PIN_SUBDIR="nix/var/nix/gcroots/tillandsias"

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# The same four outputs scripts/lua/check-nix-deps-stability.lua perturbs. Keep the
# two lists in step: that script proves the deps closures are content-stable,
# this one keeps them alive long enough for the stability to pay off.
FLAKE_OUTPUTS=(
    tillandsias-x86_64-musl
    tillandsias-headless-x86_64-musl
    tillandsias-headless-aarch64-musl
    tillandsias-router-sidecar-x86_64-musl
)

# The enclave proxy is only reachable while the enclave runs; neutralize it for
# registry traffic rather than starting the whole stack to pull one image.
_podman() { env http_proxy= https_proxy= HTTP_PROXY= HTTPS_PROXY= podman "$@"; }
_toolbox() { env http_proxy= https_proxy= HTTP_PROXY= HTTPS_PROXY= toolbox "$@"; }

daemon_live() {
    command -v nix >/dev/null 2>&1 || return 1
    # Must exercise the STORE, not just evaluation. `nix eval --expr '1'` is
    # pure and answers fine with the daemon dead — this probe said `daemon` on a
    # host where `nix build` then failed with "cannot connect to socket", which
    # is the exact false-green this script exists to avoid.
    nix "${NIX_FEATURES[@]}" store ping >/dev/null 2>&1
}

# ORDER 934-7jd4: the probes CAPTURE why they failed instead of discarding it.
# The blocked:* verdict grammar is pinned (lua/test-nix-toolbox.lua) and unchanged;
# the cause travels as a `detail:` line on STDERR beside it. Diagnosing a
# swallowed cause cost an evening on 2026-08-29: the real reason was
# "nix: command not found" inside the builder toolbox, and every verdict said
# only which rung refused.
NIX_TB_CHROOT_ERR=""
NIX_TB_PULL_ERR=""
NIX_TB_CREATE_ERR=""

chroot_works() {
    if ! command -v nix >/dev/null 2>&1; then
        NIX_TB_CHROOT_ERR="nix: command not found on PATH"
        return 1
    fi
    if ! mkdir -p "$CHROOT_STORE" 2>/dev/null; then
        NIX_TB_CHROOT_ERR="mkdir failed: $CHROOT_STORE"
        return 1
    fi
    local _cw_err
    if ! _cw_err="$(nix "${NIX_FEATURES[@]}" --store "$CHROOT_STORE" store ping 2>&1 >/dev/null)"; then
        NIX_TB_CHROOT_ERR="${_cw_err##*$'\n'}"
        return 1
    fi
}

# EXERCISE THE STORE, not merely `command -v nix` (order 914-ahsy follow-on).
#
# The header above already states this rule for the daemon rung — `nix eval` is
# pure and answers with the daemon dead, so the probe must touch the store. The
# toolbox arm did NOT follow its own rule: it asked whether the binary was in
# the container and stopped there.
#
# MEASURED on lenovinha 2026-08-28, and it is a live false green rather than a
# theoretical one. After `dnf install nix` in the tillandsias-nix toolbox,
# `command -v nix` succeeds, so the rung reported `toolbox` — but the container
# runs as the user and /nix/store is root:nixbld, so the very next store
# operation fails with `creating directory "/nix/store/.links": Permission
# denied`. The rung was reported usable and could not build.
#
# THE STORE THAT WORKS IS THE ONE THE SCRIPT ALREADY HAS. $CHROOT_STORE lives
# under $HOME, and toolbox shares $HOME with the host, so the same store is
# visible on both sides — the container needs no privileges to write it and the
# host keeps the cache when the toolbox is thrown away. Verified end to end: a
# real `nix build nixpkgs#hello` inside the toolbox against that store
# completes and prints its out-path.
toolbox_nix_works() {
    _toolbox run -c "$TOOLBOX_NAME" \
        nix "${NIX_FEATURES[@]}" --store "$CHROOT_STORE" store info >/dev/null 2>&1
}

toolbox_exists() {
    command -v toolbox >/dev/null 2>&1 || return 1
    _toolbox list -c 2>/dev/null | awk '{print $2}' | grep -qx "$TOOLBOX_NAME"
}

ensure_toolbox() {
    # ORDER 814-5avq. CAPTURE WHY, not just THAT — the 934-7jd4 rule, applied to
    # the one arm that still discarded its cause.
    #
    # MEASURED on lenovinha-tillandsias-forge 2026-09-03: a forge has no
    # `toolbox` and no `podman` (it IS the container), no sudo, and no systemd.
    # Every `return 1` below therefore fell through resolve_rung to its `*)`
    # catch-all and printed `blocked:create-failed` — a verdict that names a
    # FAILED CREATION on a host where creation was never attempted and never
    # could be. It reads as a transient, repairable fault and sends the reader
    # to podman logs that do not exist.
    #
    # The pinned verdict grammar (lua/test-nix-toolbox.lua) is deliberately
    # untouched; the cause travels beside it on stderr, which is exactly what
    # the `detail:` channel was built for.
    if ! command -v toolbox >/dev/null 2>&1; then
        if command -v podman >/dev/null 2>&1; then
            NIX_TB_CREATE_ERR="toolbox: command not found on PATH (podman IS present — install toolbox, or use the chroot rung)"
        else
            NIX_TB_CREATE_ERR="neither toolbox nor podman on PATH — this host kind has NO toolbox lane at all (a forge is already a container; nesting one is not the design). Nothing was created and nothing failed to create."
        fi
        return 1
    fi
    if toolbox_exists; then
        return 0
    fi
    # Pull explicitly so a proxy failure is reported as itself rather than as a
    # create failure.
    if ! _podman image exists "$TOOLBOX_IMAGE" 2>/dev/null; then
        local _et_err
        if ! _et_err="$(_podman pull "$TOOLBOX_IMAGE" 2>&1 >/dev/null)"; then
            NIX_TB_PULL_ERR="${_et_err##*$'\n'}"
            return 2
        fi
    fi
    _toolbox create -y "$TOOLBOX_NAME" >/dev/null 2>&1 || return 3
    return 0
}

# ORDER 917-zkge follow-on — INSTALL THE THING THE TOOLBOX EXISTS FOR.
#
# `ensure_toolbox` above creates the container and stops there, so a host could
# hold a running tillandsias-nix toolbox with no nix in it and this script would
# report `no-nix-and-no-toolbox` — a verdict naming an absent toolbox that is
# present. That is what yoga reported on 2026-08-30 while sitting one `dnf
# install nix` from capable, and 917-zkge's premise ("five hosts each
# independently confirmed no nix at all") rests partly on readings of that kind.
#
# The install step was already documented — in a COMMENT above
# `toolbox_nix_works`, describing a past manual run. A step that only a reader
# performs is not part of `ensure`.
#
# Kept deliberately narrow: only when the toolbox exists and its nix does not
# answer, only dnf, and a failure is reported rather than retried. This is a
# convenience over a step an operator would otherwise type, not a package
# manager.
ensure_toolbox_nix() {
    toolbox_exists || return 1
    toolbox_nix_works && return 0
    _toolbox run -c "$TOOLBOX_NAME" sudo dnf install -y nix >/dev/null 2>&1 || return 1
    toolbox_nix_works
}

# 1247-amcu: the why and remedy for a blocked rung, on stderr beside the pinned
# blocked:nix-toolbox:<reason> verdict (lua/test-nix-toolbox.lua pins stdout only).
# The detail:nix-toolbox:* lines resolve_rung already printed carry the cause.
_rung_afford() { # <reason>
    case "$1" in
        no-nix-and-no-toolbox)
            printf '  why: no nix daemon answers, the chroot store at %s does not work, and no %s toolbox with nix could be made, so this host has no nix lane\n' "$CHROOT_STORE" "$TOOLBOX_NAME" >&2
            printf '  remedy: install nix, or install toolbox and re-run scripts/nix-toolbox.sh ensure (it creates %s and installs nix in it); inside a forge there is no nix lane by design, so build on the host\n' "$TOOLBOX_NAME" >&2 ;;
        image-pull-failed)
            printf '  why: pulling the toolbox image %s failed (the detail:nix-toolbox:pull line above is podman'"'"'s reason)\n' "$TOOLBOX_IMAGE" >&2
            printf '  remedy: check the network or proxy (with the enclave down, unset http_proxy and https_proxy), run podman pull %s, then re-run scripts/nix-toolbox.sh ensure\n' "$TOOLBOX_IMAGE" >&2 ;;
        create-failed)
            # ensure_toolbox lands here both when toolbox is absent (nothing
            # was ever created) and when `toolbox create` failed; the remedy
            # differs, and "run toolbox create by hand" is wrong for the first.
            if ! command -v toolbox >/dev/null 2>&1; then
                printf '  why: the chroot rung did not work (the detail:nix-toolbox:chroot line above says why) and toolbox is not installed, so there is no toolbox rung either; nothing was created and nothing failed to create\n' >&2
                printf '  remedy: fix what the chroot detail names (usually: install nix), or install toolbox (Fedora: dnf install toolbox), then re-run scripts/nix-toolbox.sh ensure\n' >&2
            else
                printf '  why: the %s toolbox could not be created (a detail:nix-toolbox:create line above, when present, says why)\n' "$TOOLBOX_NAME" >&2
                printf '  remedy: run toolbox create -y %s by hand to see its error, fix that, then re-run scripts/nix-toolbox.sh ensure\n' "$TOOLBOX_NAME" >&2
            fi ;;
        *)
            printf '  why: no nix rung resolved (%s)\n' "$1" >&2
            printf '  remedy: run scripts/nix-toolbox.sh ensure and read its detail:nix-toolbox:* lines\n' >&2 ;;
    esac
}

resolve_rung() {
    if daemon_live; then
        printf 'daemon\n'
        return 0
    fi
    if chroot_works; then
        printf 'chroot\n'
        return 0
    fi
    ensure_toolbox
    case "$?" in
        0) if toolbox_nix_works; then
               printf 'toolbox\n'; return 0
           fi
           # The toolbox is there and its nix is not. Install it rather than
           # reporting the host incapable (917-zkge follow-on).
           if ensure_toolbox_nix; then
               printf 'toolbox\n'; return 0
           fi
           [ -n "$NIX_TB_CHROOT_ERR" ] && printf 'detail:nix-toolbox:chroot:%s\n' "$NIX_TB_CHROOT_ERR" >&2
           printf 'blocked:no-nix-and-no-toolbox\n'; return 1 ;;
        2) [ -n "$NIX_TB_CHROOT_ERR" ] && printf 'detail:nix-toolbox:chroot:%s\n' "$NIX_TB_CHROOT_ERR" >&2
           [ -n "$NIX_TB_PULL_ERR" ] && printf 'detail:nix-toolbox:pull:%s\n' "$NIX_TB_PULL_ERR" >&2
           printf 'blocked:image-pull-failed\n'; return 1 ;;
        *) [ -n "$NIX_TB_CHROOT_ERR" ] && printf 'detail:nix-toolbox:chroot:%s\n' "$NIX_TB_CHROOT_ERR" >&2
           [ -n "$NIX_TB_CREATE_ERR" ] && printf 'detail:nix-toolbox:create:%s\n' "$NIX_TB_CREATE_ERR" >&2
           printf 'blocked:create-failed\n'; return 1 ;;
    esac
}

# CAPABILITY, WITHOUT BUILDING THE THING THAT WOULD MAKE IT TRUE (order
# 799-tb7q, second criterion).
#
# `resolve_rung` is an ENSURE: its toolbox arm may `podman pull` a 400 MiB
# fedora-toolbox image and `toolbox create`. That is correct for `ensure` and
# `run`, and wrong for the two callers this exists for — a pre-push gate
# (scripts/lua/check-nix-deps-stability.lua) and the work selector
# (select-work-batch.sh) — which merely ASK whether nix work is runnable here.
# A question that answers itself by provisioning infrastructure changes the
# gate's cost, which is why 777-amku left both callers on host `command -v nix`
# rather than routing them through this script.
#
# So this is a strict READ of the same preference order: daemon, chroot, then
# an ALREADY-EXISTING nix toolbox. It never pulls and never creates. The cost
# is bounded by two `nix store ping`s and, only on a host with no nix at all,
# one `toolbox list` plus one `toolbox run command -v nix`.
#
# CONSEQUENCE, and it is the defect being fixed: a toolbox-capable host whose
# nix lives only in the toolbox used to report "no nix" and had every
# nix-tagged packet subtracted from its work pool. It now reports `toolbox`.
# A host that COULD have a nix toolbox but does not yet still reports none —
# deliberately: capability is what is true now, not what an ensure could make
# true, and answering otherwise would hand a selector work whose first action
# is a 400 MiB pull.
capability_rung() {
    if daemon_live; then printf 'daemon\n'; return 0; fi
    if chroot_works; then printf 'chroot\n'; return 0; fi
    # toolbox_nix_works, NOT `command -v nix` inside the container — the same
    # store-not-binary rule the daemon rung has always followed. Keeping the
    # binary check here while resolve_rung exercised the store would make
    # `capability` and `ensure` disagree about the same host, which is worse
    # than either answer alone.
    if toolbox_exists && toolbox_nix_works; then
        printf 'toolbox\n'; return 0
    fi
    return 1
}

# ---------------------------------------------------------------------------
# Persistent store (order 795-h8er)
# ---------------------------------------------------------------------------

# Always addressed explicitly with --store. The host's own /nix is NOT ours to
# collect, so nothing below can be pointed at it even on the daemon rung.
#
# ORDER 1421-3pd6: on a host whose ONLY nix is the toolbox rung, the store
# subcommands (gc, pin, store-status) called the HOST nix, which does not exist
# there, so they answered blocked:nix-store-gc:nix-unusable — every day's nix-gc
# maintenance step, on yoga, while the rung itself worked. The store is the same
# $CHROOT_STORE under $HOME either way (shared into the toolbox), so the command
# is routed through `toolbox run` when there is no host nix and the toolbox's
# nix answers against that store. Decided ONCE per process, and it neither
# creates nor installs anything: maintenance must not provision. With neither
# available it falls through to the host call, so the existing refusal stands.
_STORE_NIX_VIA=""
_store_nix() {
    if [ -z "$_STORE_NIX_VIA" ]; then
        # A WORKING host nix, not a present one: a host whose distro nix exists
        # but cannot address the store must still reach the toolbox (the
        # probe the chroot rung already uses — exercise the store, not PATH).
        if command -v nix >/dev/null 2>&1 \
           && nix "${NIX_FEATURES[@]}" --store "$CHROOT_STORE" store info >/dev/null 2>&1; then
            _STORE_NIX_VIA=host
        elif toolbox_exists && toolbox_nix_works; then _STORE_NIX_VIA=toolbox
        else _STORE_NIX_VIA=host
        fi
    fi
    if [ "$_STORE_NIX_VIA" = toolbox ]; then
        _toolbox run -c "$TOOLBOX_NAME" nix "${NIX_FEATURES[@]}" --store "$CHROOT_STORE" "$@"
    else
        nix "${NIX_FEATURES[@]}" --store "$CHROOT_STORE" "$@"
    fi
}

# nix reports store paths as LOGICAL /nix/store/... paths even for a chroot
# store, and this JSON schema gives some of them as bare basenames. Both must
# end up logical: a GC root pointing at the PHYSICAL path is not recognized.
# (Same family as the 790-mbk9 --out-link trap.)
_logical() {
    case "$1" in
        /nix/store/*) printf '%s' "$1" ;;
        *)            printf '/nix/store/%s' "$1" ;;
    esac
}

store_present() { [ -d "$CHROOT_STORE/nix/store" ]; }

store_size_gib() { # rounded down; du -sk for BSD/macOS portability
    local kib
    kib="$(du -sk "$CHROOT_STORE" 2>/dev/null | awk '{print $1}')"
    [ -n "$kib" ] || { printf '0'; return; }
    printf '%s' $((kib / 1048576))
}

# `wc -l` pads its output with leading blanks on BSD/macOS, which would emit
# `paths= 4506` and break the grammar for the osx sibling — strip it.
_count_lines() { tr -d '[:space:]'; }

store_path_count() {
    local n
    n="$(ls "$CHROOT_STORE/nix/store" 2>/dev/null | wc -l | _count_lines)"
    printf '%s' "${n:-0}"
}

pinned_count() {
    local n
    n="$(ls "$CHROOT_STORE/$PIN_SUBDIR" 2>/dev/null | wc -l | _count_lines)"
    printf '%s' "${n:-0}"
}

# Resolve the crane deps OUTPUT path for one flake output. EVALUATION ONLY —
# this must never trigger a build, or the hygiene lane would compile ~1,000
# crates as a side effect of tidying up.
# Prints the logical path on success; returns 1 if evaluation failed.
deps_out_path() { # <flake-output>
    local out="$1" json depsdrv djson outpath
    json="$(cd "$REPO_ROOT" && _store_nix derivation show ".#${out}" 2>/dev/null)" || return 1
    [ -n "$json" ] || return 1
    depsdrv="$(printf '%s' "$json" | "$JQ" -r '
        (if has("derivations") then .derivations else . end)
        | to_entries[0].value
        | ((.inputs.drvs // {}) + (.inputDrvs // {}))
        | keys[] | select(test("-deps-"))' 2>/dev/null | head -n 1)"
    [ -n "$depsdrv" ] || return 1
    djson="$(cd "$REPO_ROOT" && _store_nix derivation show "$(_logical "$depsdrv")" 2>/dev/null)" || return 1
    outpath="$(printf '%s' "$djson" | "$JQ" -r '
        (if has("derivations") then .derivations else . end)
        | to_entries[0].value | .outputs.out.path' 2>/dev/null)"
    [ -n "$outpath" ] && [ "$outpath" != "null" ] || return 1
    _logical "$outpath"
}

# Root every CURRENT deps closure that is already realized. Absent closures are
# skipped, not built. Sets PIN_RESOLVED / PIN_PINNED for callers.
store_pin() {
    PIN_RESOLVED=0
    PIN_PINNED=0
    PIN_UNRESOLVED=()
    store_present || return 0
    mkdir -p "$CHROOT_STORE/$PIN_SUBDIR" 2>/dev/null || return 1
    local out p
    for out in "${FLAKE_OUTPUTS[@]}"; do
        p="$(deps_out_path "$out")" || { PIN_UNRESOLVED+=("$out"); continue; }
        PIN_RESOLVED=$((PIN_RESOLVED + 1))
        _store_nix path-info "$p" >/dev/null 2>&1 || continue
        # ln -sfn, so re-pinning REPLACES the root for that output rather than
        # accumulating one per generation — "never duplicated".
        ln -sfn "$p" "$CHROOT_STORE/$PIN_SUBDIR/deps-$out" 2>/dev/null || continue
        PIN_PINNED=$((PIN_PINNED + 1))
    done
    return 0
}

store_gc() {
    local dry="${1:-}"
    store_present || { echo "skip:nix-store:no-store"; return 0; }
    # 1247-ngc5: each blocked:nix-store-gc:* verdict is preceded on stderr by
    # its why: and remedy:, so the verdict stays the last line (arm 17 pins it).
    if ! _store_nix store ping >/dev/null 2>&1; then
        printf '  why: neither the host nix nor an existing %s toolbox with nix can address the store at %s, so nothing can be measured or collected\n' "$TOOLBOX_NAME" "$CHROOT_STORE" >&2
        printf '  remedy: run scripts/nix-toolbox.sh ensure (it sets up a nix lane: the chroot store with host nix, or the %s toolbox with nix installed), then re-run scripts/nix-toolbox.sh gc\n' "$TOOLBOX_NAME" >&2
        echo "blocked:nix-store-gc:nix-unusable"; return 1
    fi

    store_pin
    # THE SAFETY INTERLOCK. If evaluation could not tell us what is current, we
    # do not know what to protect, and collecting would delete the live deps
    # closure along with the stale ones. Refuse rather than guess. A resolved
    # closure that is merely ABSENT is fine — there is nothing to lose.
    if [ "$PIN_RESOLVED" -lt "${#FLAKE_OUTPUTS[@]}" ]; then
        echo "  resolved ${PIN_RESOLVED}/${#FLAKE_OUTPUTS[@]} deps closures by evaluation; unresolved: ${PIN_UNRESOLVED[*]}" >&2
        echo "  why: an unresolved deps closure cannot be pinned, so collecting would delete it as garbage along with the stale ones" >&2
        echo "  remedy: from $REPO_ROOT run nix derivation show .#${PIN_UNRESOLVED[0]} (scripts/nix-toolbox.sh run -- nix ... on a toolbox host) to see why it does not evaluate, fix flake.nix or flake.lock, then re-run scripts/nix-toolbox.sh gc" >&2
        echo "blocked:nix-store-gc:unresolved-deps"
        return 1
    fi

    local size ceiling excess_gib
    size="$(store_size_gib)"
    ceiling="$STORE_CEILING_GIB"
    if [ "$size" -le "$ceiling" ]; then
        echo "ok:nix-store-gc:under-ceiling:size=${size}G:ceiling=${ceiling}G"
        return 0
    fi

    excess_gib=$((size - ceiling))
    if [ "$dry" = "--dry-run" ]; then
        # --max cannot be combined with --dry-run, so a dry run reports the
        # decision and the budget rather than pretending to model the outcome.
        echo "ok:nix-store-gc:would-free=${excess_gib}G:size=${size}G:ceiling=${ceiling}G"
        return 0
    fi

    # Do NOT swallow the collection's exit code. A failed gc that still
    # reported `ok:...freed=0G` would read as "the cache is within policy"
    # every single day while it grew past the ceiling unchecked.
    # 1247-ngc5: nix's own error used to go to /dev/null with the rest, so the
    # refusal named the failure and not its cause.
    local gc_err
    if ! gc_err="$(_store_nix store gc --max "${excess_gib}G" 2>&1 >/dev/null)"; then
        echo "  nix store gc --max ${excess_gib}G failed against $CHROOT_STORE;" >&2
        echo "  the store is ${size}G against a ${ceiling}G ceiling and was NOT pruned." >&2
        printf 'detail:nix-store-gc:%s\n' "$(grep -m1 . <<<"$gc_err")" >&2
        echo "  why: the store stays over its ceiling until a collection succeeds, and the detail line above is nix's own reason" >&2
        echo "  remedy: fix what the detail line names (a store lock held by a running build clears when it finishes), then re-run scripts/nix-toolbox.sh gc" >&2
        echo "blocked:nix-store-gc:collection-failed"
        return 1
    fi
    local after
    after="$(store_size_gib)"
    echo "ok:nix-store-gc:freed=$((size - after))G:size=${after}G:ceiling=${ceiling}G"
    return 0
}

cmd="${1:-ensure}"
shift || true

case "$cmd" in
    ensure)
        rung="$(resolve_rung)"
        case "$rung" in
            blocked:*) echo "blocked:nix-toolbox:${rung#blocked:}"; _rung_afford "${rung#blocked:}"; exit 1 ;;
            *) echo "ok:nix-toolbox:$rung"; exit 0 ;;
        esac
        ;;
    capability)
        if rung="$(capability_rung)"; then
            echo "ok:nix-capability:$rung"
            exit 0
        fi
        echo "none:nix-capability:no-nix-and-no-toolbox"
        exit 1
        ;;
    nix-args)
        rung="$(resolve_rung)"
        case "$rung" in
            daemon)  printf '%s\n' "${NIX_FEATURES[@]}" ;;
            chroot)  printf '%s\n' "${NIX_FEATURES[@]}" --store "$CHROOT_STORE" ;;
            # Same flags as chroot: $CHROOT_STORE is under $HOME, which toolbox
            # shares with the host, so the rung addresses the identical store
            # from inside the container. Before this the toolbox rung REFUSED
            # to emit args, so a caller that asked for args and then went
            # through `run` invoked nix against the container's root-owned
            # /nix and failed at the first store write (914-ahsy follow-on).
            toolbox) printf '%s\n' "${NIX_FEATURES[@]}" --store "$CHROOT_STORE" ;;
            *)       echo "blocked:nix-toolbox:${rung#blocked:}" >&2; _rung_afford "${rung#blocked:}"; exit 1 ;;
        esac
        ;;
    run)
        [ "${1:-}" = "--" ] && shift
        [ "$#" -gt 0 ] || { echo "usage: $0 run -- <command...>" >&2; exit 2; }
        rung="$(resolve_rung)"
        # NIX_FEATURES as nix.conf text, appended to any NIX_CONFIG the caller set.
        RUN_NIX_CONFIG="${NIX_CONFIG:+$NIX_CONFIG
}experimental-features = nix-command flakes"
        case "$rung" in
            daemon)        exec "$@" ;;
            # 799-nx4r: `run` used to exec the command verbatim, so on the
            # chroot rung nix addressed exactly the daemon the rung exists to
            # avoid ("cannot connect to socket … Connection refused"), and on
            # the toolbox rung it addressed the container's root-owned /nix
            # ("creating directory /nix/store/.links: Permission denied",
            # measured on yoga 2026-09-26). The rung's store now travels in
            # nix's own environment (NIX_REMOTE takes the same URL --store
            # does) so ANY command — a script that calls nix three levels
            # down, not just a bare `nix` — gets the flags `nix-args` prints.
            chroot)        exec env NIX_REMOTE="$CHROOT_STORE" NIX_CONFIG="$RUN_NIX_CONFIG" "$@" ;;
            # NOT `exec _toolbox …`: _toolbox is a shell FUNCTION and exec can
            # only exec a BINARY, so that form died with
            # `exec: _toolbox: not found` and the toolbox rung of `run` had
            # never worked. Found 2026-08-28 the only way it could be — by
            # running it on the one host that reaches this arm. The function's
            # job (neutralising the enclave proxy env, which otherwise breaks
            # registry traffic whenever the enclave is down) is inlined here so
            # the behaviour is preserved rather than dropped.
            toolbox)       exec env http_proxy= https_proxy= HTTP_PROXY= HTTPS_PROXY= \
                                toolbox run -c "$TOOLBOX_NAME" \
                                env NIX_REMOTE="$CHROOT_STORE" NIX_CONFIG="$RUN_NIX_CONFIG" "$@" ;;
            *)             echo "blocked:nix-toolbox:${rung#blocked:}" >&2; _rung_afford "${rung#blocked:}"; exit 1 ;;
        esac
        ;;
    store-path)
        printf '%s\n' "$CHROOT_STORE"
        ;;
    store-status)
        if ! store_present; then
            echo "skip:nix-store:no-store"
            exit 0
        fi
        paths="$(store_path_count)"
        size="$(store_size_gib)"
        pinned="$(pinned_count)"
        if [ "${1:-}" = "--deps" ]; then
            # Honest cold/warm: WARM means the next build will actually hit,
            # not merely that the directory has bytes in it. Costs a flake
            # evaluation per output, which is why it is opt-in.
            resolved=0; present=0
            for out in "${FLAKE_OUTPUTS[@]}"; do
                p="$(deps_out_path "$out")" || continue
                resolved=$((resolved + 1))
                _store_nix path-info "$p" >/dev/null 2>&1 && present=$((present + 1))
            done
            state=cold
            [ "$present" -gt 0 ] && state=warm
            echo "ok:nix-store:${state}:deps=${present}/${resolved}:paths=${paths}:size=${size}G:pinned=${pinned}"
            exit 0
        fi
        state=populated
        [ "$paths" -eq 0 ] && state=empty
        echo "ok:nix-store:${state}:paths=${paths}:size=${size}G:pinned=${pinned}"
        ;;
    pin)
        if ! store_present; then
            echo "skip:nix-store:no-store"
            exit 0
        fi
        store_pin
        echo "ok:nix-store-pin:${PIN_PINNED}/${PIN_RESOLVED} of ${#FLAKE_OUTPUTS[@]}"
        ;;
    gc)
        store_gc "${1:-}"
        exit $?
        ;;
    substituter-args)
        # Delegate to nix-cache-service.sh — emits nix flags only when the
        # cache is actually answering (same semantics as nix-cache-service.sh
        # substituter-args: empty output means "no cache, build as before").
        _nix_cache_script="${TILLANDSIAS_NIX_CACHE_SCRIPT:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/nix-cache-service.sh}"
        if [[ -x "$_nix_cache_script" ]]; then
            "$_nix_cache_script" substituter-args 2>/dev/null || true
        fi
        ;;
    *)
        echo "usage: $0 [ensure|capability|nix-args|run -- <command...>|store-path|store-status [--deps]|pin|gc [--dry-run]|substituter-args]" >&2
        exit 2
        ;;
esac
