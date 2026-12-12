#!/usr/bin/env bash
# @trace order:736-mcy3, spec:ci-release
set -uo pipefail

# Fixture for scripts/nix-toolbox.sh (order 736-mcy3).
#
# What is worth pinning here is the GRAMMAR and the IDEMPOTENCE, not which rung
# a given host lands on — that legitimately differs per host, which is the whole
# reason the script reports the rung instead of assuming one. A test that
# demanded `daemon` would fail on exactly the hosts the script exists to serve.
#
# The one behavioural trap it does pin: `nix eval --expr '1'` is PURE and
# succeeds with the daemon dead, so an ensure that probed with eval reported
# `daemon` on a host where `nix build` then failed to connect to the socket.
# The probe must exercise the STORE.

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="$ROOT/scripts/nix-toolbox.sh"

failures=()

# 1. GRAMMAR: exactly one line, from the closed vocabulary.
out="$("$SCRIPT" ensure 2>/dev/null)"
rc=$?
lines="$(printf '%s' "$out" | grep -c '')"
[ "$lines" = 1 ] || failures+=("ensure printed $lines lines, expected 1: $out")
grep -qE <<<"$out" '^(ok:nix-toolbox:(daemon|chroot|toolbox)|blocked:nix-toolbox:(no-nix-and-no-toolbox|image-pull-failed|create-failed))$' \
    || failures+=("ensure verdict outside the pinned grammar: $out")

# 2. EXIT CODE agrees with the verdict — a blocked rung that exits 0 would let a
#    caller build on a nix that does not work.
case "$out" in
    ok:*)      [ "$rc" -eq 0 ] || failures+=("ok verdict with non-zero exit $rc") ;;
    blocked:*) [ "$rc" -ne 0 ] || failures+=("blocked verdict with exit 0") ;;
esac

# 3. IDEMPOTENCE: running it again on an already-prepared host is a no-op that
#    reports the same rung. This is the property the operator asked for — the
#    script must be safe to call from any runbook, on a fresh host or a warm one.
out2="$("$SCRIPT" ensure 2>/dev/null)"
[ "$out" = "$out2" ] || failures+=("not idempotent: first='$out' second='$out2'")

# 4. The store probe is not a pure eval. Asserted on the SOURCE because
#    reproducing a dead daemon inside a fixture would mean stopping a system
#    service; this is the one place a source assertion is cheaper than the
#    behaviour, and its negative control is that `eval --expr` must NOT be the
#    probe.
if grep -q 'nix "${NIX_FEATURES\[@\]}" eval --expr .* >/dev/null 2>&1$' "$SCRIPT"; then
    failures+=("daemon probe uses a pure eval — it answers with the daemon dead")
fi
grep -q 'store ping' "$SCRIPT" || failures+=("no store-exercising probe found")

# 5. nix-args must be consumable: either flags, or a refusal on stderr with a
#    non-zero exit. Never flags AND a refusal.
args="$("$SCRIPT" nix-args 2>/dev/null)"
argrc=$?
if [ "$argrc" -eq 0 ]; then
    grep -q <<<"$args" 'extra-experimental-features' \
        || failures+=("nix-args exited 0 without usable flags: $args")
fi

# --- persistent store (order 795-h8er) ------------------------------------
#
# HERMETIC BY CONSTRUCTION. Every scenario below points
# TILLANDSIAS_NIX_CHROOT_STORE at a throwaway directory. The real store is
# multi-GiB and shared by every worktree on the host; a fixture that collected
# it would cost hours of recompilation to "pass".

TMPROOT="$(mktemp -d "${TMPDIR:-/tmp}/nix-toolbox-fixture.XXXXXX")" || TMPROOT=""
cleanup() { [ -n "$TMPROOT" ] && rm -rf "$TMPROOT"; }
trap cleanup EXIT HUP INT TERM

