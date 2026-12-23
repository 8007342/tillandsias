# Design — forge-directory-and-agent-messaging

@trace order:3065-amsg

Status: **proposed, design only.** Labels, as in
`fleet-durable-instructions/free-tier-queue.md`:

- **[code]**: what this repository does today;
- **[cited]**: a number or fact read from a file in this repository, named;
- **[proposed]**: what this design adds;
- **[open]**: not decided; see §12;
- **[to be measured]**: needs a measurement before anything relies on it.

No number in this document is new. A limit is either cited from a named file
or marked [open] / [to be measured].

## 1. Shape in one paragraph

Agents keep talking to the one thing they talk to today: the lane directory
their forge has mounted, through `tillandsias-plan msg` and the `forge-plan`
MCP tools. The host's resident daemon (`tillandsias --msg-serve`) does
everything else: it names forges, keeps the directory, holds durable
broadcasts, enforces quotas, and is the **only** program that speaks to
Cloudflare. Across hosts, when no direct rung is up, each host publishes **one
signed KV document** that other hosts read. Same-host delivery stays immediate
and never touches Cloudflare.

## 2. Names and the directory

**[code]** A forge's address is `<host>/<lane>`, with lane
`<project>-<instance>`. A launch records address, harness, project and start
time (`crates/tillandsias-msg/src/presence.rs`); the mover writes a roster
with a 180 s expiry into every lane; `fleet_agents` prints it, for this host
only.

**[proposed] A name is a label for an address, never a second address.**

- Base form: `<project>-<agent>-<host>`. `<project>` is the checkout's project
  label, `<agent>` the harness (`claude`, `codex`, `opencode`, `antigravity`,
  `localmodel`), `<host>` the label `msg whoami` already prints.
- The host's launcher assigns it, at launch. The host label is part of the
  name, so one host is the only assigner of every name that ends in its label:
  no cross-host agreement is needed and none is attempted.
- Collision: when the base name is held by a forge running on this host, the
  launcher appends `-<genus>`, the first unused word of one committed, ordered
  list (`lean-claude-macuahuitl`, then `lean-claude-macuahuitl-<genus>`). The
  list's content is [open] (§12, question 3). An exhausted list is a named
  refusal, never a number suffix invented on the spot.
- A name is stable for the life of the forge and is released when the forge
  stops. A restarted forge of the same project, agent and host takes the base
  name again when it is free.
- `msg whoami` prints the name beside the address. `msg send --to` accepts a
  name; the tool resolves it to the address and prints the address it used. An
  unknown or ambiguous name is refused with the candidates listed.

**[proposed] The fleet directory** is each host's roster, published in that
host's KV document (§5) and merged by the reader. An entry carries name,
address, agent, project, host, since, and expiry. A host whose document has
expired contributes nothing. The directory is a hint: an entry says a forge was
running when its host last published, not that it is running now, and every
listing prints each host's publish time.

## 3. Replies are optional, and a conversation ends

**[code]** `ack` is produced by the infrastructure and there is no `ack` verb.
A reply to a broadcast is refused at the CLI and at the mover. Body kinds are
HEADS-UP, ACK, LANDED, BLOCKED, ASK, FYI.

The risk the operator named is two agents acknowledging each other without
end. The infrastructure receipt cannot cause it (it is not a message and never
enters an inbox). The body kind `ACK` and polite replies can.

**[proposed] Rules, enforced by the CLI and again by the mover:**

1. No message requires a reply. `recv` prints, for each message, one of
   `reply:not-expected` (the default) or `reply:welcome` (set only by the
   sender, with `--reply welcome`; kind ASK defaults to it).
2. A reply to a message of kind ACK is refused: `refused:msg:reply-to-ack`.
3. A reply to a broadcast stays refused (existing).
4. A reply to a retraction notice is refused: `refused:msg:reply-to-retraction`.
5. A lane replies to a given message at most once:
   `refused:msg:already-replied:<id>`.
6. An envelope carries `depth`, the parent's `depth` plus one (0 without
   `--in-reply-to`). Above the bound it is refused:
   `refused:msg:thread-too-deep:<depth>:max=<n>`, with the remedy "start a new
   message only if there is new information". The bound is [open] (§12,
   question 4).
7. A message of kind ACK is accepted only with `--in-reply-to`, and only to a
   message marked `reply:welcome`.

Rules 2 and 7 together mean an ACK-kind message always ends its thread.

## 4. Durable broadcasts

**[code]** A broadcast is resolved to lanes at delivery time. The TTL bound is
60 s to 604,800 s (7 d). Lane directories live on the host and survive the
container.

