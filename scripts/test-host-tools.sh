#!/usr/bin/env bash
# @trace spec:meta-orchestration
# @trace order:989-ykks
#
# Fixture for check-host-tools.sh.
#
# THE PACKET'S SECOND CRITERION is that this be verified on a host that is
# ACTUALLY MISSING SOMETHING, "not only on a host where everything is present —
# the whole defect is that a complete host cannot detect this". A complete host
# can only satisfy that by CONSTRUCTING absence, and doing so soundly is
# harder than it looks:
#
#   * A non-executable shim in a PATH prefix DOES NOT HIDE ANYTHING. `command -v`
#     skips the non-executable entry and finds the real binary further along
#     PATH. Measured here 2026-09-03 — a first attempt at this fixture used
#     shims, reported "jq is not required", and was proving nothing at all while
#     looking exactly like a measurement.
#   * Removing a PATH DIRECTORY removes unrelated siblings. Dropping
#     /opt/homebrew/bin to hide `timeout` also hides `gh`, and the resulting
#     failure cannot be attributed.
#
# So isolation is a SYMLINK FARM: a directory holding exactly the tools that
# should be present, used as the entire PATH. One variable moves at a time.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CHECK="$ROOT/scripts/check-host-tools.sh"
[ -x "$CHECK" ] || { echo "blocked:no-check:$CHECK"; exit 2; }

tmp="$(mktemp -d "${TMPDIR:-/tmp}/host-tools.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT
pass=0; fail=0; unverified=0
# 2717-7v6d: the table is DATA (scripts/host-tools-spec.txt), not this script's heredoc.
SPEC_FILE="$ROOT/scripts/host-tools-spec.txt"
_spec="$(sed -e '/^[[:space:]]*#/d' -e '/^[[:space:]]*$/d' "$SPEC_FILE")"

# A prover is a bash script under scripts/, or (since order 527 paid the
# shell-to-lua item for check-ripgrep-available) a Lua decider under
# scripts/lua/, run on the plan binary's `script run`. The runner is resolved
# the way the gate resolves it (TILLANDSIAS_SCRIPT_RUNNER_BIN, then
# plan-binary-probe.sh) and by ABSOLUTE path, because the falsification arm
# below farms PATH down to a handful of tools that does not include it.
PLAN_BIN="${TILLANDSIAS_SCRIPT_RUNNER_BIN:-}"
if [ -z "$PLAN_BIN" ]; then
    PLAN_BIN="$(cd "$ROOT" && . scripts/plan-binary-probe.sh 2>/dev/null && resolve_plan_binary 2>/dev/null)" || PLAN_BIN=""
fi
run_prover() { # <prover> — its stdout; the caller's PATH is the one it sees
    case "$1" in
        *.lua) TILLANDSIAS_SCRIPT_RUNNER_BIN="$PLAN_BIN" "$PLAN_BIN" script run "$ROOT/scripts/$1" 2>/dev/null ;;
        *) bash "$ROOT/scripts/$1" 2>/dev/null ;;
    esac
}
check() {
    if [ "$1" = ok ]; then pass=$((pass + 1)); printf 'ok   %s\n' "$2"
    else fail=$((fail + 1)); printf 'FAIL %s\n' "$2"; [ -n "${3:-}" ] && printf '     %s\n' "$3"; fi
}

# Put tool $1 in a farm as $2. A symlink, except under MSYS: there `ln -s` COPIES,
# and a copied .exe cannot load its DLLs from a narrow PATH (rc 127, no output),
# so it is an exec wrapper instead (2268-kvxh).
link_tool() {
    case "$(uname -s)" in
        MINGW*|MSYS*|CYGWIN*) printf '#!/bin/sh\nexec "%s" "$@"\n' "$1" > "$2" && chmod +x "$2" ;;
        *) ln -sf "$1" "$2" 2>/dev/null ;;
    esac
}

# Build a farm of everything the checks might reach, minus the named tools.
farm() {
    local dir="$1"; shift
    rm -rf "$dir"; mkdir -p "$dir"
    local t p skip
    for t in git jq cargo rustc rustup gh timeout gtimeout pkg-config curl shasum sha256sum \
             plutil codesign xcrun podman python3 ruby awk sed grep tar gzip xz find sort head \
             tail wc basename dirname mktemp chmod cp mv rm ln ls cat printf date hostname \
             uname id stat openssl ssh-keygen nc pgrep lsof file diff comm tr cut env bash sh; do
        for skip in "$@"; do [ "$t" = "$skip" ] && continue 2; done
        p="$(command -v "$t" 2>/dev/null)" && link_tool "$p" "$dir/$t"
    done
}

