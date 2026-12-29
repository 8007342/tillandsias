# Proposal: Local Experts as a verified small-model pipeline behind one Local Router

@trace order:2778-66qw, order:2773-wubi, order:2772-mp9f, order:2766-76ha

Status: proposal for the operator and the coordinator to review. Owner: memo.
Docs and spec only; no product code changes in this change.

## Why

The operator's direction (2026-12-10, relayed by the coordinator; recorded on
order 2773-wubi) is that a forge launched from the tray, on any hardware, with
no settings, always has Local Experts running as fast as the local hardware
allows, with the mini coding models "as the cherry on top". The binding
requirements R1-R5 on 2773-wubi follow from it.

Today's Experts path does not meet that:

- The synthesis prompt asks the model to cite keys it is given
  (`crates/tillandsias-plan/src/pipeline.rs` ~1177-1225, `domain_synthesis_body`).
  Small models collapse when asked to cite: on 2772-mp9f's set, Qwen3.5-0.8B
  scores 12/12 plain on Metal (macbookair) but its v2 score drops to 5/12 under
  the citation prompt, often replying with only a citation token; yoga round 3
  saw the same (v1 12/12, v2 5/12, citations 1/9).
- The per-query `source_keys` sit at the front of the instruction, so no two
  queries share a prompt prefix. On CPU a new excerpt costs 3-6 s of prompt
  reading, while same-excerpt follow-ups cost 0.1-0.3 s (2772-mp9f, yoga
  rounds 2-3 and the forge's clean run).
- A missed tier budget is cached and served again (2768-hdq8).
- Placement, model choice and residency are fixed per host profile
  (`images/default/local-models-roles.json`), not measured at launch.
- Hosts with an NPU, iGPU+dGPU, or Metal have no zero-config path: lenovinha's
  iGPU is not passed through; the Mac has no served embedder and its relay is
  dark by default (2773-wubi events).

## What changes

1. **A verified explanation pipeline.** The embedder retrieves excerpts; a
   small model explains them without being asked to cite; deterministic code
   attaches citations and verifies the explanation against the excerpts. A
   failed verification is retried once, then escalated to a larger local model,
   and otherwise the answer is the cited excerpts or a typed "don't know".
2. **One Local Router endpoint, one answer.** The same router serves the main
   lane's local models and Experts. The answer's metadata names the rung,
   model, device and engine that produced it. Experts never block or evict the
   main model.
3. **Standalone questions.** Agents are told, in the tool descriptions, to send
   standalone questions. The server concatenates a bare follow-up with the
   previous question. There is no tiny-model query rewrite. A session ledger is
   not specified here; it must justify itself by a separate test.
4. **Static-first prompts** so that the prefix is reused across queries.
5. **Zero-config adaptation (2773-wubi R1-R5, binding).** Runtime measurement
   and a named rung ladder; placement by measured speed behind the
   output-agreement probe; one engine per accelerator vendor; the Local Router
   owns pull and load, with downloads an operator decision; typed reasons when a
   rung is unavailable.
6. **Spec fix folded in.** R6 of `expert-serve-grounded-pipeline` lists six model
   ids, including `retrieve`, and the `/v1/expand` route (2769-8vnf), because
   R6 is the clause this change already modifies.

## Capabilities

- `expert-serve-grounded-pipeline` (MODIFIED R6; ADDED pipeline requirements)
- `inference-policy-router` (ADDED: one router, Experts lane priority, answer metadata)
- `local-experts-zero-config` (NEW: R1-R5 and the acceptance runs)

## Impact

- Code later touched by the packets: `crates/tillandsias-plan/src/pipeline.rs`,
  `expert_serve.rs`, `images/default/opencode-router.mjs`,
  `images/default/config-overlay/mcp/forge-plan.sh`, the headless launcher's
  device delivery and the host-side residency path.
- No product code is changed by this change.
- Licences: ungated permissive models only (Apache-2.0, MIT, and the Bonsai
  family as the operator listed). FastFlowLM's licence is open (see design.md,
  Open questions).

## Non-goals

- A conversational session layer or tiny-model query rewrite.
- Any host-specific configuration, host name, or per-host limit.
- Pulling or accepting a licence on the operator's behalf.