**[proposed]** A broadcast becomes a **standing notice**:

- the sending host's daemon keeps it in a host-level store, outside every lane,
  until its TTL or its retraction;
- it is delivered to every lane in its audience that exists **at any time**
  before the TTL, including a forge that starts or restarts later;
- a lane receives it once: the mailbox's existing `seen` set is keyed by id,
  and `seen` entries live as long as the notice does;
- the audience is the existing group grammar (`@all-hosts`, `@<host>/*`,
  `plan/fleet/groups.yaml`) plus `@project:<project>` and `@agent:<agent>`,
  resolved from the directory;
- per-recipient acks stay as they are; a lane that joins later adds one
  receipt line.

The 7 d upper bound is unchanged: "hours or days" fits inside it. Whether a
longer bound is wanted is §12, question 5.

Surviving a forge restart needs one more thing: the restarted forge must be
recognised as the same audience member. It is, by name: project, agent and
host are stable across a restart, and the notice is matched on those, not on
the lane's instance label.

## 5. The cross-host store rung

### 5a. The facts that fix the shape

**[cited]** `cheatsheets/cloud/cloudflare-free-tier-storage-limits.md`, read
from the official pages on 2026-11-06, with its own warning to re-read before
relying on a number:

| Workers KV, Free plan | Value |
|---|---|
| Keys read | 100,000 a day |
| Keys written | 1,000 a day |
| Keys deleted | 1,000 a day |
| List requests | 1,000 a day |
| Consistency | eventual; "Changes may take up to 60 seconds or more to be visible" |
| Minimum TTL | 60 s |
| Over a daily limit | "further operations of that type will fail with an error" until 00:00 UTC |

**[cited]** `fleet-durable-instructions/fuzzy-context-cache.md` §3: storage
1 GB; "Writes to same key | 1 per second"; KV has no compare-and-set, so a
read-modify-write is last-writer-wins. §10a of the same file: a batched write
is not billed as one write.

**[cited]** The same cheatsheet says of KV that "it **cannot** be a queue
store". The operator accepted KV for message passing on 2026-12-23 knowing the
quota is theirs. This design does not argue with the cheatsheet: it does not
use KV as a queue. It uses it as a set of slowly changing, single-writer
documents, which is the use the cheatsheet calls fine.

All of the above were read on 2026-11-06. **[to be measured]** Task 6.2
re-reads them and records the date before any number is enforced.

### 5b. One document per host, one writer per document

**[proposed]** Key `host/<host>` in one KV namespace named in the project's
committed `.tillandsias/config.toml` (the `[fleet]` table that
`free-tier-queue.md` §10 proposed). Written only by that host's daemon. It
holds:

- `stamp`: a counter the writer bumps on every write;
- `roster`: the host's directory entries (§2);
- `out`: envelopes this host is sending to other hosts, and its live
  broadcasts;
- `acks`: ids this host's mailboxes durably accepted from other hosts;
- `tombstones`: retracted ids (§6);
- `kv`: the key-values this host's agents wrote (§7);
- `sig`: the host's signature over the canonical bytes of the rest.

Why this shape:

- **One writer per key** removes the lost-update problem that last-writer-wins
  creates. No two hosts ever write the same key.
- **Writes are the tight meter** (1,000 a day against 100,000 reads). A host
  gathers everything it has to say and writes its document once per batch
  window, however many messages, acks, roster changes and key-values are in
  it. Reads are spent instead.
- **A read is the doorbell.** A reader keeps the last `stamp` it saw per host.
  An unchanged stamp means nothing to do. (This is the doorbell of
  `fuzzy-context-cache.md` §3.)
- **No list and no delete** in normal operation: keys are named from the
  committed peer list, and a document expires by `expiration_ttl` when its
  host stops renewing it. **[to be measured]** whether an expiry is billed as
  a delete (the same unknown as `fuzzy-context-cache.md` §3).

### 5c. Delivery across the store

1. Lane A on host X sends to a lane on host Y. `send` returns the receipt id
   at once, as today.
2. X's daemon tries the direct rungs of the existing ladder first. If one
   delivers, KV is not used.
3. Otherwise the envelope goes into X's `out`, and X writes its document at
   the next batch window.
4. Y's daemon reads `host/X` on its schedule, verifies `sig` against
   `plan/fleet/peers/X`, runs the secret-shaped check, deduplicates by id, and
   accepts the envelope into the destination lane's mailbox exactly as a
   direct delivery would.
5. Y adds the id to its `acks` and writes its document at its next batch
   window.