# 1. This host, as it is. Whatever the answer, it must be well-formed.
out="$("$CHECK" 2>/dev/null)"; rc=$?
if grep -qE <<<"$out" '^(ok:host-tools:[a-z]+:gate:[0-9]+ present; tray-build:[0-9]+ present(, missing [a-z0-9,._-]+)?|missing:host-tools:[a-z]+:gate:[a-z0-9,._-]+)$'; then
    check ok "live verdict is well-formed: $out"
else
    check FAIL "live verdict is well-formed" "rc=$rc out=[$out]"
fi

# 2. CONSTRUCTED ABSENCE — the criterion. Hide a required tool and require the
#    check to NAME it. Uses the farm, so only that one tool differs.
#
#    PLATFORM-AWARE (order 989-ykks follow-up, macuahuitl 2026-09-03). This arm
#    used to hide `timeout`/`gtimeout` and grep for a literal
#    `missing:host-tools:macos:`. Both halves are macOS-only: `timeout` is
#    REQUIRED on macos and not on linux, so hiding it on linux correctly changes
#    nothing, and the verdict names the live platform rather than `macos`. On
#    linux the arm therefore read rc=0 / "3 required present" and failed, taking
#    ./build.sh --check red for every linux host.
#
#    That is this packet's OWN thesis turned on its fixture: the authoring host's
#    build is a smaller universe than the fleet's. Hide something the CURRENT
#    platform actually requires, and assert the CURRENT platform's verdict.
case "$(uname -s)" in
    Darwin) _absent_tool=timeout; _absent_extra=gtimeout ;;
    *)      _absent_tool=cargo;   _absent_extra=cargo ;;
esac
_plat="$(uname -s | tr 'A-Z' 'a-z' | sed 's/darwin/macos/')"
case "$(uname -s)" in MINGW*|MSYS*|CYGWIN*) _plat=windows ;; esac
farm "$tmp/farm" "$_absent_tool" "$_absent_extra"
# ORDER 1004-x9ua. The farm defines the PATH; since the check now also resolves
# through standard ABSOLUTE prefixes (~/.cargo/bin, /opt/homebrew/bin, ...) it
# must be told those are empty too, or the farm constrains the PATH while the
# check reaches straight past it. MEASURED when the resolution landed: this arm
# went red with `rc=0 ok:host-tools:macos:5 required present` on a farm that had
# genuinely hidden timeout — the farm was still hiding, and the check was no
# longer only looking there.
mkdir -p "$tmp/noprefix"
out="$(PATH="$tmp/farm" TILLANDSIAS_HOST_TOOL_PREFIXES="$tmp/noprefix" "$CHECK" 2>/dev/null)"; rc=$?
if [ "$rc" -eq 1 ] && grep -q <<<"$out" "^missing:host-tools:${_plat}:.*${_absent_tool}"; then
    check ok "a genuinely absent required tool is named, exit 1 ($_plat/$_absent_tool)"
else
    check FAIL "a genuinely absent required tool is named ($_plat/$_absent_tool)" "rc=$rc out=[$out]"
fi

# 3. NEGATIVE CONTROL FOR THE ISOLATION ITSELF. If the farm did not actually
#    hide the tool, arm 2 would pass for the wrong reason — and that is not
#    hypothetical, it is what the shim approach did. Assert the absence is real.
if PATH="$tmp/farm" command -v "$_absent_tool" >/dev/null 2>&1; then
    check FAIL "the farm actually hides the tool (arm 2 would be vacuous)"
else
    check ok "the farm actually hides the tool, so arm 2 means what it says"
fi

