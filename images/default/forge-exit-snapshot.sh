#!/usr/bin/env bash
# @trace order:2968-dxfv
#
# forge-exit-snapshot -- <command> [args...]
#
# Runs the forge's agent as a child, then, whatever its exit, saves the
# project's unsaved work to the enclave's git mirror before the container is
# torn down. A forge's project tree lives only in its container: a forge that
# ends with uncommitted edits, or with commits it never pushed, loses them
# (demon_attack, 2026-12-19: a handoff and ~117 lines of fixes, saved by hand).
#
# WHAT IS SAVED. A tree built from a TEMPORARY index (the working tree and the
# real index are never touched): tracked edits plus untracked files git does
# not ignore (.gitignore, .git/info/exclude and the global excludes all hold).
# Of the files that differ from the base (below), these are left out and named, because
# the work may end up in a public repository that cannot delete them:
#   name     a new file named like a credential (.env*, *.pem, *.key, *.p12,
#            *.pfx, id_rsa*/id_ed25519*/id_ecdsa*/id_dsa*, credentials*,
#            .netrc, .git-credentials)
#   content  any file (binary too, within the size cap) holding a token or a private key (ghp_, github_pat_,
#            gho_, AKIA..., -----BEGIN ... PRIVATE KEY)
#   size     over TILLANDSIAS_FORGE_SNAPSHOT_MAX_BYTES (default 5 MiB)
#
# WHERE IT GOES. One ref per forge session: forge-snapshot/<host>/<yyyymmdd>-<session>
# (inside every project's ref grammar; pre-receive admits it). A later snapshot in the same session
# fast-forwards it (the previous snapshot is its second parent), and a tree
# already there is not pushed again, so a session adds at most one ref. The
# mirror keeps forge-snapshot/* refs LOCAL: relay-refs.sh does not publish them
# upstream unless the operator sets TILLANDSIAS_RELAY_FORGE_SNAPSHOT=1.
#
# UNPUSHED COMMITS are never carried: their files, blobs and messages were not
# filtered. The snapshot is then one commit on the newest commit a remote holds
# that HEAD descends from (or a root commit when there is none), and the
# filter runs over every path that differs from THAT base.
#
# BOUNDED. The whole snapshot runs under `timeout -k 5` with a 20 s cap
# (TILLANDSIAS_FORGE_SNAPSHOT_TIMEOUT), inside podman's 30 s stop grace; the
# wrapper always exits with the agent's own status.
#
# Lines on stderr:
#   note:forge-snapshot:pushed:<ref>:<sha>          unsaved work is on the mirror
#   note:forge-snapshot:clean                       nothing to save
#   note:forge-snapshot:already-snapshotted:<ref>   this exact tree is already there
#   note:forge-snapshot:skipped:<name|content|size>:<path>   one file left out
#   note:forge-snapshot:unpushed-commits-flattened:<n>:<base|no-pushed-ancestor>
#                                                   n unpushed commits' content saved as one, unfiltered history dropped
#   note:forge-snapshot:failed:<reason>             it could not be saved
#
# `forge-exit-snapshot --snapshot-only` runs the snapshot alone (the host's
# `podman exec` before a stop, 2971-74u4); it always exits 0.
#
# Project dir: TILLANDSIAS_FORGE_SNAPSHOT_DIR, else /home/forge/src/$TILLANDSIAS_PROJECT.
# TILLANDSIAS_FORGE_SNAPSHOT=0 turns it off.

