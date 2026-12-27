#!/usr/bin/env bash
# @trace order:1941-rlim
#
# lib-provider-limit.sh — a provider's usage limit is reported as itself,
# stops the lane, and holds every later launch until it lifts.
#
# MEASURED on yoga 2026-11-01: after 11 opencode sessions the shared free tier
# answered `429 Too Many Requests`, `Retry-After: 78443`, body "Free usage limit
# reached". Earlier the same night the agent died four times on "EPROTO: The
# TLS handshake failed" (the edge ending sessions with a TLS alert), and later
# lanes kept calling the same provider. Nothing in the lane said "usage limit".
#
# opencode's own log carries the limit as one ERROR line:
#   ... level=ERROR ... message="stream error" providerID=opencode ...
#   error.error="AI_APICallError: Free usage limit reached. ..."
# The Retry-After header appears only when fetch tracing is on
# (BUN_CONFIG_VERBOSE_FETCH, never enabled in production because it prints
# request headers), so the hold defaults to PROVIDER_LIMIT_DEFAULT_HOLD_S when
# the provider's own value was not seen. 24 h: the one measured Retry-After
# was 78443 s (21.8 h).
#
# Record: $(provider_limit_dir)/<provider>, one line
#   <until-epoch> <until-utc> <recorded-utc>
# in the forge's persistent project cache, so every later forge of this
# project on this host reads it.
#
# OTHER HOSTS (1957-msjs). The free tier's quota is shared fleet-wide, so the
# HOST relays: when a forge exits with a record, scripts/provider-limit-relay.sh
# publishes it as a plan event, and every host's launch folds those events
# offline and passes the live ones in as TILLANDSIAS_PROVIDER_LIMIT_SHARED,
# `<provider> <until-epoch> <until-utc> <recorded-by>` entries joined by `;`.
# A shared entry refuses like an own record and names the host that recorded
# it. provider_limit_active stays own-record only: the supervisor asks it
# whether THIS run hit the limit.
#
# TILLANDSIAS_IGNORE_PROVIDER_LIMIT=1 lets an operator try anyway.

PROVIDER_LIMIT_DEFAULT_HOLD_S="${PROVIDER_LIMIT_DEFAULT_HOLD_S:-86400}"

provider_limit_dir() {
    printf '%s\n' "${TILLANDSIAS_PROVIDER_LIMIT_DIR:-${HOME:-/tmp}/.cache/tillandsias-project/provider-limits}"
}

# Is this log line a provider usage limit? Only the ERROR line: when fetch
# tracing is on, the `< 429` status line comes BEFORE its Retry-After header,
# so recording on it would miss the provider's own value.
# 3095-dnsi: Antigravity's CLI log says
#   HTTP 429 RESOURCE_EXHAUSTED: Individual quota reached … Resets in 3h8m1s
# (measured on macuahuitl 2026-12-27), and carries its own reset on that line.
provider_limit_is_limit_line() {
    case "$1" in
        *"Free usage limit reached"*) return 0 ;;
        *"RESOURCE_EXHAUSTED"*"quota"*) return 0 ;;
    esac
    return 1
}

