# Proposal — r2-storage-tools

Status, 2026-12-31: **the operator asked for it to be built** (relayed by the coordinator), starting with the simple way: one of our computers holds the key. The gateway described below is the later step.

Not approved yet, so not done: making a token, a bucket or a Worker, the extra read permission, and deleting files automatically. Until then the tools say what is missing and store nothing.

@trace order:3122-u8ks

## In plain words

**What it is.** R2 is Cloudflare's file storage. A project wants its agents to store video clips there without a person uploading each one. This design puts a small program, the *gateway*, at Cloudflare between our computers and the storage. A computer hands a clip to the gateway. The gateway checks a running count ("how full are we, how many operations this month"), then either stores the clip or says no. Think of a storage room with one attendant and one logbook: nobody carries a key, and everybody signs the same book.

**What it can reach.** Only the buckets the operator lists in its settings, one per project. In those it can read, add and delete files. It cannot make a bucket or open one to the public. It cannot reach our computers, the other websites, the domains or the GitHub account. The honest risk is that a fault in it could delete stored clips. So keep the originals somewhere else.

**What it costs.** Nothing while we stay in Cloudflare's free amounts, and the gateway stops us at half to four fifths of them. Past the free amounts, storage does **not** stop by itself: Cloudflare sends a bill. Forgetting one full 10 GB too much for a month would cost about 19 cents. The count in the gateway is there so that this does not happen.

**How to switch it off.** Three switches, from small to large:

1. One computer: turn off its access in the Cloudflare dashboard, or in the gateway's list. The others go on.
2. Everything: turn off the gateway's address. Agents then get "cannot store now, keep the file". Stored clips stay, and a web page with its own access still plays them.
3. For good: delete the gateway. The clips stay in the bucket until someone deletes the bucket.

**Is there a simpler way?** Yes: one of our computers holds the key and the logbook, and nothing runs at Cloudflare. It works only while that computer is on. [design.md](design.md), section 2, compares the two.

## Why

- Agents have read-only Cloudflare tools (`cloudflare.*`) and none for storage. The operator uploads each file by hand.
- The free amounts belong to the whole account. Five computers that each count for themselves and each stay under 5 GB can store 25 GB. One place must count for all.

## What changes

- A new tool family `r2.*` on the lane's MCP socket: `usage`, `list`, `get`, `put`, `pin`, `unpin`, `evict`, `delete`. Files go by path.
- First step: one computer (macuahuitl) holds the storage key in its vault and the ledger in its state folder. Films are made on that computer only.
- Later step, when a second computer uploads: one gateway Worker with a Durable Object that holds the ledger, and one credential per computer that can be withdrawn alone.
- Both sit behind the same `Store`, so agents see no difference.
- Metering, waiting, repeating and the refusal shape come from the shared gate (3124-ys7n).
- An eviction policy per project, in Git.
- The `cloudflare.*` family does not change. It stays GET-only.

## Not in this change

- Files over 95 MB, public buckets, the Infrequent Access class (it has no free amount), or making buckets.
- A queue that uploads later. The file stays where it is and the agent tries again.
- Quotas for other resources. They have their own change, `host-resource-quotas`, and share the refusal shape.