if [ "${1:-}" = "--snapshot-body" ]; then
    # The snapshot itself, run under timeout by the wrapper below.
    rc="$2"
    say() { printf '%s\n' "$1" >&2; }
    dir="${TILLANDSIAS_FORGE_SNAPSHOT_DIR:-}"
    [ -n "$dir" ] || { [ -n "${TILLANDSIAS_PROJECT:-}" ] && dir="/home/forge/src/$TILLANDSIAS_PROJECT"; }
    { [ -n "$dir" ] && [ -d "$dir" ]; } || { say "note:forge-snapshot:failed:no-project-dir"; exit 0; }
    head="$(git -C "$dir" rev-parse --verify -q HEAD 2>/dev/null)" \
        || { say "note:forge-snapshot:failed:not-a-git-checkout-with-a-commit"; exit 0; }
    gitdir="$(git -C "$dir" rev-parse --absolute-git-dir 2>/dev/null)" || { say "note:forge-snapshot:failed:no-git-dir"; exit 0; }
    # One snapshot at a time: the host's exec and the wrapper's own exit can
    # overlap during a stop (2971-74u4).
    if command -v flock >/dev/null 2>&1; then
        exec 9>"$gitdir/forge-snapshot.lock"
        flock -w 20 9 || { say "note:forge-snapshot:failed:locked"; exit 0; }
    fi
    tmpidx="$(mktemp "$gitdir/forge-snapshot-index.XXXXXX")" || { say "note:forge-snapshot:failed:temp-index"; exit 0; }
    trap 'rm -f "$tmpidx"' EXIT
    cp "$gitdir/index" "$tmpidx" 2>/dev/null || : > "$tmpidx"
    export GIT_INDEX_FILE="$tmpidx"
    git -C "$dir" add -A >/dev/null 2>&1 || { say "note:forge-snapshot:failed:add"; exit 0; }

    # THE BASE: what the snapshot is parented on and filtered against. HEAD when
    # a remote branch holds it. Otherwise no unpushed commit is carried (its
    # files, messages and blobs were never filtered): the base is the newest
    # commit a remote holds that HEAD descends from, or nothing at all for a
    # branch that was never pushed, and the snapshot is one commit on it.
    empty="$(git -C "$dir" hash-object -t tree /dev/null)"
    base="$head"
    if [ -z "$(git -C "$dir" branch -r --contains "$head" 2>/dev/null)" ]; then
        base="" best=0
        while IFS= read -r r; do
            mb="$(git -C "$dir" merge-base "$head" "$r" 2>/dev/null)" || continue
            t="$(git -C "$dir" log -1 --format=%ct "$mb" 2>/dev/null)"
            if [ -n "$t" ] && [ "$t" -gt "$best" ]; then best="$t" base="$mb"; fi
        done < <(git -C "$dir" for-each-ref --format='%(refname)' refs/remotes/ 2>/dev/null)
        n="$(git -C "$dir" rev-list --count "$head" ${base:+"^$base"} 2>/dev/null || echo "?")"
        say "note:forge-snapshot:unpushed-commits-flattened:$n:${base:-no-pushed-ancestor}"
    fi
    against="${base:-$empty}"

    # THE FILTER, over every path that differs from the base.
    cap="${TILLANDSIAS_FORGE_SNAPSHOT_MAX_BYTES:-5242880}"
    secret_re='ghp_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|gho_[A-Za-z0-9]{20,}|AKIA[0-9A-Z]{16}|-----BEGIN [A-Z ]*PRIVATE KEY'
    while IFS= read -r -d '' st && IFS= read -r -d '' f; do
        why=""
        if [ "$st" = A ]; then
            case "${f##*/}" in
                .env|.env.*|*.pem|*.key|*.p12|*.pfx|id_rsa*|id_ed25519*|id_ecdsa*|id_dsa*|credentials*|.netrc|.git-credentials) why=name ;;
            esac
        fi
        if [ -z "$why" ]; then
            # The STAGED blob is what would be pushed; judge it, not the file.
            sz="$(git -C "$dir" cat-file -s ":$f" 2>/dev/null || echo 0)"
            if [ "$sz" -gt "$cap" ]; then
                why=size
            elif git -C "$dir" cat-file blob ":$f" 2>/dev/null | grep -aqE -- "$secret_re"; then
                why=content
            fi
        fi
        [ -n "$why" ] || continue
        if [ "$st" = A ]; then
            git -C "$dir" rm -q --cached -- "$f" >/dev/null 2>&1
        else
            # Present in the base: keep the base's copy.
            git -C "$dir" reset -q "$base" -- "$f" >/dev/null 2>&1
        fi
        say "note:forge-snapshot:skipped:$why:$f"
    done < <(git -C "$dir" diff --cached -z --name-status --no-renames --diff-filter=AM "$against" 2>/dev/null)

    tree="$(git -C "$dir" write-tree 2>/dev/null)" || { say "note:forge-snapshot:failed:write-tree"; exit 0; }
    unset GIT_INDEX_FILE
    if [ "$base" = "$head" ] && [ "$tree" = "$(git -C "$dir" rev-parse "HEAD^{tree}")" ]; then
        say "note:forge-snapshot:clean"; exit 0
    fi

    host="${TILLANDSIAS_FORGE_SNAPSHOT_HOST:-${TILLANDSIAS_WORKSTATION:-forge}}"
    session="${TILLANDSIAS_FORGE_SNAPSHOT_LABEL:-${HOSTNAME:-session}}"
    ref="forge-snapshot/${host//[^A-Za-z0-9._-]/-}/${TILLANDSIAS_FORGE_SNAPSHOT_DAY}-${session//[^A-Za-z0-9._-]/-}"
    prev="$(git -C "$dir" ls-remote origin "refs/heads/$ref" 2>/dev/null | cut -f1)"
    parents=()
    [ -n "$base" ] && parents=(-p "$base")
    if [ -n "$prev" ]; then
        git -C "$dir" fetch -q origin "refs/heads/$ref" 2>/dev/null \
            || { say "note:forge-snapshot:failed:fetch-previous:$ref"; exit 0; }
        if [ "$(git -C "$dir" rev-parse "$prev^{tree}" 2>/dev/null)" = "$tree" ]; then
            say "note:forge-snapshot:already-snapshotted:$ref"; exit 0
        fi
        [ "$prev" != "$base" ] && parents+=(-p "$prev")
    fi
    ident=()
    [ -n "$(git -C "$dir" config user.email 2>/dev/null)" ] \
        || ident=(-c user.name=tillandsias-forge -c user.email=forge@tillandsias.invalid)
    sha="$(git -C "$dir" "${ident[@]}" commit-tree "$tree" "${parents[@]}" \
        -m "forge-snapshot: unsaved work at forge exit (agent rc=$rc)" \
        -m "Made by forge-exit-snapshot (2968-dxfv) without touching the tree. First parent: the forge's HEAD, or the newest pushed commit it descends from." 2>/dev/null)" \
        || { say "note:forge-snapshot:failed:commit-tree"; exit 0; }
    if git -C "$dir" push -q origin "$sha:refs/heads/$ref" >/dev/null 2>&1; then
        say "note:forge-snapshot:pushed:$ref:$sha"
    else
        say "note:forge-snapshot:failed:push-refused:$ref:$sha"
    fi
    exit 0
