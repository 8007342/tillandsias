#!/usr/bin/env bash
# @trace spec:ci-release
#
# ONE probe for "which tillandsias-plan can this host actually run?", sourced by
# every script that needs the binary. Order 704-zcgi.
#
# WHY A SHARED COPY. Three scripts independently wrote the same wrong probe —
# `[ -x ./target/release/tillandsias-plan ]`, first match wins — and all three
# failed the same way on a shared Windows/WSL checkout, where a WSL build leaves
# a **Linux ELF** at exactly that path beside the usable `.exe`. Two of them
# (check-stranded-in-progress.sh, check-fragment-closure-evidence-added.sh, since ported to scripts/lua) were
# fixed in place under 702-68zj; select-work-batch.sh then arrived from another
# host carrying a fresh copy of the same bug, which is the signal that fixing
# instances is not enough.
#
# THE RULE: an executable BIT is a claim; RUNNING the binary is evidence. The
# bit lies across the Windows/WSL boundary in both directions, and file
# extension alone cannot tell you which artifact a shared target/ dir last
# received. So probe by execution.
#
# Usage:
#   . "$(dirname "${BASH_SOURCE[0]}")/plan-binary-probe.sh"
#   PLAN="$(resolve_plan_binary)" || { echo "refused:no-plan-binary:..."; exit 1; }
#   plan_binary_has closure-evidence-check || echo "skip:stale-plan-binary"
#
# `resolve_plan_binary` prints the path and exits 0, or prints nothing and
# returns 1. It never prints a verdict — the caller owns its own grammar.