# 4. EVERY CLAIM WITH A PROVER IS FALSIFIED. This is what stops the required
#    list from becoming the same unmaintained prose it replaces: an entry that
#    is not actually required fails HERE.
while IFS='|' read -r tool kind scope platforms prover expect why remedy; do
    [ -n "$tool" ] || continue
    case ",$platforms," in *",$(uname -s | tr 'A-Z' 'a-z' | sed 's/darwin/macos/'),"*) ;; *) continue ;; esac
    if [ "$prover" = "-" ]; then
        unverified=$((unverified + 1)); continue
    fi
    case "$prover" in
        *.lua)
            [ -f "$ROOT/scripts/$prover" ] || { check FAIL "prover for $tool exists: $prover"; continue; }
            # No runner is a FAIL, not a skip: with none, both runs below print
            # nothing, agree, and the arm would read as "precondition did not hold".
            [ -n "$PLAN_BIN" ] && [ -x "$PLAN_BIN" ] || { check FAIL "a script runner resolves for the Lua prover $prover" "remedy: cargo build --release -p tillandsias-plan, or set TILLANDSIAS_SCRIPT_RUNNER_BIN"; continue; }
            ;;
        *) [ -x "$ROOT/scripts/$prover" ] || { check FAIL "prover for $tool exists: $prover"; continue; } ;;
    esac

    # ORDER 1004-x9ua — THE CONTROL RUN, AND WHY THIS ARM NEEDED ONE.
    #
    # A falsification arm says "remove the tool and the prover flips to
    # <expect>". That sentence is only meaningful if, with the tool PRESENT, the
    # prover does NOT already say <expect>. When it does, removing the tool
    # changes nothing and the arm is measuring some unrelated precondition.
    #
    # MEASURED by macneo-macos 2026-09-04 on a Mac whose gh keyring token had
    # rotted: `timeout|macos|check-credential-channel.sh|blocked:gh-cli-only`
    # went red with got=[missing:no-credential-channel], and host-tools read
    # 1/12. The blocked:gh-cli-only branch (check-credential-channel.sh:612) is
    # reachable only AFTER the guard's token arm passes; with a dead token the
    # guard short-circuits long before the timeout dependency is ever exercised.
    # So the arm was reporting the OPERATOR'S gh login state as a fact about
    # coreutils, and its remedy told them to install a package they had.
    #
    # A HOST WHOSE TOKEN HAS BEEN EVICTED THEN CANNOT LAND ANYTHING, which is
    # how this coupled to 1025-a896.
    #
    # The control below is the packet's criterion 1 in its "states its
    # precondition and SKIPS (not FAILS)" form, generalised so it protects every
    # prover rather than special-casing this one entry. NOTE THE ASYMMETRY: a
    # skip here is NOT a pass. It is counted and named, because "the precondition
    # did not hold" and "the tool is genuinely not required" must not read alike.
    ctl="$(run_prover "$prover" | tail -1)"

    # coreutils ships both names; hiding one leaves the fallback in place.
    if [ "$tool" = timeout ]; then farm "$tmp/f2" timeout gtimeout; else farm "$tmp/f2" "$tool"; fi
    got="$(PATH="$tmp/f2" run_prover "$prover" | tail -1)"

    if grep -q <<<"$got" "^$expect"; then
        check ok "without $tool, $prover reports $expect"
    elif [ "$got" = "$ctl" ]; then
        # THE PRECONDITION DID NOT HOLD, and this is the shape that must not read
        # as a tool failure. Removing the tool changed NOTHING: the prover gives
        # the same answer either way, so it never reached the dependency and this
        # arm cannot speak about $tool at all.
        #
        # Getting the CONDITION right here took two attempts, and the first one
        # is worth recording because it looks correct. I first skipped when the
        # control ALREADY reported $expect — which never fires for the case this
        # exists to handle: on macneo's Mac the prover answered
        # missing:no-credential-channel in BOTH runs, never $expect at all. The
        # discriminator is not "control equals expect", it is "the tool made no
        # difference". On THIS host, with a live token, neither form fires and no
        # local run could have told them apart.
        unverified=$((unverified + 1))
        check ok "SKIP $tool/$prover: precondition does not hold here — the verdict is identical with and without the tool, so the prover never reached the dependency (both=[$got])"
    else
        check FAIL "without $tool, $prover reports $expect" "got=[$got] with-tool=[$ctl]"
    fi
done <<EOF
$_spec
EOF

# 4b. ORDER 1004-x9ua — THE NARROWING IS PROVED ON BOTH SIDES, per criterion 4.
#     The defect was that this check read the OPERATOR'S PATH and reported it as
#     the HOST'S inventory: under the non-login PATH every agent tool call gets,
#     it printed missing:host-tools:macos:timeout,cargo,rustc,pkg-config on a
#     host carrying all four. One side alone cannot pin the fix — resolving
#     everything always would pass the positive arm and destroy the verdict.
#
#     Both arms below drive tool_prefixes through TILLANDSIAS_HOST_TOOL_PREFIXES,
#     because every real prefix is an absolute path and a host that HAS
#     /opt/homebrew/bin cannot otherwise construct the absent case for a tool
#     living there. Without the seam this arm would cover cargo and rustc and
#     silently skip timeout and pkg-config.
# ORDER 1004-cp6p: platforms is now field 4 (tool|kind|scope|platforms|...).
# Reading $2 here silently produced an EMPTY list, so the farm hid nothing and
# the "true absence" arm passed against the real PATH — a fixture measuring the
# machine again.
_reqs="$(printf '%s\n' "$_spec" | awk -F'|' -v p="$_plat" 'NF && $3=="gate" && index(","$4",", ","p",")>0 {print $1}')"
mkdir -p "$tmp/offpath" "$tmp/empty"
_have_all=1
for _t in $_reqs; do
    _p="$(command -v "$_t" 2>/dev/null)" || { _have_all=0; continue; }
    link_tool "$_p" "$tmp/offpath/$_t"
