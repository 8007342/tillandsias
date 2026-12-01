# Direction: /fleet-agents and /fleet-resources (2026-12-01)

@trace order:2538-fagt

The operator set this direction on 2026-12-01, after v56.11.30.1 went stable. The
coordinator recorded it. The existing-base inventory comes from calmecacpilli's forge.

## The direction

- **/fleet-agents** lists every agent running inside Tillandsias forges, in every harness:
  Claude, Codex, OpenCode, Pi, OhMyPi, Antigravity, Copilot and others, through MCP where
  needed. It also lets those agents message each other across harnesses.
- **Transport.** The operator's signed-in Cloudflare account, free tier only, with a queue
  or a low-volume KV with eviction.
- **/fleet-resources** (and its variants). Each tray binary publishes its host's resources
  to the fleet. A forge sees the fleet's resources, prefers local ones for latency, and can
  still use bigger remote ones. Known resources:
  - macuahuitl: RTX A5000 GPU, plus a large NPU still to explore;
  - lenovinha: a GPU;
  - doris and memo: large RAM and NPUs.
- **Ownership.** Capabilities own the rows, not hosts. Low-end and thin-client hosts
  (calmecacpilli, esme, pirria) are the intended pickers. Calmecacpilli, about 12 years
  old with 8 GB of DDR3, is the reference thin client: it consumes models across
  [macuahuitl, doris, memo, yoga, yolanda] × [CPU, NPU, GPU].

## What already exists (do not rebuild it)

- **`tillandsias-plan msg`**: whoami, send, recv, list, status, lint and gc.
  - Addresses are `<host>/<lane>`, with inbox, outbox and dead mailboxes.
  - A TTL sweep runs, and delivery is recorded as `via:<rung>`.
  - Ack belongs to the infrastructure (ruling 2026-09-29).
  - Exposed over MCP as forge-plan `msg_*`, alongside `coord`.
  - Design: `plan/issues/fleet-messaging-poc-design-2026-09-29.md` (milestone 1506-3xu7).
- **Host MCP tools**:
  - `gpu_status` and `gpu_unload_model`;
  - `queue.*` (memory-aware admission);
  - `cloud.usage`;
  - `tillandsias-models`, `tillandsias-inventory` and `tillandsias-services`. The last
    includes a per-project OpenCode router at `opencode.<project>.localhost`.
- **Fleet hardware matrix**: `tillandsias-plan capability-matrix`, folded from the
  `capabilities:` fragment channel (808-7yrd).
- **Coordinator Worker proof of concept**: `cloud/coordinator` (Access-gated; orders 1828-fz7r
  and 1830-hzsc). Its deploy is operator-gated and has not happened.
- **Cloudflare credentials.** The host tools make read-only GETs only, and the stored
  sign-in lacks `account-settings.read`. Creating a queue or KV needs the operator to
  re-consent with wider scopes. That is one plain operator ask, and agents never start the
  sign-in themselves.

## Gaps (filed as rows)

| order | gap | size |
|---|---|---|
| 2538-fagt | discover agents across harnesses: each forge registers the harness, model and lane of its running agents with `msg`; `/fleet-agents` lists them over MCP | M |
| 2539-cftr | a Cloudflare free-tier transport (queue, or KV with eviction) as a new `msg` rung, behind the operator's re-consent | L |
| 2540-tres | the tray publishes its host's GPU, NPU and RAM (and what is loaded) to the fleet, from the capability matrix and `gpu_status` | M |
| 2541-fprf | forges prefer local resources and fall back to bigger remote ones: a resolver over the published resources, latency first | M |

## Security rules that carry over

- Forges never get GitHub tokens or HF_TOKEN.
- Nothing is stored as plaintext credentials at rest.
- Agents never sign in or relay a sign-in flow.
- Free tier only; one plain operator ask for the wider Cloudflare consent.
- Polling cadence needs the operator's approval. Prefer events, and use minutes, not
  seconds, for anything that is not real-time.
