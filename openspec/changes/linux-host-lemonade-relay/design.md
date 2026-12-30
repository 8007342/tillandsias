# Design — linux-host-lemonade-relay

## Shape

```
forge netns                     host (tray process)                    host
┌──────────────┐  socat   ┌───────────────────────────┐  TCP   ┌──────────────────┐
│ opencode,    │ ───────► │ /run/.../lemonade/<forge> │ ─────► │ lemond           │
│ experts →    │ lo:13305 │ unix socket (0700)        │ local- │ localhost:13305  │
│ 127.0.0.1:   │ (fwd     │ + lane credential (memory)│ host:  │ GPU, NPU, CPU    │
│ 13305        │ container│ + shared relay core       │ 13305  │ (system service) │
└──────────────┘ )        │ + load_admission          │        └──────────────────┘
                          └───────────────────────────┘
```

This is the Windows lane with the hop across the VM removed. Everything that
forge code sees is unchanged: it still talks to its own loopback port 13305,
and the env is `TILLANDSIAS_LEMONADE_URL` plus `TILLANDSIAS_LEMONADE_TRANSPORT=relay`.
The forge-side loopback address is the existing cross-platform contract, and it
is already in `NO_PROXY`. A follow-up may rename it to `localhost` on all three
platforms together, with doris-windows.

## Components

| Piece | Today | After |
|---|---|---|
| Relay policy core | `tillandsias-windows-tray::lemonade_relay` | a shared crate (`tillandsias-lemonade-relay`), with its tests moved alongside |
| Windows transport | `hv` dial in the Windows tray | unchanged; it calls the shared core |
| Linux transport | none (`armed()` is never true on Linux) | `linux_relay` in headless: accepts on each forge's lane socket and serves the core in-process |
| Lane credential | minted by the guest, sent to the Windows tray over the control wire | minted and kept in the same process; never written or sent |
| Upstream | `127.0.0.1:13305` (Windows) | Linux: `localhost:13305`, resolved once at startup, loopback-only (any non-loopback answer is refused) |
| GPU engine seam | `ContainerLemonade` (`podman exec curl`) | `HostLemonade` in host mode; `ContainerLemonade` otherwise |
| Inference container | always started with a forge lane | not started in host mode |

## Choosing host mode

