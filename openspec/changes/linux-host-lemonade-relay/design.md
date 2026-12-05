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
2. Where should the roles run on macuahuitl (GPU, NPU or CPU)? The design
   measures first and asks after.