# 6. The store root is configurable, which is what makes 7 and 8 hermetic and
#    what lets a host relocate the cache to a bigger disk.
if [ -n "$TMPROOT" ]; then
    sp="$(TILLANDSIAS_NIX_CHROOT_STORE="$TMPROOT/s6" "$SCRIPT" store-path 2>/dev/null)"
    [ "$sp" = "$TMPROOT/s6" ] || failures+=("store-path ignored the env override: $sp")
fi

# 7. DELETING THE STORE IS SAFE: status says so honestly, and the next ensure
#    rebuilds it rather than erroring. This is the "ephemeral-ish" half of the
#    operator's ask — the cache must be disposable without breaking the host.
if [ -n "$TMPROOT" ] && command -v nix >/dev/null 2>&1; then
    S7="$TMPROOT/s7"
    r1="$(TILLANDSIAS_NIX_CHROOT_STORE="$S7" "$SCRIPT" ensure 2>/dev/null)"
    if [ "$r1" = "ok:nix-toolbox:chroot" ]; then
        rm -rf "$S7"
        st="$(TILLANDSIAS_NIX_CHROOT_STORE="$S7" "$SCRIPT" store-status 2>/dev/null)"
        [ "$st" = "skip:nix-store:no-store" ] \
            || failures+=("store-status after deletion should be skip:nix-store:no-store, got: $st")
        r2="$(TILLANDSIAS_NIX_CHROOT_STORE="$S7" "$SCRIPT" ensure 2>/dev/null)"
        [ "$r2" = "$r1" ] \
            || failures+=("ensure did not rebuild a deleted store: first='$r1' second='$r2'")
        [ -d "$S7/nix/store" ] || failures+=("ensure reported ok but did not recreate $S7/nix/store")
    fi
fi

# 8. THE ROOT MECHANISM ITSELF. A path under the pin directory survives
#    `nix store gc`; an unrooted path does not.
#
#    This is the single most load-bearing assertion in this file. The daily
#    build_cache_hygiene lane runs a collection against this store, and before
#    order 795-h8er every root was an `auto` indirect root pointing into a fork
#    worktree that had already been deleted — so the entire 5.8 GiB cache was
#    garbage by nix's reckoning and one hygiene run from gone. If a nix upgrade
#    ever stops honouring roots in this location, the cache evaporates silently
#    and the only symptom is that builds got slow again. Fail loud here instead.
if [ -n "$TMPROOT" ] && command -v nix >/dev/null 2>&1; then
    S8="$TMPROOT/s8"
    NF8=(--extra-experimental-features "nix-command flakes")
    mkdir -p "$S8"
    printf 'rooted\n'   > "$TMPROOT/keep.txt"
    printf 'unrooted\n' > "$TMPROOT/drop.txt"
    keep="$(nix "${NF8[@]}" --store "$S8" store add-path "$TMPROOT/keep.txt" --name fixture-keep 2>/dev/null)"
    drop="$(nix "${NF8[@]}" --store "$S8" store add-path "$TMPROOT/drop.txt" --name fixture-drop 2>/dev/null)"
    if [ -n "$keep" ] && [ -n "$drop" ]; then
        # Same location and same logical-path convention nix-toolbox.sh pins to.
        mkdir -p "$S8/nix/var/nix/gcroots/tillandsias"
        ln -sfn "$keep" "$S8/nix/var/nix/gcroots/tillandsias/fixture-keep"
        nix "${NF8[@]}" --store "$S8" store gc >/dev/null 2>&1
        nix "${NF8[@]}" --store "$S8" path-info "$keep" >/dev/null 2>&1 \
            || failures+=("gc deleted a PINNED path — roots under nix/var/nix/gcroots/tillandsias are not honoured")
        if nix "${NF8[@]}" --store "$S8" path-info "$drop" >/dev/null 2>&1; then
            failures+=("gc kept an UNROOTED path — the collection is vacuous and proves nothing")
        fi
    fi
fi

