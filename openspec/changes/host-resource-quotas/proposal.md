# Proposal — host-resource-quotas

Status, 2026-12-31: **the operator asked for it to be built** (relayed by the coordinator): use from forges is "auto metered, auto throttled", with "auto retries with exponential backoff, friendly errors and retry messages". Slices are in [tasks.md](tasks.md).

Not approved yet, so not done: the extra Cloudflare read permission, and any automatic deletion.

@trace order:3122-d2zv

## In plain words

Each computer already knows many of its own numbers: free memory, who has the graphics chip, how full the disk is, how many GitHub and Cloudflare minutes are used. Each number has its own tool, its own rule and its own way to say no. This change puts one judge in front of them. When an agent asks for something big, the host looks at the number, looks at that project's share, and answers: go ahead, wait a moment, or not now and here is what to do instead.

It is not a new monitor. It is one rule and one answer on top of the measurements that exist.

## Why

- Operator, 2026-12-31, relayed: one place on the host that knows every load and quota, and judges each request before it runs.
- On 2026-12-30 one project's folders nearly filled a shared drive. No rule compared a project with its share, so nobody was told until it was almost full.
- One repository's GitHub Actions cache is at about 92% of its limit. The number exists in `cloud.usage`. Nothing acts on it.
- An agent meets different refusals today: `busy` with `retry_after_seconds`, exit 75, `refused:disk-low`, a queue position, `unavailable: permission-missing`. Each has to be learned.

## What changes

1. **One pure function decides:** allow, throttle, exhausted or unknown, from a reading, a project's share and the clock.
2. **One answer** for every "no", with what the agent can do instead.
3. **A share per project and resource,** in percent, that the operator can change and an agent cannot.
4. **Disk joins** the measured resources. It is the first slice.
5. The existing owners (`job_queue`, `gpu_queue`, `load_admission`, `cloud.usage`) keep their measurements and rules. They only answer in the shared shape.

## Not in this change

- A second memory or graphics queue, a background poller, or a new container.
- A hard limit on what a program writes inside a forge. See design.md, section 5, for what that means.
- Anything that writes to GitHub or Cloudflare. R2 storage has its own change, `r2-storage-tools`, and its ledger is at the place that change decides.
