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
# Of the files that differ from HEAD, these are left out and named, because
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
# UNPUSHED COMMITS ride along as the snapshot's history, unless one of them
# adds a credential-named file or a token: then none of them is carried; the
# snapshot (the filtered working tree) is parented on the last pushed commit
# and each such commit is named (skipped:commit:<sha>).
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
#   note:forge-snapshot:skipped:commit:<sha>        an unpushed commit carrying a secret, not carried
#   note:forge-snapshot:failed:<reason>             it could not be saved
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
    tmpidx="$(mktemp "$gitdir/forge-snapshot-index.XXXXXX")" || { say "note:forge-snapshot:failed:temp-index"; exit 0; }
    trap 'rm -f "$tmpidx"' EXIT
    cp "$gitdir/index" "$tmpidx" 2>/dev/null || : > "$tmpidx"
    export GIT_INDEX_FILE="$tmpidx"
    git -C "$dir" add -A >/dev/null 2>&1 || { say "note:forge-snapshot:failed:add"; exit 0; }

    cap="${TILLANDSIAS_FORGE_SNAPSHOT_MAX_BYTES:-5242880}"
    secret_re='ghp_[A-Za-z0-9]{20,}|github_pat_[A-Za-z0-9_]{20,}|gho_[A-Za-z0-9]{20,}|AKIA[0-9A-Z]{16}|-----BEGIN [A-Z ]*PRIVATE KEY'
    while IFS= read -r -d '' st && IFS= read -r -d '' f; do
        why=""
        if [ "$st" = A ]; then
            case "${f##*/}" in
                .env|.env.*|*.pem|*.key|*.p12|*.pfx|id_rsa*|id_ed25519*|id_ecdsa*|id_dsa*|credentials*|.netrc|.git-credentials) why=name ;;
            esac
        fi
        if [ -z "$why" ] && [ -f "$dir/$f" ] && [ ! -L "$dir/$f" ]; then
            if [ "$(stat -c %s -- "$dir/$f" 2>/dev/null || echo 0)" -gt "$cap" ]; then
                why=size
            elif grep -aqE -- "$secret_re" "$dir/$f" 2>/dev/null; then
                why=content
            fi
        fi
        [ -n "$why" ] || continue
        if [ "$st" = A ]; then
            git -C "$dir" rm -q --cached -- "$f" >/dev/null 2>&1
        else
            # A tracked file: keep HEAD's copy in the snapshot.
            git -C "$dir" reset -q HEAD -- "$f" >/dev/null 2>&1
        fi
        say "note:forge-snapshot:skipped:$why:$f"
    done < <(git -C "$dir" diff --cached -z --name-status --diff-filter=AM HEAD 2>/dev/null)

    tree="$(git -C "$dir" write-tree 2>/dev/null)" || { say "note:forge-snapshot:failed:write-tree"; exit 0; }
    unset GIT_INDEX_FILE
    # Commits no remote branch holds are lost at teardown too.
    unpushed=0
    [ -z "$(git -C "$dir" branch -r --contains "$head" 2>/dev/null)" ] && unpushed=1
    if [ "$tree" = "$(git -C "$dir" rev-parse "HEAD^{tree}")" ] && [ "$unpushed" = 0 ]; then
        say "note:forge-snapshot:clean"; exit 0
    fi

    host="${TILLANDSIAS_FORGE_SNAPSHOT_HOST:-${TILLANDSIAS_WORKSTATION:-forge}}"
    session="${TILLANDSIAS_FORGE_SNAPSHOT_LABEL:-${HOSTNAME:-session}}"
    ref="forge-snapshot/${host//[^A-Za-z0-9._-]/-}/${TILLANDSIAS_FORGE_SNAPSHOT_DAY}-${session//[^A-Za-z0-9._-]/-}"
    prev="$(git -C "$dir" ls-remote origin "refs/heads/$ref" 2>/dev/null | cut -f1)"
    # An unpushed commit carrying a secret is not carried: parent on the last
    # pushed commit instead (2968-dxfv, memo's re-run).
    base="$head"
    if [ "$unpushed" = 1 ]; then
        bad="$( { git -C "$dir" log -E -G"$secret_re" --format=%H "$head" --not --remotes 2>/dev/null
                  git -C "$dir" log --diff-filter=A --name-only --format='@%H' "$head" --not --remotes 2>/dev/null \
                    | awk '/^@/{c=substr($0,2);next} {n=$0; sub(/.*\//,"",n)} n ~ /^(\.env(\..*)?|.*\.(pem|key|p12|pfx)|id_(rsa|ed25519|ecdsa|dsa).*|credentials.*|\.netrc|\.git-credentials)$/ {print c}'
                } | sort -u)"
        if [ -n "$bad" ]; then
            for c in $bad; do say "note:forge-snapshot:skipped:commit:$c"; done
            oldest="$(git -C "$dir" rev-list --reverse "$head" --not --remotes 2>/dev/null | head -n 1)"
            base="$(git -C "$dir" rev-parse -q --verify "$oldest^" 2>/dev/null)" \
                || { say "note:forge-snapshot:failed:secret-in-unpushed-root-commit"; exit 0; }
        fi
    fi
    parents=(-p "$base")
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
        -m "Made by forge-exit-snapshot (2968-dxfv) without touching the tree. First parent: the forge's HEAD." 2>/dev/null)" \
        || { say "note:forge-snapshot:failed:commit-tree"; exit 0; }
    if git -C "$dir" push -q origin "$sha:refs/heads/$ref" >/dev/null 2>&1; then
        say "note:forge-snapshot:pushed:$ref:$sha"
    else
        say "note:forge-snapshot:failed:push-refused:$ref:$sha"
    fi
    exit 0
fi

[ "${1:-}" = "--" ] && shift
[ "$#" -gt 0 ] || { echo "usage: forge-exit-snapshot -- <command> [args...]" >&2; exit 2; }
[ "${TILLANDSIAS_FORGE_SNAPSHOT:-1}" = 0 ] && exec "$@"

# The session's day is when it started, so a session crossing midnight keeps one ref.
export TILLANDSIAS_FORGE_SNAPSHOT_DAY="${TILLANDSIAS_FORGE_SNAPSHOT_DAY:-$(date -u +%Y%m%d)}"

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