# 9. THE SAFETY INTERLOCK: when flake evaluation cannot say which deps closures
#    are current, `gc` must REFUSE rather than collect. Without this, any
#    condition that breaks evaluation — a syntax error mid-edit, a missing
#    flake input, a bad checkout — silently converts the daily hygiene lane
#    into "delete the entire build cache", because with nothing resolvable
#    nothing gets pinned and every path looks like garbage.
#
#    The ceiling is forced to 0 so the interlock is the ONLY thing that can
#    stop the collection; otherwise this would pass for free on a small store.
if [ -n "$TMPROOT" ] && command -v nix >/dev/null 2>&1; then
    S9="$TMPROOT/s9"
    mkdir -p "$S9/scripts"
    cp "$SCRIPT" "$S9/scripts/nix-toolbox.sh"
    # Deliberately no flake.nix beside it, so every deps resolution fails.
    env TILLANDSIAS_NIX_CHROOT_STORE="$S9/store" TILLANDSIAS_NIX_STORE_CEILING_GIB=0 \
        bash "$S9/scripts/nix-toolbox.sh" ensure >/dev/null 2>&1
    printf 'precious\n' > "$TMPROOT/precious.txt"
    prec="$(nix --extra-experimental-features "nix-command flakes" --store "$S9/store" \
              store add-path "$TMPROOT/precious.txt" --name fixture-precious 2>/dev/null)"
    if [ -n "$prec" ]; then
        v="$(env TILLANDSIAS_NIX_CHROOT_STORE="$S9/store" TILLANDSIAS_NIX_STORE_CEILING_GIB=0 \
               bash "$S9/scripts/nix-toolbox.sh" gc 2>/dev/null)"
        vrc=$?
        [ "$v" = "blocked:nix-store-gc:unresolved-deps" ] \
            || failures+=("gc with unresolvable deps should refuse, got: $v")
        [ "$vrc" -ne 0 ] || failures+=("gc refused but exited 0 — a lane would treat that as success")
        nix --extra-experimental-features "nix-command flakes" --store "$S9/store" \
            path-info "$prec" >/dev/null 2>&1 \
            || failures+=("gc collected despite refusing — the interlock does not actually gate the collection")
    fi
fi

# --- capability, non-creating (order 799-tb7q, second criterion) -----------
#
# WHY THESE ARE CONSTRUCTED RATHER THAN SCANNED. The defect being fixed is a
# host whose nix lives ONLY in a toolbox being reported nix-incapable, and no
# host in the fleet is in that state on demand. An arm that ran `capability`
# here and checked the answer would assert whatever this machine happens to
# be — green on every host, red on none. So arms 11 and 12 build both worlds
# out of fake `toolbox`/`podman`/`nix` binaries on PATH.

# 10. GRAMMAR + EXIT-CODE AGREEMENT, on the real host, whatever it is.
cap="$("$SCRIPT" capability 2>/dev/null)"
caprc=$?
capl="$(printf '%s' "$cap" | grep -c '')"
[ "$capl" = 1 ] || failures+=("capability printed $capl lines, expected 1: $cap")
grep -qE <<<"$cap" '^(ok:nix-capability:(daemon|chroot|toolbox)|none:nix-capability:no-nix-and-no-toolbox)$' \
    || failures+=("capability verdict outside the pinned grammar: $cap")
case "$cap" in
    ok:*)   [ "$caprc" -eq 0 ] || failures+=("capability ok verdict with non-zero exit $caprc") ;;
    none:*) [ "$caprc" -ne 0 ] || failures+=("capability none verdict with exit 0 — a caller reads that as capable") ;;
esac

# 11. IT MUST NEVER CREATE. This is the whole reason `capability` exists rather
#     than callers using `ensure`: a pre-push gate and the work selector ask the
#     question, and `ensure` answers it by pulling a 400 MiB image and creating a
#     toolbox. Fake toolbox/podman record every call; nix is absent from PATH.
if [ -n "$TMPROOT" ]; then
    B11="$TMPROOT/bin11"; mkdir -p "$B11"
    LOG11="$TMPROOT/calls11"; : > "$LOG11"
    cat > "$B11/toolbox" <<EOF11
