#!/usr/bin/env bash
# tillandsias-model-provenance — print the Model:/Lane: commit trailers for the
# models that worked in this forge since the branch's previous commit.
# @trace order:2886-qv5i, spec:forge-git-identity-anonymization
#
# Design: plan/issues/model-provenance-design-2026-12-16.md (operator OK
# 2026-12-16). The forge writes these lines, not the model: the
# prepare-commit-msg hook calls this helper and appends what it prints.
# Metadata, never a gate: every failure prints an `unknown` line and exits 0.
#
# Sources (measured 2026-12-16):
#   OpenCode 1.19.6 (the forge's v1 line) and 2.4.3 both keep sessions in
#   $XDG_DATA_HOME/opencode/opencode.db. On 1.19.6 table `message`, column
#   `data` is JSON: role, agent, mode, providerID, modelID,
#   tokens{input,output,...}, time{created,completed} in epoch ms. Subagent
#   sessions (router, lemon-coder, experts) write to the same table. OpenCode
#   does not record a quant or build, so the version is `unknown`.
#   Claude Code: transcripts under ~/.claude/projects/*/*.jsonl (subagents
#   included); each assistant line carries "model":"<id>" and "timestamp".
#
# Usage: tillandsias-model-provenance [--since-epoch <seconds>]
#   Default window start: the committer time of HEAD, or 0 with no HEAD.
# Env:
#   TILLANDSIAS_MODEL_PROVENANCE=off   prints `Model: unknown reason=opt-out`
#   TILLANDSIAS_MODEL_PROVENANCE=none  prints nothing
#   TILLANDSIAS_OPENCODE_DB, TILLANDSIAS_CLAUDE_PROJECTS override the sources.
set -u

case "${TILLANDSIAS_MODEL_PROVENANCE:-on}" in
    none) exit 0 ;;
    off) echo "Model: unknown reason=opt-out"; echo "Lane: unknown"; exit 0 ;;
esac

since=""
if [ "${1:-}" = "--since-epoch" ]; then since="${2:-}"; fi
if [ -z "$since" ]; then
    since="$(git log -1 --format=%ct HEAD 2>/dev/null || true)"
fi
case "$since" in ''|*[!0-9]*) since=0 ;; esac
since_ms=$((since * 1000))
since_iso="$(date -u -d "@$since" +%Y-%m-%dT%H:%M:%S 2>/dev/null || echo 1970-01-01T00:00:00)"

# Lane: provider -> local (served on this machine) | cloud | unknown.

rows=""   # provider|model|agent|turns, one per line

oc_db="${TILLANDSIAS_OPENCODE_DB:-${XDG_DATA_HOME:-$HOME/.local/share}/opencode/opencode.db}"
if [ -r "$oc_db" ] && command -v sqlite3 >/dev/null 2>&1; then
    oc_rows="$(sqlite3 -readonly -separator '|' "$oc_db" "
        SELECT coalesce(json_extract(data,'\$.providerID'),'unknown'),
               coalesce(json_extract(data,'\$.modelID'),'unknown'),
               coalesce(json_extract(data,'\$.agent'),json_extract(data,'\$.mode'),'unknown'),
               count(*)
        FROM message
        WHERE json_extract(data,'\$.role')='assistant'
          AND json_extract(data,'\$.time.created') >= $since_ms
        GROUP BY 1,2,3 ORDER BY 1,2,3;" 2>/dev/null || true)"
    [ -n "$oc_rows" ] && rows="${rows}${oc_rows}
"
fi

cc_dir="${TILLANDSIAS_CLAUDE_PROJECTS:-$HOME/.claude/projects}"
if [ -d "$cc_dir" ]; then
    cc_rows="$(find "$cc_dir" -name '*.jsonl' -type f -newermt "@$since" -print0 2>/dev/null \
        | xargs -0 -r cat 2>/dev/null \
        | awk -v since="$since_iso" '
            /"type":"assistant"/ {
                if (!match($0, /"model":"[^"]*"/)) next
                m = substr($0, RSTART + 9, RLENGTH - 10)
                if (m == "" || m ~ /^</) next
                ts = ""
                if (match($0, /"timestamp":"[^"]*"/)) ts = substr($0, RSTART + 13, 19)
                if (ts != "" && ts < since) next
                agent = "main"
                if ($0 ~ /"isSidechain":true/) agent = "subagent"
                n[m "|" agent]++
            }
            END { for (k in n) print "anthropic|" k "|" n[k] }' \
        | sort || true)"
    [ -n "$cc_rows" ] && rows="${rows}${cc_rows}
"
fi

if [ -z "$(printf '%s' "$rows" | tr -d '[:space:]')" ]; then
    echo "Model: unknown reason=no-session"
    echo "Lane: unknown"
    exit 0
fi

printf '%s' "$rows" | awk -F'|' '
    NF >= 4 {
        p = $1; m = $2; a = $3; t = $4
        if (p ~ /^lemonade/ || p ~ /^ollama/ || p == "llama.cpp" || p == "llamacpp" || p ~ /^local/ || p == "inference" || p == "lmstudio") l = "local"
        else if (p ~ /^(anthropic|openai|google|openrouter|github-copilot|opencode|xai|mistral|groq|deepseek|azure|amazon-bedrock|vertex)/) l = "cloud"
        else l = "unknown"
        printf "Model: %s/%s@unknown agent=%s lane=%s turns=%s\n", p, m, a, l, t
        seen[l] = 1
    }
    END {
        if (seen["local"] && seen["cloud"]) lane = "mixed"
        else if (seen["unknown"]) lane = "unknown"
        else if (seen["local"]) lane = "local"
        else lane = "cloud"
        print "Lane: " lane
    }'
exit 0