# The seconds in a `Retry-After: <n>` line, or in a `Resets in <h>h<m>m<s>s`
# one (any part may be absent), or nothing.
provider_limit_retry_after_of() {
    case "$1" in
        *"Retry-After:"*)
            local v="${1#*Retry-After:}"
            v="${v#"${v%%[![:space:]]*}"}"
            v="${v%%[!0-9]*}"
            [ -n "$v" ] && printf '%s\n' "$v"
            ;;
        *"Resets in "[0-9]*)
            local r="${1#*Resets in }" n="" t=0 c
            r="${r%%[!0-9hms]*}"
            while [ -n "$r" ]; do
                c="${r%"${r#?}"}"
                r="${r#?}"
                case "$c" in
                    [0-9]) n="$n$c" ;;
                    h) t=$((t + 10#${n:-0} * 3600)); n="" ;;
                    m) t=$((t + 10#${n:-0} * 60)); n="" ;;
                    s) t=$((t + 10#${n:-0})); n="" ;;
                esac
            done
            [ "$t" -gt 0 ] && printf '%s\n' "$t"
            ;;
    esac
}

# _provider_limit_clock <mode> <args...> — run lua/provider-limit.lua (beside
# this file in a checkout, /usr/local/lib/tillandsias/lua/ in the image) on the
# plan binary's helper runner: the clock, with no `date` fork (2706-2aqu, paying
# forge-helper-shell). Non-zero when there is no runner, no module, or no answer.
# WITHOUT A CLOCK nothing is guessed: a limit is not recorded (the verdict still
# prints, retry_after=unknown) and an existing one is not judged active.
_provider_limit_clock() {
    local run="${TILLANDSIAS_PLAN_BIN:-tillandsias-plan}" lua="" c out
    if ! command -v "$run" >/dev/null 2>&1; then
        printf 'refused:no-plan-binary:_provider_limit_clock — %s is not on PATH, so no limit deadline is recorded or judged (2690-3msj)\n' "$run" >&2
        printf '  why: the clock runs lua/provider-limit.lua on the plan binary; without it the deadline is unknown\n  remedy: the forge image must ship /usr/local/bin/tillandsias-plan (or set TILLANDSIAS_PLAN_BIN)\n' >&2
        return 1
    fi
    for c in "${BASH_SOURCE[0]%/*}/lua/provider-limit.lua" /usr/local/lib/tillandsias/lua/provider-limit.lua; do
        if [ -r "$c" ]; then lua="$c"; break; fi
    done
    [ -n "$lua" ] || return 1
    out="$("$run" script run --helper "$lua" -- "$@" 2>/dev/null)" || return 1
    [ -n "$out" ] || return 1
    printf '%s\n' "$out"
}

# provider_limit_record <provider> <hold-seconds>
# Writes the record and prints the operator line and the verdict.
provider_limit_record() {
    local provider="$1" hold="$2" dir stamp until until_utc now_utc
    dir="$(provider_limit_dir)"
    mkdir -p "$dir" 2>/dev/null || true
    if stamp="$(_provider_limit_clock stamp "$hold")"; then
        read -r until until_utc now_utc <<<"$stamp"
    fi
    case "${until:-}" in
        '' | *[!0-9]*)
            printf '[forge] provider usage limit reached (%s); no clock to record its deadline\n' "$provider"
            printf 'blocked:provider-usage-limit:provider=%s:retry_after=unknown\n' "$provider"
            return 0
            ;;
    esac
    printf '%s %s %s\n' "$until" "$until_utc" "$now_utc" >"$dir/$provider" 2>/dev/null || true
    # 3095-dnsi: the same record at the top of this forge's message lane, where
    # the host's mover reads it on its sweep and tells senders the lane is rate
    # limited (presence::LIMIT_RECORD). Written whole, then renamed.
    local lane="${TILLANDSIAS_MSG_FORGE_MOUNT:-/run/host/tillandsias-msg}"
    if [ -d "$lane" ] && [ -w "$lane" ]; then
        printf '%s %s %s %s\n' "$until" "$until_utc" "$now_utc" "$provider" >"$lane/.provider-limit.tmp" 2>/dev/null \
            && mv -f "$lane/.provider-limit.tmp" "$lane/provider-limit" 2>/dev/null || true
    fi
    printf '[forge] provider usage limit reached, retry after %s (%s)\n' "$until_utc" "$provider"
    printf 'blocked:provider-usage-limit:provider=%s:retry_after=%s\n' "$provider" "$until_utc"
}

# provider_limit_active <provider> — 0 while a recorded limit has not lifted;
# prints its until-utc.
provider_limit_active() {
    local f until until_utc now
    f="$(provider_limit_dir)/$1"
    [ -r "$f" ] || return 1
    read -r until until_utc _ <"$f" 2>/dev/null || return 1
    case "$until" in '' | *[!0-9]*) return 1 ;; esac
    now="$(_provider_limit_clock now)" || return 1
    [ "$now" -lt "$until" ] || return 1
    printf '%s\n' "$until_utc"
}

# provider_limit_shared_active <provider> — 0 while a host-seeded entry in
# TILLANDSIAS_PROVIDER_LIMIT_SHARED has not lifted; prints
# `<until-utc> <recorded-by>` of the latest one.
provider_limit_shared_active() {
    local now best=0 best_line="" entry p until until_utc by rest
    now="$(_provider_limit_clock now)" || return 1
    local IFS=';'
    for entry in ${TILLANDSIAS_PROVIDER_LIMIT_SHARED:-}; do
        IFS=' ' read -r p until until_utc by rest <<<"$entry"
        [ "$p" = "$1" ] || continue
        case "$until" in '' | *[!0-9]*) continue ;; esac
        [ "$now" -lt "$until" ] || continue
        [ "$until" -gt "$best" ] || continue
        best="$until"
        best_line="$until_utc ${by:-another-host}"
    done
    [ -n "$best_line" ] || return 1
    printf '%s\n' "$best_line"
}

# provider_limit_refuse <provider> — 0 (refuse) while a limit is active, this
# host's own or one another host recorded, printing why; 1 to go ahead.
provider_limit_refuse() {
    local until_utc by="" shared
    [ "${TILLANDSIAS_IGNORE_PROVIDER_LIMIT:-0}" = "1" ] && return 1
    if ! until_utc="$(provider_limit_active "$1")"; then
        shared="$(provider_limit_shared_active "$1")" || return 1
        until_utc="${shared%% *}"
        by="${shared#* }"
    fi
    if [ -n "$by" ]; then
        printf '[forge] provider usage limit reached on %s, retry after %s (%s); the quota is shared, so not calling it. Set TILLANDSIAS_IGNORE_PROVIDER_LIMIT=1 to try anyway.\n' "$by" "$until_utc" "$1"
        printf 'blocked:provider-usage-limit:provider=%s:retry_after=%s:recorded_by=%s\n' "$1" "$until_utc" "$by"
    else
        printf '[forge] provider usage limit reached, retry after %s (%s); not calling it. Set TILLANDSIAS_IGNORE_PROVIDER_LIMIT=1 to try anyway.\n' "$until_utc" "$1"
        printf 'blocked:provider-usage-limit:provider=%s:retry_after=%s\n' "$1" "$until_utc"
    fi
    return 0
}

# provider_limit_watch_line <provider> <line> — for a log follower: remembers
# a Retry-After it sees, and records the limit (once) on the limit line.
# State lives in PROVIDER_LIMIT_SEEN_RETRY / PROVIDER_LIMIT_RECORDED.
provider_limit_watch_line() {
    local ra
    ra="$(provider_limit_retry_after_of "$2")"
    [ -n "$ra" ] && PROVIDER_LIMIT_SEEN_RETRY="$ra"
    provider_limit_is_limit_line "$2" || return 0
    [ "${PROVIDER_LIMIT_RECORDED:-0}" = "1" ] && return 0
    PROVIDER_LIMIT_RECORDED=1
    provider_limit_record "$1" "${PROVIDER_LIMIT_SEEN_RETRY:-$PROVIDER_LIMIT_DEFAULT_HOLD_S}"
}
