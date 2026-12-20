# Proposal — agents see the host's resources, GPU jobs get room, and the big model delegates (2918-wpqb)

Status: **design only; measurement before code.** Nothing is built.

@trace order:2918-wpqb, order:2918-gnyp, order:2918-ciqi, order:2918-hy7e

This change extends `openspec/changes/job-admission-and-host-watch`
(2094-65yz). It builds on its admission queue, where a submission MAY
already declare a GPU need. It does not repeat that change. It also builds
on the small-model placement work (2918-exrb, 2918-cdzw, 2918-x2c9) and the
doris profile fixes of 2918-evwy.

## Why

Operator, 2026-12-17: "How are we going to deal with Qwen which fits whole
VRAM to juggle the renders that run on the GPU as well? Can the large Qwen
delegate to sub agents that use the tiny Qwen, or the NPU Qwen, to lead the
GPU work? We need agents to be resource aware, to orchestrate their sub
agents accordingly."

Measured the same day on two hosts:

- **macuahuitl (discrete RTX A5000, 24.5 GB VRAM).** Qwen4-35B-A3B, the 4B
  and the embedder held 22.4 GB. A render then had no VRAM. One cold load ran
  out of memory and evicted every resident model.
- **doris (Radeon 890M, unified memory, 62 GB).**
  - Qwen4-35B-A3B on its own takes about 37 GB. Free RAM went from 47.6 GB to
    10.2 GB at ctx 65536, and to 11.6 GB at ctx 32768. Halving the context
    saves only 1.4 GB, so context is not the lever, which matches the
    operator's rule that context is never reduced.
  - Two failures came from the router's fallback. A GPU 4B cold-loaded next
    to Qwen4 and the host reached 0 GB free. Later, Qwen4 was busy with its
    one allowed request, so the router loaded Qwen3.6-35B, Lemonade evicted
    Qwen4, and a 400 s turn produced nothing.
  - The WSL VM's 4 GB cap holds one forge (OpenCode used 2.8 GB) with about
    1 GB to spare. A second OpenCode in the same forge sent the VM into swap
    and it stopped answering for minutes.

No agent can see any of this. The router's view is "a model is busy"; it
cannot tell "the GPU is full" apart from it, and a GPU job cannot ask for
room.

## What Changes

1. **A resource view agents can read (2918-gnyp).** The existing MCP tool
   `gpu.status` (called `resources_now` in this change) is extended, not
   doubled, and stays small enough for a slim first turn. It reports, per
   device: total and free memory, resident models with their ctx and
   lane, queue depth, and pending GPU jobs. It is read-only.
2. **Room for a GPU job, with one strategy per host (2918-ciqi).** A GPU job
   declares the GB it needs through the admission queue. The broker frees
   that room with the strategy that works on the host's memory kind:
   - **Discrete VRAM: demote placement.** Reload the big model with more MoE
     expert layers on the CPU (`--n-cpu-moe`), and restore it after the job.
   - **Unified memory: a small chat model stands in.** Moving layers to
     "RAM" frees nothing there, so the big model is unloaded between turns
     and reloaded after the job. A small chat model is loaded first and stays
     loaded, and the router sends it the chat meanwhile (operator,
     2026-12-18). On doris that is the NPU 4B: during image jobs it kept its
     first word at about 4 s, while the GPU 4B took up to 93 s. The app shows
     nothing about it.
   - **Never shrink the context.** Under either strategy the context size is
     never reduced (operator rule).
   - **A busy fat model is waited for, never replaced by another fat model.**
3. **Delegation by resource (2918-hy7e).** The orchestrator (the big model)
   plans and reviews. Long tool loops and GPU-heavy work go to sub-agents on
   the NPU or CPU small models. While a GPU job has the big model
   unloaded, chat goes to the small one that stayed loaded. The first exit criterion is a slim sub-agent prompt that fits
   the NPU 4B's 8192-token context. Today a sub-agent turn with OpenCode's
   full tool schemas is about 42k tokens, so it overflows back to the big
   model and nothing moves off the GPU.

## Impact

- **Router.** memo owns `images/default/opencode-router.mjs`, so the router
  pieces are coordinated with memo:
  - the wait-never-swap rule;
  - reading `resources_now` before a fallback load;
  - the sub-agent prompt profile.
- **Host side.** The resource view comes from the tray or headless binary
  (Lemonade `/health`, GPU memory counters, `router.decision` queue_wait) and
  is exposed through forge-plan.
- **Broker.** Extends the admission queue of 2094-65yz with a GPU-need
  branch.
- **Measurement first.** No packet ships code before its probe has run:
  - **CUDA demote and restore cost** on macuahuitl. The probe is sent; the
    coordinator runs it.
  - **Unified-memory unload and reload cost** on doris: measured, about
    45 s for a round trip (tasks.md, Probe B).
  - **Slim sub-agent prompt size** against the NPU 4B's 8192 tokens.
