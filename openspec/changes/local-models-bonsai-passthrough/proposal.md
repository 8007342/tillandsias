# Proposal — local-models-bonsai-passthrough

@trace order:3065-amsg

- **Status:** proposed, design only. No model is pulled, no role map is edited
  and no plan packet is filed by this change.
- **Owner of the affected rows:** the Local Router and Local Models rows belong
  to the memo and doris hosts (`local-experts-router-pipeline/proposal.md`
  names memo as owner). This change is a proposal to them and to the operator;
  it does not claim their rows.
- **Builds on:** `local-experts-router-pipeline` (one Local Router, measured
  limits, "the main model comes first", host-owned pull and load, typed
  reasons, the licence rule) and the role map
  `images/default/local-models-roles.json` (roles, `preload`, `max_resident`,
  `chat_ctx_size`, `param_sets`).
- **Supersedes:** nothing.

## Why

Operator direction, 2026-12-23 (paraphrase): in the Local Models lane, by
default on every host, pin one tiny Bonsai chat model that stays loaded with a
large context. It is the chatty, quick front the user talks to. It mostly
passes work through to larger models, local or cloud, so it never competes for
RAM or GPU with the big processes.

Today:

- Which model answers first is decided per profile by the role map. On small
  profiles the chat home is a 4B model on the NPU or GPU; on large ones a 35B
  model is preloaded. No profile has one small model that is always resident
  and always the first to answer.
- When a large model is loading, busy or evicted, the user waits with nothing
  answering.
- A small resident model and a large one can evict each other (the windows
  profile's note records one such eviction on doris, 2026-12-17).

## What Changes

- **ADDED** capability `local-models-bonsai-front`:
  - every host profile names one **front** model from the Bonsai family, loaded
    by the host at start and never unloaded while the lane runs;
  - the front answers short conversational turns itself and hands every other
    turn to a larger local or cloud model through the existing Local Router,
    telling the user it did;
  - the front's memory is budgeted **before** any other model's, from a
    measured figure, and no other load may evict it, nor may it evict the main
    model;
  - when the front cannot be loaded, the lane still works: the reason is one of
    the existing typed reasons and the router behaves as it does today;
  - the licence rule is unchanged: ungated Apache-2.0 or MIT only, and a pull
    is the operator's decision.

Which Bonsai model, how large a context, and how much memory per host class are
**not** decided here. They are open questions with the measurements that would
answer them (`design.md` §5).

## Impact

- Specs: one new capability. No existing delta is edited.
- Code, when packets are filed by the owning hosts:
  `images/default/local-models-roles.json` (a `front` entry per profile),
  `images/default/opencode-router.mjs` and the host role preload (pinning and
  pass-through), `images/inference/lemonade-lane.sh` (resident args),
  fixtures under `scripts/lua/`.
- Non-goals: choosing the large models; changing the Local Experts pipeline;
  pulling any model without the operator; a new router.
