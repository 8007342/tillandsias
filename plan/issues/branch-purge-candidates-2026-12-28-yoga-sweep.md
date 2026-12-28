# Branch purge candidates, 2026-12-28: yoga sweep

Companion to `branch-purge-candidates-2026-12-28.md`. The plan lane only adds new
issue files, so the "yoga sweep" section the coordinator asked for is filed here.

Subject: `salvage/yoga/20261228-local-only-sweep` (3d40c4bdf). Its parents are
every local-only branch tip on yoga, both stashes and the oomd-probe spike. The
audit found 37 branch/file pairs absent from trunk. Each piece of work is listed
once below. The other parents are relay merge tips with no content of their own.
Nothing was deleted.

## yoga sweep

| work (branch) | files absent from trunk | outcome |
|---|---|---|
| 1747-we43 (`work/1747-we43`, `salvage/1747-we43-050e9ce6c`) | lib-launch-failures.sh, its litmus test and fixture | LANDING: re-landed onto the startup-context template (2710-q7tg), preflight rc=0, PR #2832 on work/1747-we43. The bug is still on trunk (`cp -a <src>/. <dst>/` in populate_hot_paths). |
| 2400-az2b (`relay/20261126t084634z`, `work/2400-az2b`) | test-litmus-stdlib-holds-large-haystack.lua, implemented fragment | LANDING: mf_holds here-strings re-landed, red on trunk's primitives (2-failed) and green here, preflight rc=0, PR #2833 on work/2400-az2b (fast-forward over the old draft). The check-host-tools.sh half is superseded by 2717-7v6d. |
| 1637-cnxq (`work/1637-cnxq`) | scratch-dir.sh, check-scratch-location-added.lua, scratch-exceptions.txt, gate step, .sh fixture | NOT LANDED: 2103-pxq4 triage already closed #386 as an abandoned October draft. The row is still ready, with prior art at refs/pull/386/head. 38 files on a 2026-10-13 base: re-implementing against current trunk is a row's worth of work, not a salvage. |
| 2094-mzap (`park/2094-mzap-20261201`) | crates/tillandsias-headless/src/pressure.rs | NOT LANDED: the commit says "uncommitted memory-pressure WIP from 2026-11-17, unverified, not for landing". The row is ready. Prior art for its implementer, now on a remote ref. |
| 1880-9wpd (`work/1880-9wpd`) | crates/tillandsias-headless/examples/sk_stub.rs | NOT LANDED: a `wip(1880-9wpd)` stand-in FIDO2 authenticator with a red fixture. The row is ready. Prior art, not a landable change. |
| 1931-lcns (`work/1931-lcns`) | 5 legal cheatsheets (and their image copies), third-party-licence-management issue | NEEDS AN OPERATOR RULING: #780 was renumbered to #781 (1940-lcns), which 2103-pxq4 closed as "obsolete: Oct docs draft with no packet; never landed". 1871 lines of legal guidance is new agent-facing knowledge with no row; landing it needs the operator's OK and a row. |
| 1908-9q4c (`work/1908-9q4c`) | check-glossary-retired-synonyms.sh, its .sh test | SUPERSEDED: 7a51df5e7 (#1711) ported both to Lua, and they are on trunk. |
| 1247-amcu promote (`work/1247-amcu-promote`) | release-website-marker.sh, its .sh test | SUPERSEDED: #993 landed 1247-amcu as 12f43dace, and release-website-marker is Lua on trunk (abd70ebce). |
| enclave CA check (`relay/20261120t151915z`) | scripts/lua/check-enclave-ca-consistency.lua | SUPERSEDED: 4dbf85366 (2660-mw2c) retired the check and every block that read it. |
| 2438-kfgv (`work/2438-kfgv`) | scripts/lua/check-cargo-broad-readers.lua | SUPERSEDED: the row was obsoleted (c49ea1b15); the commit says "obsoleted part 3 kept locally". |
| 2410-g5vq (`work/2410-g5vq`) | implemented fragment | SUPERSEDED: the row is obsoleted; the batch-7 ports landed under 2412-ewmt (0fdd771fb). |
| 2298-ifpm (`work/2298-ifpm`, relays 20261124t110954z/112219z/113802z) | smoke-record row fragment | SUPERSEDED: renumbered and landed as 2300-j4cv (85e24f97e); smoke-record.lua is on trunk. |
| 2150-n8te (`work/2150-n8te`) | shell-to-lua batch 1 row fragment | SUPERSEDED: the three ports are on trunk via e6ba7e1c3 (2387-jz8p). |
| 2316-6kzg (`relay/20261124t190347z`) | implemented fragment | SUPERSEDED: landed as 54b9312d4, and the row is implemented on trunk. |
| stashes (`work/2188-qaaj` WIP, `work/1237-f9dy` build-stamp churn) | none absent (they touch tracked files) | KEPT AS PARENTS of the salvage commit. Not reviewed item by item: 1237's stash is build-stamp churn by its own name, and 2188-qaaj's WIP needs its owner. |
| oomd-probe spike | README only | NOTHING TO LAND: a probe with no code. |

Merge commits to `relay/*` with no file of their own are covered by the rows above.