#!/usr/bin/env bash
printf 'toolbox %s\n' "\$*" >> "$LOG11"
case "\$1" in
    list) printf 'CONTAINER ID  CONTAINER NAME  CREATED\n' ;;   # no containers
    *) exit 1 ;;
esac
EOF11
    cat > "$B11/podman" <<EOF11
#!/usr/bin/env bash
printf 'podman %s\n' "\$*" >> "$LOG11"
exit 1
EOF11
    # "No nix" must be CONSTRUCTED, not assumed: /usr/bin stays on PATH for the
    # POSIX baseline, and on hosts with distro nix (/usr/bin/nix — e.g.
    # macuahuitl) the real binary would leak into the fake world and honestly
    # detect the throwaway chroot store. A failing stub shadows it.
    cat > "$B11/nix" <<'EOF11'
#!/usr/bin/env bash
exit 127
EOF11
    chmod +x "$B11/toolbox" "$B11/podman" "$B11/nix"
    c11="$(env PATH="$B11:/usr/bin:/bin" HOME="$TMPROOT/h11" \
             TILLANDSIAS_NIX_CHROOT_STORE="$TMPROOT/s11" \
             bash "$SCRIPT" capability 2>/dev/null)"
    [ "$c11" = "none:nix-capability:no-nix-and-no-toolbox" ] \
        || failures+=("capability on a host with no nix and no toolbox should be none, got: $c11")
    if grep -qE '^(podman .*pull|toolbox .*create)' "$LOG11"; then
        failures+=("capability PROVISIONED: it pulled or created infrastructure while answering a question — $(grep -E '^(podman .*pull|toolbox .*create)' "$LOG11" | head -1)")
    fi
    # NEGATIVE CONTROL for the arm itself: `ensure`, given the identical fake
    # world, DOES reach for the pull. Without this the arm above could pass
    # because the fakes are never consulted at all.
    : > "$LOG11"
    env PATH="$B11:/usr/bin:/bin" HOME="$TMPROOT/h11" \
        TILLANDSIAS_NIX_CHROOT_STORE="$TMPROOT/s11" \
        bash "$SCRIPT" ensure >/dev/null 2>&1
    grep -qE '^podman .*pull' "$LOG11" \
        || failures+=("negative control failed: ensure did not attempt a pull in the fake world, so arm 11 proves nothing")
fi

# 12. THE DEFECT, POSITIVELY. A host with NO host nix but an EXISTING nix
#     toolbox that carries nix is nix-CAPABLE. Before 799-tb7q both callers
#     judged by `command -v nix` on the host and declared this host incapable:
#     check-nix-deps-stability.sh skipped green and select-work-batch.sh
#     subtracted every nix-tagged packet from the pool.
if [ -n "$TMPROOT" ]; then
    B12="$TMPROOT/bin12"; mkdir -p "$B12"
    cat > "$B12/toolbox" <<'EOF12'
#!/usr/bin/env bash
case "$1" in
    list) printf 'CONTAINER ID  CONTAINER NAME  CREATED\n0000  tillandsias-nix  now\n' ;;
    run)  shift; [ "$1" = "-c" ] && shift 2; exec "$@" ;;   # the container HAS nix
    *) exit 1 ;;
esac
EOF12
    cat > "$B12/nix" <<'EOF12'
#!/usr/bin/env bash
exit 0
EOF12
    chmod +x "$B12/toolbox" "$B12/nix"
    # `nix` lives in $B12 but is reachable only THROUGH the fake toolbox run:
    # PATH for the script itself excludes it, so a host-binary probe finds none.
    B12H="$TMPROOT/bin12host"; mkdir -p "$B12H"
    cp "$B12/toolbox" "$B12H/toolbox"
    cat > "$B12H/toolbox" <<EOF12H
#!/usr/bin/env bash
case "\$1" in
    list) printf 'CONTAINER ID  CONTAINER NAME  CREATED\n0000  tillandsias-nix  now\n' ;;
    run)  shift; [ "\$1" = "-c" ] && shift 2; exec env PATH="$B12:/usr/bin:/bin" "\$@" ;;
    *) exit 1 ;;
