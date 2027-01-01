# Design — r2-storage-tools

**Decided 2026-12-31** (the operator, relayed by the coordinator): build it; start with way B of section 2 on macuahuitl, behind the `Store`; way A follows when a second computer uploads. Old forges must keep working with a new host and new forges with an old one, and no forge is told to relaunch.

**Still open:** section 12, questions 2, 4 and 6. Nothing is made at Cloudflare and nothing is deleted before they are answered.

Read "In plain words" in [proposal.md](proposal.md) first. The request comes from a private project (2026-12-31); its file names and content stay there.

## 1. Figures, read on Cloudflare's pages on 2026-12-31

| Figure | Free | Source |
|---|---|---|
| R2 storage | "10 GB-month / month", from "averaging the *peak* storage per day" | [R2 pricing](https://developers.cloudflare.com/r2/pricing/) |
| R2 Class A (put, list, copy, each uploaded part) | "1 million requests / month" | same |
| R2 Class B (get, head) | "10 million requests / month" | same |
| R2 delete, abort; egress | free | same |
| Infrequent Access | no free amount: it "only applies to Standard storage" | same |
| Past the free amount | billed, not stopped: $0.0185 per GB-month, $4.50 per million A, $0.36 per million B | same |
| Worker requests | 100,000 a day for the account, then "Error 1027"; reset at midnight UTC | [Workers limits](https://developers.cloudflare.com/workers/platform/limits/) |
| Worker processor time | 10 ms per request | same |
| Request body through a Worker | 100 MB on a Free domain | same |
| Durable Object | 100,000 requests, 13,000 GB-s, 100,000 rows written a day; 5 GB stored; SQLite kind only | [Durable Objects pricing](https://developers.cloudflare.com/durable-objects/platform/pricing/) |
| Access service tokens | 1,000 for the account | [account limits](https://developers.cloudflare.com/cloudflare-one/account-limits/) |

The R2 page does not say "per account" in words. This design assumes it, as the stricter reading.

**Not stated by those pages, so to be measured before the slice that needs it:**

- what an upload with a wrong sha256 answers, and that nothing is then stored;
- whether streaming 95 MB fits in 10 ms of processor time;
- how late the analytics figures are;
- how fast a deleted Access token stops working.

## 2. The two ways

| | A. Gateway at Cloudflare | B. One of our computers |
|---|---|---|
| Who holds a storage key | Nobody. The Worker has a binding | That computer's vault |
| Works when one computer is off | Yes | No, if it is that one |
| Uploads from other computers | Direct | They need a network path to it, which the fleet does not have yet |
| Web page writes counted | Yes, if the page uses the gateway | No. Only seen late, in the analytics |
| Largest file | 95 MB | Larger, in parts (each part is a Class A operation) |
| New thing to understand and keep running | A Worker, a Durable Object, an Access application | None at Cloudflare |
| Shares the 100,000 daily Worker requests with our sites | Yes: a runaway client could take the sites down until midnight UTC. The daily limits in section 5 keep one project near 22,000 | No |
| Losing the ledger | Uploads stop. It is rebuilt by listing the bucket; `r2.pin` pins are lost, so eviction stays off until the operator says otherwise | Same |
| A stolen computer | Withdraw its token; the key was never there | Replace the storage key |

**Chosen: B first, A later.** One computer uploads today. B is smaller, and nothing runs at Cloudflare. The tools, the refusals, the policy file and the ledger rules are the same in both. The host code asks a `Store`, which is either the gateway or the local one, so B can become A without a change for agents.

Sections 3 to 8 describe A. In B:

- the ledger is one file in the host's state folder, changed under the same lock as the call counts, written whole and renamed into place. If it is lost, uploads stop until the bucket has been listed again;
- the host signs requests to R2's S3 address itself, with a key that can read and write objects in the named buckets only;
- the key is read from the vault for each call and never leaves the host process;
- a computer without the key answers that storage is not set up there, and says which one has it when it knows;
- files up to 95 MB too, so that moving to A changes nothing for agents.

## 3. Shape

```
agent ── r2.put(path) ──► host (tray), knows the project from the socket
                           │  sha256, size; service token from the vault
                           ▼
                    Access ──► gateway Worker ──► Durable Object: reserve
                                     │◄──────────── yes / no
                                     ├── put with sha256 ──► R2 bucket of that project
                                     └── settle the reservation
```

- **Access in front, and checked again.** The Worker verifies the Access JWT on every request, as `fleet-coordinator-warm-cache` decided. Its `workers.dev` address is off, so there is no way around Access.
- **Withdrawal does not wait for Cloudflare.** The ledger has a list of computers with an on/off mark, read on every request. Turning one off there works at once.
- **No secret at Cloudflare.** The Worker holds bindings and plain settings only.
- **Its own Access application.** Machines are never added to a project's web dashboard application.

## 4. Project isolation

1. The forge never names a project or a bucket. The host takes the project from the accepting socket, as every lane tool does. An argument that names one is refused.
2. The ledger holds which projects each computer may speak for. A computer that asks for another project is refused, so one bad host does not reach every bucket.
3. Each project has its own bucket, bound by name in the Worker's settings. Adding one is a deploy the operator approves. There is no shared bucket with prefixes.
4. Keys are checked: no leading `/`, no `..`, no control characters, at most 512 bytes.

## 5. The ledger

**Limits** (all proposed; the operator sets them in the Worker's settings, never an agent):

| | Free | Account stops at | One project's default |
|---|---:|---:|---:|
| Storage | 10 GB | 8 GB | 5 GB |
| Class A | 1,000,000 a month | 500,000 a month | 2,000 a day |
| Class B | 10,000,000 a month | 5,000,000 a month | 20,000 a day |
| Delete | free | none | 200 a day |

Storage counts what is stored now plus what is reserved. Staying under 8 GB at every moment keeps the average of daily peaks under 8 GB too. Deleting today does not lower today's peak.

**Reserve before write.** In one Durable Object transaction (`transactionSync` is all or nothing) the ledger checks every limit and adds a reservation: size, one Class A, key, sha256, computer. There is one ledger object, so two uploads at once are judged one after the other. Then:

| What happens | The ledger does |
|---|---|
| Stored | Turns the reservation into use |
| Key exists with the same sha256 | Gives the size back and answers "already stored" |
| Key exists with another sha256 | Gives the size back and answers `refused:r2:key-exists` |
| Upload fails or the sha256 is wrong | Asks R2 whether the object is there, then settles. The operation stays counted |
| The Worker dies in the middle | The reservation stays. After 15 minutes the next request asks R2 and settles it. It is never released by time alone |

**Never replaces.** `put` sends `If-None-Match: *`, which R2 evaluates "atomically" for `PutObject` ([consistency](https://developers.cloudflare.com/r2/reference/consistency/)). The first slice proves that the Worker API does the same.

**sha256.** The host computes it and the gateway passes it to R2's own `sha256` option, "to check the received object's integrity". R2 keeps it as the object's checksum. An object without one can be read, but cannot be pinned, and so says `sha256: null` in `r2.list`.

**Size limit.** 95 MB, checked on the host before anything is sent. There are no multipart uploads: their option list has no sha256, and each part is a Class A operation.

## 6. When use is unknown, writes stop

The ledger knows its own operations. Others can use the same allowance: a web page with its own binding, or a person in the dashboard. So the host reads Cloudflare's own figures (`r2StorageAdaptiveGroups`, `r2OperationsAdaptiveGroups`) with its read-only sign-in and hands the totals to the gateway.

- The higher of the two numbers counts. A report can therefore only make the gateway stricter; a computer that lies low gains nothing.
- Use is `known` when a report is younger than 24 hours (proposed). Hosts send one with a `put`, when the last is older than 6 hours. Nothing polls.
- `unknown` refuses `put` and any real eviction. `get`, `list` and the trial list of `r2.evict` go on inside their daily limits: they only read.
- **Open until tried on real R2:** Cloudflare's S3 page does not list `x-amz-checksum-sha256` for `PutObject` (read 2026-12-31). If R2 keeps no checksum of its own, files are stored but `r2.pin` refuses them. The host also writes the sha256 as metadata, which names the content but was not checked by R2.
- At first use, the ledger lists the bucket to count what is already there. Until that has finished, use is `unknown`.

This needs one more read permission on the sign-in: **Account Analytics: Read**. The [token page](https://developers.cloudflare.com/analytics/graphql-api/getting-started/authentication/api-token-auth/) names it for account analytics; the R2 page names none. It gives numbers, not files. "Workers R2 Storage Read" is not needed.

## 7. Pins and eviction

**Two pin lists, both honoured.** `state/pins.json` is written by the project's own web dashboard and holds what the operator approved or has an open note on. The pins from `r2.pin` are in the ledger. The gateway refuses `put`, `delete` and `evict` under `state/`. `r2.unpin` removes only a ledger pin, so an agent cannot unpin what the operator approved.

**Eviction does nothing at all when `state/operator-notes.jsonl`** is missing or has a line that is not JSON, **or when `state/pins.json`** is missing, unreadable, not version 1, not `complete: true`, or when a pinned key's sha256 differs from the stored object's.

**The gap: a new approval that is missing from an old, still valid file.** Proposed rules for the dashboard and the gateway:

1. *Pin first, approve second.* The dashboard writes `pins.json` with the new pin. Only when that worked does it save the approval. If the write fails, the operator sees "not approved, try again". Removing goes the other way: save the removal, then drop the pin. A failure at any point leaves one pin too many, never one too few.
2. *Numbered.* `pins.json` gets a `seq` that rises by one on each write. The approvals are in `state/operator-notes.jsonl`; each of its note lines carries `pins_seq`, the `seq` it needs, or 0 when it needs none. Other lines have no such field and are passed over. Eviction takes the highest `pins_seq` in the file and does nothing when `pins.json` has a lower `seq`, or when the notes file is missing or unreadable. This catches a dashboard that breaks rule 1. The first dashboard already follows both rules.
3. *No lost update.* The dashboard writes `pins.json` only if it is still the version it read (`If-Match`), so two open tabs do not drop each other's pin.
4. *Mark, wait, look again.* Eviction marks its candidates, and deletes at the earliest 24 hours later, after reading `pins.json` again. A clip approved in between is saved.

A moment of milliseconds stays open between the last read and the delete. Closing it needs the dashboard to pin through the gateway, so that one object orders both. That is the better end state, and it makes rules 2 and 3 unnecessary.

**Policy**, one file per project in Git: `group` (pattern), `keep_newest`, `min_age_days` (default 30), `free_down_to`. The host reads it from the project's default branch, not from the agent's working copy.

- Never evicted, whatever the policy says: a pinned object, one of the newest of its group, one younger than `min_age_days`, one the pattern does not match, anything under `state/`.
- Oldest first, only until enough is free. If that is not enough, the upload is refused.
- `r2.evict` is a dry run unless told otherwise, and a real run must name a dry run between 24 and 48 hours old (rule 4 above). It deletes only what that dry run listed.
- Before each delete, the ledger records key, size, sha256, reason, computer. `r2.usage` shows the last ones.
- No automatic eviction until the operator has seen a first dry run for that project.

## 8. When Cloudflare cannot be reached

| Situation | The agent gets | What happens to files |
|---|---|---|
| No network, or the gateway is off | `unknown`, retry later | The file stays in the project |
| Error 1027 or any answer that is not our JSON | `exhausted` until 00:00 UTC | Same |
| Connection lost during a `put` | `unknown`. Trying again is safe: same key and sha256 answers "already stored" | At most one copy |
| Ledger out of its daily amount | `exhausted` until 00:00 UTC | Same |

There is never a second way in: no fallback key, no direct upload.

## 9. The answer for "no"

The same shape as `host-resource-quotas`:

```json
{"state":"exhausted","resource":"r2.storage","scope":"project","used":4990000000,"limit":5000000000,"unit":"bytes",
 "retry_after_s":null,"resets_at":null,"instead":"run r2.evict as a dry run, or keep the file in the project"}
```

`throttled` means wait `retry_after_s`. `exhausted` means not before `resets_at`, or not before something is freed. `unknown` means use could not be read.

## 10. Fit with the `cloudflare.*` rules

| Rule in `mcp-tool-socket` | Here |
|---|---|
| `cloudflare.*` is GET-only, one fixed path per tool | Unchanged. `r2.*` is another family and never uses the sign-in to write |
| A tool takes no method, path or URL | Same. `path` is a file in the project, checked as other tools check it |
| The account comes from the host | Same. The gateway belongs to one account |
| A missing permission is named, never a zero | Same: `unknown`, and which permission is missing |
| No token in a result, log or error; Cloudflare's text is never quoted | Same, for the service token too |

## 11. Slices

1. The shared gate: count, share, wait, repeat, one refusal (3124-ys7n).
2. The ledger rules and the tools `usage`, `list`, `get`, `put`, `pin`, `unpin`, `delete` on the one-host `Store`, tested against a local stand-in (3124-twya).
3. Eviction as a dry run only, reading both state files.
4. Measure the unknowns of section 1 on a test bucket. *Needs question 6.*
5. Real eviction. *Needs question 4 and a trial list the operator has read.*
6. The gateway. *Needs a second computer that uploads.*

## 12. Decisions for the operator

1. ~~Will more than one computer upload clips in the next months?~~ Answered: one computer for now, so the simple way first.
2. **May the Cloudflare sign-in also read usage numbers?** (Account Analytics: Read.) Without it we cannot see what others use, and uploads stay refused.
3. **Are the stops right?** 8 GB for the account and 5 GB for the first project, of 10 GB free.
4. **May old clips be deleted without asking each time,** after you have seen one trial list? Approved clips, clips with open notes and clips under 30 days are never touched.
5. **Where are the originals kept?** The storage is a copy. If it is the only copy, say no to question 4.
6. **May we make a test bucket and a test gateway,** with nothing real in them, to measure what Cloudflare's pages do not say?