The tray decides once at startup, and again on its own events (a forge launch,
a status call). Nothing polls (the operator's polling-cadence ruling).

1. Opt-in: `TILLANDSIAS_LEMONADE_HOST=1`, or the tray config key for it.
   Without the opt-in, nothing changes on any host.
2. Probe: `GET http://localhost:13305/api/v1/health` with a 3 s timeout. It
   must answer `status: ok`, and the peer address must be loopback.
3. If both pass, host mode is armed. It is logged and shown in `--status-check`
   as `lemonade=host:<version>`. If the probe fails, the result is the enclave
   lane, and the reason is logged. There is no silent fallback to a
   half-working state.

## Busy, try again

Lemonade auto-loads on any `/chat/completions`, `/embeddings` or similar
request that names a model it does not have resident. It evicts the
least-recently-used model in that pool to make room. So route ruling (b) alone
does not stop churn. On every allowlisted request that names a model, the relay
does this:

```
residents = health()          # cached per request burst, never polled
if model in residents          -> forward
else advice = admission.advise(lane, model, pool, max_models, residents, now)
     Admit{..}                 -> forward (Lemonade loads it)
     Busy{reason, retry_after} -> 503, Retry-After: <s>,
                                  {"error":"busy","reason":..,"retry_after_seconds":..}
```

The forge router (doris-windows, `opencode-router.mjs`) already treats a 503
with `Retry-After` as "back off and retry". OpenAI clients treat it as
retryable. The same answer is available ahead of time from `gpu.load_advice`
and `gpu.forecast`.

## Resources on macuahuitl

The goal is a suite of models resident at the same time:

- `max_loaded_models=4` per type. Lemonade counts by type, so up to 4 chat, 4
  embedding and 4 reranker models can be resident at once.
- `ctx_size=32768`, so no chat model reserves its full context (about 30 GB
  for a 4B model).
- The role map's `linux` profile gains a `macuahuitl`-class entry once each
  role is measured on that host. The measurements are load time, tokens per
  second, and resident memory on GPU, NPU and CPU. They go into
  `forecast_table.toml` under the host's GPU PCI id, so `gpu.forecast` answers
  `measured` there.
- Device placement (`device: gpu|npu|cpu` in `/health`) comes from Lemonade's
  recipe per model. The tray reports it and never overrides it.

## Security properties (unchanged from 2456-lrly, now on Linux too)

- A forge cannot name the upstream. The request target must be origin-form,
  and `Host` is rebuilt.
- These routes are refused (403 `refused:lemonade-relay:route-not-allowed`):
  `/load`, `/unload`, `/pull`, `/delete`, `/install`, `/params`,
  `/system-info`, `/stats`, `/logs` and `/downloads`.
- `GET /models` lists only approved (downloaded) models, built by the relay.
- One lane credential per forge launch, held only by the tray, compared in
  constant time before any byte goes upstream. A sibling forge has its own
  loopback and cannot reach another forge's socket.
- Body caps, timeouts and 2 concurrent requests per lane. Media routes are
  serialised.
- No credential of any kind enters a forge.

## Tests and litmus

- The relay tests move with the core and run on every host.
- New Linux arms, static plus fixtures:
  - host mode needs both the opt-in and a loopback health answer;
  - in host mode, the inference container is not in the launch plan;
  - forges get the relay env and never `localhost:13305` or a host address;
  - `linux_relay` refuses the ruling-(b) routes;
  - an unresident model under a churn condition gets 503 with `Retry-After`.
- Live on macuahuitl:
  - two forges run different models concurrently;
  - `gpu.status` lists them with their devices;
  - a third model past the floor gets Busy, and then is admitted after
    `retry_after`.

## Open questions for the operator

1. Should the opt-in be per host (tray config) or always on when a host lemond
   answers? The design assumes an explicit opt-in.
   OPERATOR CORRECTION 2026-12-14 (order 2862-m7m2; supersedes the same day's
   "default-on" answer, which rested on a false premise): on a native Linux
   host Lemonade runs ONLY inside the inference container
   (`tillandsias-inference`, `http://inference:13305/api/v1` on the enclave);
   it runs on the host only on Windows and macOS, and every host serves
   inference through Lemonade. So Linux host mode stays opt-in
   (`TILLANDSIAS_LEMONADE_HOST=1`) and is not made default-on; a Linux forge
   gets the enclave URL, and Local Experts embeds there with the role map's
   EMBED whenever that Lemonade answers.
2. Where should the roles run on macuahuitl (GPU, NPU or CPU)? The design
   measures first and asks after.

## The router owns the model lifecycle (operator direction, 2026-12-05)

Operator, verbatim: "We won't have the forge's themselves load or pull models,
but the router should be able to ;) We'll want to pre-load and keep a tiny
model warm, for the local experts, and to be an expert on Tillandsias, the
Forge, Windows, OSX, and Linux, Pulling and Loading models, measuring
resources, etc, so all prompts go through the local router which quickly and
efficiently shall measure resources, use a local classifier model or even a
tiny thinking model, and decide to load or even pull and load other models.
Since frontier models keep getting updated we'll have this router updated
every few releases, and we have to make sure their downloaded models have
eviction policies, autodownloads, auto updates, and survive forge restarts,
and tillandsias upgrades :D"

### Consequence: the router lives in the Lemonade container