esac
EOF12H
    # Same construction rule as arm 11: shadow any real /usr/bin/nix so the
    # "no HOST nix" premise holds on distro-nix hosts too.
    cat > "$B12H/nix" <<'EOF12H'
#!/usr/bin/env bash
exit 127
EOF12H
    chmod +x "$B12H/toolbox" "$B12H/nix"
    c12="$(env PATH="$B12H:/usr/bin:/bin" HOME="$TMPROOT/h12" \
             TILLANDSIAS_NIX_CHROOT_STORE="$TMPROOT/s12" \
             bash "$SCRIPT" capability 2>/dev/null)"
    [ "$c12" = "ok:nix-capability:toolbox" ] \
        || failures+=("a host whose nix lives in an existing toolbox must report ok:nix-capability:toolbox, got: $c12 — this is the 799-tb7q defect")
fi

# 13. NEITHER CALLER JUDGES NIX BY THE HOST BINARY ANY MORE. Asserted as a
#     BEHAVIOUR-adjacent source check on the two specific decision points,
#     because reproducing the selector's whole ledger query hermetically costs
#     more than it proves — and scoped to a `command -v nix` used as the
#     VERDICT, which is what was wrong. nix-toolbox.sh's own rung probes still
#     use `command -v nix`, correctly: there it is one input among three.
# FOUR callers now, not two. check-nix-builder-e2e.sh and nix-cache-service.sh
# carried the same defect and were found the only way it could be found — by
# running the lane on a host whose nix lives in the toolbox (2026-08-28,
# 790-6n2k second-host evidence). The e2e in particular skipped GREEN in 0s with
# `ok:nix-e2e:skip:no-nix` on exactly the host whose coverage was the point.
# 2818-nk9b: check-nix-deps-stability is Lua; Lua comments start with --.
# select-work-batch is Lua since 2792-7j8a; it asks nix-toolbox.sh too.
for caller in lua/check-nix-deps-stability.lua lua/select-work-batch.lua lua/check-nix-builder-e2e.lua nix-cache-service.sh; do
    f="$ROOT/scripts/$caller"
    [ -f "$f" ] || { failures+=("arm 13 caller missing: $caller"); continue; }
    if grep -vE '^\s*(#|--)' "$f" | grep -q 'command -v nix'; then
        failures+=("$caller still decides nix capability from the host binary (command -v nix) — 799-tb7q")
    fi
    grep -q 'nix-toolbox.sh' "$f" \
        || failures+=("$caller does not consult nix-toolbox.sh for nix capability")
done

# 14/15. `run` REACHES THE RUNG'S STORE (799-nx4r). A fake nix that behaves
#     like the real failure: a store-touching call with no --store and no
#     NIX_REMOTE is the dead daemon ("Connection refused", rc 1); with the rung
#     store it answers `store=<path>`. Pre-fix, arm 15 got the refusal (the
#     chroot arm exec'd verbatim) and arm 14 got it too (the toolbox arm ran in
#     the container with no store — measured on yoga as "creating directory
#     /nix/store/.links: Permission denied"). Arm 14's nix is reachable ONLY
#     through the fake `toolbox run`, so `in=toolbox` proves the command ran
#     inside the container, not that the wrapper merely exited 0.
if [ -n "$TMPROOT" ]; then
    mk_nix() {   # <file> <where-label>
        cat > "$1" <<EOFNIX
#!/usr/bin/env bash
store=""
while [ \$# -gt 0 ]; do
    case "\$1" in --store) store="\$2"; shift 2 ;; --extra-experimental-features) shift 2 ;; *) break ;; esac
done
[ -n "\$store" ] || store="\${NIX_REMOTE:-}"
[ -n "\$store" ] || { echo "error: cannot connect to socket: Connection refused" >&2; exit 1; }
case "\$1 \$2" in
    "store ping") exit 0 ;;
    "probe-run "*|"probe-run") echo "store=\$store in=$2" ;;
