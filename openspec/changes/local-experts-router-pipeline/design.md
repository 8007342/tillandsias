# Design: local-experts-router-pipeline

@trace order:2778-66qw, order:2773-wubi, order:2772-mp9f, order:2766-76ha, order:2656-qc8s

## Inputs and their status

| Input | Status |
|---|---|
| 2773-wubi R1-R5 and the operator's words; lenovinha iGPU+dGPU inventory; Mac gap list | binding / ledger events |
| 2772-mp9f set v1, scoring v1/v2 and amendments; results from macbookair (Metal), yoga rounds 1-3, the forge's partial and clean runs | measured, small n |
| 2766-76ha explainer pilot, its correction, and the SESSION TEST | measured, n=10 for the session test |
| 2656-qc8s NPU event (Intel NPU via OpenVINO, acceptance probe) | measured on macuahuitl |
| yoga forge's design artifact (proposal+pilot, architecture, runtime) | proposal; claims tagged there as measured, cited or estimated |
| research report `plan/issues/research-local-model-context-2026-12-10.md` (origin/work/research-local-context) | unverified; only cited where noted |

## 1. The pipeline

```
question ──► normalise (standalone or concatenated)
         ──► embedder: retrieve top-k excerpts, R9 floors
              │ no hit above floor ──► typed "don't know" + scored excerpts
         ──► explainer (small rung): static prefix + excerpts + question, no citation instruction
         ──► verifier (code): attach citations, check claims against excerpts
              │ pass ──► answer {text, citations, answered_by}
              │ fail ──► retry once on the same rung
              │ fail ──► escalate to the next larger resident-eligible rung
              │ fail / no larger rung / budget spent ──► cited excerpts (retrieval-only digest)
```

### 1.1 The model is never asked to cite

Evidence (2772-mp9f): Qwen3.5-0.8B on Metal is 12/12 plain and 5/12 v2 under
the citation prompt, often replying with only the bracket; on yoga, v1 12/12 but
v2 5/12 with citations 1/9. Qwen3-1.7B scored 9/12 with the citation prompt
against 10/12 plain in the forge's partial run. The coordinator's direction,
recorded on 2772-mp9f (SCORING v2 amendment 2), is that code attaches
citations; citation-by-model stays a diagnostic.

### 1.2 Deterministic attachment and verification

The verifier is code (Rust, in `tillandsias-plan`'s pipeline), not a model.
Excerpts are numbered by source line. For each sentence of the explanation the
verifier:

1. extracts the checkable tokens: numbers with units, percentages, durations,
   identifiers (paths, requirement ids, flags, env vars, quoted strings), and
   modal words (MUST, MUST NOT, SHALL, never, at most, at least);
2. attaches the excerpt line span(s) where those tokens occur, preferring the
   span with the largest token overlap;
3. fails the sentence if a checkable token occurs in no excerpt, or if a modal
   is inverted against the supporting span (e.g. the span says MUST NOT and
   the sentence says may);
4. fails the explanation if any sentence fails, or if no sentence carries a
   checkable token and the excerpts did not contain the question's key terms
   (an ungrounded paraphrase).

A sentence with no checkable token and some lexical overlap passes with the
span of highest overlap attached. The verifier never edits the explanation;
it accepts or rejects it whole. The thresholds are tuned against 2772-mp9f's
v1 set and the pilot's recorded failures (qwen2.5:0.5b invented "port 8080"
and "50%", and answered Yes to all three No items, yoga round 1), which must
all be rejected.

A refusal from the model ("NOT IN EXCERPT" and the v2 paraphrase list) is not
an explanation: the pipeline answers "don't know" with the scored excerpts,
without escalating, because escalating a correct refusal costs time and the
REFUSE items in v1 are refused correctly by every passing model.

### 1.3 Retry, escalate, fall back

- **Retry once** on the same rung with the same prompt and a different seed.
- **Escalate** to the next rung of the ladder (section 4) that is resident, or
  loadable without evicting the main model (R2). An escalation that would wait
  longer than the remaining tier budget is skipped.
- **Fall back** to the retrieval-only digest that R3 already defines (cited
  excerpts, no prose), or to "don't know" when nothing clears the floor.
- A fallback or timed-out answer is never cached (2768-hdq8 is the
  prerequisite fix).

### 1.4 One endpoint, metadata names who answered

The caller sees one answer from one Local Router endpoint. The response carries
`answered_by: {stage, rung, model, device, engine, attempts, verified}` where
`stage` is one of `explainer`, `escalated`, `excerpts`, `dont_know`, plus the
reason the earlier stages were skipped, as a typed value. Counts, ids and enums
only; no prompt text, matching the router's existing telemetry rule.

