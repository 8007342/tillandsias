# Design — host-resource-quotas

**Decided 2026-12-31** (the operator, relayed by the coordinator):

- Build it. The shared gate comes first, with today's read-only `cloudflare.*` tools on it. Disk is the first local quota.
- Disk **only warns** in its first release. A forge start is never refused for it.
- Forges stay unblocked and are never told to relaunch. A change must work with old clients on a new host and with new forges on an old host, and must last across relaunches. So limits live on the host, tool names and first lines of refusals stay, and new facts are only added.

## 1. What exists, and what is reused

| Resource | Measured today by | Decides today | Here |
|---|---|---|---|
| Memory, processor | `job_queue`, kernel stall events | `job_queue::admit` | Unchanged. Its answer gets the shared shape |
| Memory already throttled | `memory_stall_watch` | Nothing; it warns | Its event marks memory as tight |
| GPU and NPU memory | `gpu_memory`, `gpu.status` | `gpu_queue` turns, `load_admission` | Unchanged. `busy` and `retry_after_seconds` are mapped |
| Model placement | `gpu_room`, `forecast` | 2918-ciqi, not built | Unchanged. Reads the same answer |
| Disk | `disk_preflight` in the plan tool, for worktrees only | `refused:disk-low` | **New in the host:** same threshold, plus use per project |
| GitHub Actions cache and minutes, Workers Builds minutes | `cloud.usage` | Nothing; it reports | Its readings feed the judge |
| Worker requests, R2 | Not measured | Nothing | New `cloud.usage` metrics; R2's count comes from its own ledger |
| One at a time | `resource_lock` | Waits | Reused for the counter file |
| Commands | exit 75 in the forge's `lean`, `flutter-lane`, `forge-guard` | Try later | Kept. 75 means `throttled` |

New code is one module, `quota.rs`: the pure function, the shares and a small counter file. It has no loop and no thread.

## 2. The rule

Two kinds of resource:

- **Level** (memory, GPU, NPU, disk): how much is there now.
- **Period** (minutes, requests, operations): how much until a reset.

`safe` is what we allow ourselves: 80% of a period quota or of a remote cache. For disk it is everything but the disk preflight's reserve, the larger of 2 GiB and 15%. Memory and GPU keep the floors their owners have.

**Projected use of a period quota:**

```
projected = used + rate × time left
rate      = use in the last 7 days ÷ 7   (fewer days: ÷ the days known, at least 1)
```

The average over days stops one busy hour from looking like a busy month.

**The order of the questions.** The first that applies answers.

| # | Question | Answer |
|---|---|---|
| 1 | Can the use be read? No | `unknown`. A write to a remote quota is refused. Anything local is allowed and says so |
| 2 | Would this request pass `safe` for everyone? | `exhausted` |
| 3 | Is only one project active? | Allow. Its share is 100% |
| 4 | Is the resource calm? | Allow |
| 5 | Is the project under its share, projected and with this request? | Allow |
| 6 | Is this request within the small daily minimum? | Allow |
| 7 | Otherwise | `throttled`, or `exhausted` when waiting cannot help |

- **Calm** means under 60% of `safe` for a level, or a projected total under `safe` for a period. A project's share only matters when others need the resource, so an idle machine is never rationed.
- **Active** means a forge of that project ran in the last 7 days. For disk, a project also counts as active while it holds more than 1 GiB.
- **Small minimum:** 1% of `safe` a day per project (proposed).
- Question 2 applies to a single project too. There the machine is full, and that has nothing to do with its percentage.

**Shares.** Without any setting, active projects share equally. An operator can set a percentage for one project and one resource. The rest is shared equally among the others. Percentages that add up to more than 100 are refused when set.

Every number here is a proposal. They are data in one table.

## 3. Slow down before refusing

1. The host waits inside the call, up to 20 seconds, when the resource can come free by itself: a GPU turn, a build slot, a rate per minute. The agent notices nothing.
2. After that it answers `throttled` with `retry_after_s`. The wait doubles on each refusal of the same lane and resource, from 2 seconds to 15 minutes, plus up to 20% at random so that lanes do not return together. This is `load_admission`'s back-off, moved to a shared place; its own cap of 120 seconds stays.
3. An allowed request resets it.
4. A request that would change something remote is never repeated by the host on its own.

## 4. One answer

```json
{"state":"throttled","resource":"github.actions_cache","scope":"project",
 "used":9880000000,"projected":null,"limit":8589934592,"unit":"bytes",
 "retry_after_s":900,"resets_at":null,"as_of":"2026-12-31T20:00:00Z",
 "instead":"build without saving a new cache entry"}
```

| State | Means | The agent |
|---|---|---|
| `throttled` | Works again soon by itself | Does other work for `retry_after_s`, then asks once |
| `exhausted` | Not before `resets_at`. If that is null, not until something is freed | Does what `instead` says, or tells the person |
| `unknown` | Use could not be read. `why` names the cause, such as a missing permission | Does not treat it as zero |

- `scope` says whose limit it is: `project`, `host` or `account`.
- `instead` is one fixed sentence per resource from a table, never text from a provider.
- In a tool result it is the error body. A command prints it on one line and exits 75 for `throttled` and 1 otherwise.
- Old fields such as `retry_after_seconds` stay beside it for one release, because the forge's router reads them.

## 5. Disk, the first slice

**Free space** is one `statvfs` call: microseconds, so it is read on each request.

**Use per project** is slow to count, so it is counted only when free space is under twice the reserve, at low priority, and kept for 30 minutes. It adds up what Tillandsias can assign to a project: its cache volume, mirror volume, forge containers' own layer, session folders and exported files. Models, images and the shared build cache belong to everybody and are shown as `shared`.

