# Design — local-resource-arbiter

@trace order:3073-rarb

Status: **proposed, design only.** Labels:

- **[code]**: what this repository does today, named by symbol;
- **[measured]**: measured 2026-12-23 on the coordinator host;
- **[cited]**: read from a named file or change in this repository;
- **[proposed]**: what this design adds;
- **[open]**: not decided; see §13;
- **[to be measured]**: needs a measurement before anything relies on it.

A number marked [proposed] is a starting value for the operator to change. It
is not ratified.

## 1. The motivating trace

All of this is **measured 2026-12-23 on the coordinator host**: one NVIDIA GPU
with 24.5 GB of memory and 62 GB of RAM. A coordinator agent did every step by
hand. That is the gap this change closes.

1. **Resident by default.** A 35B-A3B MoE chat model (Q4, about 35 GB on disk,
   partly offloaded to the GPU); a 4B instruct model (Q4); a 4B embedding
   model (about 5.8 GB of GPU memory), which the Local Experts need; and a
   CPU-only Q8 Lean-retrieval embedder service (about 9 GB of RAM). The GPU
   sat at 22 to 23 of 24.5 GB.
2. **A model loaded into a full GPU runs on the CPU.** A newly converted 8B
   judge model (Q8, 8.7 GB), loaded while the others were resident, ran at
   2.3 tokens per second, mostly on CPU. The window for it was then opened by
   unloading the 35B and the 4B instruct model.
3. **Context size decides speed.** A 14B Q8 judge (15.7 GB) loaded at
   Lemonade's default context of 32768 ran at about 7 tokens per second.
   Reloaded with `ctx_size` 8192 (its prompts were under 1k tokens and its
   replies under 8k) it ran at about 19. The KV cache for 32k had pushed
   layers off the GPU. Context size is a resource decision, sized to the
   request. It is not a fixed default.
4. **A studio job takes the whole GPU.** An image-edit job
   (Qwen-Image-Edit-2511 fp8, 40 steps, RealESRGAN x4) declares about
   21.5 GiB of host RAM (peak about 16 GB measured) and needs the whole GPU.
   It took 423 s per final image and 257 s per 24-step draft. 24 renders used
   2 h 10 min of GPU time.
5. **A queued ticket failed instead of waiting.** A second studio ticket,
   submitted while the first ran, failed admission with `runtime_busy`: it
   asked for 21.5 GiB, 46.3 GiB was available, `retry_after_s=60`. It was
   **not** retried. That contradicts the operator's ruling of 2026-10-17.
6. **Every window was negotiated by message.** The forge agent asked, the
   coordinator unloaded, the forge agent said done, the coordinator restored.
   Unload and load went through Lemonade's HTTP API (`/api/v1/load` and
   `/api/v1/unload`, with `model_name` and an optional `ctx_size`).
7. **Two incidents show restore must be guaranteed.**
   - (a) The host tray died in the middle of a window, killed by an unrelated
     test. The studio survived. Nothing would have restored the models if the
     agent had vanished too.
   - (b) A standing-swap shortfall. With every forge closed the host had only
     an 8 GB zram, so gates were blocked at 0% swap free. Host swap is now a
     standing 64 GB file. Resource state must not depend on a forge being
     alive.
8. **Priorities agreed in practice** by the forge agent and the coordinator:
   language models used by proofs and research come first; art renders run in
   negotiated windows of one to two hours; CPU-bound gates can share time
   with a render.

## 2. What exists today

**[code]**, all in `crates/tillandsias-headless/src` unless named:

- **The tool surface.** The tray serves one MCP server,
  `tillandsias-host-services`, on a per-lane Unix socket
  (`openspec/specs/mcp-tool-socket`). A forge reaches it through its
  `host-browser` MCP entry
  (`images/default/config-overlay/mcp/host-browser.sh`). The caller's lane is
  known from the listener that accepted the connection, never from what the
  caller says. The families that matter here: `gpu.status`, `gpu.forecast`,
  `gpu.load_advice`, `gpu.unload_model` (`gpu_queue::tool_descriptors`);
  `studio.run_workflow`, `studio.queue_workflow`, `studio.job_status`;
  `queue.*`; `services.*`.