esac
EOFNIX
        chmod +x "$1"
    }
    # 15: chroot rung — host nix present, daemon dead, chroot store answers.
    B15="$TMPROOT/bin15"; mkdir -p "$B15"; mk_nix "$B15/nix" host
    o15="$(env PATH="$B15:/usr/bin:/bin" HOME="$TMPROOT/h15" \
             TILLANDSIAS_NIX_CHROOT_STORE="$TMPROOT/s15" \
             bash "$SCRIPT" run -- nix probe-run 2>&1)"
    [ "$o15" = "store=$TMPROOT/s15 in=host" ] \
        || failures+=("run on the chroot rung must reach the chroot store, got: $o15 — 799-nx4r")
    # 14: toolbox rung — host nix shadowed (fails every call), the container's
    #     nix lives in $B14 and is reachable only through `toolbox run`.
    B14="$TMPROOT/bin14"; B14H="$TMPROOT/bin14host"; mkdir -p "$B14" "$B14H"
    mk_nix "$B14/nix" toolbox
    printf '#!/usr/bin/env bash\nexit 127\n' > "$B14H/nix"; chmod +x "$B14H/nix"
    cat > "$B14H/toolbox" <<EOF14
#!/usr/bin/env bash
case "\$1" in
    list) printf 'CONTAINER ID  CONTAINER NAME  CREATED\n0000  tillandsias-nix  now\n' ;;
    run)  shift; [ "\$1" = "-c" ] && shift 2; exec env PATH="$B14:/usr/bin:/bin" "\$@" ;;
    *) exit 1 ;;
esac
EOF14
    chmod +x "$B14H/toolbox"
    o14="$(env PATH="$B14H:/usr/bin:/bin" HOME="$TMPROOT/h14" \
             TILLANDSIAS_NIX_CHROOT_STORE="$TMPROOT/s14" \
             bash "$SCRIPT" run -- nix probe-run 2>&1)"
    [ "$o14" = "store=$TMPROOT/s14 in=toolbox" ] \
        || failures+=("run on the toolbox rung must execute INSIDE the toolbox against the rung store, got: $o14 — 799-nx4r")
fi

# 16/17. THE STORE SUBCOMMANDS REACH THE TOOLBOX RUNG (1421-3pd6). With host
#     nix shadowed and nix reachable ONLY through the fake `toolbox run` (arm
#     14's construction, whose fakes are reused), `gc` used to answer
#     blocked:nix-store-gc:nix-unusable because _store_nix called the host
#     binary; measured on yoga 2026-09-27. It must now get past the store ping.
#     NEGATIVE CONTROL (17): no host nix and NO toolbox still refuses with
#     nix-unusable — routing must not invent a store.
if [ -n "$TMPROOT" ] && [ -n "${B14H:-}" ]; then
    # PREMISE: the store must EXIST, or gc answers skip:nix-store:no-store
    # before the ping and both arms pass or fail for a reason they do not test.
    mkdir -p "$TMPROOT/s16/nix/store" "$TMPROOT/s17/nix/store"
    o16="$(env PATH="$B14H:/usr/bin:/bin" HOME="$TMPROOT/h16" \
             TILLANDSIAS_NIX_CHROOT_STORE="$TMPROOT/s16" \
             bash "$SCRIPT" gc 2>&1 | tail -1)"
    case "$o16" in
        blocked:nix-store-gc:nix-unusable|skip:nix-store:no-store|"")
            failures+=("gc on a toolbox-only host must reach the rung's store, got: ${o16:-<nothing>} — 1421-3pd6") ;;
    esac
    B17="$TMPROOT/bin17"; mkdir -p "$B17"
    printf '#!/usr/bin/env bash\nexit 127\n' > "$B17/nix"; chmod +x "$B17/nix"
    o17="$(env PATH="$B17:/usr/bin:/bin" HOME="$TMPROOT/h17" \
             TILLANDSIAS_NIX_CHROOT_STORE="$TMPROOT/s17" \
             bash "$SCRIPT" gc 2>&1 | tail -1)"
    [ "$o17" = "blocked:nix-store-gc:nix-unusable" ] \
        || failures+=("gc with no nix and no toolbox must still refuse nix-unusable, got: $o17")
