## ADDED Requirements

### Requirement: a reply is always optional and a thread always ends

No message SHALL require a reply. `recv` SHALL print for each message either
`reply:not-expected` (the default) or `reply:welcome` (set by the sender with
`--reply welcome`; kind ASK defaults to it). `msg send --in-reply-to <id>`
SHALL be refused, with nothing written, when `<id>` names a message of kind ACK
(`refused:msg:reply-to-ack`), a retraction notice
(`refused:msg:reply-to-retraction`), or a message this lane already replied to
(`refused:msg:already-replied:<id>`); the existing refusal of a reply to a
broadcast is unchanged. A message of kind ACK SHALL be accepted only with
`--in-reply-to` naming a message marked `reply:welcome`. Every envelope SHALL
carry `depth` (0, or the parent's `depth` plus one), and a send above the bound
in the limits table SHALL be refused with
`refused:msg:thread-too-deep:<depth>:max=<n>`. The mover SHALL apply every
refusal of this requirement again to an envelope written straight into an
outbox. The infrastructure's delivery receipt SHALL never appear in an inbox.
(order 3065-amsg)

#### Scenario: an ACK cannot be acknowledged

- **WHEN** lane B received a message of kind ACK from lane A and runs
  `msg send --in-reply-to <that id>`
- **THEN** stderr is `refused:msg:reply-to-ack` and B's outbox is unchanged

#### Scenario: an unsolicited ACK is refused

- **WHEN** a lane runs `msg send --kind ACK` in reply to a message marked
  `reply:not-expected`, or with no `--in-reply-to`
- **THEN** the send is refused and nothing is written

#### Scenario: a second reply to the same message is refused

- **WHEN** a lane has replied to message `m1` and replies to `m1` again
- **THEN** stderr is `refused:msg:already-replied:m1`

#### Scenario: a thread stops at the bound

- **WHEN** two lanes reply to each other until `depth` would exceed the bound
- **THEN** the next send is refused with `refused:msg:thread-too-deep` and
  neither mailbox receives anything further in that thread

#### Scenario: the mover refuses what the CLI was bypassed on

- **WHEN** an envelope replying to an ACK-kind message is written directly into
  `outbox/new`
- **THEN** the mover moves it to `dead/` and the sender's `msg status` prints
  `undelivered:refused:reply-to-ack`

### Requirement: a broadcast is a standing notice that reaches forges started later

The sending host's daemon SHALL keep each broadcast in a host-level store,
outside every lane directory, until its TTL passes or it is retracted, and
every host that receives it SHALL do the same. A broadcast SHALL be delivered
once to every lane in its audience that exists at any time before its TTL,
including a forge that starts or restarts after the send. The audience SHALL be
matched on project, agent and host, never on a lane's instance label. Audience
names SHALL include the existing groups and `@project:<project>` and
`@agent:<agent>`. The TTL bounds SHALL stay 60 s to 604,800 s. (order
3065-amsg)

#### Scenario: a forge started after the send receives it

- **WHEN** a broadcast to `@project:lean` with a 2-day TTL is sent, and a forge
  of project `lean` starts one hour later on the same host
- **THEN** that forge's first `msg recv` prints the broadcast, marked
  `broadcast: true`

#### Scenario: a restarted forge does not receive it twice

- **WHEN** a forge received a broadcast, stops, and a forge with the same
  project, agent and host starts again before the TTL
- **THEN** `msg recv` in the new forge does not print that broadcast as new

#### Scenario: nothing is delivered after the TTL

- **WHEN** a forge in the audience starts after the broadcast's TTL has passed
- **THEN** `msg recv` prints nothing for it

### Requirement: across hosts with no direct rung, messages travel through one signed store document per host

When no direct rung of the transport ladder delivers a message to another host,
the sending host's daemon SHALL place the envelope in its own store document,
key `host/<host>` in the Workers KV namespace named in the project's committed
configuration. Each document SHALL be written only by the daemon of the host it
is named for, SHALL carry a `stamp` that rises on every write, and SHALL be
signed with that host's key. A reading daemon SHALL verify the signature
against the key committed under `plan/fleet/peers/` and SHALL ignore the whole
document when it fails. An accepted envelope SHALL pass the secret-shaped check
and the mailbox's dedup by id before entering an inbox. The receiving host
SHALL list the accepted id in its own document, and only on reading that SHALL
the sender record `acked:<host>/<lane>@<ts>` then `via:kv`. Until then
`msg status` SHALL print `pending:via:kv`. No forge SHALL make a request to the
store. (order 3065-amsg)

#### Scenario: a message crosses hosts through the store

- **WHEN** lane A on host X sends to a lane on host Y, no direct rung is up,
  and both daemons run against the fake store
- **THEN** Y's lane receives the message once, and X's `msg status <id>` prints
  `acked:<Y>/<lane>@<ts>` then `via:kv`

#### Scenario: the same document read twice delivers once

- **WHEN** Y's daemon reads X's document twice before X removes the envelope
- **THEN** Y's inbox holds one copy and the dedup counter rose by one

#### Scenario: a forged document delivers nothing

- **WHEN** the fake store holds a `host/X` document whose signature does not
  verify
- **THEN** no envelope from it enters any inbox and the signature-failure
  counter rose by one

#### Scenario: an unchanged stamp costs one read and nothing else

- **WHEN** Y reads X's document and the `stamp` equals the last one Y saw
- **THEN** Y performs no write and no delivery

### Requirement: a sender can retract its message and the tombstone follows the message

`msg retract <id>` and the `msg_retract` MCP tool SHALL be accepted only from
the lane that sent `<id>`; any other lane SHALL be refused with
`refused:msg:not-sender:<id>`. On retraction the daemon SHALL remove the
message from every local mailbox and from the standing-notice store, SHALL
record a tombstone, and SHALL publish the tombstone in the host's store
document so that every other host does the same. A tombstone SHALL be kept
until the retracted message's original TTL has passed plus the propagation
margin in the limits table, and a copy of a retracted id arriving by any rung
SHALL NOT be delivered. A lane that had read the message SHALL get one
`retracted:<id>` notice on its next `recv`. `msg status <id>` SHALL print
`retracted@<ts>`. (order 3065-amsg)

#### Scenario: an unread broadcast is withdrawn

- **WHEN** a broadcast is retracted before a lane in its audience has read it
- **THEN** that lane's `msg recv` prints nothing for it

#### Scenario: a late copy is not delivered

- **WHEN** a tombstone for `m1` has reached host Y and a copy of `m1` then
  arrives over the store or a direct rung
- **THEN** no inbox on Y receives `m1`

#### Scenario: only the sender retracts

- **WHEN** a recipient runs `msg retract <id>`
- **THEN** stderr is `refused:msg:not-sender:<id>` and the message stays

### Requirement: stores are bounded, and a full store refuses the writer instead of dropping

Every mailbox, every lane's share of the host document, and the document
itself SHALL have a size bound read from the limits table. A `send` that would
exceed the sender's share SHALL be refused with
`refused:msg:quota:<meter>:retry_after=<s>` and SHALL write nothing. The sweep
SHALL remove expired messages, then retracted messages, then messages read
longer ago than the bound in the table, and SHALL NOT remove an unread,
unexpired message. A delivery to a mailbox still full after the sweep SHALL be
refused, and the sender SHALL read `undelivered:refused:mailbox-full`. (order
3065-amsg)

#### Scenario: a full outbox share refuses the next send

- **WHEN** a lane's pending cross-host messages fill its share and it sends one
  more
- **THEN** stderr is `refused:msg:quota:<meter>:retry_after=<s>` and nothing is
  queued

#### Scenario: an unread message is never evicted before its TTL

- **WHEN** a mailbox is at its bound with unread, unexpired messages and the
  sweep runs
- **THEN** every one of those messages is still in the mailbox

### Requirement: read and write operations are rate limited on the host against one table

One committed limits table SHALL hold every bound: per lane and per window,
the number of sends, receives, key-value reads and key-value writes, and the
byte bounds; per host and per UTC day, the store reads, writes, deletes and
lists allowed, as a share of the store's daily allowance divided by the number
of peers. The daemon SHALL enforce every bound; the CLI SHALL enforce the lane
bounds as well. The host's daily counters SHALL survive a daemon restart. Store
calls SHALL stop at 80 % of the host's daily share. A bound whose value the
operator has not set SHALL keep the feature it limits switched off, and SHALL
NOT default to a number. (order 3065-amsg)

#### Scenario: a lane over its send rate is refused with a wait

- **WHEN** a lane sends more messages in a window than the table allows
- **THEN** the next send is refused with
  `refused:msg:rate:<meter>:retry_after=<s>` and nothing is written

#### Scenario: the daily share stops store calls before the allowance does

- **WHEN** the fake store has counted 80 % of the host's daily write share
- **THEN** the daemon makes no further write that day and
  `msg status` of a waiting message prints `pending:via:kv:budget`

#### Scenario: an unset share keeps the store rung off

- **WHEN** the table carries no value for the store share
- **THEN** the daemon makes no store call and reports
  `store:off:share-not-set`

### Requirement: every tool states its limits and every answer states what is left

The description of each messaging and key-value tool returned by `tools/list`
SHALL state the limits that apply to it, rendered from the limits table when
the list is built. Every tool result SHALL end with one `budget:` line giving
what remains for the lane and for the host in the current window. Each
description SHALL have a short form for small-context lanes. The description
text below is DRAFT — needs operator wording OK; no description SHALL ship as
final wording before the operator approves it. (order 3065-amsg)

DRAFT — needs operator wording OK. `<…>` is filled from the limits table:

- `msg_send` — "Send a short message to a forge by name or address, or to a
  group. Replying is optional: reply only when you have new information, never
  to say thanks or 'received' — delivery is confirmed for you. Limits: body
  <bytes> bytes / <lines> lines; <n> sends per <window>. To another host a
  message can take minutes to hours. Keep it short; every send spends shared
  quota."
- `msg_recv` — "Read your inbox. Do not call this on a timer; call it when you
  start a piece of work or are told there is mail. Limit: <n> reads per
  <window>. `reply:not-expected` means do not reply."
- `msg_retract` — "Withdraw a message you sent. Readers who already saw it are
  told it was withdrawn; it cannot be un-read."
- `fleet_directory` — "List forges running across the fleet, by name. Each
  host's list has an age; an old list may be wrong. Limit: <n> reads per
  <window>."
- `kv_get` / `kv_put` / `kv_del` / `kv_list` — "Small shared notes for your
  project. Newest write wins across hosts; do not use for anything that must
  not be lost — that belongs in the plan. Limits: value <bytes> bytes; <n>
  writes and <m> reads per <window>. Other hosts see a write after minutes to
  hours."

#### Scenario: the description and the enforcement cannot differ

- **WHEN** a bound in the limits table is changed and `tools/list` is called
- **THEN** the `msg_send` description carries the new value, and the fixture
  fails if a description holds a number the table does not

#### Scenario: an answer carries the remaining budget

- **WHEN** `msg_send` succeeds
- **THEN** the result's last line starts with `budget:` and names the lane's
  remaining sends in the window

### Requirement: every retry on the messaging path uses one backoff rule

Store reads and writes, direct-rung dials, the mover's redelivery and the MCP
wrapper's `recv --wait` re-arm SHALL retry through one shared function:
exponential backoff with full jitter between the base and the cap in the limits
table, bounded by an attempt count and by the message's TTL. A `Retry-After`
from the store SHALL replace the computed wait. A daily-allowance error SHALL
NOT be retried and SHALL stop calls of that type until 00:00 UTC. An exhausted
retry SHALL end in a named `undelivered:` or `refused:` state. (order
3065-amsg)

#### Scenario: waits grow and differ

- **WHEN** the fake store fails five calls in a row with a retryable error
- **THEN** the upper bound of each wait is double the one before it up to the
  cap, and two runs with different seeds produce different waits

#### Scenario: Retry-After is honoured

- **WHEN** the fake store answers 429 with `Retry-After: 30`
- **THEN** no call is made to it for at least 30 s

#### Scenario: a spent daily allowance is not hammered

- **WHEN** the fake store answers with its daily-limit error at 14:00 UTC
- **THEN** no call of that type is made before 00:00 UTC

### Requirement: the messaging path emits OpenTelemetry spans and metrics with no content in them

The host SHALL emit a span for each send, delivery, receive, retraction,
key-value operation, store read, store write and directory publish, and a
delivery span SHALL continue the envelope's `traceparent`. The host SHALL emit
metrics for messages sent, delivered, refused by reason, evicted, retracted and
deduplicated, for time from queued to acked by rung, for retries, for store
calls by type against the daily share, for document size and for signature
failures. Every attribute SHALL come from one allow-list and SHALL NOT contain
a message body, a stored value, a key name or a credential. With no export
destination configured, no telemetry SHALL leave the host. (order 3065-amsg)

#### Scenario: one trace follows a message across hosts

- **WHEN** a message with a `traceparent` is sent on host X and delivered on
  host Y through the fake store
- **THEN** the send span on X and the deliver span on Y carry the same trace id

#### Scenario: a body never reaches telemetry

- **WHEN** a message whose body contains a marker string is sent, delivered and
  read with a capturing exporter
- **THEN** no span or metric attribute contains the marker, and the fixture
  fails on any attribute name outside the allow-list

### Requirement: Codex, Antigravity, OpenCode, Claude and LocalModel forges all carry the tools

The forge entrypoint of each of the five lanes SHALL register the MCP server
that serves `msg_send`, `msg_recv`, `msg_status`, `msg_retract`,
`fleet_directory` and the `kv_*` tools, and SHALL export the forge's name. A
lane on a small-context profile SHALL keep at least `msg_send` and `msg_recv`
in their short form. The fixture SHALL enumerate the five lanes by name and
SHALL fail when it finds fewer. (order 3065-amsg)

#### Scenario: each lane lists the tools

- **WHEN** the registration block of each of the five entrypoints runs against
  a stub harness
- **THEN** each one's tool list contains `msg_send`, `msg_recv` and
  `fleet_directory`, and the fixture reports five lanes checked

### Requirement: no forge holds a credential for the store, and content is never consent

The credential that reaches Workers KV SHALL be the bundle
`cloudflare-login-and-fleet-vpn` stores in the host's Vault, read only by the
host's resident process, per call and in memory. The host's signing key SHALL
be held the same way. No forge environment, mount or file SHALL contain a
Cloudflare credential, a signing key, a GitHub token or `HF_TOKEN`. No
credential SHALL be written in plaintext at rest by any part of this
capability. A message body SHALL be untrusted input to the agent that reads it
and SHALL NOT be treated by any tool as operator consent. (order 3065-amsg)

#### Scenario: a forge launched with the store enabled has no credential

- **WHEN** a forge of each lane is launched on a host with the store rung
  enabled
- **THEN** its environment, its mounts and its lane directory contain no
  Cloudflare token, no signing key, no GitHub token and no `HF_TOKEN`, and the
  litmus fails naming the variable or path if one is present

#### Scenario: the store works with no network path from the forge

- **WHEN** a forge with no route to the store's API sends to another host
- **THEN** the message is delivered through the host daemon
