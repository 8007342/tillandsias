# Reading rule, written before any measurement (order 2941-pm9q, yoga, 2026-12-17)

Reference: the current router's judge, Qwen3-4B-Instruct-2507-GGUF on llamacpp:vulkan,
asked with the router's own classifier messages and knobs (images/default/opencode-router.mjs
classify(): the same system text, user text cut to 3000 chars, max_tokens 8, temperature 0,
the first FAST|CODE|COMPLEX word, anything else = COMPLEX).

Candidates: qwen3.5-2b-FLM and qwen3-it-4b-FLM on the NPU, same messages and knobs.

A candidate PASSES if its label equals the reference's on at least 90% of prompts.tsv
(33 of 36). This threshold is set here by yoga; it is not a fleet floor.
Also reported, not part of the pass: agreement of each model with the label a prompt was
written for ("intended"), and the classifier call's latency p50/p90.
One run per model; temperature 0, so a second run is expected to repeat it.
