#!/bin/bash
# @trace order:2851-kzra, order:1903-djsq, order:1004-8p76, order:2847-6u6c, order:2850-vh4j
#
# credential-keyring-probes.sh — the part of scripts/check-credential-channel.sh that STAYS
# SHELL (coordinator rulings 2026-12-12; bootstrap-shell-allowlist.txt). Sourced by the
# guard from its own directory; it defines functions and runs nothing.
#
#   _ccc_keyring_bounded <secs> <cmd...>  a keyring client, ABANDONED (never killed) past
#                                         <secs> (1903-djsq). No Lua door can leave a
#                                         timed-out child running (2850-vh4j).
#   _ccc_ro_git_args / _ccc_push_probe    the read-only push probe (1004-8p76, 876-exg2,
#                                         886-qmdz). It hands the resolved token to its
#                                         get-only helper as CCC_PROBE_PASS, which the
#                                         runner's child env refuses by name (2847-6u6c).
#
# Moved from the guard (2851-kzra) unchanged except that the probe functions lost one
# indent level (they were nested in credential_channel_verdict); same behaviour. The probe
# uses the guard's _ccc_timeout and is called only inside its credential_channel_verdict
# (test-check-credential-channel.lua arm 13). Nothing else may source this file.

# ORDER 1903-djsq — A KEYRING CLIENT IS BOUNDED BY ABANDONING IT, NEVER BY KILLING IT.
#
# gnome-keyring-daemon aborts in invoke_get_property_in_idle_cb (1265-8qr6)
# when the client that asked a property vanishes before the idle callback
# replies, and D-Bus re-activates it LOCKED. timeout(1) SIGTERMs the client's
# whole process group (gh, or git's `gh auth git-credential` helper) mid-call,
# which is that input. Measured during gates: macuahuitl 2026-10-25 20:36,
# 20:51, 2026-10-26 02:01 PDT; lenovinha 2026-10-26 01:03 PDT.
#
# So the three calls that reach the keyring (gh auth status, gh api user,
# git credential fill) wait at most <secs> and then STOP WAITING: the client is
# left to finish (or to keep blocking on a locked keyring, which is harmless —
# blocking is not a crash) and the guard answers rc 124 exactly as before. Its
# stdout/stderr go to files, so an abandoned client never holds the caller's
# command-substitution pipe open. Needs no timeout(1), so it also bounds on a
# stock Mac.
_ccc_keyring_bounded() {
  local _secs="$1"; shift
  local _d _pid _i=0 _rc=0 _ticks
  _d="$(mktemp -d "${TMPDIR:-/tmp}/ccc-probe.XXXXXX")" || return 127
  "$@" <&0 >"$_d/out" 2>"$_d/err" &
  _pid=$!
  _ticks=$((_secs * 5))
  while kill -0 "$_pid" 2>/dev/null && [ "$_i" -lt "$_ticks" ]; do
    sleep 0.2; _i=$((_i + 1))
  done
  if kill -0 "$_pid" 2>/dev/null; then
    disown "$_pid" 2>/dev/null || true
    echo "[check-credential-channel] '$1' did not answer in ${_secs}s; left running, not killed (1903-djsq)." >&2
    rm -rf "$_d"
    return 124
  fi
  wait "$_pid" 2>/dev/null; _rc=$?
  cat "$_d/out"; cat "$_d/err" >&2
  rm -rf "$_d"
  return "$_rc"
}

