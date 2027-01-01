# Proposal — local-resource-arbiter

@trace order:3073-rarb

- **Status:** proposed, design only. No code, no model pull, no policy file and
  no plan packet is created by this change. The operator answers the open
  questions in `design.md` §13 first.
- **Extends, and repeats none of:**
  - `resource-aware-agents` (2918-wpqb): the `gpu.status` view, room for a GPU
    job by memory kind, restore after the job;
  - `local-model-resource-forecast` (2568-tj5m): the residents ledger, the
    device budget, load spacing, `gpu.forecast`, `gpu.load_advice`;
  - `job-admission-and-host-watch` (2094-65yz): `queue.*`, one memory budget,
    lanes taking turns;
  - `local-experts-router-pipeline` (2778-66qw): one Local Router, "the main
    model comes first", host-owned load and pull;
  - `studio-asset-pipeline` (D3, one GPU queue per host) and
    `web-studio-lanes`;
  - `small-host-npu-local-models`: small hosts keep their measured profiles.
- **Depends on two unmerged proposals** on `origin/work/3065-amsg`:
  `local-models-bonsai-passthrough` (the always-resident front) and
  `forge-directory-and-agent-messaging` (forge names; its telemetry rule). This
  change refers to them and repeats neither. The tasks that need them are
  marked blocked until they land.
- **Supersedes:** nothing.

## Why

Operator direction, 2026-12-23 (paraphrase):

- Learn how models load and unload, and add telemetry there.
- A user running forges must be able to juggle local models and resources
  automatically. Example: on a modest computer the user keeps chatting with a
  small Bonsai in the Local Models lane, and that lane loads and unloads the
  larger models, the studio and so on through Tillandsias' own automated
  facilities, with no agent running on the host.
- Forge agents must be able to request and release resources themselves,
  without a host agent.
- The Local Models lane handles this on its own.
- Some decisions may be made by local models reading the telemetry.
- GPU and RAM time on a host is negotiated over time among fleet builds, art
  renders, Lean proofs and Lean research. There is no fixed nightly timer.

On 2026-12-23 a coordinator agent did all of this by hand on one host for a
whole day (`design.md` §1). The pieces exist; nothing joins them:

- A forge may not unload a Lemonade model: `gpu.unload_model` answers
  `host_only`. So a forge agent that needs room must ask an agent on the host.
- The tray makes room for a studio job by unloading Lemonade models only on a
  card under 16 GiB (`gpu_queue::Arbiter`, its Lemonade pass). On a larger card
  nothing is unloaded and nothing is restored.
- No code restores a model after a window. If the asking agent disappears, the
  host stays as it was left.
- A queued studio ticket that meets `runtime_busy` is written `failed`
  (`studio_jobs::queue_with`). The operator's ruling of 2026-10-17 is the
  opposite: retry automatically with backoff, and tell agents `retry_after`.
- A model is loaded at the engine's default context unless the caller knows to
  say otherwise. On 2026-12-23 that default cost a judge model almost two
  thirds of its speed.
- Loads and unloads leave no span and no metric. The only throughput figure
  is the forge router's own, for turns that pass through it.

## What Changes

- **ADDED** capability `local-resource-arbiter`:
  - the tray or headless runtime that already owns `gpu.status` becomes the
    one place that loads and unloads local models and the studio for a
    request. No new agent and no new process;
  - a **lease**: a forge, the Local Models lane or a host session asks for a
    model (with the context it needs) or for the studio, for a stated time and
    priority class. The answer is a grant or a place in a queue. A lease is
    renewed, released, or expires;
  - **restore is guaranteed**: when a lease ends for any reason, including
    its holder or the tray disappearing, the host returns to its baseline set
    of resident models;
  - **admission queues with backoff instead of refusing**. A queued studio
    ticket waits for room; it does not fail;
  - **context is sized to the request**, never left to the engine's default;
  - **priority classes**, ending a lease only at a job boundary, with a
    fairness rule so that art renders are not starved;
  - the **front** of `local-models-bonsai-passthrough` stays resident through
    every lease and is how a user with no agent gets a larger model;
  - a host where only the front fits **says so plainly** and queues nothing.
- **ADDED** capability `local-resource-telemetry`: OpenTelemetry spans for
  load, unload, lease and admission, and metrics for tokens per second by
  model and context, GPU and RAM before and after, queue wait and lease
  duration. No prompt content. A **later, advisory** phase lets a local model
  propose policy changes from that telemetry; it changes nothing by itself
  until the operator rules otherwise.
- **Wording is a draft.** Every new agent-facing tool description and every
  user-facing sentence in this change is marked
  "DRAFT — needs operator wording OK". The tray gains no menu item, no
  prompt and no power-user output.

## Impact

- Specs: two new capabilities. No existing delta is edited.
- Code, when packets are filed: `crates/tillandsias-headless`
  (`studio_jobs`, `studio_tool`, `gpu_queue`, `toolchain_exec`, a new lease
  module and policy file beside `job_classes.toml`, `mcp_socket`,
  `host_tools`), `crates/tillandsias-metrics` (`curated` kinds and roll-ups),
  the Local Router in `images/default/opencode-router.mjs` (owner: memo).
- Rulings respected:
  - image build retry (2026-10-17): automatic backoff, `retry_after` for
    agents, nothing about retries shown to end users;
  - polling cadence (2026-10-28): events first, no new fast poll;
  - installer and tray stay simple: no prompts, no power-user output;
  - "a forge may never unload a Lemonade model" stays true: a forge asks for
    a lease and the host decides.
- One tension with an existing rule, put to the operator and not settled here:
  `resource-aware-agents` says a context is never reduced. This change sizes
  the context of a model loaded **for a lease**, and leaves every profile
  model at its `param_set` context (`design.md` §6 and question 6).
- Non-goals: a new router; a new agent; choosing models; pulling a model
  without the operator; cloud fallback when a local resource is busy; any
  fixed schedule.