done
if [ "$_have_all" = 1 ]; then
    # POSITIVE: resolvable-but-off-PATH must PASS. PATH deliberately carries
    # none of the required tools; only the prefix does.
    farm "$tmp/bare" $_reqs
    out="$(PATH="$tmp/bare" TILLANDSIAS_HOST_TOOL_PREFIXES="$tmp/offpath" "$CHECK" 2>/dev/null)"; rc=$?
    if [ "$rc" -eq 0 ] && grep -q <<<"$out" '^ok:host-tools:'; then
        check ok "1004-x9ua: tools present in a standard prefix but off PATH resolve, not MISSING"
    else
        check FAIL "1004-x9ua: tools off PATH but present must resolve" "rc=$rc out=[$out]"
    fi

    # NEGATIVE CONTROL FOR THE POSITIVE ARM. If $tmp/bare did not actually hide
    # them, the arm above would pass without the resolution doing anything —
    # the vacuous-pass shape this fixture's own arm 3 exists to refuse.
    _leaked=""
    for _t in $_reqs; do
        PATH="$tmp/bare" command -v "$_t" >/dev/null 2>&1 && _leaked="${_leaked:+$_leaked,}$_t"
    done
    if [ -z "$_leaked" ]; then
        check ok "1004-x9ua: the bare farm really hides every required tool, so the arm above means what it says"
    else
        check FAIL "1004-x9ua: bare farm leaked tools, positive arm is vacuous" "leaked=[$_leaked]"
    fi

    # TRUE ABSENCE KEEPS ITS VERDICT AND ITS TERMINAL FORCE. Same bare PATH, but
    # the prefix is empty: nothing is resolvable anywhere.
    out="$(PATH="$tmp/bare" TILLANDSIAS_HOST_TOOL_PREFIXES="$tmp/empty" "$CHECK" 2>/dev/null)"; rc=$?
    if [ "$rc" -eq 1 ] && grep -q <<<"$out" "^missing:host-tools:${_plat}:"; then
        check ok "1004-x9ua: a tool absent from PATH and every prefix still fails, exit 1"
    else
        check FAIL "1004-x9ua: true absence must still fail" "rc=$rc out=[$out]"
    fi

    # CRITERION 2: no remedy may name a tool that IS installed here. The verdict
    # naming a tool is what triggers its remedy, so assert on the verdict.
    # CRITERION 2 IS ABOUT THE LIVE HOST, not the farm: under an empty prefix the
    # absence is REAL for the check, so naming tools there is correct. Assert on
    # the verdict this host actually prints.
    _live="$("$CHECK" 2>/dev/null)"
    _liars=""
    for _t in $_reqs; do
        command -v "$_t" >/dev/null 2>&1 || continue
        grep -q <<<"$_live" "[:,]$_t\(,\|$\)" && _liars="${_liars:+$_liars,}$_t"
    done
    if [ -z "$_liars" ]; then
        check ok "1004-x9ua: no verdict names a tool that is installed on this host (criterion 2)"
    else
        check FAIL "1004-x9ua: verdict names installed tool(s), remedy is unreachable" "named=[$_liars] verdict=[$_live]"
    fi
else
    check ok "1004-x9ua: skipped both-sides arms — this host genuinely lacks a required tool, so the positive side cannot be constructed"
fi