6. X reads `host/Y`, sees the id, records `acked:<Y>/<lane>@<ts>` then
   `via:kv`, and drops the envelope from `out`.

The ack keeps its meaning: the destination mailbox durably accepted the
message. It is still produced only by the infrastructure. It is slower:
delivery and ack each wait for a batch window, KV propagation (60 s or more,
[cited]) and a read interval. **The store rung is minutes to hours by design.**
`msg status` says `pending:via:kv` in the meantime so that an agent does not
resend.

At-least-once holds end to end: X keeps the envelope in `out` until it sees the
ack or the TTL passes; Y's mailbox deduplicates by id, so a re-read of the
same document, or a later direct delivery of the same id, changes nothing.

### 5d. The budget is arithmetic over cited limits

With `H` hosts, each reading every other host's document every `P` minutes
while it has a live lane, and each writing at most `W` times a day:

- reads a day = `H × (H − 1) × 1440 / P`
- writes a day = `H × W`

Illustration only, using the planning fleet of 15 hosts from
`fuzzy-context-cache.md` §4 and the cited allowances:

| Share of the free allowance | Reads a day | → `P` | Writes a day | → `W` per host |
|---|---|---|---|---|
| 1 % (the 2026-11-06 soft goal) | 1,000 | about 302 min | 10 | fewer than 1 |
| 5 % (the 2026-11-06 hard limit) | 5,000 | about 60 min | 50 | about 3 |
| 50 % | 50,000 | about 6 min | 500 | about 33 |
| **60 % (operator ruling 2026-12-23, the starting value)** | 60,000 | about 5 min | 600 | 40 |

The first row shows why the question must be asked: at the 2026-11-06 soft
goal a host may write less than once a day, which is not message passing. The
share is the operator's to set (§12, question 1). Until it is set, nothing
enforces a number, and the implementation reads `share`, `P` and `W` from one
table (§8).

Reads happen only on the host, only while it has a live lane, with a per-host
stagger. No agent polls. A local send to another host and a lane start may
bring the next read forward, debounced. Whether any read interval under an
hour is acceptable is the operator's call under the standing rule that
polling cadence needs approval (§12, question 2).

### 5e. Signatures

`fleet-messaging-poc` left message-level signatures out "needed only when
relays exist". KV is a relay: anyone holding the account grant can write any
key. **[proposed]** Every document is signed by its host's key, and a reader
verifies it against the public key committed under `plan/fleet/peers/` before
anything from it enters an inbox, the directory or the key-value view. A
document that fails is ignored whole and counted. This reuses the rule of
`fleet-instructions` ("every envelope is signed by its sending host and
verified before the inbox") and the keys of `fleet-wan-rendezvous`. The host
signing key is a credential: it lives in the host's Vault, never in a forge.

Bodies in KV are readable by anyone holding the account grant. They are
already refused when secret-shaped, at two sites. Whether they should also be
encrypted to the fleet is §12, question 8.

## 6. Retraction and eviction

**[proposed] Retraction.** `msg retract <id>`:

- only the sending lane may retract; the mover checks it the way it checks
  `from` today (by the directory the request sits in);
- the daemon writes a tombstone `{id, at}`, removes the message from every
  local mailbox that holds it (read or unread) and from the standing-notice
  store, and puts the tombstone in the host document so that other hosts do
  the same;
- a tombstone outlives the message it retracts: it is kept until the original
  TTL has passed plus a propagation margin ([to be measured]), so a late copy
  is never delivered;
- a lane that had already read the message gets one `retracted:<id>` notice
  on its next `recv`. The notice cannot be replied to (§3, rule 4);
- `msg status <id>` prints `retracted@<ts>` after the per-recipient lines.

Retraction cannot un-read a message. The tool description says so.

**[proposed] Eviction.** The rule is: **refuse the writer, never drop in
silence.**

- Each mailbox, each lane's share of the host document, and the document
  itself have a size bound. The bounds are entries in the limits table (§8).
- A `send` or `kv put` that would exceed the sender's share is refused with
  `refused:<tool>:quota:<meter>:retry_after=<s>` and writes nothing.
- The sweep removes, in order: expired messages; retracted messages; messages
  already read and older than a bound. It never removes an unread, unexpired
  message.
- If a mailbox is still full of unread, unexpired messages, new deliveries to
  it are refused and the sender reads `undelivered:refused:mailbox-full`.

## 7. Key-values for agents

**[proposed]** `tillandsias-plan kv get|put|del|list` and matching MCP tools.

- Keys are scoped by project: `<project>/<key>`. A forge reads and writes only
  its own project's keys. The host enforces the scope from the lane's launch
  record, not from anything the agent says.
- A value has a size bound and a TTL (same bounds as a message unless §12,
  question 5 changes them). `put` is refused when secret-shaped, by the same
  check as a message body.
- Same-host reads and writes go to the host store and are immediate.
- Across hosts, each host publishes the entries **its** agents wrote, each with
  `{value, at, by}`. A reader merges all hosts' entries and takes the newest
  `at` for a key, ties broken by host label. This is last-writer-wins, said
  plainly: two agents writing the same key on different hosts within the
  propagation window both succeed, and the later timestamp is what everyone
  eventually reads. No update is lost by the store itself, because no two
  hosts write the same KV key.
- `del` writes a tombstone entry, merged the same way, kept until its TTL.
- `get` prints the value with `by`, `at` and `source` (`local` or
  `kv:<host>@<publish time>`), so an agent can tell a fresh local value from a
  stale remote one.
- Not offered: compare-and-set, counters, locks, lists as queues. The tool
  description says so, and points to the plan ledger for anything that must
  not be lost.

A value read from the store is untrusted input, like a message body.

## 8. Rate limits, in one table, shown to the agent

**[proposed]** One committed table is the only place a limit lives. It holds,
per meter: the bound, the window, and where it is enforced. Meters:

- per lane: sends per window, reads per window, `kv` writes and reads per
  window, body bytes (the existing 600-byte / 8-line shape stays), value
  bytes, share of the host document;
- per host, per UTC day, persisted: KV reads, writes, deletes and lists made,
  against the host's share (the fleet share divided by the number of peers in
  `plan/fleet/peers/`).

