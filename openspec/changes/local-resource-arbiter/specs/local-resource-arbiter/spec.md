# local-resource-arbiter delta

@trace order:3073-rarb

Figures marked "measured" were measured 2026-12-23 on the coordinator host
(`design.md` §1). Values marked "open" await the operator (`design.md` §13).

## ADDED Requirements

### Requirement: the host runtime is the one arbiter of loads and unloads made for a request

The tray or headless runtime that serves `gpu.status` SHALL be the only
component that loads or unloads a local model, or makes room for the studio,
on behalf of a request. It SHALL NOT be a new agent, process or MCP server.
It SHALL keep, on the host's disk, a **baseline** (the models resident when
no lease is held, each with device and context) and a **lease ledger**.
After every grant, release, expiry and start it SHALL reconcile the engine's
residents to the baseline, less what active leases displace, plus what they
asked for. A forge SHALL NOT load or unload a Lemonade model directly;
`gpu.unload_model` keeps its `host_only` answer. (order 3073-rarb)

#### Scenario: a forge asks, the host acts

- **WHEN** a forge agent needs a model that is not resident and no agent is
  running on the host
- **THEN** the forge's lease request is answered by the tray, the tray sends
  the unloads and the load, and the ledger records each one with the lease
  that caused it

#### Scenario: a direct unload is still refused

- **WHEN** a forge calls `gpu.unload_model` for a Lemonade resident
- **THEN** the call is refused with `host_only`
- **AND** the refusal names `gpu.lease_request` as the way to get room

### Requirement: a lease is requested, renewed and released through the existing host tool socket

The host SHALL offer `gpu.lease_request`, `gpu.lease_renew` and
`gpu.lease_release` in the existing `gpu.*` family of the
`tillandsias-host-services` MCP server, reached from a forge through its
`host-browser` MCP entry and from a host session through the host lane. It
SHALL NOT add a status tool: `gpu.status` SHALL carry a `leases` block.

A request SHALL state what is wanted (a model with its largest prompt and
largest reply in tokens, or the studio with its GPU and RAM need), the
minutes wanted and the priority class. The answer SHALL carry the lease id,
the state (`granted`, `queued` or `refused`), the deadline, the `ctx_size`
used, the models displaced and, when queued, the position and
`retry_after_seconds`. The holder SHALL be the lane of the socket that
accepted the call. A lane SHALL renew and release only its own leases, and
SHALL see other lanes' leases only as counts by class.

Draft descriptions, each **DRAFT — needs operator wording OK**:

- `gpu.lease_request`: "Ask this computer for a local model or the image
  studio for a while. Say which model and the longest prompt and reply you
  will send, in tokens, or say studio and what the job needs; how many
  minutes; and the class of work. You get it now, or a place in line with a
  time to ask again. Call again with the lease id to wait. When you are
  done, release it. If you stop, it is taken back for you."
  — DRAFT — needs operator wording OK
- `gpu.lease_renew`: "Ask for more minutes before your lease ends. If other
  work is waiting, the answer says your lease ends at its time; finish the
  job in hand." — DRAFT — needs operator wording OK
- `gpu.lease_release`: "Give your lease back now. The computer puts its
  usual models back." — DRAFT — needs operator wording OK
- `gpu.status`, `leases` block: "leases lists your own leases and how many
  others hold or wait, by class." — DRAFT — needs operator wording OK

#### Scenario: a grant

- **WHEN** a forge requests a model that fits after one resident is unloaded
- **THEN** the answer is `granted` with a lease id, a deadline, the
  `ctx_size` used and the name of the displaced model

#### Scenario: a lane cannot release another lane's lease

- **WHEN** lane A calls `gpu.lease_release` with a lease id held by lane B
- **THEN** the call is refused and lane B's lease is unchanged

#### Scenario: waiting is one call, not a poll

- **WHEN** a lane calls `gpu.lease_request` again with the id of its queued
  lease
- **THEN** the call returns when the lease is granted, or after at most nine
  minutes with the state still `queued` and the current position

### Requirement: every lease ends, and its end restores the host