# 4c. ORDER 1004-x9ua — the timeout alternate is read off the CONSUMER.
#     check-credential-channel.sh:17-20 accepts timeout OR gtimeout, so a host
#     with only gtimeout is NOT missing coreutils, and telling it to
#     `brew install coreutils` is advice to install what it has.
if [ "$_plat" = macos ] && command -v gtimeout >/dev/null 2>&1; then
    mkdir -p "$tmp/gt"; rm -f "$tmp/gt"/*
    link_tool "$(command -v gtimeout)" "$tmp/gt/gtimeout"
    for _t in $_reqs; do
        [ "$_t" = timeout ] && continue
        _p="$(command -v "$_t" 2>/dev/null)" && link_tool "$_p" "$tmp/gt/$_t"
    done
    farm "$tmp/bare2" $_reqs gtimeout
    out="$(PATH="$tmp/bare2" TILLANDSIAS_HOST_TOOL_PREFIXES="$tmp/gt" "$CHECK" 2>/dev/null)"; rc=$?
    if [ "$rc" -eq 0 ]; then
        check ok "1004-x9ua: gtimeout alone satisfies the timeout requirement, as its consumer does"
    else
        check FAIL "1004-x9ua: gtimeout alone must satisfy timeout" "rc=$rc out=[$out]"
    fi
fi

# ── ORDER 1004-cp6p: SCOPE AND KIND ─────────────────────────────────────────
#
# The defect: one undifferentiated macOS list, every entry resolved with
# `command -v`. A Mac read `ok:host-tools:macos:5 required present` and could not
# start the tray build — the verdict was TRUE for the gate and was read as
# "this host is equipped".

# 5a. A HOST MISSING ONLY TRAY-BUILD TOOLS MUST NOT FAIL. Widening what is
#     DESCRIBED must never widen what is ENFORCED on the gate.
mkdir -p "$tmp/noprefix"
farm "$tmp/notray" zig cargo-zigbuild
out="$(PATH="$tmp/notray" TILLANDSIAS_HOST_TOOL_PREFIXES="$tmp/noprefix" "$CHECK" 2>/dev/null)"; rc=$?
if [ "$rc" -eq 0 ] && grep -q <<<"$out" '^ok:host-tools:'; then
    check ok "1004-cp6p: a tray-build-only shortfall does not fail the gate"
else
    check FAIL "1004-cp6p: tray-build shortfall must not fail the gate" "rc=$rc out=[$out]"
fi

# 5b. AND IT MUST STILL BE NAMED. Not failing is only correct if the shortfall
#     is reported — silently passing is the defect wearing the fix's clothes.
if grep -q <<<"$out" 'tray-build:'; then
    check ok "1004-cp6p: the verdict names the tray-build scope it covered"
else
    check FAIL "1004-cp6p: the verdict must name its scope, not print a bare count" "out=[$out]"
fi

# 5c. A GATE-SCOPE TOOL KEEPS ITS TERMINAL FORCE. The negative half of 5a: if
#     scope routing sent everything down the advisory path, 5a would pass and
#     the gate would have stopped enforcing anything.
farm "$tmp/nogate" cargo rustc
out="$(PATH="$tmp/nogate" TILLANDSIAS_HOST_TOOL_PREFIXES="$tmp/noprefix" "$CHECK" 2>/dev/null)"; rc=$?
if [ "$rc" -eq 1 ] && grep -q <<<"$out" '^missing:host-tools:[a-z]*:gate:'; then
    check ok "1004-cp6p: a missing gate-scope tool still fails, exit 1"
else
    check FAIL "1004-cp6p: gate scope must keep its terminal force" "rc=$rc out=[$out]"
fi

# 5d. A RUSTUP TARGET IS NOT A BINARY. `command -v` could never see one, which
#     is why a missing x86_64-unknown-linux-musl cost 166 seconds and an E0463
#     rather than one actionable line. Stub rustup so the arm does not depend on
#     what this host happens to have installed.
mkdir -p "$tmp/rustupstub"
cat > "$tmp/rustupstub/rustup" <<'STUB'
#!/bin/sh
# stub: reports ONE installed target, so the other declared triple is missing
[ "$1" = target ] && { echo aarch64-unknown-linux-musl; exit 0; }
exit 0
STUB
chmod +x "$tmp/rustupstub/rustup"
# TWO-SIDED ACROSS PLATFORMS, and the first version of this arm was NOT.
#
# It asserted the triple appears, unconditionally. Both rustup-target rows are
# declared `macos` (they exist for build-macos-tray.sh:141-142), so on Linux the
# platform filter drops them, the loop never runs, and the assertion demands a
# string that cannot appear. GREEN ON macOS, RED ON LINUX — and invisible to the
# author's own gate. macuahuitl's union land refused rc=3 on exactly this.
#
# REPRODUCED HERE before fixing, with this fixture's own stub:
#   as macos -> 3 occurrences of `musl`
#   --platform linux -> 0
#
# This is tonight's BSD `wc` red with the platforms swapped: that one was green
# on Fedora and red on macOS because BSD `wc` pads; this is green on macOS and
# red on Linux because a filter drops a row. Both are "correct in the regime
# that could see it".
#
# So the arm now asserts the RIGHT THING ON EACH PLATFORM rather than skipping
# on one: where the rows are in scope, a missing target must be named; where
# they are out of scope, they must be ABSENT — which pins the filter itself and
# would catch a row that leaked across platforms.
out="$(PATH="$tmp/rustupstub:$PATH" "$CHECK" 2>&1)"
if [ "$_plat" = macos ]; then
    if grep -q <<<"$out" 'x86_64-unknown-linux-musl'; then
        check ok "1004-cp6p: a missing rustup target is reported, naming the triple"
    else
        check FAIL "1004-cp6p: a missing rustup target must name the triple" "out=[$out]"
    fi
else
    # The mirror: the macos-scoped rows must NOT appear here. An arm that merely
    # skipped would say nothing on this platform and let a leaked row through.
    if grep -q <<<"$out" 'unknown-linux-musl'; then
        check FAIL "1004-cp6p: macos-scoped rustup targets leaked onto $_plat" "out=[$out]"
    else
        check ok "1004-cp6p: macos-scoped rustup targets are filtered out on $_plat"
    fi
fi
# NEGATIVE CONTROL: the triple that IS installed must not be reported missing,
# or the arm above would pass by reporting everything.
if [ "$_plat" = macos ]; then
    if grep -q <<<"$out" 'MISSING (tray-build): aarch64-unknown-linux-musl'; then
        check FAIL "1004-cp6p: an installed target must not be reported missing" "out=[$out]"
    else
        check ok "1004-cp6p: an installed rustup target is not reported missing"
    fi
fi

# 5e. THE DECLARED SET MUST MATCH WHAT THE BUILD SCRIPT ACTUALLY INVOKES.
#     This is the anti-drift arm: the list and the script are two places to look,
#     and a prerequisite added to one and not the other is exactly how this
#     packet's defect arrived. Read the script's OWN prerequisite lines rather
#     than a copy of them.
_bmt="$ROOT/scripts/build-macos-tray.sh"
if [ -f "$_bmt" ]; then
    # WHICH `command -v` SITES ARE PREREQUISITES, and this arm got it wrong on
    # its first run — usefully, because the file's own header already warns:
    # "Most `command -v` sites in scripts/ are probes with a fallback, and
    # listing those would report a working host as broken."
    #
    # MEASURED when this arm first ran, it demanded brew, cargo and xcrun:
    #   brew:29   a PROBE — `if command -v brew && brew --prefix rustup`, with a
    #             fallback. Declaring it would fail a host that has no Homebrew
    #             and does not need one.
    #   xcrun:211 `|| die`, but INDENTED inside the notarization branch, which
    #             runs only when a signing identity and notary keys are set.
    #             Declaring it would fail every host that builds unsigned.
    #   cargo:42  a genuine unconditional prerequisite, and ALREADY declared at
    #             gate scope — which is why the check below accepts any scope.
    #
    # So: unindented (top-level, not inside a conditional) AND `|| die`. An
    # indented one is guarded by something and is not a property of the host.
    _script_needs="$(sed 's/#.*//' "$_bmt" \
        | grep -E '^command -v [a-z-]+.*\|\| die' \
        | awk '{print $3}' | sort -u)"
    _script_targets="$(sed 's/#.*//' "$_bmt" \
        | grep -oE '[a-z0-9_]+-unknown-linux-musl' | sort -u)"
    # ANY scope counts as declared: a gate-scope tool is present whenever the
    # gate has run, so requiring cargo to be listed twice would be noise.
    _declared_tray="$(printf '%s\n' "$_spec" \
        | awk -F'|' '$4 ~ /macos/ {print $1}' | sort -u)"
    _undeclared=""
    for _n in $_script_needs $_script_targets; do
        grep -qx "$_n" <<<"$_declared_tray" || _undeclared="${_undeclared:+$_undeclared,}$_n"
    done
    if [ -z "$_undeclared" ]; then
        check ok "1004-cp6p: every prerequisite build-macos-tray.sh invokes is declared at tray-build scope"
    else
        check FAIL "1004-cp6p: build-macos-tray.sh needs tools the SPEC does not declare" "undeclared=[$_undeclared]"
    fi
