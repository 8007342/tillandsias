#!/usr/bin/env bash
# @trace order:1747-we43, spec:runtime-diagnostics-stream
#
# lib-launch-failures.sh: projects the lifecycle log's FAILED lines into one
# machine-readable token for .forge-startup-context.md.
#
# A launch step that fails says so with `trace_lifecycle <phase> "FAILED: ..."`,
# which writes `[lifecycle] <phase> | FAILED: ...` to /tmp/forge-lifecycle.log.
# Before this file the agent never read that log, so a failed step (hot-paths,
# measured on yolanda 56.10.16.1) was known only to whoever opened it by hand.
#
# Kept outside lib-common.sh so it can be sourced by a test: lib-common.sh
# hard-fails at source time without the vendor CA bundle.
#
# Grammar (closed): `launch_failures=none`, or
# `launch_failures=<phase>[,<phase>...]` with each phase once, in first-seen
# order. `launch_failures=unreadable` when the log is absent, so a missing log
# is never reported as a clean launch.

# tillandsias_launch_failures [log]: sets TILLANDSIAS_LAUNCH_FAILURES.
tillandsias_launch_failures() {
    local log="${1:-/tmp/forge-lifecycle.log}"
    if [[ ! -r "$log" ]]; then
        TILLANDSIAS_LAUNCH_FAILURES="launch_failures=unreadable"
        return 0
    fi
    local line phase seen=","
    local phases=""
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ "$line" == "[lifecycle] "*" | FAILED:"* ]] || continue
        phase="${line#\[lifecycle\] }"
        phase="${phase%% | FAILED:*}"
        [[ -n "$phase" && "$phase" != *[!A-Za-z0-9._-]* ]] || phase="unnamed"
        [[ "$seen" == *",$phase,"* ]] && continue
        seen="${seen}${phase},"
        phases="${phases:+$phases,}$phase"
    done < "$log"
    TILLANDSIAS_LAUNCH_FAILURES="launch_failures=${phases:-none}"
}