fi

# 2971-74u4: the HOST runs this through `podman exec` before it stops a forge,
# so work is saved even when the wrapper itself is then killed (the stop grace
# runs out, or the wrapper is OOM-killed). Same filter, same ref, same cap.
# The session's day is the day it STARTED, kept in a file the host's exec can
# read too, so a session crossing midnight keeps one ref.
DAY_FILE="${TILLANDSIAS_FORGE_SNAPSHOT_DAY_FILE:-/tmp/tillandsias-forge-snapshot-day}"
session_day() {
    local d
    d="$(cat "$DAY_FILE" 2>/dev/null)"
    [ -n "$d" ] || { d="$(date -u +%Y%m%d)"; printf '%s\n' "$d" > "$DAY_FILE" 2>/dev/null; }
    printf '%s' "$d"
}

if [ "${1:-}" = "--snapshot-only" ]; then
    export TILLANDSIAS_FORGE_SNAPSHOT_DAY="${TILLANDSIAS_FORGE_SNAPSHOT_DAY:-$(session_day)}"
    timeout -k 5 "${TILLANDSIAS_FORGE_SNAPSHOT_TIMEOUT:-20}" "$0" --snapshot-body host-stop
    case $? in
        124|137) printf '%s\n' "note:forge-snapshot:failed:timed-out" >&2 ;;
    esac
    exit 0
fi

[ "${1:-}" = "--" ] && shift
[ "$#" -gt 0 ] || { echo "usage: forge-exit-snapshot -- <command> [args...]" >&2; exit 2; }
[ "${TILLANDSIAS_FORGE_SNAPSHOT:-1}" = 0 ] && exec "$@"

# The session's day is when it started, so a session crossing midnight keeps one ref.
export TILLANDSIAS_FORGE_SNAPSHOT_DAY="${TILLANDSIAS_FORGE_SNAPSHOT_DAY:-$(session_day)}"

# The agent runs as a child so this shell outlives it; a stop signal is passed
# on. (Not under setsid: a new session would take the agent's terminal away.)
"$@" <&0 &
child=$!
trap 'kill -TERM "$child" 2>/dev/null' TERM INT HUP
rc=0
while :; do
    wait "$child"; rc=$?
    kill -0 "$child" 2>/dev/null || break
done
trap - TERM INT HUP
timeout -k 5 "${TILLANDSIAS_FORGE_SNAPSHOT_TIMEOUT:-20}" "$0" --snapshot-body "$rc"
case $? in
    124|137) printf '%s\n' "note:forge-snapshot:failed:timed-out" >&2 ;;
esac
exit "$rc"