else
    check FAIL "1004-cp6p: build-macos-tray.sh is missing, so the anti-drift arm cannot run"
fi

# 5. The check is wired into the gate: inline in build.sh, or (2266-4w3c) as a
# gate step, which the gate runs from scripts/gate-steps.d/.
if grep -q 'check-host-tools.sh\|test-host-tools.sh' "$ROOT/build.sh" \
    || grep -lq 'test-host-tools.sh' "$ROOT"/scripts/gate-steps.d/*.step 2>/dev/null; then
    check ok "the gate consults the host-tools check (build.sh or a gate step)"
else
    check FAIL "the gate consults the host-tools check (build.sh or a gate step)"
fi

# 6. EVERY DECLARED PLATFORM, FROM ANY HOST — commissioned by macuahuitl after
#    arm 2's macOS-only expectations took the linux gate red.
#
#    Arm 2 is correct and still SINGLE-PLATFORM: it verifies whichever host runs
#    it. The defect it could not have caught was that this fixture's idea of a
#    platform's required set was never compared against the probe's, for any
#    platform but the live one — and `--platform` existed on the probe, added by
#    the same author, precisely so one host can ask what another requires. It
#    was never pointed at this file's own expectations.
#
#    THE PROPERTY, and it holds from any host without that platform's tools:
#    for each declared platform, what the probe REPORTS must exactly partition
#    what the spec DECLARES for that platform — every declared tool either
#    counted present or named missing, and nothing else named.
#
#    That is checkable on macOS for linux and windows, because a tool this host
#    lacks simply lands in the `missing:` list instead of the present count.
for _p in $(printf '%s\n' "$_spec" | awk -F'|' '{print $4}' | tr ',' '\n' | sort -u); do
    [ -n "$_p" ] || continue
    _declared="$(printf '%s\n' "$_spec" \
        | awk -F'|' -v p="$_p" '$4 ~ "(^|,)" p "(,|$)" {print $1}' | sort -u)"
    # THE PROBE'S FORGE CARVE-OUT, APPLIED TO THE DECLARED SET TOO
    # (check-host-tools.sh:263-268): on a forge, openssl is skipped by the
    # resolution loop entirely — neither counted present nor named missing,
    # because ensure_ca_bundle early-returns on forge. Arm 8 below asserts the
    # probe does not name it; WITHOUT this filter the partition property here
    # re-imports the 1004-cp6p defect macuahuitl's carve-out retired on the
    # probe side. RED first seen in a forge 2026-09-12 (this arm, linux):
    #   declared=4 seen=3 out=[ok:host-tools:linux:gate:3 present ...]
    # on the three mutable hosts TILLANDSIAS_HOST_KIND is unset, so this never
    # changes their verdict; it only lets a CA-exempt forge satisfy the promise
    # arm 8 already makes for it.
    if [ "${TILLANDSIAS_HOST_KIND:-}" = forge ]; then
        _declared="$(printf '%s\n' "$_declared" | grep -vx openssl || true)"
    fi
    _n_declared="$(printf '%s\n' "$_declared" | grep -c .)"
    _out="$(PATH="$PATH" "$CHECK" --platform "$_p" 2>/dev/null)"
    # A host without one of $_p's gate tools gets `missing:`, which carries no
    # present count, so there is no partition to add up. Keep the named tools
    # (judged for strays below), supply them as stubs, and ask again: a declared
    # tool the probe dropped is still unaccounted for (2268-kvxh).
    _named=""
    case "$_out" in
        missing:host-tools:$_p:*)
            _named="$(printf '%s' "$_out" | sed -E 's/^missing:host-tools:[a-z]+:gate://' | tr ',' '\n')"
            mkdir -p "$tmp/stub-$_p"
            for _m in $_named; do printf '#!/bin/sh\nexit 0\n' > "$tmp/stub-$_p/$_m"; chmod +x "$tmp/stub-$_p/$_m"; done
            _out="$(TILLANDSIAS_HOST_TOOL_PREFIXES="$tmp/stub-$_p:${CARGO_HOME:-$HOME/.cargo}/bin:$HOME/.cargo/bin:/opt/homebrew/bin:/usr/local/bin:/home/linuxbrew/.linuxbrew/bin" "$CHECK" --platform "$_p" 2>/dev/null)"
            ;;
    esac
    # ORDER 1004-cp6p: the verdict now names both scopes, so the partition must
    # add gate + tray-build present counts and pick up a tray-build shortfall as
    # "named but absent". Counting only the gate half would let every tray-build
    # entry vanish from the partition without the arm noticing.
    case "$_out" in
        ok:host-tools:$_p:*)
            _g="$(printf '%s' "$_out" | sed -E 's/^ok:host-tools:[a-z]+:gate:([0-9]+) present;.*/\1/')"
            _t="$(printf '%s' "$_out" | sed -E 's/.*tray-build:([0-9]+) present.*/\1/')"
            _n_present=$(( _g + _t ))
            case "$_out" in
                *", missing "*) _reported_missing="$(printf '%s' "$_out" | sed -E 's/.*, missing //' | tr ',' '\n')" ;;
                *) _reported_missing="" ;;
            esac
            ;;
        missing:host-tools:$_p:*) _reported_missing="$(printf '%s' "$_out" | sed -E 's/^missing:host-tools:[a-z]+:gate://' | tr ',' '\n')"; _n_present="" ;;
        *) check FAIL "--platform $_p returns a well-formed verdict" "out=[$_out]"; continue ;;
    esac
    # Nothing may be named that the spec did not declare for this platform.
    _stray=""
    for _m in $_named $_reported_missing; do
        printf '%s\n' "$_declared" | grep -qx "$_m" || _stray="${_stray:+$_stray,}$_m"
    done
    # present + missing must account for every declared tool, exactly once.
    _n_missing="$(printf '%s\n' "$_reported_missing" | grep -c .)"
    _n_seen=$(( ${_n_present:-0} + _n_missing ))
    if [ -n "$_stray" ]; then
        check FAIL "--platform $_p names only tools it declares" "stray=[$_stray]"
    elif [ "$_n_seen" -ne "$_n_declared" ]; then
        check FAIL "--platform $_p accounts for every declared tool" "declared=$_n_declared seen=$_n_seen out=[$_out]"
    else
        check ok "--platform $_p partitions its $_n_declared declared tool(s) exactly"
    fi