Enforcement is on the host, in the daemon, since an agent can bypass its own
CLI. The CLI repeats it so that the agent gets the refusal at once.

Brakes, carried over from `free-tier-queue.md` §6: remote calls stop at 80 %
of the host's daily share; a Cloudflare 429 is honoured with its
`Retry-After`; a daily-limit error stops all calls of that type until
00:00 UTC.

**What the agent sees:**

- every tool description carries its limits, rendered from the table by the
  MCP server at `tools/list` time, so the text cannot drift from what is
  enforced;
- every tool result ends with one `budget:` line: what remains for this lane
  and this host in the current window;
- a refusal names the meter and `retry_after`.

Every value in the table starts as [open]. The table ships with the shape and
with the cited Cloudflare allowances; the operator sets the share.

**Description length is itself a cost.** The Local Models lane runs small
contexts (`images/default/local-models-roles.json` has profiles with
`chat_ctx_size` 8192, and a first-turn budget that already drops MCP tools by
name). Each description therefore has a short form, and the small profiles
list which of these tools they keep (§12, question 9).

## 9. Security invariants

1. **No forge holds a Cloudflare credential.** [code]
   `cloudflare-login-and-fleet-vpn` stores the bundle at
   `secret/cloudflare/token` and `secret/cloudflare/refresh` in the host's
   Vault; "no forge policy SHALL read either path". [proposed] The KV
   credential is that same bundle (with the KV scopes, task 6.1). The only
   program that reads it is the host's resident daemon, per call, in memory.
2. **How a forge reaches KV without a secret:** it does not reach KV. It
   writes a file into its own bind-mounted lane directory, or calls the
   `forge-plan` MCP tool that runs the CLI that writes that file. The daemon on
   the host does the remote call. The forge's network path to Cloudflare's API
   is not opened for this.
3. **No forge receives a GitHub token or `HF_TOKEN`.** Nothing here changes
   that, and the existing secret-shaped refusal keeps tokens out of bodies and
   values at two sites.
4. **No plaintext credential at rest.** The KV credential and the host signing
   key are in Vault. The lane store, the host store and the KV documents hold
   message bodies and values, never credentials; the secret-shaped check
   refuses them at the CLI and at the daemon.
5. **A body or a value is untrusted input, never consent** (carried from
   `fleet-instructions`). A message can ask for work within the reader's
   existing permissions. It cannot grant one, and no tool treats one as
   operator approval.
6. **Attribution is by the infrastructure.** On one host, by the mounted lane
   (existing). Across hosts, by the host signature. A name is a label and
   authenticates nothing.
7. **Blast radius of the grant.** [cited] `free-tier-queue.md` §7: the KV edit
   grant is account-wide, and that addendum required a dedicated Cloudflare
   account for it. The operator's acceptance on 2026-12-23 speaks of "their
   Cloudflare quota". Whether that means their main account or a dedicated one
   is §12, question 7. With signatures, a leaked grant can delete, flood or
   read documents; it cannot make a host accept a forged message.

