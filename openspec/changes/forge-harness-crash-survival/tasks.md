# Tasks — forge-harness-crash-survival

- [x] 1. Classify the session wrapper's exit status (signal or core dump versus a normal exit) and hand it to the entrypoint.
- [x] 2. Crash salvage: bundle the unpushed refs and diff the dirty trees under /home/forge/src into <project cache>/crash-salvage before the container exits. Test with a fixture harness that kills itself with SIGSEGV, plus a negative control on a clean exit.
  Done in 3104-qrz4: images/default/lib-crash-salvage.sh, called at the end of codex-oauth-session.sh; fixture scripts/lua/test-crash-salvage.lua (litmus:crash-salvage). The classification (normal, shutdown:HUP/INT/TERM, crash:<sig>) goes to the lifecycle log as harness-exit:<class>:rc=<rc>; the bundle holds only commits no remote has, so it restores into a clone of the upstream.
- [ ] 3. Curated tray message for a harness crash, sent once. Its wording needs the operator's OK.
- [ ] 4. Final-harvest fallback that compares the stored copy with the watcher's last digest.
- [ ] 5. Litmus binding: a pre-fix run that loses the commit, and a post-fix run that keeps it.