A lease SHALL have a deadline; no lease is granted without one. The longest
lease SHALL be a value in the policy file (open: question 2). A lease SHALL
end when its holder releases it, when its deadline passes, or when its
holder's lane is torn down. On each of these the host SHALL reconcile, so
the models the lease displaced are resident again without any action by the
holder. A profile model SHALL be restored at the context it had or its
`param_set` context, whichever is larger. A restore load that fails SHALL be
retried with backoff and reported in `gpu.status`; it SHALL NOT be dropped
silently.

> Measured: every window of 2026-12-23 was restored by a coordinator agent
> after the forge agent said it was done. Nothing would have restored the
> models had that agent vanished.

#### Scenario: the holder's forge is killed

- **WHEN** a forge holding a granted lease is stopped or killed
- **THEN** the lease ends with reason `holder_gone`
- **AND** the models it displaced are loaded again with no further call

#### Scenario: the deadline passes with no renewal

- **WHEN** a lease's deadline passes and the holder has not renewed
- **THEN** the lease ends with reason `expired` at the next job boundary
- **AND** the baseline is restored

#### Scenario: two leases overlap

- **WHEN** one of two active leases ends while the other still needs the
  room a displaced model would take
- **THEN** that model is restored only after the second lease ends

### Requirement: restore survives a tray restart

The lease ledger and the baseline SHALL be files on the host, written
atomically, holding no credential and no prompt content. At start the
runtime SHALL read them, end every lease whose deadline has passed or whose
lane no longer exists, and reconcile. A lease still inside its deadline
whose lane exists SHALL continue.

> Measured: on 2026-12-23 the host tray was killed by an unrelated test in
> the middle of a window. The studio survived; no restore was pending
> anywhere.

#### Scenario: the tray dies mid-window and the holder is gone

- **WHEN** the tray is killed while a lease is granted, the holder's forge
  then stops, and the tray starts again
- **THEN** the lease is ended with reason `holder_gone` and the baseline is
  restored during that start

#### Scenario: the tray dies mid-window and the holder is alive

- **WHEN** the tray restarts inside a lease's deadline and the holder's lane
  exists
- **THEN** the lease is still `granted` and nothing is unloaded or loaded

### Requirement: admission queues with backoff and refuses only what can never fit

A request that fits SHALL be granted. A request that does not fit now but
could fit once a lease ends or a job finishes SHALL be `queued`, with its
position and `retry_after_seconds`; it SHALL NOT be refused. A queued
request SHALL be re-examined on an event (a reservation released, a lease
ended, the GPU turn passed on) and otherwise no sooner than its retry time,
which SHALL grow by exponential backoff to a cap in the policy file (open:
question 7). Only a request that could not fit with everything but the
front unloaded SHALL be `refused`. A busy local resource SHALL NOT be
answered by using a cloud model.

#### Scenario: a request behind a running render

- **WHEN** a model lease is requested while a render holds the whole GPU
- **THEN** the answer is `queued` with a position and a retry time
- **AND** it is granted when the render's lease ends, with no new request

### Requirement: a queued studio ticket waits for admission instead of failing

A ticket made by `studio.queue_workflow` whose job is answered
`runtime_busy` SHALL stay in the queue with status `waiting`, the reason and
`retry_after_s` in its record, and SHALL be tried again under the previous
requirement's rules. It SHALL become `failed` only on an error that is not
`runtime_busy`, or when its lane is gone. `studio.job_status` SHALL report
`waiting` as a state. The blocking `studio.run_workflow` SHALL keep
answering `runtime_busy` with `retry_after_s` to its caller. No user-facing
surface SHALL say that a job ran on a later attempt (operator ruling,
2026-10-17).

Draft description change, **DRAFT — needs operator wording OK**:
`studio.job_status`: "… queued, waiting (the computer is busy; it will run
when there is room, you need do nothing), running, done or failed."
— DRAFT — needs operator wording OK

> Measured: on 2026-12-23 a second studio ticket, submitted while the first
> ran, asked for 21.5 GiB with 46.3 GiB available, was answered
> `runtime_busy` with `retry_after_s=60`, and was written `failed`. It was
> not retried.

#### Scenario: busy, then room

- **WHEN** a queued ticket's job is answered `runtime_busy` and the memory
  it needs is released later