- **`gpu_queue::Arbiter`** already holds the single ledger of who is on the
  GPU. Its `admit` unloads ollama models for a GPU job. Its Lemonade pass
  runs only when the card is under `SMALL_CARD_BYTES` (16 GiB). On a larger
  card a studio job gets no room from Lemonade's residents. Nothing reloads
  what `admit` unloaded.
- **`LemonadeEngine`** (the arbiter's view of Lemonade) has `health` and
  `unload`. It has no `load`. Loads are sent by `lemonade_role_preload` (with
  the `ctx_size` of the model's `param_set`) and by
  `router_residency::ModelBackend`.
- **`gpu.unload_model`** refuses a forge's unload of a Lemonade model with
  `host_only` (`Arbiter::unload_model_as`).
- **RAM admission.** `toolchain_exec::admit_one_shot_at` reserves a job's RAM
  when `one_shot_fits` holds: the need fits `MemAvailable`, and all
  reservations together stay within three quarters of host RAM. Lean
  one-shots, declared services and studio jobs share these reservations. A
  refusal is `runtime_busy` with `retry_after_s` (`ONE_SHOT_RETRY_AFTER_S`,
  60).
- **Studio tickets.** `studio_jobs::queue_with` runs the job on a worker
  thread and writes any error as `status: failed`. A `runtime_busy` error is
  written the same way. This is fact 5.
- **Load spacing.** `load_admission` spaces loads that would evict and
  answers "busy, retry after N" with per-lane backoff (2 s to 120 s).
- **Forecast.** `forecast` and `forecast_table.toml` answer fit, eviction,
  load time and speed from measured rows. A row has no context column.
- **Telemetry.** `tillandsias-metrics::curated` admits events on a closed
  allowlist per kind (`ctx.first_turn`, `router.delegate_outcome`,
  `router.decision`). `router.decision` carries `model`, `ctx` and
  `tok_s_x100` for turns that pass through the forge router. No kind covers a
  load, an unload, an admission or a lease. The crate has no OTLP exporter.
- **Image build retry.** `image_ensure_marker` implements the 2026-10-17
  ruling for image builds: background retries on exponential backoff, a retry
  time reported to agents, nothing shown to the user as a failure.

**[cited]** `resource-aware-agents` already requires restore after a GPU job
and a small chat model that stays loaded. Its broker tasks are open. This
design is how they are carried out; it does not restate them.

## 3. Shape

**[proposed]** The arbiter is the existing `gpu_queue::Arbiter`, extended. It
lives in the tray or headless runtime that already serves the tool socket. It
is not a new agent, a new process or a new MCP server.

It owns three things:

1. **The baseline.** The set of models that are resident when nobody holds a
   lease: the profile's role set as the host preload last applied it, each
   with its device and context, plus the front. It is recorded on the host's
   disk.
2. **The lease ledger.** Every lease, with its holder, what it displaced and
   its deadline. It is a file on the host, written atomically, as the studio
   tickets are. It holds no credential and no prompt.
3. **Every load and unload made for a lease.** A holder never loads or
   unloads. It asks; the arbiter acts and records.

After any change (a grant, a release, an expiry, a tray start) the arbiter
**reconciles**: it compares what is resident with "baseline, less what the
active leases displace, plus what they asked for", and performs the
difference. Restore is therefore not a step a holder must remember. It is
what reconciling does when a lease is gone.

Other loads keep their own paths and rules: the Local Router's residency
(`router_residency`), the role preload, and `load_admission`'s spacing. The
arbiter reads the same residents ledger and the same device budget as
`gpu.status`. One budget, one ledger.

## 4. The lease

**[proposed]** Three tools join the existing `gpu.*` family on
`tillandsias-host-services`. Status is not a fourth tool: `gpu.status` gains
a `leases` block (`resource-aware-agents` requires one resource view, not
two).

| Tool | Does |
|---|---|
| `gpu.lease_request` | Ask for a model or the studio. Answers `granted` or `queued`. Called again with a queued lease's id, it waits inside the call. |
| `gpu.lease_renew` | Ask for more time before the deadline. Answers a new deadline, or says the lease ends at its deadline and why. |
| `gpu.lease_release` | Give the lease back now. Restore starts. |

A request carries:

- **what**: a model name with the context it needs, stated as the largest
  prompt and the largest reply in tokens (§6); or the studio, with the job's
  GPU and RAM need;
- **minutes**: how long the holder expects to need it;
- **class**: the priority class (§7).

The answer carries the lease id, the state, the deadline, the `ctx_size` the
model was loaded with, the models displaced, and, when queued, the position
and `retry_after_seconds`.

States: `queued` → `granted` → `ended` (reason `released`, `expired`,
`holder_gone` or `superseded`). A request that can never fit ends at once as
`refused` with a typed reason (§10).

Rules:

- **The holder is the lane.** It comes from the socket that accepted the
  call. A lane renews and releases only its own leases.
- **A lease always has a deadline.** There is no lease without an end. The
  longest lease is [open] (question 2); [proposed] 120 minutes, from fact 8.
- **A holder that vanishes loses its lease.** When the tray tears a lane
  down, that lane's leases end with `holder_gone` and the host reconciles.
- **A deadline needs no holder.** It is a time in the ledger. It passes
  whether or not anyone is alive to notice (§8).
- **Waiting happens inside one call**, bounded by the same nine minutes as
  `watch.wait` ([cited] `job_classes.toml`, `wait_max_minutes`). An agent
  does not poll on a timer.
- **A studio job with no lease gets one.** `studio.run_workflow` and
  `studio.queue_workflow` take a lease for the length of the job when the
  caller holds none. A user or agent who never heard of leases still gets
  room made and the host restored.
- **Host sessions** reach the same tools through the host lane of
  `job-admission-and-host-watch`. No second surface.

A lease is not a lock on a model's turns. Sharing a resident model between
callers stays the Local Router's work.

## 5. Admission queues; it does not refuse

**[proposed]** Three answers, and only one of them is a refusal:

| Situation | Answer |
|---|---|
| Fits now | `granted` |
| Does not fit now, could fit after a lease ends or a job finishes | `queued`, with position and `retry_after_seconds` |
| Could not fit on this host with everything else unloaded | `refused`, typed, at once (§10) |

For a **queued studio ticket** (fact 5): a job that meets `runtime_busy`
stays in the queue as `waiting`, with the reason and the retry time in its
ticket, and is tried again. It becomes `failed` only for a real failure. Busy
is not a failure and has no retry budget: waiting costs nothing, unlike
rebuilding a broken image.

How a waiter is woken, in keeping with the polling-cadence ruling:

- first by an **event**: a reservation was released, a lease ended, the GPU
  turn passed on;
- as a fallback, by a re-check no sooner than `retry_after_s` (60 s, the
  existing constant), doubling to a cap. The cap is [open] (question 7);
  [proposed] 600 s.

The blocking call `studio.run_workflow` keeps its present answer:
`runtime_busy` with `retry_after_s`. That is the ruling's "agents get
retry_after". Only a queued ticket waits by itself.

The end user sees none of this. A ticket that ran on its third attempt is
reported as done.

## 6. Context is sized to the request

**[measured]** Fact 3: the same model, 32768 against 8192, about 7 against
about 19 tokens per second.

**[proposed]**

- Every load the arbiter sends names a `ctx_size`. It never relies on the
  engine's default.
- For a lease, `ctx_size` is the smallest step that holds the stated prompt
  plus the stated reply plus a margin, and never more than the model
  supports. Steps and margin are data in the policy file.
- The GPU need of a lease is the weights plus the context cache at that
  size. Where the cache cost per 1k tokens is not measured for a model, the
  forecast says `unknown` and invents nothing ([cited]
  `local-model-resource-forecast`).
- A request that states no token figures is loaded at the smallest step and
  the answer says so. It is never loaded at the engine's default.
- A turn that then exceeds the context is refused once, by the existing
  `fixed-prompt-exceeds-context` rule. It is not answered by silently
  reloading larger.

**Tension, not settled here.** [cited] `resource-aware-agents`: "It MUST NOT
reduce any model's context size", from the operator's rule that context is
never the lever. That rule was written for the profile's chat models, where
halving the context freed 1.4 GB of 37. Fact 3 is a different case: a batch
judge with short prompts, where the context was the lever. This design keeps
both: a **profile model** is always loaded and restored at its `param_set`
context, and only a model loaded **for a lease** is sized to its request.
Whether the operator accepts that split is question 6.

## 7. Priority classes, boundaries and fairness

**[proposed]** Classes are data. The order is [open] (question 1). From fact
8 the starting order is:

1. `front`: the resident front. Never leased, never displaced.
2. `proof`: language models used by proofs and research.
3. `render`: art renders and other studio work.

CPU-bound gates and builds are not leases. They stay with `queue.*`. They
share the one RAM budget with leases and may run beside a render when the RAM
fits, as fact 8 found.

**Preemption is by not renewing, never by killing.**

- The arbiter never stops a model in the middle of a turn, or a studio job in
  the middle of an image.
- A lease ends early only at a **job boundary**: between two turns, or
  between two images. At 423 s per image, that can take seven minutes.
- When a higher class is waiting, the holder's next renewal answers
  `ends_at_deadline` with the reason, and the waiting request is granted at
  the next boundary or the deadline, whichever is first.
- A forge never names another forge's lease. Whether one ever may is [open]
  (question 3); this design assumes not.

**Fairness, so art is not starved.**

- Within a class, lanes take turns, as in `job-admission-and-host-watch`.
- A `render` request that has waited longer than `starve_after` is granted
  the next window, for at most `fair_window` minutes, whatever is waiting
  above it. Then the higher class resumes.
- Both figures are [open] (question 1). [proposed] `starve_after` 4 hours,
  `fair_window` 60 minutes.

**No fixed timer.** Nothing here runs at a time of day. Windows are asked
for, queued, granted and ended.

## 8. Restore, and what it must survive

| Event | What happens |
|---|---|
| Holder releases | Reconcile now. |
| Deadline passes | The lease ends at the next job boundary. Reconcile. |
| Holder's forge stops or is killed | The lane teardown ends its leases. Reconcile. |
| Tray dies during a lease (fact 7a) | Nothing acts while it is down. At its next start it reads the ledger, ends every lease whose deadline has passed or whose lane is gone, and reconciles. A lease still inside its deadline with a live lane continues. |
| Engine restarts and comes back empty | Reconcile loads the baseline again. |
| A restore load fails | It is retried with the existing load backoff and reported in `gpu.status`. It is never dropped silently. |

Restore order: models of the highest class first. Each profile model returns
at the context it had or its `param_set`'s, whichever is larger ([cited]
`resource-aware-agents`).

Two limits, stated plainly:

- While the tray is down nothing restores. Whether something outside the
  tray should is [open] (question 8).
- A model is restored only while no other active lease still needs its room.

**Swap (fact 7b).** [cited] `forge-swap-backed-memory-ceiling` requires host
swap to be provisioned for the tier. The arbiter does not depend on swap that
exists only while a forge runs:

- `gpu.status` reports the host's standing swap, total and free;
- a request whose RAM need counts on swap the host does not have standing is
  queued with the reason `swap_short` and the figures, not started.

## 9. The front and the Local Models lane

[cited] `local-models-bonsai-passthrough` (unmerged, order 3065-amsg): one
small front model per host, loaded first, budgeted first, never evicted, that
answers small talk and passes work through unchanged. This change adds only
how the larger model gets its room.

**[proposed]**

- The front is in the baseline and outside every lease. No lease displaces
  it. The room offered to a lease is what is left after the front's measured
  figure.
- When the front passes a turn to a larger local model that is not resident,
  the **Local Router** asks for the lease, deterministically. The request is
  not left to the small model's own tool call. Whether a front model can make
  that call reliably is [to be measured] and nothing depends on it.
- While the request is queued or the model is loading, the front tells the
  user in one sentence (draft text in §14) and keeps answering small talk.
- The lane holds the lease while the conversation uses the larger model and
  releases it after an idle time. The idle time is the dwell rule of
  `local-model-resource-forecast` (k times the measured load time), not a new
  number.
- Opening the studio from the Local Models lane is the same request with
  the studio as its subject.

So the operator's example holds with no agent on the host: the user chats
with the front, the lane asks, the arbiter loads, and the arbiter restores.

## 10. A host where only the front fits

**[proposed]** At start the arbiter works out, from the device budget and
the forecast table, the largest lease the host could ever grant with
everything but the front unloaded.

- A request above that is `refused` at once with reason `does_not_fit_host`
  and the two figures. It is never queued, because waiting would not help.
- `gpu.status` says which lease kinds the host can ever grant.
- The Local Models lane says so once, plainly (draft text in §14), and
  carries on with the front.
- Nothing is downloaded and no cloud model is used in its place.

[cited] `small-host-npu-local-models` keeps its profiles; a small host that
can hold a small chat model and one more still uses them.

## 11. Telemetry

**[proposed]** Telemetry lands before any policy does (see `tasks.md`), so
the first policy numbers come from measurement.

Spans:

| Span | Covers | Attributes |
|---|---|---|
| `arbiter.admission` | request received to granted or refused | class, kind (model or studio), outcome, queue position at entry, wait ms, reason |
| `arbiter.lease` | grant to end | class, kind, asked minutes, held ms, end reason, renewals |
| `arbiter.model.load` | load sent to ready | model, ctx_size, device, load ms, GPU free and RAM available before and after, GPU share of layers when the engine reports it |
| `arbiter.model.unload` | unload sent to gone | model, unload ms, GPU free and RAM available before and after, cause (lease id) |
| `arbiter.restore` | one reconcile after a lease ends | models restored, total ms, outcome |

Metrics:

| Metric | Unit | Keyed by |
|---|---|---|
| decode throughput | tokens per second | model, ctx_size, device |
| load time | seconds | model, ctx_size, device |
| GPU memory free and RAM available, before and after a load or unload | MiB | device |
| queue wait | seconds | class, kind |
| lease duration | seconds | class, kind, end reason |
| studio time per image | seconds | workflow digest, steps |

Rules:

- **No prompt content.** No prompt, reply, file name from a checkout or
  workflow text in any attribute. Events go through
  `tillandsias-metrics::curated`, whose allowlist refuses a text field by
  name. A model is named by its token; a workflow by its digest.
- **The same rule as the messaging change** ([cited]
  `forge-directory-and-agent-messaging`: OpenTelemetry with no body in any
  attribute). The two changes share one export path once one exists.
- **Bounded keys.** `ctx_size` takes only the step values of §6.
- **Names follow the OpenTelemetry conventions** where one exists (`gen_ai.*`
  for the model, `hw.gpu.*` and `system.memory.*` for memory), as
  `local-model-resource-forecast` already chose.
- **Throughput has two sources.** Turns through the forge router already
  carry `tok_s_x100` and `ctx`. A model called directly, as the judges of
  facts 2 and 3 were, reports nothing today. How the arbiter learns their
  speed is [to be measured] (the engine's own timing fields are the
  candidate).
- **Where it goes** is [open] (question 4). Today the destination is the
  tray's metrics socket and its roll-ups; no OTLP exporter exists.

Measured rows also feed `forecast_table.toml`, which gains a context column,
so `gpu.forecast` can answer fact 3 before the load instead of after.

## 12. Later: a local model proposes policy

**[proposed]**, as its own later phase:

- A local model reads the roll-ups of §11, never raw events, and proposes
  changes to the policy file: a parameter, its present and proposed value,
  the roll-up rows it rests on, and the effect it expects.
- A proposal is a record on the host. `gpu.status` reports how many are
  waiting.
- **Advisory only.** No proposal changes the policy file. A proposal that is
  not accepted expires.
- The arbiter's decisions stay deterministic code reading the policy file.
  The model writes suggestions, not grants.
- How the operator sees and accepts a proposal, and whether any class of
  proposal may ever apply itself, are [open] (question 5).

## 13. Open questions for the operator

1. **Priority order and fairness defaults.** Is the order front, proof,
   render right? Are there more classes (research apart from proofs, the
   user's own chat apart from agents)? What are `starve_after` and
   `fair_window`? [proposed] 4 hours and 60 minutes.
2. **Longest lease.** [proposed] 120 minutes, renewable. Is there a longest
   total with renewals?
3. **May a forge preempt another forge's lease?** This design says no: only
   the arbiter ends a lease, by class, at a job boundary.
4. **Where does telemetry go?** The tray's own roll-ups only, a local
   collector, the observatorium, or elsewhere. And how long is it kept?
5. **May local-model policy ever act without approval?** This design says
   never, until the operator rules. If ever: for which parameters, within
   what bounds?
6. **Context sizing against "context is never reduced".** May a model
   loaded for a lease be sized to its request, while profile models keep
   their `param_set` context?
7. **Fallback re-check for a waiting ticket.** It starts at the existing
   60 s. [proposed] cap 600 s. This is a timer, so it needs the operator's
   approval under the polling-cadence ruling.
8. **Restore while the tray is down.** Is "at the next tray start" enough,
   or must something outside the tray restore?
9. **Any tray text at all?** `resource-aware-agents` says the app shows no
   text about GPU jobs. Does that stand for leases, or may the one status
   line carry the draft of §14?
10. **Is the embedding model displaceable?** The Local Experts need it
    (fact 1). May a render displace it for a window, or is it in the same
    protected set as the front?

For memo (owner of the Local Router):

11. The router asking for a lease on pass-through (§9): in the router, or in
    the host relay?

## 14. Draft text

Every line here is **DRAFT — needs operator wording OK**.

Tray: no menu item, no prompt, no power-user output. If question 9 allows
any text, it is the one existing status line:

- "Making room for a larger model…" — DRAFT — needs operator wording OK
- "Getting the studio ready…" — DRAFT — needs operator wording OK

Said by the front in the Local Models lane:

- "I'm loading a larger model for this. I'll stay here while it starts." —
  DRAFT — needs operator wording OK
- "The larger model is busy. Your request is next in line."
  — DRAFT — needs operator wording OK
- "This computer can run the small assistant only. Larger local models and
  the image studio need more memory than it has."
  — DRAFT — needs operator wording OK

Agent-facing tool descriptions (the full drafts are in the spec):

- `gpu.lease_request`, `gpu.lease_renew`, `gpu.lease_release`, the `leases`
  block of `gpu.status`, and the changed sentences of
  `studio.queue_workflow` and `studio.job_status` — each
  DRAFT — needs operator wording OK.

## 15. Not verified here

- Nothing was loaded or measured for this change. The figures in §1 are the
  coordinator's measurements of 2026-12-23, as relayed.
- Fact 5's refusal was not reproduced. The available memory (46.3 GiB) was
  above the ask (21.5 GiB), so by `one_shot_fits` the refusal came from the
  three-quarters cap on reservations. That is read from the code, not
  measured. `studio_tool::call` waits for the GPU turn before RAM admission,
  so why a second ticket reached RAM admission while the first ran is also
  not explained here. Task 1.1 fixes the outcome either way; task 1.4 asks
  for the cause.
- Lemonade's load options beyond `model_name` and `ctx_size` were not
  re-read.
- The two changes on `origin/work/3065-amsg` are unmerged and may change.