## 2. One router for the main lane and Experts

The in-forge router (`images/default/opencode-router.mjs`) already reads the
role map, residency, busy back-off and the forecast hook. Experts' chat calls go
through it rather than re-implementing residency in Rust. The router starts in
every forge, not only OpenCode forges (artifact architecture section 1: today it
starts only from `entrypoint-forge-opencode.sh`).

Priority rules:

- The main lane's model is admitted first; Experts take what remains (R2).
- An Experts call never waits on the main model's busy back-off and never
  causes a load that evicts it; if no Experts rung is resident and none fits
  beside the main model, the Experts call falls to the excerpts stage at once.
- The in-forge router still has no load path (FORGE-ROUTER-6). "The Local Router
  owns pull and load" is satisfied by its host-side half: the tray's residency
  path (`gpu.load_advice` / `gpu.unload_model` in
  `crates/tillandsias-headless/src/gpu_queue.rs`), which the in-forge router
  asks. This keeps loads host-side, as ruling b and FORGE-ROUTER-6 require.

## 3. Requests: standalone questions, no rewrite

SESSION TEST (2766-76ha, yoga's forge, n=10 follow-ups, live retrieve top 8):
hit@3 / hit@8 / MRR were 0/2/0.04 for the bare follow-up, 4/6/0.36 for
first question + follow-up concatenated, 3/6/0.35 for a 1.7B rewrite, and
7/9/0.74 for an agent-written standalone question. So:

- Tool descriptions (`experts_retrieve`, `spec_answer`, `methodology_ask`,
  `lemon-experts`) tell the agent to send a standalone question that names the
  file, requirement or symbol.
- When a request carries more than one user turn and the last is short or
  starts with a pronoun reference, the server concatenates it with the
  previous user question. Deterministic; no model.
- No tiny-model rewrite.
- A session ledger (corrections, dedup, stale-fact detection) is out of this
  change. Each of those three mechanisms may be proposed later only with its
  own test against the standalone-question arm.

## 4. Zero-config: measurement, rungs, placement, engines

### 4.1 Measured at runtime (R1)

At router start and on change (device added or lost, memory pressure, the main
model loaded or unloaded), the host-side Local Router measures:

- RAM available, VRAM per device, iGPU shared ceiling, NPU presence and engine,
  Metal; what is already loaded and its resident size;
- per device and candidate model: prefill tok/s and decode tok/s on a fixed
  short probe, and the load time, measured separately.

No host name and no per-host limit enters the decision. Floors prevent swap:
a rung whose resident size plus the main model's would leave less than the
headroom of ROUTE-4 is unavailable, with a typed reason.

### 4.2 The ladder of rungs (R4)

Rungs, highest first; each is reported by name:

| Rung | What answers | Example fit |
|---|---|---|
| `explain-large` | a 2-4B explainer (e.g. Qwen3.5-2B, Qwen3-4B) | dGPU, A5000, Mac 16 GB |
| `explain-small` | a 0.8-1.7B explainer (e.g. Qwen3.5-0.8B, Qwen3-1.7B) | 16 GB laptop CPU, NPU |
| `excerpts` | embedder only: cited excerpts, no prose | any host with an embedder |
| `excerpts-lexical` | no embedder: typed refusal with grep remedy | embedder unavailable |

Escalation in 1.3 moves up this ladder. The rung's model is chosen from
candidates that passed the bake-off (2772-mp9f through the pipeline, section 6),
not from a per-host table.

Benchmark facts the ladder must respect (2772-mp9f):

- Qwen3.5-0.8B: 12/12 plain on Metal (llama-server); under ollama it showed no
  prefix reuse (follow-ups 1.67 s, equal to a new excerpt) and 4.34 GB
  resident from a 766 MB file (yoga round 3). Its rung choice therefore depends
  on the engine, and the measured follow-up time decides.
- qwen2.5:0.5b fails (4/12 v1, inventions). It is not an explainer rung.
- Qwen3-1.7B is prompt-sensitive: 10/10/10 plain, 8/7/8 with a run label
  prepended (forge clean run). The static prefix is therefore fixed and tested.
- Qwen3.5-2B: 11/12 plain, 11/12 v2, citations 9/9 on Mac; its one miss is a
  correct refusal in other words, which amendment 1 now scores as refused, so
  12/12 v2 after re-scoring.
- On CPU, a new excerpt's prefill takes about 3-6 s (yoga rounds 2-3, forge
  partial run); same-excerpt follow-ups 0.1-0.3 s.