- **THEN** the ticket reads `waiting` in between and `done` afterwards
- **AND** it was never `failed`

#### Scenario: a real failure still fails

- **WHEN** a queued ticket's job ends with `engine_failed`
- **THEN** the ticket is `failed` with that error and is not retried

### Requirement: a studio job always runs inside a lease

`studio.run_workflow` and `studio.queue_workflow` SHALL take a lease of the
render class for the length of the job when the caller holds none. The room
SHALL be made by the arbiter on a card of any size, by the strategy
`resource-aware-agents` gives for the device's memory kind, and the host
SHALL be restored when the lease ends.

> Measured: the image-edit job of 2026-12-23 needs the whole 24.5 GB GPU and
> about 21.5 GiB of host RAM declared. Today the tray unloads Lemonade
> models for a studio job only on a card under 16 GiB.

#### Scenario: a render on a large card with a full GPU

- **WHEN** a studio job that needs the whole GPU is queued on a 24.5 GB card
  whose GPU is held by resident chat models, and the caller holds no lease
- **THEN** the arbiter makes the room before the first step runs
- **AND** the resident models are back after the job with no further call

### Requirement: every load made for a lease names a context sized to the request

Every load the arbiter sends SHALL carry an explicit `ctx_size`; it SHALL
NOT rely on the engine's default. For a lease the `ctx_size` SHALL be the
smallest step in the policy file that holds the stated prompt tokens, the
stated reply tokens and the margin, and no more than the model supports. A
request that states no token figures SHALL be loaded at the smallest step,
and the answer SHALL say so. The GPU need of a lease SHALL count the context
cache at that size, and SHALL be `unknown` where that cost is not measured.
A profile model SHALL keep its `param_set` context (open: question 6).

> Measured: a 14B Q8 judge (15.7 GB) ran at about 7 tokens per second at the
> engine's default context of 32768 and at about 19 at 8192, with prompts
> under 1k tokens and replies under 8k.

#### Scenario: a short-prompt judge

- **WHEN** a lease asks for a model with at most 1,000 prompt tokens and
  8,000 reply tokens
- **THEN** the load request carries a `ctx_size` of the first step at or
  above their sum plus the margin, and not 32768

#### Scenario: no token figures

- **WHEN** a lease asks for a model and states no token figures
- **THEN** the model is loaded at the smallest step
- **AND** the answer names the `ctx_size` and says it was not stated

#### Scenario: a profile model is restored

- **WHEN** a displaced profile chat model is restored
- **THEN** its load carries a `ctx_size` no smaller than its `param_set`'s

### Requirement: leases have priority classes and end early only at a job boundary

Each lease SHALL carry a class from the policy file. The front SHALL be
above every class and outside every lease. The order of the other classes
SHALL be data (open: question 1; the starting order is `proof`, for language
models used by proofs and research, above `render`). The arbiter SHALL NOT
stop a model during a turn or a studio job during an image. When a higher
class waits, the holder's next renewal SHALL be answered `ends_at_deadline`
with the reason, and the waiting request SHALL be granted at the holder's
next job boundary or deadline, whichever is first. A forge SHALL NOT end
another lane's lease (open: question 3). CPU-bound jobs SHALL stay with
`queue.*` and share the one RAM budget; they MAY run beside a render when
the RAM fits.

#### Scenario: a proof request during a render

- **WHEN** a `proof` lease is requested while a `render` lease is mid-image
- **THEN** the image in progress finishes
- **AND** the `render` lease ends at that boundary and the `proof` lease is
  granted

#### Scenario: a gate beside a render

- **WHEN** a CPU-bound gate is submitted through `queue.submit` while a
  render holds the GPU and the gate's RAM fits the budget
- **THEN** the gate is admitted and the render's lease is unchanged

### Requirement: a waiting render is not starved

Within a class, lanes SHALL take turns. A `render` request that has waited
longer than `starve_after` SHALL be granted the next window, for at most
`fair_window` minutes, ahead of requests of a higher class, after which the
higher class resumes. Both values SHALL be data in the policy file (open:
question 1). Nothing in the arbiter SHALL act at a fixed time of day.

#### Scenario: proofs all day

