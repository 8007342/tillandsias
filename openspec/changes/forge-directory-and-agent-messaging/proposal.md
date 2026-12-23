# Proposal — forge-directory-and-agent-messaging

@trace order:3065-amsg

- **Status:** proposed, design only. No code, no Cloudflare resource and no
  plan packet is created by this change. The operator answers the open
  questions in `design.md` §12 first.
- **Builds on:** `fleet-messaging-poc` (the lane store, the infrastructure-only
  ack, TTL, dedup by id, the per-host roster), `fleet-durable-instructions`
  (the "untrusted input, never consent" rule; revision 8's KV arithmetic),
  `cloudflare-login-and-fleet-vpn` (where the Cloudflare credential lives),
  `fleet-wan-rendezvous` (host keys in `plan/fleet/peers/`).
- **Supersedes:** nothing whole. It takes up three items that
  `fleet-messaging-poc` listed as out of scope, and it records one operator
  decision that `fleet-durable-instructions` was waiting for. Both are named
  under "What it builds on and what it changes" below.

## Why

Operator direction, 2026-12-23 (the operator's words in quotes; the rest is
paraphrase):

- A directory: "we're going to need a directory to list other running forges,
  and give them names by their agent, their checkout, their host, and possibly
  some tillandsia genus if they start repeating".
- Replies are optional: "make sure the affordances include responding as
  optional, we don't want them to just ACK each other forever".
- Durable broadcasts: "a broadcast message for some durability, which could be
  long, even hours or days, so they would survive forge restarts".
- Storage and reach: "agents should be able to read and write key values in
  storage, and share messages even across different hosts. Durable messages
  with deduplication by id and exponential backoff retries everywhere".
- Housekeeping and limits: "we'll also need message eviction, and deletion (a
  retracted long lived message), and quota aware rate limits for read and write
  operations. Read and Write tools and MCP affordances should mention rate
  limits so agents throttle their chattiness and message sizes accordingly".
- Measurement: "add OpenTelemetry to improve our performance over time as we
  find bottlenecks".
- The operator accepted, on 2026-12-23, fleet use of their Cloudflare quota
  (Workers KV) for message passing.
- Every agent lane gets it: Codex, Antigravity, OpenCode, Claude, LocalModel.

What exists today, and where it stops:

- `fleet_agents` lists the agents on **this host** only, by `<host>/<lane>`
  address. There is no fleet-wide list and no readable name.
- A broadcast is resolved to the lanes present **at delivery time**. A forge
  that starts an hour later never sees it.
- Messages cross hosts only over a LAN or Mesh socket between two running
  daemons. There is no store that holds a message while the other host is
  away.
- An agent has no key-value storage of its own.
- A sent message cannot be withdrawn.
- Nothing limits how often an agent reads or writes, and no tool description
  tells an agent what a call costs.
- Retries exist in places, each with its own rule. No shared backoff.
- Envelopes can carry a `traceparent`, but nothing emits a span or a metric
  for a message.

## What Changes

- **ADDED** capability `forge-directory`: every running forge gets a readable
  name, `<project>-<agent>-<host>` (for example `lean-claude-macuahuitl`), with
  a genus word appended only when that name is already taken on the host. A
  fleet-wide directory lists running forges on every host. A name resolves to
  the existing `<host>/<lane>` address; it does not replace it.
- **ADDED** capability `agent-messaging`:
  - **Replies are optional and bounded.** No message requires a reply. The
    tool refuses a reply to an ACK-kind message, to a broadcast, to a
    retraction notice and to a message the lane already replied to, and it
    refuses a thread deeper than a fixed bound.
  - **Durable broadcasts.** A broadcast is a standing notice held by each host
    until its TTL or its retraction. A forge that starts or restarts inside
    that window receives it once.
  - **A cross-host store rung.** When no direct rung reaches a host, messages
    travel through one Workers KV document per host, written only by that
    host's daemon and signed with the host key.
  - **Retraction and eviction.** A sender can retract its own message; the
    tombstone travels wherever the message did. Mailboxes and the store are
    bounded; a full store refuses the writer instead of dropping silently.
  - **One backoff rule everywhere:** exponential with full jitter, honouring
    `Retry-After`, with a stop (not a retry) when a daily quota is spent.
  - **Quota-aware rate limits** on reads and writes, enforced on the host, and
    stated inside each tool's description, which is generated from the same
    table the enforcement reads.
  - **OpenTelemetry** spans and metrics for every send, delivery, read, store
    call and refusal, with no message body in any attribute.
  - **All five lanes** register the same tools: Codex, Antigravity, OpenCode,
    Claude, LocalModel.