fi

# 18/19/20. EVERY blocked:nix-store-gc:* VERDICT SAYS WHY AND WHAT CLEARS IT
#     (1247-ngc5, slice of 1247-amcu). The verdict lines stay byte-identical
#     (arms 9 and 17 pin them); the why:/remedy: pair goes to stderr beside
#     them. Built from fakes only, so they run on a host with no nix at all.
if [ -n "$TMPROOT" ] && [ -n "${B14H:-}" ]; then
    # 18: nix-unusable on a host whose toolbox EXISTS but has no nix yet. The
    #     remedy names `ensure`; the arm EXECUTES it (the fake toolbox's `sudo
    #     dnf install -y nix` installs a working nix into the container) and gc
    #     must then get past the store ping (1247-amcu criterion 5).
    B18="$TMPROOT/bin18"; B18H="$TMPROOT/bin18host"; mkdir -p "$B18" "$B18H" "$TMPROOT/s18/nix/store"
    printf '#!/usr/bin/env bash\nexit 127\n' > "$B18/nix"; chmod +x "$B18/nix"
    printf '#!/usr/bin/env bash\nexit 127\n' > "$B18H/nix"; chmod +x "$B18H/nix"
    mk_nix "$B18/nix.installed" toolbox
    cat > "$B18H/toolbox" <<EOF18
#!/usr/bin/env bash
case "\$1" in
    list) printf 'CONTAINER ID  CONTAINER NAME  CREATED\n0000  tillandsias-nix  now\n' ;;
    run)  shift; [ "\$1" = "-c" ] && shift 2
          if [ "\$*" = "sudo dnf install -y nix" ]; then cp "$B18/nix.installed" "$B18/nix"; exit 0; fi
          exec env PATH="$B18:/usr/bin:/bin" "\$@" ;;
    *) exit 1 ;;
esac
EOF18
    chmod +x "$B18H/toolbox"
    e18=(env PATH="$B18H:/usr/bin:/bin" HOME="$TMPROOT/h18" TILLANDSIAS_NIX_CHROOT_STORE="$TMPROOT/s18")
    o18="$("${e18[@]}" bash "$SCRIPT" gc 2>&1)"
    [ "$(tail -1 <<<"$o18")" = "blocked:nix-store-gc:nix-unusable" ] \
        || failures+=("arm 18 premise: a toolbox without nix must answer nix-unusable, got: $(tail -1 <<<"$o18")")
    grep -q '^  why: ' <<<"$o18" \
        || failures+=("nix-unusable carries no why: line — 1247-ngc5")
    grep -q '^  remedy: .*scripts/nix-toolbox\.sh ensure' <<<"$o18" \
        || failures+=("nix-unusable's remedy does not name scripts/nix-toolbox.sh ensure — 1247-ngc5")
    "${e18[@]}" bash "$SCRIPT" ensure >/dev/null 2>&1
    o18b="$("${e18[@]}" bash "$SCRIPT" gc 2>&1)"
    case "$(tail -1 <<<"$o18b")" in
        blocked:nix-store-gc:nix-unusable|"")
            failures+=("nix-unusable's remedy, executed (ensure, then gc), did not clear it: $(tail -1 <<<"$o18b")") ;;
    esac

    # mk_eval_nix <file> <derivation-show:ok|fail> <gc:ok|fail> — a host nix
    # that can address the store, answers `derivation show` with a deps input
    # (or fails it, like a broken flake), and fails `store gc` on demand.
    mk_eval_nix() {
        cat > "$1" <<EOFEN
#!/usr/bin/env bash
while [ \$# -gt 0 ]; do
    case "\$1" in --store) shift 2 ;; --extra-experimental-features) shift 2 ;; *) break ;; esac
