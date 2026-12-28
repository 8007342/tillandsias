# Branch purge candidates, 2026-12-28

Operator (2026-12-28): audit every unmerged branch, recover what is worth recovering, close the
rest, and mark them as candidates for purging. **Candidates only: nothing is deleted without the
operator's word.**

Audit: read-only, by `git cherry`, a file-by-file compare with linux-next, an order-id and subject
search of trunk history, and PR state. 1255 refs scanned; 217 have commits outside linux-next;
4 skipped (PR updated in the last 3 days). Result: PURGE 114, RECOVER 51, REVIEW 48.
Two PURGE rows moved to REVIEW on a spot check: work/1645-pu4d (#2687) and work/2132-2yjt (#1212),
where trunk mentions the order only in passing. Closed as landed elsewhere: #2243 (2758-8dkc),
#2560 (2918-gnyp).

Purge reasons: merge-only or relay tips (58); every file identical in or deleted from trunk (14);
every subject already on trunk (5); toolbox lock dirt (4); order landed through other commits,
with the branch hunks conflicting with ≥3 later trunk changes (inferred, 29).

RECOVER (51) and REVIEW (48) are listed with evidence in the audit table. Owners are the host in
the ref name, or the plan id's holder for work/* refs. Each owner lands, closes as superseded,
or keeps a plan row.
The biggest RECOVER item is salvage/yoga/20261228-local-only-sweep: 73 commits, with 33 files
absent from trunk (legal cheatsheets, scratch-dir.sh, pressure.rs, glossary and scratch guards).
Keep gh-pages: it has unrelated history and is the APT publishing branch.

## PURGE candidates

| branch | evidence |
|---|---|
| salvage/macbookair/20261228-2865-85zs-stash | unique=1;files=1;DIFF=1;mtconf=1;mtchange=1;commit says superseded on trunk |
| salvage/macbookair/20261228-restored-salvage-forge-tillandsias-20260921-1331-884p-splitter-alt | unique=1;files=1;DELETED_LN=1;mtconf=1;mtchange=1;all files identical or deleted in linux-next |
| salvage/macbookair/20261228-restored-salvage-forge-tillandsias-20260923-pirria-forge-openspec-regen | unique=1;files=78;DIFF=47,SAME=9,ABSENT_NEW=22;mtconf=41;mtchange=63;all unique commit subjects already in lin |
| salvage/macbookair/20261228-restored-salvage-lenovinha-20260918-1252-r72q-bash-hazard-advisory | unique=1;files=6;DIFF=4,DELETED_LN=2;mtconf=3;mtchange=5;all unique commit subjects already in linux-next |
| salvage/macbookair/20261228-restored-salvage-macuahuitl-20260926-centicolon-design | unique=1;files=2;SAME=2;mtconf=0;mtchange=0;all files identical or deleted in linux-next |
| salvage/macbookair/20261228-restored-salvage-macuahuitl-20260929-1475-j9kv-startup-dirt | unique=1;files=3;SAME=1,ABSENT_NEW=2;mtconf=0;mtchange=2;only toolbox *.lock dirt |
| salvage/macbookair/20261228-restored-salvage-macuahuitl-20260929-codex-resume-20260929 | unique=1;files=3;SAME=1,ABSENT_NEW=2;mtconf=0;mtchange=2;only toolbox *.lock dirt |
| salvage/macbookair/20261228-restored-salvage-macuahuitl-20261002-lua-pr-201-gate-blocker | unique=1;files=2;ABSENT_NEW=2;mtconf=0;mtchange=2;only toolbox *.lock dirt |
| salvage/macbookair/20261228-restored-salvage-tlatoanis-macbook-air-20260919-stash-1029-5wvd-discriminant-pin | unique=1;files=4;DELETED_LN=4;mtconf=1;mtchange=5;all files identical or deleted in linux-next |
| salvage/macbookair/20261228-restored-salvage-tlatoanis-macbook-air-20260920-830-xsk2-rust-seccomp-derivation | unique=1;files=4;DIFF=1,SAME=1,DELETED_LN=2;mtconf=1;mtchange=1;all unique commit subjects already in linux-ne |
| salvage/macbookair/20261228-restored-salvage-tlatoanis-macbook-air-20260925-1242-4x53-claim | unique=1;files=1;SAME=1;mtconf=0;mtchange=0;all files identical or deleted in linux-next |
| salvage/macbookair/20261228-restored-salvage-tlatoanis-macbook-air-20261003-darwin-runtime-baseline-and-preflight-finding | unique=1;files=9;SAME=1,ABSENT_NEW=8;mtconf=0;mtchange=8;all unique commit subjects already in linux-next |
| salvage/macbookair/20261228-restored-salvage-tlatoanis-macbook-air-20261008-1258-99k9-fifth-macbookair | unique=1;files=1;SAME=1;mtconf=0;mtchange=0;all files identical or deleted in linux-next |
| salvage/macbookair/20261228-restored-salvage-tlatoanis-macbook-air-20261008-osx-next-pre-ff-backup | unique=11;files=13;SAME=13;mtconf=0;mtchange=0;all files identical or deleted in linux-next |
| salvage/macbookair/20261228-restored-salvage-tlatoanis-macbook-air-20261111-2068-dmck | unique=1;files=2;ABSENT_NEW=2;mtconf=1;mtchange=3;all unique commit subjects already in linux-next |
| salvage/macbookair/20261228-restored-salvage-tlatoanis-macbook-neo-20260918-osx-next-sync-blocked-631-wpkd | unique=16;files=19;SAME=19;mtconf=2;mtchange=2;all files identical or deleted in linux-next |
| salvage/macbookair/20261228-restored-salvage-yoga-20260912-restart-20260912 | unique=1;files=1;DIFF=1;mtconf=0;mtchange=0;merge-tree: no change vs linux-next (content already present) |
| salvage/macbookair/20261228-restored-salvage-yoga-20260926-packet-278-startup-dirt | unique=1;files=1;ABSENT_NEW=1;mtconf=0;mtchange=1;ephemeral paths only |
| salvage/macbookair/20261228-restored-salvage-yolanda-20260926-close-1256-f7td | unique=1;files=1;SAME=1;mtconf=0;mtchange=0;all files identical or deleted in linux-next |
| salvage/macuahuitl/20261228-keep-wt-a3a1a617 | unique=0;files=0;;mtconf=1;mtchange=1;merge-only/patch-equivalent |
| salvage/macuahuitl/20261228-relay-20260930t180343z | unique=0;files=0;;mtconf=0;mtchange=0;merge-only/patch-equivalent |
| salvage/macuahuitl/20261228-relay-20261001t043757z | unique=0;files=0;;mtconf=0;mtchange=0;merge-only/patch-equivalent |
| salvage/macuahuitl/20261228-relay-20261125t153444z | unique=0;files=0;;mtconf=0;mtchange=0;merge-only/patch-equivalent |
| salvage/macuahuitl/20261228-relay-20261125t154355z | unique=0;files=0;;mtconf=0;mtchange=0;merge-only/patch-equivalent |
| salvage/macuahuitl/20261228-relay-20261125t165706z | unique=0;files=0;;mtconf=0;mtchange=0;merge-only/patch-equivalent |
| salvage/macuahuitl/20261228-relay-20261125t174417z | unique=0;files=0;;mtconf=0;mtchange=0;merge-only/patch-equivalent |
| salvage/macuahuitl/20261228-relay-20261125t181617z | unique=0;files=0;;mtconf=0;mtchange=0;merge-only/patch-equivalent |
| salvage/macuahuitl/20261228-relay-20261125t194504z | unique=0;files=0;;mtconf=0;mtchange=0;merge-only/patch-equivalent |
| salvage/macuahuitl/20261228-relay-20261125t194523z | unique=0;files=0;;mtconf=0;mtchange=0;merge-only/patch-equivalent |
| salvage/macuahuitl/20261228-relay-20261125t233436z | unique=0;files=0;;mtconf=0;mtchange=0;merge-only/patch-equivalent |
| salvage/macuahuitl/20261228-relay-20261125t235427z | unique=0;files=0;;mtconf=0;mtchange=0;merge-only/patch-equivalent |
| salvage/macuahuitl/20261228-relay-20261126t023738z | unique=0;files=0;;mtconf=0;mtchange=0;merge-only/patch-equivalent |
| salvage/macuahuitl/20261228-relay-20261126t032716z | unique=0;files=0;;mtconf=0;mtchange=0;merge-only/patch-equivalent |
| salvage/macuahuitl/20261228-relay-20261223t022311z | unique=0;files=0;;mtconf=0;mtchange=0;merge-only/patch-equivalent |
| salvage/macuahuitl/20261228-relay-20261223t022525z | unique=0;files=0;;mtconf=0;mtchange=0;merge-only/patch-equivalent |
| salvage/macuahuitl/20261228-relay-20261224t153331z | unique=0;files=0;;mtconf=0;mtchange=0;merge-only/patch-equivalent |
| salvage/macuahuitl/20261228-relay-post-cut-bundle | unique=0;files=0;;mtconf=0;mtchange=0;merge-only/patch-equivalent |
| salvage/macuahuitl/20261228-salvage-macuahuitl-20260911-recover-sep6-fragments | unique=0;files=0;;mtconf=0;mtchange=2;merge-only/patch-equivalent |
| salvage/macuahuitl/20261228-stash-0 | unique=1;files=2;ABSENT_NEW=2;mtconf=0;mtchange=0;only toolbox *.lock dirt |
| salvage/macuahuitl/20261228-stash-10 | unique=0;files=0;;mtconf=6;mtchange=6;merge-only/patch-equivalent |
| salvage/macuahuitl/20261228-stash-11 | unique=0;files=0;;mtconf=1;mtchange=1;merge-only/patch-equivalent |
| salvage/macuahuitl/20261228-stash-12 | unique=0;files=0;;mtconf=1;mtchange=1;merge-only/patch-equivalent |
| salvage/macuahuitl/20261228-stash-13 | unique=0;files=0;;mtconf=1;mtchange=1;merge-only/patch-equivalent |
| salvage/macuahuitl/20261228-stash-14 | unique=0;files=0;;mtconf=6;mtchange=6;merge-only/patch-equivalent |
| salvage/macuahuitl/20261228-stash-15 | unique=0;files=0;;mtconf=6;mtchange=6;merge-only/patch-equivalent |
| salvage/macuahuitl/20261228-stash-16 | unique=0;files=0;;mtconf=6;mtchange=6;merge-only/patch-equivalent |
| salvage/macuahuitl/20261228-stash-17 | unique=0;files=0;;mtconf=6;mtchange=6;merge-only/patch-equivalent |
| salvage/macuahuitl/20261228-stash-18 | unique=0;files=0;;mtconf=6;mtchange=6;merge-only/patch-equivalent |
| salvage/macuahuitl/20261228-stash-19 | unique=0;files=0;;mtconf=6;mtchange=6;merge-only/patch-equivalent |
| salvage/macuahuitl/20261228-stash-20 | unique=0;files=0;;mtconf=6;mtchange=6;merge-only/patch-equivalent |
| salvage/macuahuitl/20261228-stash-21 | unique=0;files=0;;mtconf=6;mtchange=6;merge-only/patch-equivalent |
| salvage/macuahuitl/20261228-stash-3 | unique=0;files=0;;mtconf=1;mtchange=1;merge-only/patch-equivalent |
| salvage/macuahuitl/20261228-stash-4 | unique=0;files=0;;mtconf=1;mtchange=1;merge-only/patch-equivalent |
| salvage/macuahuitl/20261228-stash-5 | unique=0;files=0;;mtconf=1;mtchange=1;merge-only/patch-equivalent |
| salvage/macuahuitl/20261228-stash-6 | unique=0;files=0;;mtconf=1;mtchange=1;merge-only/patch-equivalent |
| salvage/macuahuitl/20261228-stash-7 | unique=0;files=0;;mtconf=1;mtchange=1;merge-only/patch-equivalent |
| salvage/macuahuitl/20261228-stash-8 | unique=0;files=0;;mtconf=1;mtchange=1;merge-only/patch-equivalent |
| salvage/macuahuitl/20261228-stash-9 | unique=0;files=0;;mtconf=1;mtchange=1;merge-only/patch-equivalent |
| salvage/macuahuitl/20261228-tmp-wiring-a38ec3b | unique=0;files=0;;mtconf=0;mtchange=0;merge-only/patch-equivalent |
| salvage/macuahuitl/20261228-tmp-wt-114eb75 | unique=0;files=0;;mtconf=0;mtchange=0;merge-only/patch-equivalent |
| salvage/macuahuitl/20261228-work-2870-5zz8 | unique=0;files=0;;mtconf=0;mtchange=0;merge-only/patch-equivalent |
| salvage/macuahuitl/20261228-work-fleet-messaging-poc-design | unique=0;files=0;;mtconf=6;mtchange=6;merge-only/patch-equivalent |
| salvage/macuahuitl/20261228-work-forge-uncapped-resources | unique=0;files=0;;mtconf=2;mtchange=2;merge-only/patch-equivalent |
| salvage/macuahuitl/20261228-work-polling-caching-packets | unique=0;files=0;;mtconf=0;mtchange=0;merge-only/patch-equivalent |
| salvage/macuahuitl/20261228-worktree-agent-a4b763020f29aee51 | unique=0;files=0;;mtconf=0;mtchange=0;merge-only/patch-equivalent |
| salvage/yolanda/20261223-2865-vqbj-r4 | unique=0;files=0;;mtconf=5;mtchange=200;merge-only/patch-equivalent |
| salvage/yolanda/20261224-3073-dxh5-r3 | unique=0;files=0;;mtconf=0;mtchange=0;merge-only/patch-equivalent |
| work/1738-wqmt | unique=0;files=0;;mtconf=0;mtchange=0;merge-only/patch-equivalent |
| work/1781-wves | unique=1;files=2;DIFF=2;mtconf=0;mtchange=2;order 1781-wves landed in linux-next via other commits; branch dif |
| work/2108-m4tz | unique=0;files=0;;mtconf=0;mtchange=0;merge-only/patch-equivalent |
| work/2110-rwhf | unique=1;files=3;DIFF=2,DELETED_LN=1;mtconf=0;mtchange=0;merge-tree: no change vs linux-next (content already  |
| work/2118-2hda | unique=1;files=12;DIFF=3,DELETED_LN=9;mtconf=9;mtchange=12;order 2118-2hda landed in linux-next via other comm |
| work/2118-98dq | unique=3;files=11;DIFF=8,DELETED_LN=3;mtconf=6;mtchange=6;order 2118-98dq landed in linux-next via other commi |
| work/2118-9mk4 | unique=4;files=13;DIFF=9,SAME=1,DELETED_LN=3;mtconf=3;mtchange=3;order 2118-9mk4 landed in linux-next via othe |
| work/2118-dbuu | unique=1;files=5;SAME=1,DIFF=3,DELETED_LN=1;mtconf=2;mtchange=2;order 2118-dbuu landed in linux-next via other |
| work/2118-ihuh | unique=1;files=5;DIFF=3,DELETED_LN=2;mtconf=4;mtchange=4;order 2118-ihuh landed in linux-next via other commit |
| work/2118-jdcy | unique=1;files=10;DIFF=1,DELETED_LN=9;mtconf=9;mtchange=9;order 2118-jdcy landed in linux-next via other commi |
| work/2118-jtky | unique=1;files=10;DIFF=1,DELETED_LN=9;mtconf=9;mtchange=9;order 2118-jtky landed in linux-next via other commi |
| work/2118-n8e5 | unique=1;files=12;DIFF=2,DELETED_LN=10;mtconf=11;mtchange=12;order 2118-n8e5 landed in linux-next via other co |
| work/2118-nwrj | unique=1;files=11;DIFF=2,DELETED_LN=9;mtconf=9;mtchange=9;order 2118-nwrj landed in linux-next via other commi |
| work/2118-u5b7 | unique=0;files=0;;mtconf=0;mtchange=0;merge-only/patch-equivalent |
| work/2118-wtrw | unique=1;files=8;DIFF=1,DELETED_LN=7;mtconf=7;mtchange=7;order 2118-wtrw landed in linux-next via other commit |
| work/2118-wyne | unique=1;files=9;DIFF=1,DELETED_LN=8;mtconf=8;mtchange=8;order 2118-wyne landed in linux-next via other commit |
| work/2126-4cyq | unique=1;files=9;DIFF=3,DELETED_LN=6;mtconf=8;mtchange=9;order 2126-4cyq landed in linux-next via other commit |
| work/2127-br92 | unique=1;files=10;DIFF=5,DELETED_LN=5;mtconf=7;mtchange=9;order 2127-br92 landed in linux-next via other commi |
| work/2130-trcy | unique=1;files=10;DELETED_LN=10;mtconf=10;mtchange=10;all files identical or deleted in linux-next |
| work/2136-vsfy | unique=1;files=6;DELETED_LN=6;mtconf=6;mtchange=6;all files identical or deleted in linux-next |
| work/2137-it4m | unique=1;files=5;DELETED_LN=5;mtconf=5;mtchange=5;all files identical or deleted in linux-next |
| work/2138-chbu | unique=1;files=5;DELETED_LN=5;mtconf=5;mtchange=5;all files identical or deleted in linux-next |
| work/2139-surv | unique=1;files=4;DELETED_LN=4;mtconf=4;mtchange=4;all files identical or deleted in linux-next |
| work/2141-2m3f | unique=1;files=2;DELETED_LN=2;mtconf=2;mtchange=2;all files identical or deleted in linux-next |
| work/2150-6vpc | unique=0;files=0;;mtconf=0;mtchange=0;merge-only/patch-equivalent |
| work/2151-gcls | unique=1;files=1;DIFF=1;mtconf=1;mtchange=1;order 2151-gcls landed in linux-next via other commits; branch dif |
| work/2166-dbpx | unique=1;files=6;DIFF=4,DELETED_LN=2;mtconf=3;mtchange=3;order 2166-dbpx landed in linux-next via other commit |
| work/2219-27uv | unique=1;files=9;DIFF=7,DELETED_LN=2;mtconf=4;mtchange=4;order 2219-27uv landed in linux-next via other commit |
| work/2275-fcpy | unique=2;files=5;DIFF=3,DELETED_LN=2;mtconf=5;mtchange=5;order 2275-fcpy landed in linux-next via other commit |
| work/2292-62a5 | unique=1;files=4;DIFF=3,DELETED_LN=1;mtconf=2;mtchange=2;order 2292-62a5 landed in linux-next via other commit |
| work/2392-bj3c | unique=0;files=0;;mtconf=0;mtchange=0;merge-only/patch-equivalent |
| work/2480-pilr | unique=2;files=5;DELETED_LN=3,DIFF=1,SAME=1;mtconf=4;mtchange=4;order 2480-pilr landed in linux-next via other |
| work/2589-tp7a-init | unique=0;files=0;;mtconf=0;mtchange=0;merge-only/patch-equivalent |
| work/2589-tp7a-mcp | unique=0;files=0;;mtconf=0;mtchange=0;merge-only/patch-equivalent |
| work/2589-tp7a-pin | unique=0;files=0;;mtconf=0;mtchange=0;merge-only/patch-equivalent |
| work/2609-kncz-81 | unique=0;files=0;;mtconf=2;mtchange=2;merge-only/patch-equivalent |
| work/2654-vh6k | unique=1;files=1;DIFF=1;mtconf=0;mtchange=1;order 2654-vh6k landed in linux-next via other commits; branch dif |
| work/2673-9z7b | unique=1;files=7;DIFF=5,SAME=1,DELETED_LN=1;mtconf=2;mtchange=2;order 2673-9z7b landed in linux-next via other |
| work/2758-8dkc | unique=2;files=15;DIFF=14,BRANCH_DELETES=1;mtconf=3;mtchange=15;order 2758-8dkc landed in linux-next via other |
| work/2767-nvvz | unique=0;files=0;;mtconf=1;mtchange=1;merge-only/patch-equivalent |
| work/2847-6u6c | unique=1;files=1;DIFF=1;mtconf=1;mtchange=1;order 2847-6u6c landed in linux-next via other commits; branch dif |
| work/2906-kab3 | unique=1;files=10;DIFF=8,SAME=1,DELETED_LN=1;mtconf=3;mtchange=3;order 2906-kab3 landed in linux-next via othe |
| work/2918-evwy | unique=2;files=2;DIFF=2;mtconf=2;mtchange=2;order 2918-evwy landed in linux-next via other commits; branch dif |
| work/2918-gnyp | unique=1;files=2;DIFF=2;mtconf=0;mtchange=2;order 2918-gnyp landed in linux-next via other commits; branch dif |
| work/2960-yzyf | unique=2;files=3;DIFF=3;mtconf=2;mtchange=3;order 2960-yzyf landed in linux-next via other commits; branch dif |
| work/3067-96n4 | unique=1;files=1;DIFF=1;mtconf=0;mtchange=1;order 3067-96n4 landed in linux-next via other commits; branch dif |
| work/397 | unique=0;files=0;;mtconf=0;mtchange=0;merge-only/patch-equivalent |
