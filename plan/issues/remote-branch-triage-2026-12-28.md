# Remote branch triage, 2026-12-28

Operator order (2026-12-28): no host holds local-only or unaccounted work, and every remote
branch with commits that linux-next lacks gets an outcome: landed, superseded, or a plan row
with an owner. **Nothing is deleted without the operator's word.**

First slice: 27 branches whose order id or name appears in no linux-next commit message.
The triage was read-only, by content compare, `git cherry` and PR state, run from macuahuitl.
Owners are taken from the host in the ref name or from the PR author. Where the author is
"Tlatoani", the owner is the coordinator's best guess, and the owner should confirm it.

| branch | outcome | evidence | owner |
|---|---|---|---|
| salvage/memo/20261228-blender-wsl-gpu | LIVE | 1 commit unlanded; PR 2827 open; toolchain_exec.rs and blender Containerfile GPU-under-WSL2 change absent | memo |
| salvage/memo/20261228-windows-local-models-context | LIVE | 1 commit, no PR; Windows larger context/Qwen3.6 coder, 14 files, not patch-equivalent | memo |
| salvage/yolanda/2026-11-20-2120-sv7m | UNCLEAR | Merges work/2110-pk4s and 2108-dptd, 8489 behind; 4 unlanded patches; unsure if only duplicates pk4s | - |
| work/3102-blnd | LIVE | PR 2821 open; lane-prepare progress test and flutter-lane fix absent | yoga |
| work/3073-rarb | LIVE | PR 2782 open; local-resource-arbiter openspec change absent; draft until the operator answers its open questions | macuahuitl |
| work/3065-amsg | LIVE | PR 2768 open; forge-directory-and-agent-messaging openspec absent; draft until the operator answers its open questions | macuahuitl |
| work/3001-mpym | LIVE | PR 2706 open; agent_roles_render and host flag absent in linux-next | macuahuitl |
| work/2964-vjgc | LIVE | PR 2594 closed; 1 of 2 patches landed; RRF x authority option and retrieval benchmark remain | macuahuitl |
| work/2529-lgat | LIVE | PR 2585 open; pre-push-landed-gates.lua and gate step absent | macuahuitl |
| work/1919-wpmp | LIVE | PR 2664 open; notify_icon.rs wake-on-work perf change unlanded; plan row status ready | doris |
| work/2916-dftt | SUPERSEDED | Branch test lacks the 2917-tgbj re-measure (46771) that linux-next has (bb6146cf2); no PR | - |
| work/2842-hs72 | LIVE | PR 2399 closed; credential_host_push_lane.lua, tcp_banner slice absent in linux-next; closure unclear | macuahuitl |
| work/2711-dsgn | LIVE | PR 2146 open; 22 openspec design files (router designs, retire-ollama) absent; draft until the operator answers its open questions | macuahuitl |
| work/2685-ncqr | LIVE | PR 2080 open; Lemonade host-config cheatsheet and plan fragment absent | doris |
| work/2682-nwpz | LIVE | Only a plan fragment (WSL2 preflight gap), absent in linux-next; no PR | doris |
| work/2664-6xzh | SUPERSEDED | PR 2039 closed; linux-next has 15fda67e6 (2679-uemx) porting fetch-cheatsheet-source to Lua | - |
| work/2609-kncz-81 | LANDED | git cherry shows its only commit patch-equivalent in linux-next; PR 2034 closed | - |
| work/2402-6c9q | LIVE | PR 1634 open; discipline_hooks.rs Windows-path test fix differs, plan fragment absent | doris |
| work/2390-cvmy | LIVE | PR 1605 open; doris NPU capability row and XDNA2 survey issue absent | doris |
| work/2220-gtri | SUPERSEDED | PR 1331 closed; linux-next has check-groundtruth-regime-invariance.lua (2673-9z7b, 2801-j55b); native-argv fix not checked | - |
| work/2143-p678 | LIVE | PR 1234 open; land-admit.sh and its test absent; plan row in_progress | macuahuitl |
| work/2110-pk4s | LIVE | PR 1160 open; plan status claimed; puck/studio-front save-per-click diffs remain (2 patches) | macbookair |
| work/2110-unst | SUPERSEDED | PR 1186 open but linux-next has env unset via child_env (lua_predicate.rs); lua_proc_unset.rs test absent | - |
| work/2112-ebtv | LIVE | PR 1221 open; 83-row post-promotion checklist and fragment absent | calmecacpilli |
| work/2080-win1 | SUPERSEDED | PR 1189 closed; linux-next 3ec4860fe (2306-3hr6) moved host-lane-refusal to Lua; old .sh gone | - |
| work/triage-scripts-and-caching | LIVE | 3 plan/issues triage docs absent; no PR | macuahuitl |
| work/research-local-context | SUPERSEDED | Single commit is also in work/triage-scripts-and-caching (same patch); keep the other | - |

Counts: landed 1, superseded 6, live 18, unclear 1.

Next:
- LIVE rows: the owner either lands the work through a ready PR, closes it as superseded with
  the evidence, or keeps a plan row with next_action.
  - Docs-only rows (2682, 2112, 2390, 2711, 3065, 3073, triage-scripts) can go in as one docs PR.
  - Closed-PR rows (2964, 2842): first find out why the PR was closed.
- SUPERSEDED and LANDED rows wait for the operator's word on deletion.
- UNCLEAR (salvage/yolanda/2026-11-20-2120-sv7m): compare its 4 patches against work/2110-pk4s.
- Remaining: about 96 more tillandsias branches, plus other repos (demon_attack 40 including
  2 linger-parity WIP snapshots, lean 20, tillandsias.org 4, escriba 1 = work/audit-fluid, live
  and the operator's call, macron.dev 1).
- 2026-12-28 local-only sweep:
  - macuahuitl: 54 refs pushed to salvage/macuahuitl/20261228-*.
  - yoga: salvage/yoga/20261228-local-only-sweep 3d40c4bdf.
  - memo, escriba-forge and the lean art forge: clean.
  - doris: offline, unchecked.

Correction, 2026-12-28 (memo read the commits): 3073-rarb, 3065-amsg, 2711-dsgn and
triage-scripts-and-caching carry the coordinator's own session link, so their owner is
macuahuitl, not memo. One commit in 2711-dsgn (c604708c1) comes from another session that
mentions memo's lane tasks. 3073, 3065 and 2711 are draft openspec PRs. Their next_action is that
the operator answers each design's open questions (3073: design §13; 3065: open questions plus
the agent-facing wording). The three triage-scripts docs land as a docs PR from macuahuitl.
