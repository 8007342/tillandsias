#!/usr/bin/env bash
# @trace order:2968-dxfv
#
# forge-exit-snapshot -- <command> [args...]
#
# Runs the forge's agent as a child, then, whatever its exit, saves the
# project's unsaved work to the git mirror before the container is torn down.
# The forge's project tree lives only in the container: a forge that ends with
# uncommitted edits, or with commits it never pushed, loses them at teardown
# (demon_attack, 2026-12-19: a full handoff and ~117 lines of fixes, saved by
# hand with `git stash create` and a push).
#
# The snapshot never touches the working tree or the index: it builds a tree
# from a TEMPORARY index (tracked changes plus untracked, non-ignored files),
# makes a commit whose parent is HEAD, and pushes it to a fresh work ref,
# work/forge-snapshot-<UTC stamp>-t<tree12>. The mirror refuses force pushes and
# deletes, so every name is new; the integration branch is never written.
#
# One line says what happened, on stderr:
#   note:forge-snapshot:pushed:<ref>:<sha>      unsaved work is on the mirror
#   note:forge-snapshot:clean                   nothing to save
#   note:forge-snapshot:already-snapshotted:<ref>  this exact tree is already on the mirror
#   note:forge-snapshot:skipped-sensitive:<n>   n new files left out: credential-shaped
#                                               name or over the size cap (default 5 MiB)
#   note:forge-snapshot:failed:<reason>         it could not be saved
# Teardown is never blocked: the snapshot is bounded by a timeout and the
# wrapper always exits with the agent's own status.
#
# Project dir: TILLANDSIAS_FORGE_SNAPSHOT_DIR, else /home/forge/src/$TILLANDSIAS_PROJECT.
# TILLANDSIAS_FORGE_SNAPSHOT=0 turns it off.

[ "${1:-}" = "--" ] && shift
[ "$#" -gt 0 ] || { echo "usage: forge-exit-snapshot -- <command> [args...]" >&2; exit 2; }

_snap_say() { printf '%s\n' "$1" >&2; }