### 4.3 Placement by measured speed behind the agreement probe (R3)

On a multi-device host, each model goes to the device with the best measured
speed for its role (e.g. dGPU for the main model; iGPU or NPU for the embedder
and explainer), after the main model's placement. A device is used only after
the output-agreement probe passes: several repeated inferences compared with
the CPU (cosine for embeddings, exact match at temperature 0 for chat), with
fall-back by name on NaN, mismatch or device-lost. The probe is repeated
because macuahuitl's bad NPU state passed the first two inferences and then
gave NaN (2656-qc8s).

### 4.4 An engine per vendor

| Accelerator | Engine |
|---|---|
| Intel NPU (and Intel iGPU) | OpenVINO (2656-qc8s: embeddings cosine 0.999-1.000 vs CPU) |
| AMD NPU (XDNA2) | FastFlowLM, through Lemonade (licence open) |
| Apple | Metal through llama.cpp (llama-server) |
| NVIDIA | CUDA through llama.cpp / Lemonade |
| AMD iGPU / other GPU | Vulkan through llama.cpp |
| CPU | llama.cpp |

Device delivery into the inference container follows the device found, not the
ROCm tier (artifact runtime section 1: `/dev/dri` is passed only for the
`gpu-rocm` tier or the llama-server engine, and `/dev/accel` never).

### 4.5 Pull and load

The host-side Local Router owns pulls and loads. A model that is not on disk is
a rung that is unavailable with reason `needs-download` and the size; a
download happens only on the operator's decision (on Mac this is the #2262
relay decision). The router never pulls silently.

### 4.6 Typed reasons

When a rung is unavailable, the reason is one of a closed set:
`needs-download`, `licence-not-accepted`, `does-not-fit`, `would-evict-main`,
`device-not-delivered`, `engine-missing`, `probe-failed`, `probe-pending`,
`busy`, `embedder-unavailable`. Each carries a remedy line.

## 5. Static-first prompt

Order, most stable first: system instruction (static per domain, no
`source_keys`), the context pack, then the excerpts, then the question. Per-query
`source_keys` leave the prompt entirely, since the model no longer cites. The
measurement is the engine's reused-prefix count (`cached_tokens` or
`timings.cache_n`) on the second query of a domain.

## 6. Acceptance

- **(a) Coding with Experts.** A fixed set of small real tasks from this repo,
  each judged by its tests, in three arms: a tiny coding model alone; the same
  model with Experts; a larger local model alone. Experts pass if arm 2 beats
  arm 1 and closes part of the gap to arm 3, with the set and the margins fixed
  before the run.
- **(b) The benchmark through the whole pipeline.** 2772-mp9f's set run
  end-to-end through the router against its best single model on that host,
  with latency (p50/p90, new-excerpt and follow-up separately) and peak RAM.
- **(c) Stock tray launch per host class**, zero settings: 16 GB laptop, Mac,
  Windows, iGPU+dGPU, A5000/large RAM. Each reports its active rung by name,
  no swap, no eviction of the main model. This is 2773-wubi's exit criterion.

## 7. Licences

Ungated permissive licences only: Apache-2.0 and MIT, including the Bonsai
family as the operator named it. Models under community, gated or
research licences are not candidates (llama3.2:3b, Gemma, LFM). FastFlowLM's
NPU binaries are under the "FastFlowLM NPU Binary License" (free for
commercial use, redistribution unmodified), per the design artifact; not yet
accepted.

## 8. Open questions for the operator

1. FastFlowLM: accept its binary licence (through `accept-licence`), and may it
   be baked into the image (redistribution)?
2. FastFlowLM downloads: the binary (~57 MB) and NPU model builds (~3.7 GB on
   yoga's list): who decides, and per host or once?
3. FastFlowLM chattiness: its server logging and any network calls it makes
   are not characterised; is a network-silent run a requirement?
4. Downloads in general: is a per-model operator prompt in the tray the
   decision path, or a one-time "allow Experts downloads" setting?
5. Acceptance (a): who picks the fixed task set, and what margin counts as
   "Experts help"?
6. Should the Windows class include an Intel NPU host for (c), since the
   agreement probe is its only protection there?

## 9. Not verified here

- The research report says llama.cpp hybrid-model checkpoints are invalidated
  (an upstream issue it cites); that may explain Qwen3.5-0.8B's missing reuse
  under ollama. Unverified; the packets measure it rather than assume it.
- The verifier thresholds are a design, not a measurement.
- Router memory per forge; FastFlowLM in a rootless container on kernel 7.3.
