# What porting shell to Lua cost, 2026-11-13 to 2026-12-30

Order 2080-553e. Written for the decision in 2080-y8h7. All counts come from git,
from `6c4679d76` (trunk when both rows were filed) to `8fe031691`.
**Hours were never recorded, so this note gives none and estimates none.**

## Before and after

| | 2026-11-13 | 2026-12-30 |
|---|---|---|
| Shell under `scripts/` | 890 files, 176,599 lines | 142 files, 48,157 lines |
| Lua under `scripts/` and `lib/` | 292 files, 41,894 lines | 1,387 files, 193,442 lines |
| Shell under `images/` (runs inside containers) | 25,363 lines | 29,128 lines |

The Lua growth includes new checks that were never shell. For the ports alone, see below.

## The ports

- 684 scripts ported in 367 commits, landed by 349 pull requests. 530 of them were tests.
- They removed 123,829 lines of shell and added 82,555 lines of Lua: about 2 lines for every 3.
- One port was undone the same day (`setup-podman-registries.sh`, 2741-u47a) and is shell again.

A port here is one commit that deletes `scripts/**/X.sh` and writes `X.lua`. Ports under a new
name are not counted, so 684 is a low count.

## Follow-up fixes

- **69 ports (10%)** were later fixed by another pull request that changed no other code. For 37 of
  them (5%) that came within 7 days. This is the closest count to "the port needed a repair".
- **155 ports (23%)** were touched by any small later fix. This is an upper bound: many of those
  fixes were about the thing under test, not the port.
- 29 of the 68 fix commits behind the first figure mention Windows or macOS.

A fix here is a commit from a different pull request, titled `fix`, touching at most 5 ported files.
Titles are not proof; a repair titled otherwise is missed.

## How much new shell still arrives

- New shell files under `scripts/`: 14 since 2026-11-13, 3 in December, none since 2026-12-15.
- Pull requests that add shell overall, since 2026-12-01: 202 of the 426 that touched shell,
  7,075 lines. 69 of the 202 add 10 lines or fewer.
- Of those 7,075 lines, 4,391 (62%) are outside `scripts/`, mostly container start-up code in
  `images/`, and 860 are in files already allowed to stay shell.

## Recommendation for 2080-y8h7

**No to refusing every push that adds shell.** It would have stopped about 200 pull requests in
December, mostly small edits and container code, while `scripts/` was shrinking anyway. The rules
in force since the row was filed are working: the backlog is at stage `gentle` (2026-10-10) and
bound to the module a change touches (ruled 2026-12-01).

**Yes to a narrower rule: refuse a new `.sh` file under `scripts/`.** Three pull requests added one in
December, and one of those files is on the exception list below, so it would have stopped two. Exceptions:

1. a file listed with its reason in `scripts/portability/bootstrap-shell-allowlist.txt`;
2. edits to shell files that already exist, of any size;
3. everything under `images/`, which needs its own decision if we want that shell to shrink.

This would be a stricter gate, so it needs the operator's approval before anything is built.