Ruling (b) is still in force: a forge is refused `/load`, `/unload`, `/pull` and
`/delete`. The router may use those routes. Anything that runs inside a forge
can do whatever the forge can do, so the router cannot run in the forge. Today
it does (`opencode-router.mjs` on the forge's `localhost:13306`).

Operator, 2026-12-05: "the router might need to live in the Lemonade Server
container". So:

- **lemond binds only the container's own loopback.** The router, in the same
  container, is the only thing listening on the enclave. Forges can reach the
  router and nothing else.
- **The router is lemond's only client.** It uses the lifecycle routes over
  that loopback. A forge's request reaches the router, and the router serves
  only the inference routes (chat, completions, embeddings, rerank, models,
  health) to it. Ruling (b) is therefore enforced by where things listen,
  with the relay's allowlist as a second layer.
- **On each lane:**
  - Enclave lane: the inference container runs lemond and the router, and
    `inference:13305` is the router.
  - Host lane (macuahuitl's bare-metal lemond, until it is containerised):
    the router runs beside lemond as a host service on the host loopback,
    and the relay forwards to the router, not to lemond.
  - Windows and macOS: Lemonade runs on the host itself, so the guest runs
    a router-only container where Linux runs the Lemonade container. Operator:
    "on Non-Linux hosts [it] might just be a router that can interact with the
    Lemonade Server running on the host". The router reaches the host's
    Lemonade through its own relay lane. That lane is the only one the tray
    grants the lifecycle routes; every forge lane is still refused them. The
    tray tells the two kinds apart by the lane credential it minted, never by
    anything the guest asserts.
- The forge side keeps one OpenAI-shaped endpoint, `TILLANDSIAS_LEMONADE_URL`.
  Whether a request runs on a resident model, a newly loaded one or a newly
  pulled one is the router's decision, and the forge never sees it.
- The tray keeps its role: `gpu.status`, forecast, admission inputs and the
  operator's view. It reads lemond through the container (podman exec) or the
  host loopback, never through the router.

### Request path

```
forge prompt ─► enclave name / relay ─► router (in the Lemonade container)
                               1. sample resources (gpu.status / forecast; no poll)
                               2. classify with the warm tiny model
                               3. pick a model; if not resident: load_admission
                                    Admit -> /load (or /pull then /load) -> forward
                                    Busy  -> 503 Retry-After to the forge
                               4. forward to lemond, stream back
```

### The warm tiny model

One small model is pinned resident by the router for as long as its
container runs: a classifier or tiny thinking model, measured per host class. It
serves two things:

1. **The router's decisions** (step 2 above).
2. **Local Experts:** grounded answers about Tillandsias, the Forge, Windows,
   macOS and Linux, pulling and loading models, and measuring resources.
   These come from the spec, cheatsheet and methodology index (L1 retrieval)
   with the tiny model writing the answer.

It is never an eviction candidate. Lemonade counts `max_loaded_models` per
type, so the pinned model takes one slot of its type, and the budget and the
forecast account for it.

### Model store: survives restarts and upgrades

- Models live in one host store outside every forge and every image. On
  macuahuitl that is `models_dir=/srv/fastbuild/lemonade/models`. In the
  enclave lane it is the models volume. Forge restarts, tray restarts and
  Tillandsias upgrades never touch it. An upgrade test pins this: install over
  a populated store, and every model is still listed.
- **Router manifest:** each router release ships a manifest of role to model
  id, quantisation, digest and minimum host class. It is versioned with the
  router, so updating the router "every few releases" means updating the
  manifest.
- **Auto-download:** at tray start, and when the router is updated, the
  manifest's missing models for this host class are pulled in the background.
  The pull goes through the proxy (spliced after 2609-gt7x) and is checked
  against the manifest digest. A pull never blocks a prompt: until it is done,
  the router uses what is resident.
- **Auto-update:** when a manifest names a newer revision of a role model, the
  new one is pulled beside the old. The router switches once it is verified,
  and the old one becomes an eviction candidate. It is never deleted while
  loaded.
- **Eviction policy (disk):** there is a store budget (bytes) per host. When
  a pull would exceed it, the policy deletes, in order: models no manifest
  role names, then superseded revisions, then the least recently used
  non-role models. The warm tiny model and the current role models are never
  evicted. Every deletion is logged and shown in `gpu.status`.
- **Licences:** a model outside the permissive list is not auto-downloaded.
  It waits for the operator's acceptance (the accept-licence flow).

### Open questions

3. Which tiny model is the warm one? A classifier or a thinking model,
   measured per host class: memo (780M), macuahuitl (24 GB GPU plus NPU),
   Windows, macOS.
4. What store budget per host?
5. Should the router (`opencode-router.mjs`, doris-windows) move into the
   Lemonade container as it is (Node beside lemond), or be rewritten? This needs
   agreement with doris-windows. The image rule (microdnf only) applies to its
   runtime.

## Choosing and re-measuring the warm model (operator, 2026-12-05)

Operator, verbatim: "use the previous measurements, and the latest ones, as Qwen
embedding models keep updating, some might perform better in a few days :P
we're going to need to re-measeure quickly the latest models once a week at
first, then once a month if we notice they remain stable. We'll likely want
something to run quikly-ish on the NPU to keep it nice and memory and energy
efficient, then the ruoter can delegate the fat models that chug on power and
resources accordingly :) but we want a router to be quick, and warm with RAG,
on Forge and Tillandsias info and usage, we want this to be aware of
resources, local models, model usage, model sizes, first time downloads, etc,
and the Local Experts shall also be aware of the local project recently
checked out, so combining those the model shall route the models that best
fit the resources AND the project."

### Selection is measured, never picked by hand

- **Starting point (already measured on memo):** the embedder is
  Qwen3-Embedding-0.6B (R@5 .89, 3/3 ground truth on CPU, Vulkan and ROCm),
  and the small chat model is Qwen3-4B-Instruct-2507 (ctx 32k). Sources:
  `cheatsheets/runtime/lemonade-linux-igpu-benchmark.md` and
  `lemonade-role-model-benchmark.md`.
- **Candidates for the warm router and expert model:** the newest small
  releases of the measured families (Qwen embedding and instruct, and any new
  tiny thinking or classifier models) plus the incumbents, restricted to
  permissive licences.
- **The scorecard is fixed, so results compare across weeks:**
  - routing accuracy on a labelled prompt set (which role should answer);
  - spec-rung1 and recall@5 on the spec corpus;
  - first-token latency;
  - tok/s;
  - resident memory;
  - watts where the platform reports them.
  It is measured per device: NPU first, then CPU, then GPU.
- **The winner per host class** goes into the router manifest (task 7.4).
  A challenger replaces the incumbent only if it is better on routing accuracy
  and recall, and no worse on latency and memory.

### Re-measurement cadence

- **Weekly at first** (a scheduled job per host class). It checks for new
  revisions of the candidate families, pulls only the new ones, runs the
  scorecard one model at a time with the bench rules (flock, memory cap,
  CPU first, no churn), and files the table plus a manifest proposal.
- **Monthly after that,** once the winner has held for four consecutive
  weekly runs. A new upstream release of a candidate family returns it to
  weekly.
- **A manifest change is a reviewed PR,** never applied by the job itself.

### Device placement: NPU, then iGPU, then GPU, then CPU (operator, 2026-12-05)

Operator, verbatim: "The order is NPU/iGPU/GPU/CPU for the warm models. CPU
models are usually far slower on benchmarks, unless proven otherwise this
shall be the fallback hiearchy. NPU's are slower and are only preferred for
being energy efficient, we only pick them when we find an embedding model that
runs quickly and with modest resources in the NPU. That's where we want our
local experts and model router to live, then the heavy models can use the GPU
and other expensive resources."

- **Fallback order for the warm models** (the router's classifier or tiny
  thinking model, and the Local Experts embedder): NPU, then iGPU, then
  discrete GPU, then CPU. CPU is last unless a measurement shows otherwise
  on that host.
- **The NPU is chosen on a measured bar, not by default.** It is preferred
  for energy, not speed. The warm models go to the NPU only when a model on
  it is fast enough and modest in memory; the bar is set from the scorecard
  (8.1) against the iGPU result on the same host. If no model clears the bar,
  the next device in the order is used.
- **Heavy models** (coder, reasoning, vision) use the discrete GPU and the
  other expensive resources. The router loads them on demand within
  `load_admission`, and they are the eviction candidates. The warm models do
  not compete with them for the GPU where an NPU or iGPU can hold them.
- Whether Lemonade's NPU backends run on Linux (memo's XDNA, macuahuitl) is
  measured first, not assumed (task 8.2).

### What the warm router knows (its RAG and live context)

1. **Static knowledge,** from L1 retrieval over the indexed corpus: Tillandsias
   and Forge specs, cheatsheets and methodology, plus Windows, macOS and Linux
   notes and model-handling docs.
2. **Live host state,** read on each decision with no background polling:
   - resources (`gpu.status`, `free_bytes`, the forecast);
   - resident models and their sizes;
   - downloaded versus not-yet-downloaded models, and first-download cost
     from the manifest size;
   - recent model usage (per-model request counts and last use, kept by the
     router).
3. **The project,** from the forge's recently checked-out project:
   - its language and toolchain markers;
   - its size;
   - its own spec, plan and cheatsheet index where it has one (the existing
     per-project spec index; Local Experts already builds it at forge
     launch).

The route is the best fit for both the prompt and project and the resources:
for example, a Rust-heavy repo with a free GPU gets the coder model, while
a battery host under memory pressure gets the NPU model's answer or a busy
retry.