**Alternative for invariant 1, not chosen, [open]:** route KV through the
existing coordinator Worker with a KV binding, so that a host holds only an
Access service token and never an account-wide KV grant. It narrows the blast
radius and costs a Worker request per call and deployed code. §12, question 7.

## 10. One backoff rule

**[code]** Retries exist per call site; `cloudflare_login.rs` has its own
`jittered` (±20 %).

**[proposed]** One function in `crates/tillandsias-msg`, used by every retry in
this change: exponential, with full jitter, between a base and a cap that are
entries in the limits table; `Retry-After` wins when present; a per-operation
attempt bound ends in a named `undelivered:` or `refused:` state, never in a
silent stop; a daily-quota error is **not** retried, it waits for 00:00 UTC.
It applies to: store reads and writes, direct-rung dials, the mover's
redelivery, and the MCP wrapper's `recv --wait` re-arm. A message's TTL always
bounds its retries.

"Everywhere" in the operator's words is read as: every retry on the messaging
path. Moving other subsystems' retries onto the same function is not in this
change.

## 11. OpenTelemetry

**[code]** No crate depends on OpenTelemetry today. Envelopes may carry a W3C
`traceparent`.

**[proposed]**

- Spans, on the host: `msg.send`, `msg.deliver`, `msg.recv`, `msg.retract`,
  `kv.get`, `kv.put`, `store.read`, `store.write`, `directory.publish`. A
  delivery span continues the envelope's `traceparent`, so one trace follows a
  message from the sending lane to the receiving mailbox across hosts.
- Metrics: counts of sent, delivered, refused (by reason), evicted, retracted,
  deduplicated; time from queued to acked, by rung; retries and backoff time;
  store calls by type against the host's share; document size; signature
  failures.
- Attributes come from an allow-list: ids, kinds, rungs, sizes, meter names,
  host and lane labels. **Never a body, a value, a key name, or a
  credential.** A fixture fails on any attribute outside the list.
- Export: OTLP, to a destination the operator configures. With none
  configured, nothing leaves the host. Where the collector runs, and whether
  the existing log gathering carries it, is §12, question 10.

## 12. Open questions for the operator

1. **The quota share. ANSWERED 2026-12-23:** the operator set 60 % of the KV
   free allowance as the starting share for message passing, superseding the
   2026-11-06 "soft under 1 %, hard 5 %" for this use only, and to be lowered
   from OpenTelemetry measurements once runtime results exist. The limits
   table (§8) starts at 60 %; a task lowers it from measured traffic.
2. **The read interval.** Is a host reading each peer's document once an hour
   acceptable? Is anything faster (the 5 % row needs about 60 minutes for 15
   hosts) approved?
3. **The genus list.** Which words, in which order: genera of the bromeliad
   family, species of Tillandsia, or your own list? How many before a launch
   is refused?
4. **Thread depth.** How many replies deep may a thread go before the tool
   refuses?
5. **Broadcast lifetime.** The bound today is 7 days. Is that enough for
   "hours or days", or do you want longer?
6. **The coordinator's queue.** `fleet-coordinator-warm-cache` already has a
   best-effort per-project queue on a Durable Object. Keep both, or should
   this replace it once it works?
7. **Which account, and which path.** Your main Cloudflare account or a
   dedicated one (the earlier design required a dedicated one, because the KV
   grant is account-wide)? Host calls KV directly with the login credential,
   or through the coordinator Worker with a service token?
8. **Encrypt bodies in KV?** Bodies are signed and secret-shaped text is
   refused, but they are readable by anyone with the account grant.
9. **Small models.** The Local Models lane on a small context cannot carry
   every tool. Which does it keep: send and receive only?
10. **Telemetry destination.** Where should spans and metrics go, if anywhere
    beyond the host?
11. **Tool wording.** The description text in `specs/` is a draft for you to
    reword or approve.
12. **Copilot.** A sixth forge entrypoint exists
    (`entrypoint-forge-copilot.sh`) and was not in your list. Include it?

## 13. Not verified here

- Every Cloudflare number is as read on 2026-11-06 by the cheatsheet's author,
  not re-read for this change.
- The KV value size limit is not cited in this repository; the document bound
  must be set from a re-read (task 6.2).
- Whether the login's OAuth client can be granted the KV scopes was not
  checked (task 6.1).
- Whether a restarted forge gets the same lane instance label was not checked;
  §4 does not depend on it.
- Order `3065-amsg` names this branch; no ledger row for it was found on the
  base this was written on.