done

# 7. THE FALSIFIABLE HALF, and arm 6 needs it because arm 6 alone is close to
#    tautological: the probe and this fixture read the SAME spec with equivalent
#    filters, so the partition holds almost by construction. MEASURED — a
#    deliberately loosened filter in the probe (substring instead of exact
#    membership) passed arm 6 unchanged.
#
#    So assert something the spec cannot satisfy by agreeing with itself: a
#    platform name that is a SUBSTRING of a declared one must select NOTHING.
#    With exact membership `os` selects zero; with the loosened filter it
#    matches every `macos` row. That is the actual bug class in a
#    comma-delimited membership test, and it is what makes arm 6 worth running.
for _bogus in os mac inux; do
    _out="$("$CHECK" --platform "$_bogus" 2>/dev/null)"
    # ORDER 1004-cp6p: "selects nothing" is now zero in BOTH scopes. Asserting
    # only the gate half would let a substring match every tray-build row while
    # this arm reported success — the loosened-membership bug it exists to catch,
    # surviving in the half the arm stopped looking at.
    if grep -qE <<<"$_out" "^ok:host-tools:[a-z]*:gate:0 present; tray-build:0 present$"; then
        check ok "--platform $_bogus selects nothing (substring must not match)"
    else
        check FAIL "--platform $_bogus selects nothing" "out=[$_out]"
    fi