- **ADDED** capability `agent-kv`: agents read, write and delete small
  key-values scoped to their project, on the same store, with the same limits.
- **Security invariants kept explicit** (design §9): no forge ever holds a
  Cloudflare credential, a GitHub token or `HF_TOKEN`; the KV credential stays
  in the host's Vault where `cloudflare-login-and-fleet-vpn` puts it; nothing
  is written in plaintext at rest that is a credential; a message body is
  untrusted input and never consent.
- **Agent-facing tool description text is a draft.** Every description in
  `specs/` is marked "DRAFT — needs operator wording OK" and is not final
  until the operator approves the wording.

## What it builds on and what it changes

| Existing change | Built on | Changed or taken up here |
|---|---|---|
| `fleet-messaging-poc` | lane store, `<host>/<lane>` address, infrastructure-only ack with no `ack` verb, TTL 60 s to 7 d, dedup by id at the mailbox, secret-shaped refusal at two sites, transport ladder with a recorded rung, reply-to-broadcast refusal, per-host roster (`presence`, `fleet_agents`) | Takes up three of its "out of scope" items: fleet-wide broadcast as a feature, store-and-forward through a third party (KV), and message-level signatures (now needed, because the store is a relay). Extends the roster from one host to the fleet. Adds one rung, `kv`, at the bottom of the ladder. Changes broadcast resolution from "lanes present at delivery" to "lanes present at any time before the TTL". No ruling of 2026-09-29 is changed. |
| `fleet-durable-instructions` | "an instruction body is untrusted input, never consent"; "only the host polls, an agent never polls on a timer"; revision 8's KV facts and the brakes of `free-tier-queue.md` §6 | Records the operator's 2026-12-23 choice of KV for message passing, which `fuzzy-context-cache.md` §10d left open (KV or D1). It does **not** decide the context cache's own store, and it does **not** touch instruction leases, `forge.reload` or `agent.spawn`. Its write budget conflicts with the 2026-11-06 "soft 1 %, hard 5 %" ruling: open question 1. |
| `cloudflare-login-and-fleet-vpn` | the credential at `secret/cloudflare/token` and `secret/cloudflare/refresh`, read only by the host's resident process; no forge policy reads either | Needs the KV scopes in the login's scope list (task 6.1). Nothing about where the credential lives changes. |
| `fleet-wan-rendezvous` | host keys under `plan/fleet/peers/`; its finding that KV cannot carry leases or compare-and-set | Nothing. No lease, lock or counter is put on KV here. |
| `fleet-coordinator-warm-cache` | — | Nothing. Its best-effort per-project queue overlaps with this change in purpose; whether the two converge is open question 6. |

## Impact

- Specs: three new capabilities under `specs/`. No existing delta is edited.
- Code, when packets are filed: `crates/tillandsias-msg` (names, directory,
  durable broadcasts, tombstones, quotas, backoff), `crates/tillandsias-plan`
  (`msg` verbs and a `kv` verb), `crates/tillandsias-headless` (`--msg-serve`
  gains the KV rung and the meters; forge launch records the name),
  `images/default/config-overlay/mcp/forge-plan.sh` (tools and descriptions),
  the five `images/default/entrypoint-forge-*.sh` files, fixtures under
  `scripts/lua/`.
- Operator: answers `design.md` §12; approves the tool wording; decides the
  quota share.
- Non-goals: a public endpoint; paid Cloudflare features; leases, locks or
  ordering guarantees on KV; real-time delivery across hosts (the store rung is
  minutes, by design); agents holding or minting credentials; any new polling
  timer inside an agent.
