# Tasks: local-experts-router-pipeline

@trace order:2778-66qw

Each task names its plan order. Rows marked (linked) already existed.

## 1. Pipeline

- [ ] 1.1 Never cache a timed-out or degraded synthesis — order 2768-hdq8 (linked; prerequisite)
- [ ] 1.2 Static-first synthesis prompt: no per-query `source_keys`, no citation instruction; reused-prefix count recorded — order 2778-224q
- [ ] 1.3 Deterministic citation attachment and verification; retry once, escalate, fall back to excerpts or "don't know"; `answered_by` metadata — order 2778-rds6
- [ ] 1.4 Standalone-question guidance in tool descriptions; server-side concatenation of bare follow-ups; no model rewrite — order 2778-q569
- [ ] 1.5 R6 lists the six served model ids and `/v1/expand`, pinned by a litmus — order 2769-8vnf (linked)

## 2. One Local Router, zero config

- [ ] 2.1 One router for main lane and Experts: router starts in every forge; Experts lane never waits on or evicts the main model — order 2778-zczq
- [ ] 2.2 Runtime measurement and the named rung ladder with typed unavailability reasons (R1, R4, R5) — order 2778-ui63
- [ ] 2.3 Placement by measured speed per device behind the repeated output-agreement probe; one engine per vendor; device delivery by device found (R3) — order 2778-47r5 (NPU engine work stays on order 2656-qc8s, linked)
- [ ] 2.4 Host-side Local Router owns pull and load; a missing model is `needs-download` until the operator decides — order 2778-dy4p
- [ ] 2.5 Endpoint defaults use names, never numeric loopback — order 2774-d5e3 (linked)

## 3. Acceptance

- [ ] 3.1 (b) 2772-mp9f's set through the whole pipeline vs the host's best single model, with latency and RAM — order 2778-a7pq
- [ ] 3.2 (a) tiny coding model on a fixed set of small repo tasks judged by tests: alone / with Experts / larger model alone — order 2778-2fby
- [ ] 3.3 (c) stock zero-settings tray launch per host class (16 GB laptop, Mac, Windows, iGPU+dGPU, A5000/large RAM) — order 2773-wubi (linked; its exit criterion)

## 4. Related, not in this change

- Context work: 2766-76ha and its slices 2766-r3tp, 2766-pjgp, 2766-wiwk, 2766-wcgz; 2764-kjun (first-turn budget).
- Benchmark collection: 2772-mp9f.
