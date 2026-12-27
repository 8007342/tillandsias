# Tasks — forge-harness-crash-survival

- [ ] 1. Classify the session wrapper's exit status (signal or core dump versus a normal exit) and hand it to the entrypoint.
- [ ] 2. Crash salvage: bundle the unpushed refs and diff the dirty trees under /home/forge/src into <project cache>/crash-salvage before the container exits. Test with a fixture harness that kills itself with SIGSEGV, plus a negative control on a clean exit.
- [ ] 3. Curated tray message for a harness crash, sent once. Its wording needs the operator's OK.
- [ ] 4. Final-harvest fallback that compares the stored copy with the watcher's last digest.
- [ ] 5. Litmus binding: a pre-fix run that loses the commit, and a post-fix run that keeps it.