forge_snapshot() { # <agent rc>
    local dir="${TILLANDSIAS_FORGE_SNAPSHOT_DIR:-}"
    [ -n "$dir" ] || { [ -n "${TILLANDSIAS_PROJECT:-}" ] && dir="/home/forge/src/$TILLANDSIAS_PROJECT"; }
    [ -n "$dir" ] && [ -d "$dir" ] || { _snap_say "note:forge-snapshot:failed:no-project-dir"; return 0; }
    git -C "$dir" rev-parse --verify -q HEAD >/dev/null 2>&1 \
        || { _snap_say "note:forge-snapshot:failed:not-a-git-checkout-with-a-commit"; return 0; }

    local gitdir tmpidx tree head unpushed sha stamp ref
    gitdir="$(git -C "$dir" rev-parse --absolute-git-dir)" || { _snap_say "note:forge-snapshot:failed:no-git-dir"; return 0; }
    tmpidx="$(mktemp "$gitdir/forge-snapshot-index.XXXXXX")" || { _snap_say "note:forge-snapshot:failed:temp-index"; return 0; }
    cp "$gitdir/index" "$tmpidx" 2>/dev/null || : > "$tmpidx"
    if ! GIT_INDEX_FILE="$tmpidx" git -C "$dir" add -A >/dev/null 2>&1 \
        || ! tree="$(GIT_INDEX_FILE="$tmpidx" git -C "$dir" write-tree 2>/dev/null)"; then
        rm -f "$tmpidx"; _snap_say "note:forge-snapshot:failed:write-tree"; return 0
    fi
    # The remote is often a PUBLIC repository. Ignored files never enter (add -A
    # honours .gitignore, info/exclude and the global excludes); of the files new
    # since HEAD, credential-shaped names and anything over the size cap are left
    # out too, and counted.
    local cap="${TILLANDSIAS_FORGE_SNAPSHOT_MAX_BYTES:-5242880}" skipped=0 f base sz
    while IFS= read -r -d '' f; do
        base="${f##*/}"
        sz="$(stat -c %s -- "$dir/$f" 2>/dev/null || echo 0)"
        case "$base" in
            .env|.env.*|*.pem|*.p12|*.pfx|*.key|*key*|*Key*|*KEY*|id_*|credentials*|*token*|*Token*|*TOKEN*|*secret*|*Secret*|*SECRET*|.netrc|.git-credentials) ;;
            *) [ "$sz" -le "$cap" ] && continue ;;
        esac
        GIT_INDEX_FILE="$tmpidx" git -C "$dir" rm -q --cached -- "$f" >/dev/null 2>&1
        skipped=$((skipped + 1))
    done < <(GIT_INDEX_FILE="$tmpidx" git -C "$dir" diff --cached -z --name-only --diff-filter=A HEAD 2>/dev/null)
    [ "$skipped" -gt 0 ] && _snap_say "note:forge-snapshot:skipped-sensitive:$skipped"
    tree="$(GIT_INDEX_FILE="$tmpidx" git -C "$dir" write-tree 2>/dev/null)" \
        || { rm -f "$tmpidx"; _snap_say "note:forge-snapshot:failed:write-tree"; return 0; }
    rm -f "$tmpidx"
    head="$(git -C "$dir" rev-parse HEAD)"
    # Commits no remote branch holds are lost at teardown too.
    unpushed=0
    [ -z "$(git -C "$dir" branch -r --contains "$head" 2>/dev/null)" ] && unpushed=1
    if [ "$tree" = "$(git -C "$dir" rev-parse "HEAD^{tree}")" ] && [ "$unpushed" = 0 ]; then
        _snap_say "note:forge-snapshot:clean"; return 0
    fi
    # The mirror refuses deletes, so every ref stays: the tree's id is in the name,
    # and a tree already snapshotted is not pushed again.
    local prior
    prior="$(timeout 20 git -C "$dir" ls-remote origin "refs/heads/work/forge-snapshot-*-t${tree:0:12}" 2>/dev/null | cut -f2 | head -n 1)"
    if [ -n "$prior" ]; then
        _snap_say "note:forge-snapshot:already-snapshotted:${prior#refs/heads/}"; return 0
    fi
    local -a ident=()
    [ -n "$(git -C "$dir" config user.email 2>/dev/null)" ] \
        || ident=(-c user.name=tillandsias-forge -c user.email=forge@tillandsias.invalid)
    sha="$(git -C "$dir" "${ident[@]}" commit-tree "$tree" -p "$head" \
        -m "forge-snapshot: unsaved work at forge exit (agent rc=$1)" \
        -m "Made by forge-exit-snapshot (2968-dxfv) without touching the tree. Parent: the forge's HEAD." 2>/dev/null)" \
        || { _snap_say "note:forge-snapshot:failed:commit-tree"; return 0; }
    stamp="$(date -u +%Y%m%dt%H%M%Sz)"
    ref="work/forge-snapshot-$stamp-t${tree:0:12}"
    if timeout "${TILLANDSIAS_FORGE_SNAPSHOT_TIMEOUT:-60}" \
        git -C "$dir" push -q origin "$sha:refs/heads/$ref" >/dev/null 2>&1; then
        _snap_say "note:forge-snapshot:pushed:$ref:$sha"
    else
        _snap_say "note:forge-snapshot:failed:push-refused-or-timed-out:$ref:$sha"
    fi
    return 0
}

[ "${TILLANDSIAS_FORGE_SNAPSHOT:-1}" = 0 ] && exec "$@"

# The agent runs as a child so this shell outlives it; a stop signal is passed on.
"$@" <&0 &
child=$!
trap 'kill -TERM "$child" 2>/dev/null' TERM INT HUP
rc=0
while :; do
    wait "$child"; rc=$?
    kill -0 "$child" 2>/dev/null || break
done
trap - TERM INT HUP
forge_snapshot "$rc"
exit "$rc"