- **WHEN** `proof` leases are requested back to back and a `render` request
  has waited longer than `starve_after`
- **THEN** at the next job boundary the `render` request is granted for at
  most `fair_window` minutes
- **AND** the next `proof` request is granted after it

### Requirement: the front stays resident and the Local Models lane gets larger models by lease

The front of `local-models-bonsai-passthrough` SHALL be part of the baseline
and SHALL NOT be displaced by any lease; the room offered to a lease SHALL
be what is left after the front's measured figure. When the front passes a
turn to a larger local model that is not resident, the Local Router SHALL
request the lease itself; the request SHALL NOT depend on the front model
making a tool call. The lane SHALL release the lease after the idle time of
`local-model-resource-forecast`'s dwell rule. No agent on the host SHALL be
needed for any of this.

Draft sentences said by the front, each
**DRAFT — needs operator wording OK**:

- "I'm loading a larger model for this. I'll stay here while it starts." —
  DRAFT — needs operator wording OK
- "The larger model is busy. Your request is next in line."
  — DRAFT — needs operator wording OK

#### Scenario: a user chats while a larger model loads

- **WHEN** a user in the Local Models lane sends a work turn, the larger
  model is not resident, and no agent runs on the host
- **THEN** the router requests a lease, the front tells the user it is
  loading, and the turn is answered by the larger model once it is granted
- **AND** the engine lists the front as loaded throughout

#### Scenario: the conversation goes quiet

- **WHEN** the lane's larger model has been idle longer than the dwell time
- **THEN** the lane releases its lease and the baseline is restored

### Requirement: a host where only the front fits says so plainly

At start the arbiter SHALL work out the largest lease the host could grant
with everything but the front unloaded. A request above it SHALL be
`refused` at once with reason `does_not_fit_host` and both figures, and
SHALL NOT be queued. `gpu.status` SHALL say which kinds of lease the host
can ever grant. The Local Models lane SHALL tell the user once, in one plain
sentence. Nothing SHALL be downloaded and no cloud model SHALL be used in
its place.

Draft sentence, **DRAFT — needs operator wording OK**: "This computer can
run the small assistant only. Larger local models and the image studio need
more memory than it has." — DRAFT — needs operator wording OK

#### Scenario: a floor-tier host asked for the studio

- **WHEN** the studio is requested on a host whose RAM and GPU cannot hold
  the job with everything but the front unloaded
- **THEN** the answer is `refused` with `does_not_fit_host` and the two
  figures, within the call
- **AND** no ticket is left waiting

### Requirement: resource state does not depend on a forge being alive

The baseline, the lease ledger and the figures admission reads SHALL belong
to the host runtime and SHALL be the same whether or not any forge runs.
`gpu.status` SHALL report the host's standing swap, total and free. A
request whose RAM need counts on swap the host does not have standing SHALL
be `queued` with reason `swap_short` and the figures.

> Measured: on 2026-12-23, with every forge closed, the host had only an
> 8 GB zram and gates were blocked at 0% swap free. Host swap is now a
> standing 64 GB file.

#### Scenario: no forge is running

- **WHEN** every forge is closed and a host session requests a lease
- **THEN** admission reads the same budget and the same standing swap as
  with forges open

#### Scenario: standing swap is short

- **WHEN** a request's RAM need exceeds available RAM plus standing swap
- **THEN** it is `queued` with reason `swap_short` and the swap figures

### Requirement: the tray gains no menu item, prompt or power-user output

This capability SHALL NOT add a tray menu item, a prompt, a dialog or any
figure to the tray or the installer. Whether the tray's one status line
carries any text for a lease is open (question 9); until the operator rules,
it SHALL carry none. Every new agent-facing description and user-facing
sentence SHALL be shipped only after the operator approves its wording.

Draft status-line text, used only if question 9 allows it, each
**DRAFT — needs operator wording OK**:

- "Making room for a larger model…" — DRAFT — needs operator wording OK
- "Getting the studio ready…" — DRAFT — needs operator wording OK

#### Scenario: a lease is granted on an end user's computer

- **WHEN** a lease is granted, held and ended
- **THEN** the tray menu has the same items as before
- **AND** no prompt or dialog was shown