# A CHECK MUST NOT BE ABLE TO DESTROY WHAT IT CHECKS (1004-8p76, coordinator
# 2026-09-28). A refused push makes git run `credential reject`, and the store
# helper ERASES the entry: one transient refusal (network, proxy, a hook)
# would delete a GOOD credential and leave the operator to re-seed by hand.
# So every probe runs with the helper chain REPLACED: the credential is
# resolved once, read-only (`git credential fill`, bounded, never prompting),
# and the probe's only helper answers `get` from that answer and drops
# `store` and `erase`. The generic list AND every URL-scoped helper
# (credential.<url>.helper, e.g. gh's) are cleared, since either could erase.
_ccc_ro_git_args() {
  local _url _k _cred
  _ccc_ro=(-c credential.helper=)
  while read -r _k _; do
    [ -n "$_k" ] && _ccc_ro+=(-c "$_k=")
  done < <(git config --get-regexp '^credential\..+\.helper$' 2>/dev/null)
  _ccc_ro+=(-c 'credential.helper=!f() { cat >/dev/null; [ "$1" = get ] || exit 0; [ -n "${CCC_PROBE_PASS:-}" ] || exit 0; printf "username=%s\npassword=%s\n" "${CCC_PROBE_USER:-x-access-token}" "$CCC_PROBE_PASS"; }; f')
  CCC_PROBE_USER=""; CCC_PROBE_PASS=""
  _url="$(git remote get-url origin 2>/dev/null)"
  case "$_url" in
    http://*|https://*)
      _cred="$(printf 'url=%s\n\n' "$_url" | GIT_TERMINAL_PROMPT=0 GCM_INTERACTIVE=never \
               GIT_ASKPASS=/bin/false _ccc_keyring_bounded 20 git credential fill 2>/dev/null)"
      CCC_PROBE_USER="$(printf '%s\n' "$_cred" | sed -n 's/^username=//p' | head -n 1)"
      CCC_PROBE_PASS="$(printf '%s\n' "$_cred" | sed -n 's/^password=//p' | head -n 1)"
      ;;
  esac
  export CCC_PROBE_USER CCC_PROBE_PASS
}
_ccc_push_probe() {
    local _ccc_ro
    _ccc_ro_git_args
    _probe_cmd="${TILLANDSIAS_CRED_PROBE_CMD:-git push --dry-run origin HEAD}"
    # `git …` gets the read-only helper chain spliced in after `git`; a
    # fixture stub (true/false) runs as given.
    set -- $_probe_cmd
    if [ "$1" = git ]; then shift; set -- git "${_ccc_ro[@]}" "$@"; fi
    if GIT_TERMINAL_PROMPT=0 GCM_INTERACTIVE=never GIT_ASKPASS=/bin/false \
       _ccc_timeout 45 "$@" >/dev/null 2>&1; then
      echo ""
      return 0
    fi
    # ORDER 876-exg2. THE PROBE RUNS OUR OWN PRE-PUSH HOOK, AND THAT HOOK
    # REFUSES FOR REASONS THAT HAVE NOTHING TO DO WITH CREDENTIALS.
    #
    # 860-g798 was right to stop trusting `gh auth status` and start proving an
    # authenticated push. What it did not account for is that `git push` — even
    # `--dry-run` — executes the local pre-push chain first, and
    # pre-push-local-gate.sh refuses whenever the worktree has changed since
    # `./build.sh --check` last stamped it. Every one of these leaves the tree
    # in that state, and all of them are NORMAL:
    #
    #   - a fetch/fast-forward, which is what Start-Of-Cycle does immediately
    #     BEFORE running this guard (skill step 2);
    #   - the previous cycle's own Finalization step 9, which commits
    #     plan/mo-full-attestations.d/<host>.md through the hook's plan-only
    #     lane and therefore never refreshes the stamp;
    #   - minting a claim fragment, which the skill mandates before any work.
    #
    # So the guard reported `blocked:gh-cli-only` — "seed the repo-local store"
    # — on a host whose credential was fine, and the skill hard-stops the cycle
    # on any `blocked:*`. Measured on pirria 2026-08-25 on two consecutive
    # cycles (clean tree, HEAD == origin, the stale path being the attestation
    # file the previous cycle was REQUIRED to write), and independently on yoga
    # ten minutes before the first of those. The printed remedy could not have
    # helped in any of these cases.
    #
    # THE FIX IS TO ASK THE QUESTION THIS GUARD IS ACTUALLY ASKING. "Can this
    # credential authenticate to the remote" is answered by a probe with the
    # local hook out of the way; "would this tree pass the gate" is a DIFFERENT
    # question, asked and enforced at Finalization step 4, and it must stay
    # asked there. A guard that conflates them fails the cycle for the wrong
    # reason and names a remedy that does not apply.
    #
    # The retry runs ONLY on the failure path, so the healthy case costs
    # nothing and the true positive 860-g798 caught is untouched: an
    # interactive-helper hang fails BOTH probes and still reaches the verdicts
    # below.
    if [ -z "${TILLANDSIAS_CRED_PROBE_CMD:-}" ]; then
      if GIT_TERMINAL_PROMPT=0 GCM_INTERACTIVE=never GIT_ASKPASS=/bin/false \
         _ccc_timeout 45 git "${_ccc_ro[@]}" push --dry-run --no-verify origin HEAD >/dev/null 2>&1; then
        # The credential authenticated. The refusal was ours.
        echo "  note: the push probe was refused by this checkout's own pre-push" >&2
        echo "  hook, not by the remote — the credential authenticated fine with" >&2
        echo "  the hook out of the way. Usually a gate stamp gone stale behind a" >&2
        echo "  fetch, a claim fragment, or the previous cycle's attestation" >&2
        echo "  commit. This is NOT a credential fault and must not stop the" >&2
        echo "  cycle; the tree is validated at Finalization by:" >&2
        echo "    TILLANDSIAS_SKIP_VERSION_BUMP=1 ./build.sh --check" >&2
        echo "-hook-refused"
        return 0
      fi
    fi
    # The push cannot authenticate non-interactively. Name the interactive
    # helper if one is configured — the failure must be legible the FIRST
    # time, not on the second diagnosis pass (exit criterion 2).
    # ORDER 886-qmdz. THE PROBE ALSO CARRIES THE REF STATE OF THE BRANCH,
    # AND A BEHIND BRANCH IS REJECTED FOR REASONS THAT HAVE NOTHING TO DO
    # WITH CREDENTIALS.
    #
    # 876-exg2 took the local pre-push hook out of the probe, on the
    # principle that this guard asks ONE question — can this credential
    # authenticate a push — and must not fail the cycle for any other.
    # The same conflation survives one layer down: `git push origin HEAD`
    # names a CONCRETE branch, so it is refused as a non-fast-forward
    # whenever the local branch is behind its remote counterpart. That
    # refusal happens AFTER the credential authenticated, and it is the
    # single most normal state a cycle can be in: Start-Of-Cycle runs
    # `git fetch` (skill step 2) and this guard IMMEDIATELY after it,
    # before the fast-forward in step 5. Any host whose siblings pushed
    # since its last cycle enters this arm by construction.
    #
    # Measured on lenovinha 2026-08-25: the guard printed
    # `blocked:gh-cli-only` with a clean tree and a green keyring; the
    # remote had answered `Updates were rejected because the tip of your
    # current branch is behind its remote counterpart` — which only a
    # remote that had ALREADY authenticated us could say. Fast-forwarding
    # and re-running the same guard returned `ok:gh-keyring-push-verified`
    # with nothing about the credential having changed. The 876-exg2
    # retry does not rescue this: `--no-verify` removes the hook, not the
    # non-fast-forward, so both probes fail and the cycle hard-stops on a
    # `blocked:*` whose printed remedy (seed the repo-local store) is
    # inert.
    #
    # THE FIX IS TO TAKE THE REF STATE OUT OF THE QUESTION. Probe a
    # unique ref under refs/tillandsias/cred-probe/ that cannot already
    # exist: a CREATE is always fast-forwardable, so the only thing left
    # that can fail it is authentication — exactly what this guard is for.
    # `--dry-run` means the ref is never created; verified on lenovinha
    # that `git ls-remote origin refs/tillandsias/cred-probe/*` stays
    # empty after the probe returns 0.
    #
    # Like 876-exg2 this runs ONLY on the failure path, so the healthy
    # case costs nothing, and it weakens no true positive: a credential
    # that cannot authenticate fails a create exactly as it fails an
    # update.
    if [ -z "${TILLANDSIAS_CRED_PROBE_CMD:-}" ]; then
      _cred_probe_ref="refs/tillandsias/cred-probe/$(hostname -s 2>/dev/null | tr "A-Z" "a-z" || echo host)-$$"
      if GIT_TERMINAL_PROMPT=0 GCM_INTERACTIVE=never GIT_ASKPASS=/bin/false \
         _ccc_timeout 45 git "${_ccc_ro[@]}" push --dry-run --no-verify origin "HEAD:$_cred_probe_ref" >/dev/null 2>&1; then
        # The credential authenticated. The refusal was this branch's ref state.
        echo "  note: the push probe was refused by the REMOTE's ref state, not by" >&2
        echo "  the credential — a create to a fresh ref authenticated fine. Usually" >&2
        echo "  this branch is behind origin because Start-Of-Cycle fetched before" >&2
        echo "  fast-forwarding it (skill step 2 runs before step 5). This is NOT a" >&2
        echo "  credential fault and must not stop the cycle; update the branch with:" >&2
        echo "    git merge --ff-only origin/\$(git symbolic-ref --short HEAD)" >&2
        echo "-refstate-refused"
        return 0
      fi
    fi
  # END-OF-PROBE-RETRIES (the fixture's mutation controls cut to this line)
  unset CCC_PROBE_USER CCC_PROBE_PASS
  return 1
}