**When the judge is asked:** a forge start, `queue.submit`, an image or model download, a new worktree, and tools that save large files.

**What it cannot do.** A program inside a forge that writes without asking is not stopped by this. A hard limit per folder needs root on these file systems, and we do not use root. What it does instead: the next request that asks is refused, the tray names the project and its largest folder, and other projects are allowed to go on until the reserve is reached.

The case of 2026-12-30, replayed: free space falls under twice the reserve, the count runs, one project holds far more than its share, and the tray warns with the project's name, its largest folder and the size. In the first release its next forge still starts, like the others.

**It deletes nothing.** `instead` names what can go. Cleaning is separate and needs its own rule (3121-pqyi, waiting for the operator).

**A 16 GB laptop with one project,** measured on yoga on 2026-12-31: 475 GB disk, 66 GB free, reserve 71 GB. This host is already under the reserve, so question 2 would refuse a new worktree today, as the disk preflight does. It must not refuse a forge start. So a request states what it expects to write, and small ones may use the reserve down to 5%.

| Request | Expected size | Allowed down to |
|---|---:|---|
| Forge start, small file | under 1 GiB | 5% free |
| Worktree, image build, model download | the size it states | the reserve, 15% |

## 6. GitHub and Cloudflare

**Actions cache, about 92%.** GitHub's limit is "10 GB per repository" by default, and it removes entries "in order of last access date, from oldest to most recent" ([dependency caching](https://docs.github.com/en/actions/reference/workflows-and-actions/dependency-caching)). So nothing breaks at 100%. Builds only get slower, because useful entries are thrown out.

- Use passes `safe` (80%), so `cloud.usage` marks it `tight`.
- No forge writes to that cache. A workflow run does. So nothing is refused. The tray says once which repository it is, and `instead` says to save fewer entries.
- Deleting old entries needs a write permission. Not in this change.
- GitHub says 10 GB; `cloud.usage` counts 10 GiB (7% more). The slice corrects or explains that.

**Which repositories.** `cloud.usage` reads two fixed ones. A share per project needs the lane's own repository, taken by the host from the project's registration, never from a request.

**Cloudflare.** The stored sign-in stays read-only. Today it asks for `workers-ci.read`, `workers-ci.write`, `workers-routes.read`, `workers-scripts.metadata_read` and `account-settings.read`. (`workers-ci.write` is there for the approved deploy tool; this change does not use it.)

To read R2 use and Worker requests, the operator would grant exactly one more:

- **Account Analytics: Read**, named on Cloudflare's [token page](https://developers.cloudflare.com/analytics/graphql-api/getting-started/authentication/api-token-auth/). It shows numbers, not files.

Two things are open. The R2 page names no permission for its figures. And the sign-in uses other names for permissions than that page does, so the exact word to ask for must be looked up in Cloudflare's list first. "Workers R2 Storage: Read" is not needed and must not be asked for.

GraphQL allows "300 GraphQL queries over 5-minute window" ([limits](https://developers.cloudflare.com/analytics/graphql-api/limits/)). We would send a few an hour at most.

## 7. Cost when idle

| Reading | When | Kept for |
|---|---|---|
| Free memory, free disk | On each request | Not kept |
| GPU and NPU | On each request, by the existing code | As today |
| Disk per project | On a request, only when space is short | 30 minutes |
| GitHub and Cloudflare | On a request that uses them, or `cloud.usage` | 15 minutes; one hour when a read failed |
| Memory pressure | Kernel event | Until calm |

No timer is added. A host where no agent asks for anything does no work for this change.

**Counters.** Some use must be counted by us, because the provider's figure is late. They are one small file per project with one line per day, kept for 35 days, in the host's state folder, which no forge can write.

## 8. Seeing and changing it

- `gpu.status` gets `disk` and this project's share. `cloud.usage` gets the project's share and `projected`. No new tool: the tool list has a size limit and is close to it.
- `tillandsias --quotas` prints one table for a person: resource, used, limit, each project's part.
- `tillandsias --quota <project> <resource> <percent>` changes a share, in `~/.config/tillandsias/config.toml`, which no forge can reach. There is no MCP tool for it.

## 9. Slices

Each is one pull request and useful alone.

1. **The gate for provider calls** (3124-ys7n): counts, shares, waiting, repeating, the answer. `cloudflare.*` and `cloud.usage` are on it.
2. **Disk, warning only** (3124-4qie). `statvfs`, use per project, looked at when a forge starts. The tray names the project and its largest folder. Nothing is refused.
3. **One answer everywhere.** Map `load_admission`, `gpu_queue`, `job_queue` and exit 75. No decision changes, proved by the existing tests.
4. **Shares.** The two commands and the counter file.
5. **GitHub.** The project's own repository, `tight` for the Actions cache, projected minutes.
6. **Cloudflare figures.** After the operator grants the permission: Worker requests and R2 figures.
7. **Memory and GPU shares,** only if a case is seen that the queues do not already handle.

## 10. Decisions for the operator

1. **Equal shares between active projects when nothing is set.** Is that right, or should the project you work in come first?
2. ~~When a project is over its disk share, may its next forge start be refused?~~ Answered: warn only.
3. **Are the stops right?** 80% of remote quotas, and 15% of the disk kept free (5% for small things).
4. **May the Cloudflare sign-in also read usage numbers?** (Account Analytics: Read. The same question as in `r2-storage-tools`.)
5. **The wording** of the tray's message and the `instead` sentences will be shown to you before slice 1 lands.