# The main checkout's release path, without .exe, when cwd is a linked worktree; else nothing.
_pbp_main_release() {
    local gitdir="" main
    [ -f .git ] || return 0
    read -r gitdir < .git || true
    gitdir="${gitdir%$'\r'}"
    case "$gitdir" in "gitdir: "*/.git/worktrees/*) ;; *) return 0 ;; esac
    main="${gitdir#gitdir: }"
    main="${main%/.git/worktrees/*}"
    case "$main" in /*|[A-Za-z]:*) ;; *) main="$PWD/$main" ;; esac
    printf '%s\n' "$main/target/release/tillandsias-plan"
}

# Print the first candidate that actually runs. `.exe` first: on the host where
# both exist, that is the runnable one.
resolve_plan_binary() {
    local candidate
    # An EXPLICIT override is the caller naming the binary, not a candidate to
    # be judged: honour it on existence alone. Running `capabilities` on it
    # would collapse a distinction the callers depend on — the litmus injects a
    # stub that fails the way a STALE binary fails, and a stale binary must
    # refuse as `stale-plan-binary`, never as `no-plan-binary`. Probing the
    # override turned the former into the latter and the corpus caught it
    # immediately (704-zcgi, first run).
    if [ -n "${TILLANDSIAS_PLAN_BIN:-}" ]; then
        [ -f "${TILLANDSIAS_PLAN_BIN}" ] || return 1
        printf '%s\n' "${TILLANDSIAS_PLAN_BIN}"
        return 0
    fi
    # CARGO_TARGET_DIR FIRST (order 783-jdeh). Every forge exports it
    # (images/default/lib-common.sh: CARGO_TARGET_DIR="$PROJECT_CACHE/cargo/target")
    # so that ./target/ does not exist in the mounted checkout at all. A probe
    # that looks only under ./target therefore cannot see the binary
    # cycle-preflight.sh JUST BUILT one line earlier, and reports
    # `blocked:preflight:plan:capabilities-refused` — blaming the instrument
    # for a path assumption and costing the forge its whole cycle. Measured on
    # yoga 2026-08-17: the forge lane died here with no ./target/ directory
    # while the build had succeeded.
    #
    # WINDOWS FOUND THE SAME DEFECT INDEPENDENTLY, same day, different cause —
    # recorded here because two unrelated causes converging on one line is the
    # argument for fixing it HERE rather than at either call site:
    # scripts/with-wsl2-builder.sh points CARGO_TARGET_DIR at a distro-native
    # path precisely so target/ never lands on 9p ("9p-backed target/ makes
    # cargo crawl"), so on that host too the just-built binary is not under
    # ./target and preflight refused a binary that ran fine and declared 35
    # capabilities. Their framing of the family is worth keeping: the four
    # earlier instances re-implemented the probe and looked in the right place
    # the wrong way; this one uses the shared probe correctly and the shared
    # probe looks in the wrong place.
    #
    # resolve_target_binary (order 770-ifeg), fifty lines below in THIS file,
    # already honours CARGO_TARGET_DIR. The newer generic probe learned the
    # lesson the older specific one still had — the fifth instance of the
    # path-assumption class 704-zcgi centralised this file to end.
    local ctd="${CARGO_TARGET_DIR:-}"
    # ORDER 1415-my8j: a drive-letter path (C:/..., what cygpath -m and every
    # Windows tool emits) is absolute too. Testing only a leading / rewrote it
    # to ./C:/..., which never resolves. The "" arm leaves an UNSET
    # CARGO_TARGET_DIR empty rather than turning it into "./": every candidate
    # below is built with ${ctd:+...}, so empty means "skip those candidates".
    case "$ctd" in
        ""|/*|[A-Za-z]:*) ;;
        *) ctd="./$ctd" ;;
    esac
    # ORDER 1030-i2p8 — LOCUS-NATIVE ARTEFACT FIRST, WITHIN EACH GROUP.
    #
    # These used to try `.exe` before the ELF. Inside the tillandsias-build WSL2
    # distro on a SHARED Windows/WSL checkout both artefacts sit side by side,
    # and with WSL interop enabled the .exe RUNS there — so this probe resolved
    # the .exe while ensure_fresh_plan_binary rebuilt and touched the ELF. The
    # thing touched was not the thing resolved, the .exe stayed stale forever,
    # and every floor gate refused at `blocked:fragment-events-land:no-fresh-
    # plan-binary` without ever completing. Measured on esmeraldinha 2026-09-04:
    # gate6 exit=1 at 7m58s, after a `git pull` bumped two plan-crate source
    # mtimes past the .exe.
    #
    # REORDERING IS SAFE BECAUSE THIS IS A RUN-DON'T-STAT PROBE: it returns a
    # candidate only when that candidate's `capabilities` actually succeeds.
    # Inside a Linux distro the ELF runs and the .exe is skipped; on the Windows
    # side the ELF cannot execute and is skipped, leaving the .exe. Each locus
    # gets its native artefact without either having to know which locus it is
    # in, and no caller has to pass a flag saying so.
    #
    # The premise is currently MASKED on esmeraldinha, not absent: interop is
    # disabled in that distro today (a .exe there exits 126, `Exec format
    # error`), so the probe already falls through to the ELF. Interop is a
    # per-distro setting that can be turned back on without anyone touching this
    # repository, which is why this is fixed by ordering rather than left to the
    # environment.
    #
    # ORDER 2404-7yv4 — EVERY RELEASE BUILD, AND PATH, BEFORE ANY DEBUG BUILD. A crate's
    # `cargo test` leaves target/debug/tillandsias-plan behind, and nothing keeps
    # it current. With debug second in each group, a worktree without a release
    # build answered that leftover ahead of the release copy on PATH (which
    # check-plan-binary-current.sh keeps in ~/.local/bin): lenovinha 2026-11-26,
    # three ci-release litmus red on one worktree only. Debug still answers when
    # nothing else runs. Fixture: test-plan-binary-probe-release-over-debug.lua.
    #
    # ORDER 2815-heta — THE RUNNER build.sh ALREADY RESOLVED, BEFORE ANY target/.
    # _run_lua_decider hands every decider its runner as
    # TILLANDSIAS_SCRIPT_RUNNER_BIN (1570-mxcg). A worktree with no target/ has
    # no other candidate, and the litmus runner refused blocked:litmus-no-plan-
    # binary while the decider beside it ran fine. Judged like every candidate
    # here (it must answer `capabilities`), unlike the explicit override above.
    #
    # ORDER 2527-pbin — A LINKED WORKTREE FALLS BACK TO THE MAIN CHECKOUT'S RELEASE.
    # It has no target/ of its own until something builds there, so every hook run
    # from one refused no-plan-binary beside a working binary. A linked worktree's
    # .git is a FILE naming <main>/.git/worktrees/<name>; read here without git,
    # which a caller's PATH may lack. After PATH, before any debug build.
    local main_rel
    main_rel="$(_pbp_main_release)"
    for candidate in \
        ${TILLANDSIAS_SCRIPT_RUNNER_BIN:+"$TILLANDSIAS_SCRIPT_RUNNER_BIN"} \
        ${ctd:+"$ctd/release/tillandsias-plan"} \
        ${ctd:+"$ctd/release/tillandsias-plan.exe"} \
        ./target/release/tillandsias-plan \
        ./target/release/tillandsias-plan.exe \
        "$(command -v tillandsias-plan 2>/dev/null)" \
        ${main_rel:+"$main_rel"} \
        ${main_rel:+"$main_rel.exe"} \
        ${ctd:+"$ctd/debug/tillandsias-plan"} \
        ${ctd:+"$ctd/debug/tillandsias-plan.exe"} \
        ./target/debug/tillandsias-plan \
        ./target/debug/tillandsias-plan.exe; do
        [ -n "$candidate" ] || continue
        [ -f "$candidate" ] || continue
        # ORDER 1508-7s4w. On MSYS (Git Bash) an EXTENSIONLESS name whose `.exe`
        # sibling exists is that .exe under exe magic, so trying it here
        # promoted target/debug ahead of target/release/…exe. Measured on
        # yolanda 2026-09-29: with an unrunnable Linux ELF at the release
        # path, this answered ./target/debug/tillandsias-plan (the DEBUG .exe)
        # before the fresh release .exe. A real ELF at that name cannot run on
        # Windows either, so skip it and let the .exe entries below answer in
        # their own release-before-debug order. Linux and WSL are untouched:
        # this only applies under an MSYS/Cygwin kernel name.
        case "$(uname -s 2>/dev/null)" in
            MINGW*|MSYS*|CYGWIN*)
                case "$candidate" in
                    *.exe) ;;
                    *) [ -e "$candidate.exe" ] && continue ;;
                esac ;;
        esac
        # `capabilities` is the right probe rather than `--help`: it exits 0
        # only on a binary built from sources carrying order 569, and its
        # output is the capability set the caller may want next.
        if "$candidate" capabilities >/dev/null 2>&1; then
            # ORDER 1637-arwp: a PROBED candidate is returned ABSOLUTE. The
            # ./target/... spelling is relative to the caller's cwd at resolve
            # time, and every caller that later cd's (a scratch repo, a fake
            # tree) or hands it to a child that does got "spawn failed" or
            # `env: './target/release/tillandsias-plan': No such file`. 38
            # callers hand-normalised ./ themselves (their `./*)` arms are now
            # no-ops); the release-tier fixtures that cd'd elsewhere were the
            # ones that never got one, and they went red only in the release
            # gate (shell-ratchet, fragment-status-loss-attribution-shape).
            # $PWD, not `pwd -P`: the spelling must stay comparable with
            # ensure_fresh_plan_binary's readlink -f under a symlinked checkout.
            # A relative CARGO_TARGET_DIR was given a ./ prefix above, so this
            # covers it too. The TILLANDSIAS_PLAN_BIN override is NOT rewritten:
            # it is returned verbatim on purpose (704-zcgi).
            case "$candidate" in
                ./*) candidate="$PWD/${candidate#./}" ;;
            esac
            # 2971-qb88: say on stderr when another checkout's binary answers.
            if [ "${candidate%.exe}" = "$main_rel" ]; then
                "$candidate" validator-surface-hash --check >/dev/null 2>&1 \
                    && echo "note:plan-binary-borrowed:current:$candidate" >&2 \
                    || echo "note:plan-binary-borrowed:stale:$candidate" >&2
            fi
            printf '%s\n' "$candidate"
            return 0
        fi
    done
    return 1
}

# ── Installing a resolved binary over a canonical copy (order 1060-wxdh) ─────
#
# RUN IT BEFORE YOU INSTALL IT. resolve_plan_binary honours an explicit
# TILLANDSIAS_PLAN_BIN on EXISTENCE alone and never executes it — deliberately,
# so a stub failing the way a STALE binary fails stays distinguishable from an
# absent one. cycle-preflight then installs the resolved path over
# ~/.local/bin/tillandsias-plan so the MCP experts do not read a stale copy —
# also deliberate, also conservative. Composed, they wrote an UNVERIFIED path
# over the one binary CLAUDE.md makes the default read path for every agent on
# the host.
#
# MEASURED on yoga 2026-09-05, by causing it: a positive-control run
# `TILLANDSIAS_PLAN_BIN=<stub exiting 127> cycle-preflight` installed the stub,
# and the next `tillandsias-plan next-order` answered
# `/lib64/libm.so.6: version GLIBC_2.44 not found`. Silent, and recoverable only
# by knowing preflight writes there at all.
#
# It lives HERE rather than inline in cycle-preflight for two reasons: this file
# is already the one place that decides anything about "the plan binary", and a
# sourceable function can be pinned without running a whole preflight — which,
# under a redirected HOME, provisions an entire second builder toolbox.
#
# Never blocks: a canonical copy that stays PUT is the safe outcome, and the
# caller's contract is that a failed refresh is a report, not a refusal to start.
#
# ORDER 2217-ab8h: TRUNK ONLY, when the caller names its checkout ($3). The
# copy is the HOST's PATH binary, and fixtures that cannot find one in their
# scratch tree fall through to it. Installing a WORK-BRANCH build there turned
# a trunk fixture red on one host only (lenovinha 2026-11-22: a 2213-ag5u build
# whose validator surface differed from trunk's, so the pre-push lane refused
# it as STALE inside test-pre-push-plan-lane-fails-closed-without-binary).
# With $3 the copy is refreshed only when that checkout's HEAD is contained in
# ${TILLANDSIAS_PLAN_COPY_TRUNK_REF:-${TILLANDSIAS_GATE_DIFF_BASE:-origin/linux-next}}; otherwise it is left
# as it is and the answer says why. Without $3 the old contract holds.
#
# Prints exactly one token: absent | current | refreshed |
# refresh-refused-not-runnable | refresh-failed | refresh-skipped-off-trunk
refresh_plan_binary_copy() {
    local src="$1" dest="$2" root="${3:-}"
    [ -e "$dest" ] || { printf 'absent
'; return 0; }
    if cmp -s "$src" "$dest"; then
        printf 'current
'
        return 0
    fi
    if [ -n "$root" ] && ! git -C "$root" merge-base --is-ancestor HEAD \
            "${TILLANDSIAS_PLAN_COPY_TRUNK_REF:-${TILLANDSIAS_GATE_DIFF_BASE:-origin/linux-next}}" 2>/dev/null; then
        printf '%s\n' refresh-skipped-off-trunk
        return 0
    fi
    if ! "$src" capabilities >/dev/null 2>&1; then
        printf 'refresh-refused-not-runnable
'
        return 0
    fi
    if install -m0755 "$src" "$dest" 2>/dev/null; then
        printf 'refreshed
'
    else
        printf 'refresh-failed
'
    fi
    return 0
}

# True when the resolved binary carries a named subcommand. Lets a caller
# distinguish "this binary predates the rule I enforce" (host state — skip and
# say so) from "the thing I check is wrong" (a real finding). Conflating those
# is how a stale binary produced a red gate naming three violations that did
# not exist (702-68zj).
plan_binary_has() {
    local bin="$1" subcommand="$2"
    "$bin" capabilities 2>/dev/null | grep -qx "$subcommand"
}

# ── Point-of-use freshness (order 851-cduu) ──────────────────────────────────
#
# resolve_plan_binary proves the artifact RUNS; it cannot prove the artifact
# matches the checkout. That gap produced two field breaches in one day
# (2026-08-23): on yolanda the Windows gate executes in WSL against a
# CARGO_TARGET_DIR cycle-preflight never rebuilds, so a 6-day-stale
# tillandsias-plan red-gated a behaviour fixture (and, run by hand, deleted
# every fragment it loaded — it predated 843-624y); on macuahuitl preflight
# built the RIGHT artifact but runs once per cycle, so sibling work pulled
# mid-cycle left check-resumable-claim-dirt.sh answering
# unattributable:plan-query-failed for 11 hours. Per-copy refresh lanes do not
# close this class: wsl-plan-expert-ensure.sh reported wsl-ok on yolanda while
# the gate's cache copy sat six days stale, because it refreshes the copy it
# knows about, not the copy the consumer resolves. A stale instrument does not
# fail; it answers wrong. So the verification happens at the POINT OF USE, in
# the locus about to consume the answer — not at cycle start, not in whichever
# locus preflight ran.
#
# ensure_fresh_plan_binary: resolve, vintage-check against the worktree, and
# when stale rebuild IN THIS LOCUS (cargo build is incremental — the fresh
# case costs a no-op; after a large merge it costs exactly the rebuild the
# consumer was missing). Contract:
#   prints path, returns 0  — resolved binary is current for this tree
#   prints nothing, returns 1 — no runnable binary (same as resolve_plan_binary)
#   prints nothing, returns 2 — binary exists but is STALE and could not be
#                               refreshed here (no cargo, or the build failed).
#                               Callers MUST refuse loudly on 2, never consume.
# A TILLANDSIAS_PLAN_BIN override passes through on existence alone, exactly
# as resolve_plan_binary treats it: the caller named the binary (litmus stubs
# depend on this), so freshness judgment would collapse the distinction
# 704-zcgi preserves.
#
# The vintage test is cargo's own model, MTIMES: git writes files at
# checkout/merge time, so any instrument source newer than the binary means
# the binary predates this tree. Deliberately NOT commit timestamps — %ct is
# stamped on the ORIGIN host hours before a merge lands here, so a commit-time
# comparison calls a pre-merge binary fresh. The source set is the crate plus
# Cargo.lock (tillandsias-plan carries no sibling path deps — workspace
# serde/serde_yaml/serde_json only; widen this set if that ever changes).
# Call from the repo root, the same working-directory contract the ./target
# candidates above already assume.
plan_binary_is_stale() {   # $1 = binary path; true when any source FILE is newer
    # -type f: directory mtimes bump on any entry add/remove (an editor temp
    # file, a scratch dir) without the build inputs changing; content lives in
    # files, which is also cargo's own fingerprint surface.
    [ -n "$(find crates/tillandsias-plan Cargo.lock -type f -newer "$1" -print -quit 2>/dev/null)" ]
}

# 2187-sdtz: on Windows the stale binary is often the image RUNNING the caller
# (a Lua runner's script sourcing this probe). Windows refuses to delete or
# overwrite a running image (cargo: "failed to remove file ... Access is denied
# (os error 5)"), but it does allow RENAMING one. So move the old .exe aside
# before cargo links, put it back if the build produced nothing, and sweep
# earlier set-aside copies whose process has since exited. A no-op off Windows:
# only a .exe artifact is set aside.
_PBP_EXE="target/release/tillandsias-plan.exe"
_pbp_cargo_build() {
    local _pbp_aside="" _pbp_rc _pbp_old
    for _pbp_old in "$_PBP_EXE".old-*; do
        [ -e "$_pbp_old" ] && rm -f "$_pbp_old" 2>/dev/null
    done
    if [ -f "$_PBP_EXE" ]; then
        _pbp_aside="$_PBP_EXE.old-$$"
        # Rename the (possibly running) image aside, then put a COPY back under
        # the real name: the copy is not running, so cargo may delete it, and a
        # build killed at any point still leaves a runnable binary where every
        # resolver looks (measured: a memory reap mid-build left only .old-<pid>).
        if mv -f "$_PBP_EXE" "$_pbp_aside" 2>/dev/null; then
            cp -p "$_pbp_aside" "$_PBP_EXE" 2>/dev/null || true
        else
            _pbp_aside=""
        fi
    fi
    _pbp_cargo_build_inner
    _pbp_rc=$?
    if [ -n "$_pbp_aside" ]; then
        if [ -f "$_PBP_EXE" ]; then
            rm -f "$_pbp_aside" 2>/dev/null   # still running: the next build sweeps it
        else
            mv -f "$_pbp_aside" "$_PBP_EXE" 2>/dev/null
        fi
    fi
    return $_pbp_rc
}

# 1804-sccl: build the plan binary; a failing ambient compiler wrapper (sccache)
# must never become "no fresh tillandsias-plan". Retry once without the wrapper.
_pbp_cargo_build_inner() {
    local _pbp_log
    _pbp_log="$(mktemp "${TMPDIR:-/tmp}/pbp-build.XXXXXX" 2>/dev/null || echo /dev/null)"
    if cargo build --release -p tillandsias-plan >"$_pbp_log" 2>&1; then rm -f "$_pbp_log"; return 0; fi
    # Name WHY the first build failed (a wrapper failure used to vanish into /dev/null).
    [ "$_pbp_log" = /dev/null ] || { tail -n 15 "$_pbp_log" | sed 's/^/plan-binary-probe: first build: /' >&2; rm -f "$_pbp_log"; }
    [ -n "${RUSTC_WRAPPER:-}${RUSTC_WORKSPACE_WRAPPER:-}${CARGO_BUILD_RUSTC_WRAPPER:-}" ] || return 1
    echo "plan-binary-probe: build failed under a compiler wrapper; retrying without it" >&2
    env -u RUSTC_WRAPPER -u RUSTC_WORKSPACE_WRAPPER -u CARGO_BUILD_RUSTC_WRAPPER \
        cargo build --release -p tillandsias-plan >/dev/null 2>&1
}

ensure_fresh_plan_binary() {
    local bin
    if [ -n "${TILLANDSIAS_PLAN_BIN:-}" ]; then
        resolve_plan_binary
        return $?
    fi
    if ! bin="$(resolve_plan_binary)"; then
        # Nothing runnable anywhere: try to create one, then re-resolve.
        command -v cargo >/dev/null 2>&1 || return 1
        _pbp_cargo_build || return 1
        bin="$(resolve_plan_binary)" || return 1
    fi
    # 2527-pbin: the main checkout's binary was built from ANOTHER tree, so its mtime
    # says nothing about this one; it must vouch for this surface by content.
    local _pbp_borrowed=""
    case "${bin%.exe}" in
        "$(_pbp_main_release)") "$bin" validator-surface-hash --check >/dev/null 2>&1 || _pbp_borrowed=stale ;;
    esac
    if [ -z "$_pbp_borrowed" ] && ! plan_binary_is_stale "$bin"; then
        printf '%s\n' "$bin"
        return 0
    fi
    if command -v cargo >/dev/null 2>&1 \
        && _pbp_cargo_build; then
        # A zero-exit build means the release artifact matches the tree by
        # cargo's own HASH-BASED fingerprints — but a no-op build never
        # touches the binary, so the mtime vintage test above can still call
        # it stale when a source file's mtime moved without its bytes (live
        # case: `git checkout -- Cargo.lock` restoring identical bytes, yoga
        # 2026-08-23, refused the gate's set-field fixture as
        # stale-plan-binary). Record cargo's verdict in the mtime domain for
        # the artifact THIS build governs; a PATH-installed binary the build
        # does not produce is deliberately not touched.
        # ORDER 1030-i2p8 — TOUCH AND SELECT THE ARTEFACT CARGO ACTUALLY
        # PRODUCED, under whichever name exists in this locus.
        #
        # This used to `touch` a path CONSTRUCTED independently of resolution
        # and then re-resolve, so on a shared checkout the touched file and the
        # resolved file could be different artefacts and the resolved one stayed
        # stale forever. The ordering fix above makes that agree in the normal
        # case; this makes it agree BY CONSTRUCTION even when it does not.
        #
        # The ELF name is tried first and the .exe second for the same
        # locus-native reason, and each candidate must still RUN before it is
        # touched — touching an artefact this cargo run did not build would
        # bless a stale binary as fresh, which is the failure this whole packet
        # is about, inverted.
        _pbp_built=""
        for _pbp_c in "${CARGO_TARGET_DIR:-target}/release/tillandsias-plan" \
                      "${CARGO_TARGET_DIR:-target}/release/tillandsias-plan.exe"; do
            [ -f "$_pbp_c" ] || continue
            "$_pbp_c" capabilities >/dev/null 2>&1 || continue
            touch "$_pbp_c" 2>/dev/null || true
            _pbp_built="$_pbp_c"
            break
        done
        if [ -n "$_pbp_built" ]; then
            # Prefer the RESOLVER'S SPELLING of that same file. Callers treat
            # this return value as a path and 851-cduu pins its form — it
            # expects the resolver's ABSOLUTE $PWD/target/release/... spelling
            # (1637-arwp; it was ./target/... before), and returning the
            # constructed ${CARGO_TARGET_DIR:-target}/... spelling reds it. The
            # two are the same FILE; only the string differs. What must agree
            # is the artefact, which readlink -f settles; the string should
            # stay the one every other caller already sees. When the resolver
            # disagrees, the built path is used and is made absolute the same
            # way, so neither branch hands a caller a cwd-relative path.
            # REFUSE ON AN EMPTY SIDE — this compare used to pass SILENTLY when
            # both substitutions failed. `readlink -f` is GNU-only on older BSD,
            # and where it is missing BOTH sides are "" and `[ "" = "" ]` is
            # TRUE, so the check deciding whether the RESOLVED binary is the
            # BUILT one answered "same artefact" having compared nothing.
            # Measured 2026-09-12: A=[] B=[] compares equal. Dormant on today's
            # fleet — Darwin 25.6.0 carries readlink -f, verified — but dormant
            # is not safe: it is one older host away from a guard that always
            # agrees. Silent-degrade by the 1130-i6xj split (order 1135-z8gn).
            _pbp_c1=""; _pbp_c2=""
            if _pbp_r="$(resolve_plan_binary 2>/dev/null)"; then
                _pbp_c1="$(readlink -f "$_pbp_r" 2>/dev/null || true)"
                _pbp_c2="$(readlink -f "$_pbp_built" 2>/dev/null || true)"
            fi
            if [ -n "$_pbp_r" ] && [ -n "$_pbp_c1" ] && [ -n "$_pbp_c2" ] \
               && [ "$_pbp_c1" = "$_pbp_c2" ]; then
                bin="$_pbp_r"
            else
                bin="$_pbp_built"
                case "$bin" in
                    /*|[A-Za-z]:*) ;;
                    ./*) bin="$PWD/${bin#./}" ;;
                    *) bin="$PWD/$bin" ;;
                esac
            fi
        else
            bin="$(resolve_plan_binary)" || return 1
        fi
        if ! plan_binary_is_stale "$bin"; then
            printf '%s\n' "$bin"
            return 0
        fi
    fi
    return 2
}

# ── Generic run-don't-stat probe for ANY target/ binary (order 770-ifeg) ─────
#
# The same rule generalized beyond tillandsias-plan. Every script that execs a
# target/(debug|release)/<name> artifact after an existence or `-x` check has
# the identical bug on a shared Windows/WSL checkout: a WSL build leaves a
# Linux ELF at exactly that extensionless path beside the runnable `.exe`, the
# exact-name match wins over the shell's `.exe` fallback, and the script dies
# with "Exec format error" (~30s lost per run of the former regenerate-cheatsheet-index.sh
# on the windows host — see
# plan/issues/windows-host-tooling-hits-linux-elves-in-target-2026-08-16.md).
#
# target_binary_runs <path>: true when the OS loader actually executes the
# file. Exit 126 (found but cannot execute — wrong format, no permission) and
# 127 (not runnable) are the loader saying no; ANY other exit code means the
# artifact ran, which is the evidence an executable bit only claims. `--help`
# is the probe argument because every workspace binary answers it without side
# effects; callers that must also gate on binary VERSION keep using
# resolve_plan_binary's `capabilities` probe, which is a stricter contract.
target_binary_runs() {
    [ -f "$1" ] || return 1
    "$1" --help >/dev/null 2>&1
    local rc=$?
    [ "$rc" -ne 126 ] && [ "$rc" -ne 127 ]
}

# resolve_target_binary <name> [profile] [root]
#   Print the first runnable candidate for a cargo-built binary and exit 0, or
#   print nothing and return 1. `.exe` first: on the host where both artifacts
#   exist, that is the runnable one. Honours CARGO_TARGET_DIR (absolute or
#   root-relative) ahead of <root>/target, matching cargo's own resolution.
#   profile defaults to debug — the profile `cargo build` produces.
resolve_target_binary() {
    local name="$1" profile="${2:-debug}" root="${3:-.}"
    local ctd="${CARGO_TARGET_DIR:-}" dir candidate
    # 1415-my8j: a drive letter is absolute too. The "" arm keeps an unset
    # CARGO_TARGET_DIR empty (not "$root/"): the loop below reads it through
    # ${ctd:+...}, so empty means "skip that candidate".
    case "$ctd" in
        ""|/*|[A-Za-z]:*) ;;
        *) ctd="$root/$ctd" ;;
    esac
    # ORDER 1142-wn2k (esme filed the same defect as 1140-d6ni) — LOCUS-NATIVE ARTEFACT FIRST, the same reorder 1030-i2p8 made
    # for resolve_plan_binary fifty lines above. That comment predicted the
    # masking would lift; this sibling never got the change, so it lifted here
    # instead.
    #
    # These used to try `.exe` before the ELF. On a SHARED Windows/WSL checkout
    # both artefacts sit in one target dir, and with WSL interop enabled the
    # .exe RUNS inside the distro — so a stale .exe beside a fresh ELF is the
    # one this probe returned. MEASURED by esme: a Sep-4 tillandsias-policy.exe
    # was selected over the current ELF, the Windows binary joined `/mnt/c/...`
    # with a backslash, and check-cheatsheet-tiers refused "cheatsheets/
    # directory not found" against a tree where it plainly exists. Same tree,
    # same args: .exe -> ERROR, ELF -> silent pass. 67.5 minutes to reach that
    # false verdict, and every Windows gate was refused until the reorder
    # landed.
    #
    # SAFE FOR THE SAME REASON AS 1030-i2p8: this is a RUN-don't-stat probe, so
    # a candidate is returned only when it actually executes. Inside a Linux
    # locus the ELF runs and the .exe is skipped; on the Windows side the ELF
    # cannot execute and is skipped, leaving the .exe. Each locus gets its
    # native artefact with no caller passing a flag to say which it is in.
    for dir in ${ctd:+"$ctd/$profile"} "$root/target/$profile"; do
        for candidate in "$dir/$name" "$dir/$name.exe"; do
            if target_binary_runs "$candidate"; then
                printf '%s\n' "$candidate"
                return 0
            fi
        done
    done
    return 1
}

# ── plan_lua_run: THE launcher for a Lua script (order 2770-4fk6) ────────────
#
#   plan_lua_run [--helper] <script.lua> [-- args...]
#
# Resolves the runner ONCE per shell, then either runs the script (its own
# stdout, stderr and exit code, untouched) or prints ONE line on stdout and
# returns 3:
#   could-not-run:lua-host:<name>:no-plan-binary     nothing resolves
#   could-not-run:lua-host:<name>:no-script-runner   the binary predates `script`
#   could-not-run:lua-host:<name>:stale-plan-binary  crate sources are newer than it
# <name> is the script's basename without .lua.
#
# WHY: each of local-ci.sh's ~22 launch sites resolved the binary its own way,
# and a missing or stale host fell through as an empty command or an empty
# report. Measured in source: the dead-env check then archived "pass"
# ("treated as advisory-clean") when the runner never ran.
#
# A TILLANDSIAS_PLAN_BIN override skips the staleness test, as
# ensure_fresh_plan_binary does: the caller named the binary. Call from the
# repo root, the same contract as resolve_plan_binary.
_pbp_lua_host() {
    if [ "${_PBP_LUA_KEY-unset}" = "${TILLANDSIAS_PLAN_BIN-}" ] && [ -n "${_PBP_LUA_HOST:-}${_PBP_LUA_WHY:-}" ]; then
        return 0
    fi
    _PBP_LUA_KEY="${TILLANDSIAS_PLAN_BIN-}"
    _PBP_LUA_HOST="" _PBP_LUA_WHY=""
    local bin
    if ! bin="$(resolve_plan_binary)" || [ -z "$bin" ]; then
        _PBP_LUA_WHY="no-plan-binary"; return 0
    fi
    case "$bin" in /*) ;; *) bin="$PWD/${bin#./}" ;; esac
    if ! plan_binary_has "$bin" script; then
        _PBP_LUA_WHY="no-script-runner"; return 0
    fi
    if [ -z "${TILLANDSIAS_PLAN_BIN:-}" ] && [ -d crates/tillandsias-plan ] && plan_binary_is_stale "$bin"; then
        _PBP_LUA_WHY="stale-plan-binary"; return 0
    fi
    _PBP_LUA_HOST="$bin"
}
plan_lua_run() {
    local helper=""
    if [ "${1:-}" = "--helper" ]; then helper="--helper"; shift; fi
    local script="${1:-}"
    [ -n "$script" ] && shift
    local name="${script##*/}"; name="${name%.lua}"
    _pbp_lua_host
    if [ -z "$_PBP_LUA_HOST" ]; then
        printf 'could-not-run:lua-host:%s:%s\n' "${name:-<none>}" "$_PBP_LUA_WHY"
        return 3
    fi
    "$_PBP_LUA_HOST" script run $helper "$script" "$@"
}