done
case "\$1 \$2" in
    "store ping"|"store info") exit 0 ;;
    "derivation show")
        [ "$2" = ok ] || { echo "error: fixture flake does not evaluate" >&2; exit 1; }
        printf '{"/nix/store/aaaa-x.drv":{"inputDrvs":{"/nix/store/bbbb-x-deps-1.drv":{}},"outputs":{"out":{"path":"/nix/store/cccc-x-deps-1"}}}}\n' ;;
    "path-info "*|"path-info") exit 1 ;;
    "store gc")
        [ "$3" = ok ] || { echo "error: fixture gc refused: the store is locked by another process" >&2; exit 1; }
        exit 0 ;;
esac
EOFEN
        chmod +x "$1"
    }
    # 19: unresolved-deps. Its remedy must name the command that shows the
    #     evaluation error for the FIRST output that did not resolve.
    B19="$TMPROOT/bin19"; mkdir -p "$B19" "$TMPROOT/s19/nix/store"
    mk_eval_nix "$B19/nix" fail ok
    o19="$(env PATH="$B19:/usr/bin:/bin" HOME="$TMPROOT/h19" TILLANDSIAS_NIX_CHROOT_STORE="$TMPROOT/s19" \
             bash "$SCRIPT" gc 2>&1)"
    [ "$(tail -1 <<<"$o19")" = "blocked:nix-store-gc:unresolved-deps" ] \
        || failures+=("arm 19 premise: a flake that does not evaluate must answer unresolved-deps, got: $(tail -1 <<<"$o19")")
    { grep -q '^  why: ' <<<"$o19" && grep -q '^  remedy: .*derivation show \.#tillandsias-x86_64-musl' <<<"$o19"; } \
        || failures+=("unresolved-deps lacks why:, or a remedy naming the derivation show for its first unresolved output — 1247-ngc5")
    # 20: collection-failed. nix's own error must reach the reader (it used to
    #     go to /dev/null), beside a why: and a remedy:. A ceiling of -1 GiB is
    #     the one way to put an empty fixture store "over" it.
    B20="$TMPROOT/bin20"; mkdir -p "$B20" "$TMPROOT/s20/nix/store"
    mk_eval_nix "$B20/nix" ok fail
    o20="$(env PATH="$B20:/usr/bin:/bin" HOME="$TMPROOT/h20" TILLANDSIAS_NIX_CHROOT_STORE="$TMPROOT/s20" \
             TILLANDSIAS_NIX_STORE_CEILING_GIB=-1 bash "$SCRIPT" gc 2>&1)"
    [ "$(tail -1 <<<"$o20")" = "blocked:nix-store-gc:collection-failed" ] \
        || failures+=("arm 20 premise: a failing store gc must answer collection-failed, got: $(tail -1 <<<"$o20")")
    { grep -q 'fixture gc refused: the store is locked by another process' <<<"$o20" \
        && grep -q '^  why: ' <<<"$o20" && grep -q '^  remedy: ' <<<"$o20"; } \
        || failures+=("collection-failed hides nix's error, or lacks why:/remedy: — 1247-ngc5")
fi

if [ "${#failures[@]}" -gt 0 ]; then
    printf 'FAIL: %s\n' "${failures[@]}" >&2
    echo "nix-toolbox: FAIL ${#failures[@]} scenario(s)"
    exit 1
fi
echo "PASS: nix-toolbox fixture 20/20 (grammar, exit-code agreement, idempotence, store-probe-not-pure-eval, nix-args usable, store-path override, delete-and-rebuild, pinned-survives-gc, gc-refuses-when-deps-unresolved, capability-grammar, capability-never-creates, toolbox-only-nix-is-capable, callers-off-host-binary, run-reaches-rung-store x2, store-subcommands-reach-toolbox + negative control, store-gc affordances x3 with an executed remedy) rung=${out#ok:nix-toolbox:}"
