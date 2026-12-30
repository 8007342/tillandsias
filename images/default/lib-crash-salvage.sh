#!/usr/bin/env bash
# =============================================================================
# lib-crash-salvage.sh — a harness that dies of a signal leaves its unpushed
# work in the project cache, not in a container that --rm is about to delete.
#
# @trace spec:default-image, order:3104-qrz4 (change: openspec/changes/forge-harness-crash-survival)
#
# 2026-12-27, lean forge on macuahuitl: Copilot CLI 1.0.129 died with SIGSEGV
# (codex-oauth-session line 77, core dumped). The container ran with --rm, so
# ~16 minutes of commits nobody had pushed went with it.
#
#   crash_salvage_classify <rc>   -> normal | shutdown:<sig> | crash:<sig>
#   crash_salvage_on_exit  <rc>   -> classify, log it, and salvage on a crash
#
# HUP, INT and TERM are an ordered shutdown (terminal close, ^C, podman stop),
# the same set harness-supervisor.sh treats as forwarded: no salvage, or every
# graceful stop would litter the cache. Any other signal (SEGV, ABRT, BUS,
# KILL from the OOM killer) is a crash.
#
# Salvage, per git repository under TILLANDSIAS_CRASH_SALVAGE_SRC
# (default /home/forge/src) that has commits on no remote or a dirty tree:
#   <cache>/crash-salvage/<forge>/<UTC ts>/<repo>/unpushed.bundle
#   <cache>/crash-salvage/<forge>/<UTC ts>/<repo>/worktree.patch
#   <cache>/crash-salvage/<forge>/<UTC ts>/<repo>/manifest
# <cache> is ${PROJECT_CACHE:-$HOME/.cache/tillandsias-project}, the durable
# project volume. The patch is taken through a COPY of the index, so the
# repository's own index is untouched. Nothing is pushed, ever.
#
# Output goes only to the lifecycle log: what the operator is told about a
# crash is task 3 of the change, and its wording is the operator's.
# =============================================================================

crash_salvage_classify() { # <rc>
    local rc="${1:-0}"
    if [[ ! "$rc" =~ ^[0-9]+$ ]] || (( rc < 128 )); then
        echo normal
        return 0
    fi
    local sig=$(( rc - 128 ))
    case "$sig" in
        1|2|15) echo "shutdown:$sig" ;;
        *) echo "crash:$sig" ;;
    esac
}

crash_salvage__log() { # <line>
    printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$1" \
        >>"${TILLANDSIAS_LIFECYCLE_LOG:-/tmp/forge-lifecycle.log}" 2>/dev/null || true
}

crash_salvage__repo() { # <repo> <out-dir> <class>
    local repo="$1" out="$2" class="$3" unpushed dirty head index tmp_index base
    unpushed="$(timeout 30 git -C "$repo" rev-list --count --branches --not --remotes 2>/dev/null || echo 0)"
    dirty="$(timeout 30 git -C "$repo" status --porcelain --untracked-files=all 2>/dev/null | head -c 1)"
    [[ "$unpushed" != 0 || -n "$dirty" ]] || return 1
    mkdir -p "$out" || return 1
    head="$(git -C "$repo" rev-parse --verify -q HEAD 2>/dev/null || true)"
    if [[ "$unpushed" != 0 ]]; then
        timeout 60 git -C "$repo" bundle create "$out/unpushed.bundle" --branches --not --remotes \
            >/dev/null 2>&1 || rm -f -- "$out/unpushed.bundle"
    fi
    if [[ -n "$dirty" ]]; then
        index="$(git -C "$repo" rev-parse --path-format=absolute --git-path index 2>/dev/null)"
        tmp_index="$out/.index"
        [[ -f "$index" ]] && cp -- "$index" "$tmp_index"
        # An unborn branch diffs against the empty tree.
        base="${head:-$(git -C "$repo" hash-object -t tree /dev/null)}"
        GIT_INDEX_FILE="$tmp_index" timeout 60 git -C "$repo" add -A >/dev/null 2>&1 \
            && GIT_INDEX_FILE="$tmp_index" timeout 60 git -C "$repo" diff --cached --binary "$base" \
                >"$out/worktree.patch" 2>/dev/null \
            || rm -f -- "$out/worktree.patch"
        rm -f -- "$tmp_index"
    fi
    {
        printf 'repo: %s\n' "$repo"
        printf 'exit: %s\n' "$class"
        printf 'head: %s\n' "${head:-unborn}"
        printf 'branch: %s\n' "$(git -C "$repo" symbolic-ref -q --short HEAD 2>/dev/null || echo detached)"
        printf 'unpushed_commits: %s\n' "$unpushed"
        printf 'dirty: %s\n' "$([[ -n "$dirty" ]] && echo yes || echo no)"
    } >"$out/manifest"
    return 0
}

crash_salvage_on_exit() { # <rc>
    local rc="$1" class src cache forge ts dest kept=0 gitdir repo rel
    class="$(crash_salvage_classify "$rc")"
    crash_salvage__log "harness-exit:$class:rc=$rc"
    [[ "$class" == crash:* ]] || return 0
    src="${TILLANDSIAS_CRASH_SALVAGE_SRC:-/home/forge/src}"
    cache="${PROJECT_CACHE:-$HOME/.cache/tillandsias-project}"
    forge="${TILLANDSIAS_FORGE_NAME:-${HOSTNAME:-forge}}"
    ts="$(date -u +%Y%m%dT%H%M%SZ)"
    dest="$cache/crash-salvage/$forge/$ts"
    if [[ ! -d "$src" ]]; then
        crash_salvage__log "crash-salvage:none:no-src:$src"
        return 0
    fi
    while IFS= read -r -d '' gitdir; do
        repo="${gitdir%/.git}"
        rel="${repo#"$src"/}"
        [[ "$repo" == "$src" ]] && rel=root
        if crash_salvage__repo "$repo" "$dest/${rel//\//_}" "$class"; then
            kept=$(( kept + 1 ))
        fi
    done < <(find "$src" -maxdepth 3 -name .git -print0 2>/dev/null)
    if (( kept > 0 )); then
        crash_salvage__log "crash-salvage:kept:$kept:$dest"
    else
        crash_salvage__log "crash-salvage:none:nothing-unpushed"
    fi
    return 0
}