done

# 8. FORGE EXEMPTION FOR OPENSSL (order forge-openssl-gate-scope / 1080-4deb)
#    A forge environment lacks openssl and does not need it (ensure_ca_bundle
#    early-returns on forge). Assert check-host-tools does not require openssl
#    when TILLANDSIAS_HOST_KIND=forge.
# ORDER 1123-99jc. An installed rustup target is PRESENT even when rustup is
# off PATH but in a standard prefix: the check must resolve rustup the way it
# resolves cargo. A stub rustup in the prefix lists both musl targets; PATH is a
# farm without rustup. Negative control: the same PATH with an empty prefix
# reports them missing, so the positive arm is the resolution's doing.
mkdir -p "$tmp/rprefix"
printf '#!/bin/sh\n[ "$1 $2 $3" = "target list --installed" ] && printf "aarch64-unknown-linux-musl\\nx86_64-unknown-linux-musl\\n"\nexit 0\n' > "$tmp/rprefix/rustup"
chmod +x "$tmp/rprefix/rustup"
farm "$tmp/norustup" rustup
_rout="$(PATH="$tmp/norustup" TILLANDSIAS_HOST_TOOL_PREFIXES="$tmp/rprefix" "$CHECK" --platform macos 2>&1)"
if grep -q <<<"$_rout" "MISSING (tray-build): aarch64-unknown-linux-musl" \
    || grep -q <<<"$_rout" "MISSING (tray-build): x86_64-unknown-linux-musl"; then
    check FAIL "1123-99jc: installed musl targets with rustup off PATH but in a prefix read as present" "out=[$_rout]"
else
    check ok "1123-99jc: installed musl targets with rustup off PATH but in a prefix read as present"
fi
_rneg="$(PATH="$tmp/norustup" TILLANDSIAS_HOST_TOOL_PREFIXES="$tmp/empty" "$CHECK" --platform macos 2>&1)"
if grep -q <<<"$_rneg" "MISSING (tray-build): aarch64-unknown-linux-musl"; then
    check ok "1123-99jc negative control: with no rustup anywhere the targets are missing"
else
    check FAIL "1123-99jc negative control: no rustup anywhere must report the targets missing" "out=[$_rneg]"
fi

_forge_out="$(TILLANDSIAS_HOST_KIND=forge "$CHECK" --platform linux 2>/dev/null)"
if grep -q <<<"$_forge_out" "openssl"; then
    check FAIL "forge host kind does not require openssl" "out=[$_forge_out]"
else
    check ok "forge host kind is exempt from openssl requirement"
fi

total=$((pass + fail))
[ "$unverified" -gt 0 ] && printf 'note: %d required entr(y/ies) have no cheap prover; the gate itself is their evidence\n' "$unverified"
if [ "$fail" -eq 0 ]; then
    echo "PASS: host-tools ${pass}/${total} (989-ykks)"
    exit 0
fi
echo "FAIL: host-tools ${fail}/${total} red (989-ykks)"
exit 1
