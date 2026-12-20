#!/usr/bin/env bash
# opencode-session-tail — what the last `opencode run` left behind, for the
# harness supervisor's idle-continue check (order 2957-d7vr).
# @trace order:2957-d7vr, spec:default-image
#
#   opencode-session-tail text  <since-epoch-ms>   final assistant text
#   opencode-session-tail tools <since-epoch-ms>   tool calls started since
#
# Source: $XDG_DATA_HOME/opencode/opencode.db (TILLANDSIAS_OPENCODE_DB
# overrides), the store model-provenance.sh reads. OpenCode 1.19.6 keeps
# `session` (id, parent_id), `message` (id, session_id, time_created, data JSON
# with role) and `part` (id, message_id, time_created, data JSON with type;
# a text part carries `text`, a tool part `tool`). `text` prints the text parts
# of the newest assistant message of a ROOT session (subagent sessions have a
# parent_id) created since <since>, nothing when there is none. `tools` counts
# tool parts since <since> in any session (a subagent's work is still work).
#
# 2980-spf4 decisions: a child session (parent_id non-NULL) never supplies the
# text, even when it is newer. An assistant message with several text parts
# prints ALL of them, in (time_created, id) order, one per line, synthetic
# parts left out; the supervisor reads the last non-empty line, so the token
# counts only when it ends the LAST text part.
#
# Exit 0 with the answer; exit 3 when the store cannot be read (no sqlite3, no
# db, a schema it does not know): the supervisor then does NOT continue, since
# a blind re-run cannot tell finished from unfinished.
set -u

mode="${1:-}"
since="${2:-}"
case "$since" in ''|*[!0-9]*) echo "usage: opencode-session-tail text|tools <since-epoch-ms>" >&2; exit 2 ;; esac
db="${TILLANDSIAS_OPENCODE_DB:-${XDG_DATA_HOME:-$HOME/.local/share}/opencode/opencode.db}"
command -v sqlite3 >/dev/null 2>&1 || exit 3
[ -r "$db" ] || exit 3

case "$mode" in
    text)
        sqlite3 -readonly -noheader "$db" "
            SELECT json_extract(p.data,'\$.text') FROM part p
            WHERE p.message_id = (
                SELECT m.id FROM message m JOIN session s ON s.id = m.session_id
                WHERE s.parent_id IS NULL
                  AND json_extract(m.data,'\$.role') = 'assistant'
                  AND m.time_created >= $since
                ORDER BY m.time_created DESC, m.id DESC LIMIT 1)
              AND json_extract(p.data,'\$.type') = 'text'
              AND coalesce(json_extract(p.data,'\$.synthetic'), 0) = 0
            ORDER BY p.time_created, p.id;" 2>/dev/null || exit 3
        ;;
    tools)
        sqlite3 -readonly -noheader "$db" "
            SELECT count(*) FROM part
            WHERE json_extract(data,'\$.type') = 'tool' AND time_created >= $since;" 2>/dev/null || exit 3
        ;;
    *) echo "usage: opencode-session-tail text|tools <since-epoch-ms>" >&2; exit 2 ;;
esac
